# Database Schema Reference

The full Postgres schema behind `main/`, as it exists in
`main/supabase/migrations/` — `20260801155807_remote_schema.sql` (the baseline
dump, 19 of the 20 objects below), `20260820_meeting_transcripts.sql` (the two
meeting-transcript tables, additive), `20260914_manual_redaction_editor.sql`
(the three `case_document_*` tables),
`20260915_case_verification_and_regeneration.sql` (two additive `cases`
columns plus one RPC), and the account-roles migrations applied
2026-09-27: `20260927_profiles_access_role.sql` (`profiles.role`/
`linked_clinician_id` plus the immutability trigger),
`20260927_case_opinions_questions_rls.sql`, and
`20260927_mtbs_mtb_cases_rls.sql` (RLS for the new roles — see "Row Level
Security" below), plus the later issue #90/#91/#92 migrations and the three
issue #93 account-deletion migrations
(`20270101_issue93_account_identity_and_helpers.sql`,
`20270102_issue93_board_history_and_handover.sql`,
`20270103_issue93_account_deletion_and_jobs.sql` — summarised under
"Account deletion and board handover (issue #93)" below; product rules and
Edge Function setup: `docs/ACCOUNT_DELETION.md`). This is the single reference
for what table holds what; nothing here needs to be re-derived from the SQL
or from app code.

Project: `vMTB-Veritas` (`gwvqxetjheveelqrkjhg`), org `VMTB.in` — see
`docs/CLOUD_INVENTORY.md`. **Do not confuse with `VMTB-Amala`
(`togobilqdevoyijxrexc`)**, an unrelated project in the same org — see the
"Known issue" callout at the bottom of this file, which is exactly about that
confusion.

## Tables and views

| Table / view | Purpose | Key columns |
|---|---|---|
| `cases` | Core case record | `case_name`, `patient_name`/`patient_age`/`patient_sex`, `cancer_type`, `summary` (text), `ai_generated_summary` (text, default `''`), `treatment_plan` (text), `summary_status` (CHECK `processing`/`unverified`/`verified`/`failed`, DEFAULT `'processing'` since `20261201_issue68_case_state_machine.sql` — it used to default to `'verified'`; legal transitions between those four are enforced by the `trg_cases_state_transition` trigger, so e.g. `processing → verified` is rejected — see "Case lifecycle state machine" in `docs/CASE_AND_MTB_WORKFLOW.md`), `case_state` (**stored generated column**, `processing`/`failed`/`needs_verification`/`verified` — the one computed state every UI status badge reads; `archived_at` stays a separate flag), `report_status` (default `'not_ready'`, CHECK `not_ready`/`verified`/null), `request_id` (**unique** — the join key to the document-AI pipeline's S3 prefix, see `docs/DOCUMENT_AI_PIPELINE.md`), `owner_id` → `profiles(id)` ON DELETE NO ACTION (repointed from `auth.users` by issue #93), `deleted_with_account_at` (timestamptz, nullable, server-only via `cases_guard_account_deleted_column` — set when the owner ticks "delete my cases"; hidden immediately and hard-deleted on day 30), `first_verified_at` (timestamptz, nullable — set **once** on first verification and never cleared; this, not `summary_status`, is what gates tab locking in `ViewCase.tsx`, because `summary_status` cycles back to processing on every regeneration), `summary_regeneration_count` (int, default 0, CHECK `0..5` — the cap on the owner-facing "Regenerate Summary" action), `archived_at` (timestamptz, nullable — set by `archive_case()`, cleared on restore; archived cases have no `mtb_cases` rows, see RPCs below), `content_generation`/`summary_generation` (bigint — bumped by every committed edit / stamped by the run that wrote the summary), `verified_generation` + `verified_snapshot` (jsonb: summary, age, sex, cancer type, notes, verified_at — what MTB members see while newer changes are unverified); see "Edits and pipeline runs" in `docs/DOCUMENT_AI_PIPELINE.md`. `patient_age`/`patient_sex` are **written by the document-AI pipeline**, not by case creation, and are nullable — every read site must handle null. `patient_name` is user-entered only and is **never written by any Lambda**. Non-owner reads should go through `cases_viewer_safe` below, not this table directly (see "Row Level Security"). Issue #93 makes a kept case whose owner is deleted/inactive **read-only** (`can_edit_case` requires an active effective owner; `deleted_with_account_at IS NULL`), hides ticked cases from all reads, and clears `patient_name` on day 30. |
| `cases_viewer_safe` | **View** (`20260922_cases_patient_name_read_guard.sql`, applied live; redefined by `20261210_issue91_case_tables_rls.sql` for issue #91 and again by `20270101_issue93_account_identity_and_helpers.sql`) — every `cases` column unchanged except `patient_name`, which is `null` unless `owner_id = effective_owner_id()` **and the owner account is active** (so a linked coordinator still sees it, and it is masked immediately for everyone once an owner starts deletion/erases), plus the computed `case_state` (`20261201_issue68_case_state_machine.sql`) and `owner_deleted` (issue #93: `not is_account_active(c.owner_id)`, used by the UI for "Deleted user"/read-only) | `with (security_invoker = false)`, `WHERE public.can_view_case(c.id)`, `grant select ... to authenticated`. Closes the concrete patient-name leak (any non-owner route to a case — a bookmarked `/case/:id` with no `?from=mtb`, browser history, the MTB case list — previously returned `patient_name` unfiltered). Since `20261210_issue91_case_tables_rls.sql` (issue #91) it is also the **only** way an MTB member reads a case row at all, and its rows are scoped by `can_view_case`: that migration gives `cases` owner-only SELECT policies, so a raw read returns a member nothing, while this view — running as its owner, past RLS — returns only rows the caller may see. An unrelated signed-in user gets zero rows; the owner/coordinator, an MTB member of a board the case is shared into, and that board's owner get the row (with `patient_name` masked unless the caller is the effective owner). Switched-over read sites: `CasesContext.getCaseById`/`fetchCaseRow`, `MTBDetail`'s shared-case list, `Reports.tsx`'s member snapshot read. Owner-scoped reads (`refetchCases`, `.eq('owner_id', ...)`) and all writes still go through `cases` directly — this view is read-only and is never written to. |
| `case_documents` | Metadata for uploaded clinical files — maintained by `commit_case_edits` (uploads insert, removals soft-delete) | `file_name`, `size`, `type`, `storage_path` (the S3 key under `uploads/{request_id}/data/`), `document_name` (set by a BEFORE INSERT trigger), `added_generation`, `deleted_generation`/`deleted_at`/`deleted_by`, `deleted_s3_key` (where the materializer moved the file), `anonymized_generation` (issue #72: case generation at which this document's `ANO_` PDF was last confirmed published; NULL = never anonymized or a `.txt` doc; written only by the `pipeline_*` RPCs/backfill, read by `VMTB-GET-REPORTS`). CHECK `case_documents_deleted_pair_check`: `(deleted_at IS NULL) = (deleted_generation IS NULL)`. A removed name can be re-added as a new row |
| `case_pipeline_runs` | One row per document-edit/regenerate/retry pipeline run (`20260918_case_pipeline_runs.sql`) | `id` (= the client save's session id, idempotency key), `case_id`, `generation` (unique per case), `kind` (initial/edit/regenerate/retry), `status` (pending/running/completed/failed/superseded), `materialize_done`/`anonymize_done`/`summary_done`, `has_uploads`/`upload_files`, `error_code`/`error`, `created_by` |
| `case_additional_documents` | The free-text "case explanation" typed at creation — content lives directly in Postgres, no S3 involved | `document_title`, `document_data`; `UNIQUE(case_id)` (`one_document_per_case`) |
| `case_questions` | Owner-authored "questions for experts" | `question_text` |
| `case_opinions` | Threaded discussion (opinions, question answers, replies) | `opinion_text`, `question_id` (nullable), `parent_id` (nullable, self-referential — replies), `mtb_id` (nullable — scopes the opinion/answer to one MTB); `user_id` now points at `profiles(id)` ON DELETE NO ACTION (issue #93), so opinions survive account deletion and show "Deleted user" |
| `opinion_answers` | A second answers table — **appears unused**; no app code found that reads or writes it (see Known issues) | `opinion_id`, `question_id`, `answer_text` |
| `case_follow_ups` | Free-text follow-up notes, distinct from the structured `case_treatment_followups` below | `follow_up`, `created_by` |
| `case_treatment_plans` | Structured MTB treatment-plan record, one per case | `vmtb_discussion_date`, `participants[]`, consensus/evidence fields (`amp_level_of_evidence`, `escat_level`, …), implementation tracking (`is_treatment_implemented`, dates, `non_implementation_reason` — CHECK enforces the reason is set iff not implemented); `UNIQUE(case_id)` |
| `case_treatment_followups` | Longitudinal follow-up entries against a treatment plan | `treatment_plan_id` → `case_treatment_plans`, `followup_date`, `disease_progression_date`, `current_patient_status` (CHECK: `Alive`/`Deceased`), `discontinuation_or_ltfu_reason` |
| `mtbs` | MTB boards | `name` (**globally unique**), `owner_id` (→ `profiles(id)`, nullable when the board is closed, issue #93), `join_code` (unique), `notification_enabled` (default `true` — gates the WhatsApp "meeting started" notification), `closed_at` (timestamptz, nullable — set when the owner left/deleted with no eligible successor; closed boards are read-only and closed boards have no owner) |
| `mtb_members` | Membership join table | `UNIQUE(mtb_id, user_id)`; `is_co_owner` (boolean, default false — co-owner flag, no extra powers, first in line for handover, issue #93); `user_id` → `profiles(id)` ON DELETE NO ACTION; written only by the MTB owner or by the `join_mtb_by_code()` / `leave_mtb()` / `set_mtb_co_owner()` RPCs (issue #92/#93); board owners are never members |
| `mtb_cases` | Case-sharing join table | `UNIQUE(mtb_id, case_id)` |
| `mtb_meeting_stats` | **View**, not a table — aggregates `meeting_sessions` per MTB | total/completed meetings, avg/total duration, avg/peak participants |
| `meeting_session_status` | **View**, not a table — the single definition of "is this meeting live?" (issue #67, `20261128_issue67_meeting_session_liveness.sql`) | `meeting_sessions.*` + `effective_status` (`live`/`stale`/`ended`) from one 3-minute heartbeat cut-off; every reader uses it instead of re-deriving liveness — see `docs/MEETING_TRANSCRIPTION_PIPELINE.md` |
| `meeting_sessions` | One row per Jitsi meeting (written server-side by the `meeting_participant_identity` Edge Function since issue #92; the widget asks it for a live row via `session_sync`) | `mtb_id`, `room_name`, `started_at`/`ended_at`, `total_duration_seconds`, `max_participants`, `status` (CHECK: `active`/`ended`), `last_heartbeat`; **stale** (all tabs gone) is not a stored state — it is `status='active'` with an older-than-3-min heartbeat, computed by the `meeting_session_status` view and closed by `_expire_stale_meeting_sessions()` |
| `meeting_participants` | Per-participant attendance within a session | `meeting_session_id` → `meeting_sessions`, `participant_id`, `display_name`, `joined_at`/`left_at`, `last_heartbeat` (30 s heartbeat, refreshed server-side by the Edge Function's `session_heartbeat` action since issue #92 — issue #67), `duration_seconds`, `left_reason` |
| `meeting_transcripts` | One row per transcribed meeting — see `docs/MEETING_TRANSCRIPTION_PIPELINE.md` | keyed by `meeting_id` (**the opaque JVB/Jicofo session id — NOT `meeting_sessions.id` and NOT `mtb_id`**), `mtb_id` nullable FK (written NULL by the proxy; lazily auto-linked by the `get_mtb_transcripts` RPC — not yet applied live, see RPCs below), `status` (`PENDING`→`PROCESSING`→`COMPLETED`/`FAILED`), `claimed_at`/`attempts` (claim lease + attempt cap — `20261125_meeting_transcript_lease.sql`), `transcript_object_key` (GCS path), `mom` (JSONB minutes-of-meeting) |
| `meeting_transcript_segments` | Individual FINAL transcript segments | `meeting_id` → `meeting_transcripts`, `participant_id`, `start_time`/`end_time`, `text`, `provider`; in the `supabase_realtime` publication for a future live-transcript UI |
| `profiles` | User profile, PK = `id` (the account identity anchor; the old FK to `auth.users` is **dropped** by issue #93 so the scrubbed row survives sign-in-account deletion) | `full_name`, `profession`, `hospital`, `whatsapp_number`, `whatsapp_opt_in`, `whatsapp_verified` (server-set only, by the `verify_whatsapp_otp` Edge Function — also what `AuthContext` now reads to decide whether a signed-in session's registration is actually complete, see "Google OAuth" in `docs/AUTH_AND_NOTIFICATIONS.md`), `role` (text, `NOT NULL DEFAULT 'clinician'`, CHECK `clinician`/`site_data_coordinator`/`mtb_expert` — `20260927_profiles_access_role.sql`), `linked_clinician_id` (uuid → `profiles.id`, CHECK required iff `role = 'site_data_coordinator'`, and CHECK `<> id`; a `BEFORE UPDATE` trigger, `trg_profiles_role_immutable` / `enforce_profile_role_immutable()`, locks both `role` and `linked_clinician_id` forever once `whatsapp_verified` is true — see "Account roles" in `docs/CASE_AND_MTB_WORKFLOW.md` and "WhatsApp OTP" in `docs/AUTH_AND_NOTIFICATIONS.md`), `avatar_key`, `theme_preference` (nullable text, CHECK `light`/`dark`/`system`; **NULL = never chosen → the app shows light**; column applied live as migration `20260918105458`; see "Theme" in `docs/AUTH_AND_NOTIFICATIONS.md`), `onboarding_seen` (jsonb, default `{}` — walkthrough parts finished or closed, `{"<part>": "<timestamp>"}`), `onboarding_ended_at` (timestamptz, nullable — walkthrough over: stopped, all parts seen, or the account predates it; `20260918_profiles_onboarding.sql` backfilled every existing row), **issue #93:** `deleted_at` (pending deletion; set immediately, restored to NULL within 30 days) and `erased_at` (set on day 30, profile row scrubbed to `full_name = 'Deleted user'` and kept as the FK anchor). TEMPORARY (testing, `20260919_onboarding_test_restart.sql`): `onboarding_test_restart` (bool, default false — restart the walkthrough on every new login) and `onboarding_test_reset_for` (timestamptz — the sign-in it last restarted for). See "Onboarding walkthrough" in `docs/CASE_AND_MTB_WORKFLOW.md`. |
| `feedback` | User feedback submissions | `content`, `status` (CHECK: `pending`/`reviewed`/`resolved`/`dismissed` — **reserved: only `pending` is ever written, by the insert default; see "Columns nothing writes" in `docs/LEGACY_AND_KNOWN_ISSUES.md`**); `user_id` → `profiles(id)` (issue #93) |
| `whatsapp_otps` | OTP records backing the WhatsApp OTP Edge Functions | `phone`, `otp_hash` (never the raw code), `purpose` (which flow the code was for), `expires_at`, `verified`, `attempts`/`max_attempts` |
| `speech_transcriptions` | Backs the **legacy voice-dictation pipeline** (`voiceTranscriptionService.ts`) | **Not present in either migration file** — it must have been created directly against the live database (dashboard, or a migration never committed here), so its schema isn't visible in this repo. Treat as untracked; don't assume its columns without checking the live project. Its `source` CHECK constraint (`speech_transcriptions_source_check`) is the one piece now managed by a tracked migration (`20260916_case_archive_and_feedback_voice.sql`): `step2`, `general_opinion`, `question`, `answer`, `reply`, `feedback`. Its `status` CHECK allows six values but only `pending`/`completed`/`failed` are ever written — see "Do not touch: legacy voice-dictation pipeline" in `docs/LEGACY_AND_KNOWN_ISSUES.md`. |
| `case_document_redactions` | Manual anonymization editor — one row per redaction region, automated or manual (`20260914_manual_redaction_editor.sql`) | keyed by `(case_id, request_id, document_name)`, not `case_documents.id`; `page_number` (**0-indexed** — the `N` in `page_N.png`, so the first page is `0`; the same number `VMTB-GET-ORIGINALS-V2` returns for each original page, so any UI that counts pages from 1 must translate), `bbox` (JSONB, normalized `[0,1]`), `category`/`confidence` (null for manual), `style` (CHECK: `blur`/`whiteout`/`blackout`), `source` (CHECK: `automated_text`/`automated_visual`/`manual`), `is_active`, `removed_at`/`removed_by` (soft-delete, audit trail; CHECK `case_document_redactions_active_removed_at_check`: `is_active = (removed_at IS NULL)` — issue #72, so an inactive row always carries its removal timestamp) |
| `case_document_versions` | Manual anonymization editor — version history for a document's regenerated PDF | `version`, `s3_key` (current version points at the canonical `data/` key; superseded ones point at their archived `versions/` key), `redaction_id` → `case_document_redactions` (null for the original automated version), `UNIQUE(case_id, document_name, version)` |
| `case_document_retention` | Manual anonymization editor — tracks the 30-day S3 Lifecycle clock on retained originals | `PRIMARY KEY (case_id, document_name)`, `originals_retained_at` (re-stamped on every fresh write, not just the first) |
| `mtb_board_history` | **Private** append-only board ownership/membership log (issue #93, `20270102_…`) | `mtb_id`, `user_id`, `event` (`owner_added`/`owner_removed`/`board_closed`/`board_reopened`/`member_joined`/`member_left`/`co_owner_granted`/`co_owner_revoked`), `actor_user_id`, `occurred_at`, `request_id` (tagged for deletion-caused events so restore can roll them back), `details` jsonb; RLS on, no client policies, `service_role` only |
| `account_deletion_requests` | **Private** per-account deletion workflow row (issue #93, `20270103_…`) | `user_id` → `profiles`, `status` (`pending`/`restored`/`erased`), `requested_at`, `restore_deadline_at`, `restored_at`, `erased_at`, `delete_owned_cases`, `legal_retain_until`, `s3_purge_payload` jsonb, `profile_snapshot`/`identity_snapshot` jsonb, `auth_cleanup_done`/`s3_cleanup_done`, `last_error`; unique one pending request per user |
| `account_deletion_verifications` | **Private** single-use verification proofs minted after WhatsApp OTP / fresh Google sign-in | `user_id`, `method` (`whatsapp_otp`/`google`), `proof_hash` (unique SHA-256), `created_at`, `expires_at` (10 min), `consumed_at`, `request_id` |
| `account_deletion_participant_snapshots` | **Private** snapshot of past-meeting participant names for restore | `request_id`, `participant_row_id` → `meeting_participants` ON DELETE CASCADE, previous display/verified names and profession |
| `account_deletion_boards` | **Private** per-board membership/ownership handover record for restore + legal copy | `request_id`, `mtb_id`, `was_owner`/`was_member`, previous membership (`joined_at`, `is_co_owner`), `successor_user_id` + successor's previous membership, `board_closed` |
| `account_legal_records` | **Private** 5-year legal record of an erased doctor (no patient names) | `user_id`, `request_id` unique, `identity` jsonb (name, profession, hospital, role, phone, email), `requested_at`, `erased_at`, `retain_until` |
| `account_legal_board_history` | **Private** 5-year legal copy of board history for the erased doctor | `legal_record_id` → `account_legal_records` CASCADE, `user_id`, `mtb_id`, `board_name`, `event`, `history_user_id`, `actor_user_id`, `occurred_at`, `request_id`, `details`, `retain_until` |
| `account_legal_opinions` | **Private** 5-year legal copy of opinions/replies (deleted doctor's + all authors on ticked-for-deletion cases) | `legal_record_id`, `user_id`, `author_user_id`, `author_identity` jsonb, `case_code`, `mtb_id`, `board_name`, `opinion_id`, `parent_opinion_id`, `opinion_text`, `posted_at`, `is_reply`, `is_from_deleted_case`, `retain_until` |
| `account_legal_events` | **Private** audit log of deletion steps | `user_id`, `request_id`, `event` (`requested`/`restored`/`erased`), `occurred_at`, `retain_until` |

## Row Level Security — what's actually enforced

This is the single most important thing in this file: **most tables above
still have RLS off**, despite most of them having `CREATE POLICY` statements
defined. A policy with no `ENABLE ROW LEVEL SECURITY` on its table is inert
— Postgres never evaluates it, and the table's blanket `GRANT ALL ... TO
anon, authenticated, service_role` (present on every table in the baseline
migration) applies unfiltered instead. Access control is therefore still
enforced almost entirely in **application code**
(`CasesContext`/`AuthContext` ownership checks like `.eq('owner_id',
user.id)`) for most tables — `case_opinions`, `case_questions`, `mtbs`,
`mtb_cases`, `meeting_sessions`, `meeting_participants` and `mtb_members`
are the exceptions (below): RLS was enabled on the first four 2026-09-27,
specifically to enforce the new account-roles restrictions server-side (see
"Account roles" in `docs/CASE_AND_MTB_WORKFLOW.md`), and on the three
meeting/membership tables 2026-12-10 (issue #92), not as a general
lock-down. **Issue #91 adds the seven case tables** — `cases`,
`case_documents`, `case_additional_documents`, `case_follow_ups`,
`case_treatment_plans`, `case_treatment_followups`, `opinion_answers` — in
`20261210_issue91_case_tables_rls.sql`, written but **not yet applied**: it
waits on issue #90 moving the three pipeline Lambdas to the service-role
key. The per-table policy detail is in the bullet list below; until that
migration is applied, those seven still describe the live database, where
they are wide open. **Issue #93** (three migrations, also written but not yet
applied) builds on that RLS foundation: it enables/policy-tightens
`profiles`, `cases`, board/case/opinion/meeting tables so inactive accounts
(pending/erased/frozen) can read or write nothing, adds active-account rules
on `feedback` and `speech_transcriptions`, and creates the private
account-deletion/legal tables with RLS on and **no policies** (service role
only). Its full RLS/helper breakdown is under "Account deletion and board
handover (issue #93)" and "Where enforcement stands" below.

One column-level exception exists on `cases` (issue #68): `UPDATE` on the
table was revoked from `anon`/`authenticated` and re-granted only on the
columns the browser writes (`case_name`, `patient_name`, `patient_age`,
`patient_sex`, `cancer_type`, `summary`, `treatment_plan`, `archived_at`),
so a client can no longer write `summary_status`/`report_status` directly —
those, plus the lifecycle transition rules, are RPC and trigger territory
(`enforce_case_state_transition`).

**RLS enabled — 8 tables live, plus the 7 case tables from issue #91 (not
yet applied):**
- `case_opinions`, `case_questions` — enabled live 2026-09-27
  (`20260927_case_opinions_questions_rls.sql`). Existing dormant
  `USING (true)` SELECT / owner-or-author-scoped INSERT policies became
  active; added owner-scoped DELETE and author-scoped opinion UPDATE
  policies to match real app behavior (neither existed before); layered a
  `RESTRICTIVE` INSERT policy on each blocking `role = 'site_data_coordinator'`
  from posting opinions or adding questions, even via a direct API call.
  **Issue #91 replaces the two dormant `USING (true)` SELECT policies with
  `public.can_view_case(case_id)`** (pending application), so an unrelated
  signed-in user sees zero opinions and questions.
- `mtbs`, `mtb_cases` — enabled live 2026-09-27
  (`20260927_mtbs_mtb_cases_rls.sql`). Existing dormant SELECT/INSERT
  policies on `mtbs` became active; added an owner-scoped UPDATE policy
  (rename/notification-toggle, previously unguarded) and, on `mtb_cases`, an
  owner-inclusive SELECT policy (the old dormant one excluded MTB owners
  entirely) plus INSERT/DELETE policies matching current wide-open app
  behavior; layered a `RESTRICTIVE` INSERT policy on each blocking
  `role = 'mtb_expert'` from creating an MTB or adding a case to one, even
  via a direct API call. **Issue #91 tightens the `mtb_cases` INSERT/DELETE
  policies** (pending application): INSERT requires the caller to own the
  case via `effective_owner_id()` and be the board owner (also via
  `effective_owner_id()`, so a linked SDC still works) or an `auth.uid()`-based
  member; DELETE requires the case owner or board owner. MTB Expert's
  meeting-start restriction has **no** equivalent server-side enforcement —
  it's client-side-only (disabled button); see the security finding in
  `docs/LEGACY_AND_KNOWN_ISSUES.md`.
  **`20270102_board_visibility_and_join_gate.sql`** replaces the baseline
  `mtbs` SELECT policy: a board is visible to its owner (via
  `effective_owner_id()`, so the linked SDC too) and its members only, and
  `anon` has no privileges on `mtbs`. Creating your own `profiles` row and
  `join_mtb_by_code()` also require a Google identity
  (`caller_is_google_linked()`), which every account has because sign-up
  starts with Google in both apps.
- `meeting_sessions`, `meeting_participants`, `mtb_members` — enabled
  2026-12-10 (`20261210_issue92_meeting_tables_rls.sql`, issue #92), with
  policies written for how they are actually used rather than the dormant
  baseline ones: MTB **owner and** members read their board's sessions and
  participants (the baseline SELECT policies were members-only, which locks
  owners out — they are never in `mtb_members`); members read their own
  board's membership plus their peers' rows (owner-inclusive for the same
  reason, since `refetchMTBs` counts members on owned boards too); and
  membership is written only by the MTB owner or by the `join_mtb_by_code()`
  / `leave_mtb()` RPCs — the self-INSERT and self-DELETE clauses are gone.
  The permissive `Service can insert/update …` policies were **dropped**,
  not kept: `jitsi-frontend` used to write both meeting tables directly as
  `anon`, and the Android app's `meetingAnalytics` wrote them directly too;
  that access moved behind the ticket-gated `meeting_participant_identity`
  Edge Function (`session_sync`, `session_heartbeat`, `participant_leave`),
  which uses the service-role key. Android's `leaveMtb` also moved from a
  direct `mtb_members` DELETE to `leave_mtb()`. Deployment order matters —
  the RLS migration goes on last, after the Edge Function and all three
  clients (`jitsi-frontend`, `main`, the Android release); the migration
  header has the full sequence.
  Membership tests in the policies go through `is_mtb_member()`
  (`SECURITY DEFINER`) so a policy on `mtb_members` doesn't recurse into
  itself.
- `profiles` — **RLS is enabled live** (checked against the live project on
  2026-09-21; the older revision of this doc said it was not). Policies:
  select-all (`Users can view all profiles`, also `profiles_select_own`),
  and own-row (`id = auth.uid()`) INSERT / UPDATE / DELETE — several
  overlapping duplicates. So one user cannot write another user's row
  (including `theme_preference`) through the API, and `anon` matches no write
  policy. The `profiles_*_own` policies exist only live: the tracked baseline
  migration (`20260801155807_remote_schema.sql`) has just the four older
  `Users can …` policies, so the repo has drifted from the live database
  here. **Issue #93 replaces all of these** (pending application): the
  view-all policy is dropped so a deleted/pending profile's identity is not
  readable by others, leaving `profiles_select_own` (`id = auth.uid()` AND
  `is_account_active(id)`), `profiles_insert_own` and `profiles_update_own`
  (both gated the same way; DELETE revoked from `authenticated` and all of
  `anon` revoked). Identity/account columns are also server-only via
  `profiles_guard_identity_columns`.
- `cases`, `case_documents`, `case_additional_documents`, `case_follow_ups`,
  `case_treatment_plans`, `case_treatment_followups`, `opinion_answers` —
  enabled by `20261210_issue91_case_tables_rls.sql` (issue #91). **In the
  repo, not yet applied live**: apply only after issue #90 has moved
  `VMTB-OCR2ANO-V2` / `VMTB-EXTRACT-SUMMARIZE-V2` /
  `VMTB-APPLY-REDACTION-CHANGES-V2` to the service-role key, because those
  Lambdas still read and write these tables directly with the anon key.
  Shape of the policies:
  - **Owner** (`owner_id = (SELECT effective_owner_id())` — never `auth.uid()`,
    so a linked coordinator still acts for their clinician) gets SELECT, and
    the writes the browser performs directly: UPDATE/DELETE on `cases`,
    DELETE on `case_documents`, and full CRUD on `case_follow_ups`,
    `case_treatment_plans`, `case_treatment_followups` and
    `opinion_answers`. Anything only ever written through an RPC
    (`commit_case_edits`, `create_case_with_initial_run`, `pipeline_*`, …)
    gets **no** direct-write policy — those RPCs are all `SECURITY DEFINER`
    and keep doing the writing themselves, which is what "RPC-only" means
    here.
  - **MTB members** get SELECT on `case_documents`,
    `case_additional_documents`, `case_follow_ups`, `case_treatment_plans`
    and `case_treatment_followups` — the rows the member UI actually reads
    (the case detail load, the Reports tab including its snapshot mode, and
    the Treatment & Follow-up tab) — through `public.can_view_case(case_id)`,
    a `SECURITY DEFINER` (`SET search_path = public`) helper defined in the
    same migration and granted EXECUTE to `authenticated` only (revoked from
    PUBLIC/anon/service_role). It returns true for the case owner via
    `effective_owner_id()`, an `mtb_members` row for a board the case is
    shared into (membership stays on `auth.uid()`), or that board's owner
    (`mtbs.owner_id = effective_owner_id()`) — the same three-way test
    `get_case_run_state` uses, because board owners are never inserted into
    `mtb_members`. The helper has to be `SECURITY DEFINER`: a policy's inline
    `EXISTS (SELECT 1 FROM cases ...)` runs under the caller's RLS, and once
    `cases` is owner-only that subquery sees zero rows for a member; running
    as the table owner lets it resolve the case row.
  - **`cases` gets no member SELECT policy at all**, and that is the
    `patient_name` rule: a row-level SELECT returns every column, so
    members read the case row through `cases_viewer_safe` (which masks it)
    instead. See the view's row above.
  - `opinion_answers` is owner-only — nothing in the app reads it (see
    `docs/LEGACY_AND_KNOWN_ISSUES.md`), so there is no member UI to serve.
  - **`mtb_cases` sharing is owner-checked** by this migration (its RLS is
    from 20260927): INSERT requires the caller to own the case via
    `effective_owner_id()` and be the board owner (also via
    `effective_owner_id()`) or an `auth.uid()`-based member; DELETE allows the
    case owner or board owner. This backs the web and Android add/remove calls
    (`CasesContext.addCaseToMTB`/`addCaseToMTBs`/`removeCaseFromMTB` and
    `mtbs.ts`).
  - **`case_opinions` and `case_questions`** keep the RLS enabled by
    20260927; this migration replaces their two dormant `USING (true)` SELECT
    policies with `can_view_case(case_id)`.
  - **The three `case_document_*` tables** get their RLS from issue #90
    (`20261015_redaction_tables_rls_grants.sql`), which activates the SELECT
    policies from `20260914_manual_redaction_editor.sql`. This migration
    replaces those three SELECT policies to use `can_view_case` too: their
    old inline `EXISTS (SELECT 1 FROM cases ...)` subquery had the same
    member-zero-rows problem, and their owner branch compared `auth.uid()`
    instead of `effective_owner_id()`, hiding rows from linked coordinators.
  - **`cases_viewer_safe`** is redefined in this migration with
    `WHERE public.can_view_case(c.id)` and an `effective_owner_id()` name
    mask; see its row above.
  - Table/view grants are untouched here (RLS and the #90/20261010 revokes
    already gate them); the only grant this migration adds is EXECUTE on
    `can_view_case` for `authenticated`.
  - Scenario test: `main/supabase/tests/case_tables_rls_test.sql` (run per
    its header; covers owner, linked coordinator, MTB member, board owner,
    outsider and anon across all seven tables, the three `case_document_*`
    tables, `cases_viewer_safe`, the `mtb_cases` add/remove paths and the
    scoped opinions/questions reads).

**Verified live 2026-09-29** (`pg_class.relrowsecurity`, direct query, not
`get_advisors`), because the Realtime work depends on it — which tables are
safe to subscribe to *unfiltered* is decided entirely by this split, since
Realtime evaluates each subscriber's SELECT policies only where RLS is on:

- **RLS on:** `mtbs`, `mtb_cases`, `case_opinions`, `case_questions`,
  `profiles`.
- **RLS off:** `cases`, `case_documents`, `case_pipeline_runs`,
  `case_treatment_plans`, `case_treatment_followups`, `case_follow_ups`,
  `case_additional_documents`, `opinion_answers`, `mtb_members`,
  `meeting_sessions`.

That 2026-09-29 reading is the historical baseline, not current truth: of
those ten, seven are switched on by `20261210_issue91_case_tables_rls.sql`
(issue #91 — `cases`, `case_documents`, `case_additional_documents`,
`case_follow_ups`, `case_treatment_plans`, `case_treatment_followups`,
`opinion_answers`) and one, `case_pipeline_runs`, by issue #90. `mtb_members`
and `meeting_sessions` are in the RLS-on list since 2026-12-10 (issue #92,
see below), and `meeting_participants` — not covered by that check — went on
with them. Re-run the `relrowsecurity` query after applying them rather than
trusting this list.

The check confirms the two lists below rather than changing them.
`forcerowsecurity`
is off everywhere, so the table owner and the service role still bypass RLS on
the enabled tables. Not covered by this check: `feedback`,
`meeting_transcripts`, `meeting_transcript_segments`, `meeting_participants`,
`whatsapp_otps`, the three `case_document_*` tables, and
`speech_transcriptions` — those claims here remain as previously recorded.
`case_pipeline_runs` had not been listed in this section at all before; it is
RLS-off, like the rest of the pipeline tables.
- `feedback` — insert-own, select-own policies actually apply.
- `meeting_transcripts`, `meeting_transcript_segments` — MTB-member-scoped
  SELECT policies apply, but the app never reads these tables directly for
  this purpose anyway — it goes through the `get_mtb_transcripts` RPC (own
  `SECURITY DEFINER` owner-or-member check, bypassing RLS), so these
  policies stay inert either way. `mtb_id` being NULL until that RPC's
  auto-link runs (see `docs/MEETING_TRANSCRIPTION_PIPELINE.md`) would have
  made them inert regardless. Writes are service-role-only via grants
  (service role bypasses RLS).

All of that changes once issue #90's migrations are applied (deploy order
is in both headers — the document Lambdas must already run on
`SUPABASE_SERVICE_ROLE_KEY` first): `20261015_redaction_tables_rls_grants.sql`
turns RLS on for the three `case_document_*` tables and for
`case_pipeline_runs` (revoking `anon`), and
`20261209_issue90_pipeline_rpcs_service_role.sql` adds the
`case_pipeline_runs` owner-read policy and takes the `pipeline_*` RPCs
away from `anon`/`authenticated`.

**RLS NOT enabled — wide open at the table level** (this is the live
database; the issue #90/#91 migrations close most of it, and each entry
below says which part they close):
- `cases`, `case_documents` — both have `CREATE POLICY` statements defined
  but RLS is never switched on for the table, so none of those policies
  actually run. Any authenticated (or, per the blanket grant, even `anon`)
  client can read/write these tables directly, relying purely on the app
  not doing anything malicious client-side.
  - **`cases` and `case_documents` — closed by issue #91.**
    `20261210_issue91_case_tables_rls.sql` replaces the `USING (true)`
    policies with owner-scoped ones (plus a viewer-scoped SELECT on
    `case_documents`), adds the missing DELETE/INSERT policies, and turns
    RLS on — pending application, behind issue #90's deploy. Until it is
    applied, everything in this bullet still holds for those two tables.
- `mtb_members`, `meeting_sessions`, `meeting_participants` — **no longer in
  this group**: RLS enabled 2026-12-10 (issue #92, see above). They had the
  same dormant-policies shape as `cases` until then, and were the reason a
  browser could read and write every board's meeting rows with the anon key.
- `case_opinions`, `case_questions`, `mtbs`, `mtb_cases` — **no longer in
  this group**: RLS enabled live 2026-09-27 (see above).
  **`cases`'s one confirmed sensitive column, `patient_name`, has a narrow
  mitigation**: the app's non-owner-reachable reads go through
  `cases_viewer_safe` (above), which nulls it for non-owners — this closes
  that one concrete leak without enabling RLS on `cases` itself, which
  remains fully open at the table level (a direct REST/anon query against
  `cases` still returns `patient_name` unfiltered). **Issue #91 finishes
  the job**: `cases` gets owner-only SELECT policies and no member policy at
  all, so once applied a non-owner's raw read of `cases` returns zero rows
  and `patient_name` only ever travels through the masked view — and the
  view itself is narrowed with `WHERE public.can_view_case(c.id)`, so an
  unrelated signed-in caller gets zero rows; owners/coordinators see
  `patient_name`, members/board owners get the row with it masked (see its
  entry above).
- `profiles` — **no longer in this group**: verified RLS-enabled live (see
  above). Note `whatsapp_number` (PII) is still readable by every signed-in
  user through the view-all SELECT policy.
- `whatsapp_otps` — **no policies defined at all**, and no RLS — fully open
  via the blanket grants; it holds OTP hashes. The rest of this former
  group — `case_additional_documents`, `case_follow_ups`,
  `case_treatment_plans`, `case_treatment_followups`, `opinion_answers` —
  **closed by issue #91**: `20261210_issue91_case_tables_rls.sql` gives
  them owner policies (viewer SELECT where the member UI reads them) and
  turns RLS on, pending application. That removes the "clinical treatment
  data readable by anyone" half of this finding.
- `case_document_redactions`, `case_document_versions`,
  `case_document_retention` — same "policies defined, RLS not switched on"
  pattern as the first group above, but this one was **deliberate and
  tracked**, not inherited baseline debt: these were originally designed
  with RLS on and writes restricted to the service role, relaxed to match
  this table's baseline on purpose since the manual anonymization editor
  had no real users yet at the time. Since issue #90 that lock-down is in
  `../supabase/migrations/20261015_redaction_tables_rls_grants.sql`
  (RLS on, `anon` revoked, writes service-role only) — apply it only after
  the document Lambdas run on `SUPABASE_SERVICE_ROLE_KEY`. See
  `docs/LEGACY_AND_KNOWN_ISSUES.md`.

**Where enforcement stands** (was: "the 10 tables that already have policies
defined are dead code, ready to activate — just `ENABLE ROW LEVEL
SECURITY`", which is no longer the whole story):

- **Applied live:** `profiles`, `case_opinions`, `case_questions`, `mtbs`,
  `mtb_cases` (2026-09-27 and earlier), and — since 2026-12-10 (issue #92) —
  `meeting_sessions`, `meeting_participants`, `mtb_members`.
- **Written, pending application:** the seven case tables in issue #91
  (`20261210_issue91_case_tables_rls.sql`, behind #90's Lambda deploy) and —
  as issue #90's own step 3 — the three `case_document_*` tables plus
  `case_pipeline_runs` (`20261015_redaction_tables_rls_grants.sql`,
  whose header still says NOT YET APPLIED). Issue #90 is merged on main
  (#99); both still wait for the Lambda redeploy before the migrations are
  applied. Note that merely enabling RLS was never enough for `cases`: its
  dormant read policy is `USING (true)`, so #91 replaces the policies first
  and enables second, in the same file. **Issue #93** (three migrations,
  pending) also rewrites the policies/helpers listed under "Account deletion
  and board handover (issue #93)" — apply after #91/#92 as its header says.
- **Issue #93 private tables:** `mtb_board_history`,
  `account_deletion_requests`, `account_deletion_verifications`,
  `account_deletion_participant_snapshots`, `account_deletion_boards`,
  `account_legal_records`, `account_legal_board_history`,
  `account_legal_opinions`, `account_legal_events` — RLS enabled, **no
  policies**, grants revoked from `PUBLIC`/`anon`/`authenticated` and given
  to `service_role` only. They are never reachable through the API; the
  Edge Function and `SECURITY DEFINER` RPCs access them.
- **Still open afterwards:** `whatsapp_otps` (no RLS, fully open via the
  blanket grants; issue #93 only makes OTP Edge Function actions require a
  caller JWT for `delete_account`), and the blanket `anon` grants on most
  tables. Issue #93 revokes `anon` on `profiles`, `mtbs`, `feedback`,
  `speech_transcriptions` and the private tables, but does not remove the
  baseline blanket grants elsewhere. `feedback` and the meeting-transcript
  tables have scoped policies that do apply but were not part of the
  2026-09-29 check above.

For the remaining tables that already have policies defined (dead code,
ready to activate), enforcement is a plain `ALTER TABLE <table> ENABLE ROW
LEVEL SECURITY;`. Note most existing policies use `USING (true)` for reads
("view all"), so enabling RLS alone would formally turn it on without
actually restricting access — the policies themselves need tightening first
to be meaningfully protected. Issue #92 is the worked example: it wrote the
policies for `meeting_sessions`/`meeting_participants`/`mtb_members`
*before* flipping the switch, because the dormant ones were either
members-only (locking owners out) or `USING (true)`.

See `docs/LEGACY_AND_KNOWN_ISSUES.md` for the standing security-finding list
this belongs to.

## Realtime publication

A `postgres_changes` subscription on a table that is **not** in the
`supabase_realtime` publication reaches `SUBSCRIBED` and then silently never
fires — there is no error, so client code looks correct and does nothing.
Check with `select tablename from pg_publication_tables where pubname =
'supabase_realtime'` before assuming a live-update feature is broken in the
client.

Published as of 2026-09-29: `meeting_transcript_segments`
(`20260820_meeting_transcripts.sql`), `cases` and `case_opinions`
(`20260929_realtime_cases_and_opinions.sql`), and — once
`20260929_realtime_mtb_and_questions.sql` is applied — `mtb_cases`, `mtbs`
and `case_questions`.

Two constraints that decide what a subscription can actually do:

- **RLS is the only per-subscriber filter.** Realtime evaluates the
  subscriber's SELECT policies for RLS-on tables, so `mtb_cases`/`mtbs`/
  `case_questions` can be subscribed unfiltered and are still server-scoped.
  For an RLS-off table there is no scoping at all: publishing it streams
  every row to every authenticated subscriber, which is why the pipeline and
  treatment tables are deliberately left unpublished. A client-side
  `filter:` is a delivery convenience, never an access boundary. `cases` is
  the case this rule was written about: with issue #91's
  `20261210_issue91_case_tables_rls.sql` applied, its owner-only SELECT
  policy makes the owner's `owner_id=eq.` subscription genuinely
  server-enforced and gives a member nothing at all (see the last bullet).
- **Deletes are the hard case, and mostly can't be handled by payload.**
  Read `realtime.apply_rls()` if in doubt — it is the authority, and two of
  its rules govern everything here. First, `if not is_rls_enabled or action =
  'DELETE'` — a DELETE is delivered *without* an RLS check, so any subscriber
  to a published table receives every delete on it. Second, the old_record is
  built with `and ( not is_rls_enabled or (c).is_pkey )` — on an **RLS-enabled**
  table a DELETE's payload is stripped to **primary-key columns only**,
  whatever the replica identity is. So for `mtb_cases` (PK = surrogate `id`)
  a removal arrives as one opaque uuid naming neither board nor case.
  - Replica identity still matters, for a different reason: the subscription's
    `filter:` is matched against the old row, so `REPLICA IDENTITY FULL` on
    `mtb_cases` is what lets an `mtb_id=eq.` filter match a delete at all. The
    filter then carries the information the payload can't — a delivered event
    *is* that board — which is why `MTBDetail` subscribes per board and
    re-reads instead of patching. Don't apply FULL to `cases`; its rows carry
    the full summary text.
  - On an **RLS-disabled** table the payload isn't stripped, so a delete
    carries whatever the replica identity holds — for `cases` (default
    identity) that is `{id}` and nothing else, which is why the `cases` DELETE
    subscription in `CasesContext` can safely run unfiltered: a bare uuid
    discloses nothing, and a filtered one would never match. After issue #91
    `cases` crosses to the other branch of that rule (RLS on → old_record
    stripped to primary-key columns) and the payload is `{id}` for the
    opposite reason — the conclusion, and the subscription, are unchanged.
- **Payloads are raw base-table rows.** Realtime replays the WAL row, so it
  cannot route through `cases_viewer_safe`, and RLS cannot help: RLS filters
  rows, not columns. A `cases` subscription therefore always ships
  `patient_name` — to whoever the SELECT policy lets see the row, which
  after issue #91 means the owner and their linked coordinator only, since a
  member has no `cases` SELECT policy and so receives **zero** INSERT/UPDATE
  events (DELETEs bypass the RLS check entirely and arrive for everyone, but
  on an RLS-enabled table their payload is primary-key columns only — a bare
  uuid, no `patient_name` and no other case data). That is the mechanism
  behind the "members never receive `patient_name` through Realtime" half of
  issue #91, and it is also why no MTB-member-facing surface subscribes to
  `cases` in the first place — see the Realtime section in
  `docs/LEGACY_AND_KNOWN_ISSUES.md`.

## Triggers

- `update_updated_at_column()` — a generic `BEFORE UPDATE` trigger function,
  applied to `case_treatment_plans`, `feedback`, `meeting_participants`,
  `meeting_sessions`, `profiles`, `meeting_transcripts`,
  `meeting_transcript_segments`.
- `trg_cases_delete_role` / `enforce_case_delete_role()` (`SECURITY DEFINER`,
  `20260928_sdc_archive_not_delete.sql`) — `BEFORE DELETE ON cases`. Raises if
  the caller's `profiles.role` is `site_data_coordinator`: that role may
  archive a case but never delete one. Written as a trigger rather than an
  RLS policy because RLS was off on `cases` at the time — issue #91 turns it
  on, but the trigger stays: a DELETE policy would only govern the browser's
  own direct delete, while this also fires for the service role and the
  `SECURITY DEFINER` RPCs that RLS never evaluates (and a RESTRICTIVE policy
  expressing the same rule would be strictly narrower than that).
  `auth.uid()` is NULL for the service role and the pipeline Lambdas, so it
  only fires for a real signed-in coordinator. It guards the `cases` row only
  — `deleteCase` removes child rows (`case_opinions`, `case_documents`, …)
  first; those cascade-adjacent deletes are now owner-scoped by #91's
  policies rather than open to every role (see
  `docs/LEGACY_AND_KNOWN_ISSUES.md`).
- `trg_profiles_role_immutable` / `enforce_profile_role_immutable()`
  (`SECURITY DEFINER`, `20260927_profiles_access_role.sql`) — `BEFORE UPDATE
  ON profiles`. While `OLD.whatsapp_verified IS TRUE`, raises an exception if
  the statement changes `role` or `linked_clinician_id`; a no-op before that
  (registration still in flight). This is the one place those two columns
  can ever be written intentionally: the `verify_whatsapp_otp` Edge
  Function's Step B3 upsert, which sets `role`/`linked_clinician_id` and
  flips `whatsapp_verified` to `true` in the same statement. Because it's a
  plain `public` schema function, PostgREST auto-exposes it as an
  anon/authenticated-callable RPC (`get_advisors` flags this) — harmless,
  since calling it outside trigger context has no `OLD`/`NEW` to act on.
- Three notification triggers exist live but are captured as **commented-out**
  `CREATE OR REPLACE TRIGGER` statements in the baseline dump (`pg_dump` can't
  fully round-trip triggers that call the `supabase_functions.http_request`
  extension function):
  - `"Case Created Notification"` — `AFTER INSERT ON mtb_cases` → `notify_case_created`
  - `"notify_meeting"` — `AFTER INSERT ON meeting_sessions` → `notify_meeting`
  - `"notify_opinion_added"` — `AFTER INSERT ON case_opinions` → `notify_opinion_added`

  See `docs/AUTH_AND_NOTIFICATIONS.md` for what each notification Edge
  Function does.

**Issue #93 triggers:**

- `trg_mtb_board_history_on_mtbs` / `mtb_history_on_mtbs()` and
  `trg_mtb_board_history_on_members` / `mtb_history_on_members()` — after
  insert/update/delete on `mtbs`/`mtb_members`, append `owner_added`/
  `owner_removed`/`board_closed`/`board_reopened` and `member_joined`/
  `member_left`/`co_owner_granted`/`co_owner_revoked` to `mtb_board_history`,
  tagged with `app.account_deletion_request_id` when a deletion caused them
  (`app.suppress_board_history = 'on'` during restore).
- `trg_mtb_cases_guard_closed_board` / `mtb_cases_guard_closed_board()` —
  `BEFORE INSERT OR UPDATE ON mtb_cases`: raises `BOARD_CLOSED` when the
  target board has `closed_at` set or no owner.
- `trg_cases_guard_account_deleted_column` /
  `cases_guard_account_deleted_column()` — client INSERT/UPDATE cannot set
  `cases.deleted_with_account_at`.
- `trg_profiles_guard_identity_columns` / `profiles_guard_identity_columns()`
  — client INSERT/UPDATE cannot write `role`, `linked_clinician_id`,
  `whatsapp_verified`, `whatsapp_number`, `deleted_at`, `erased_at`;
  `enforce_profile_role_immutable` is updated to allow the account deletion
  path (`app.account_deletion = 'on'` / `erased_at` set) to clear/restore
  those fields.

**Issue #93 scheduler:** guarded `pg_cron` schedules
`issue93_account_deletion_daily` (`15 2 * * *`, calls
`account_deletion_daily_job()` → `net.http_post` to the `delete_account`
Edge Function's `run_due_jobs` action with URL/secret read from Supabase
Vault) and `issue93_legal_record_purge` (`45 2 * * *`, calls
`purge_expired_legal_records()` directly). See `docs/ACCOUNT_DELETION.md`
for Vault/Edge env setup and on-demand test payloads.

## RPCs

**Meeting-transcript status machine** — all `SECURITY DEFINER`, defined in
`20260820_meeting_transcripts.sql`: `ensure_meeting_transcript`,
`claim_meeting_transcript`, `complete_meeting_transcript`,
`fail_meeting_transcript`; the lease/attempt overlay (claimable `PROCESSING`
rows, `claimed_at` claim token, attempt cap) is in
`20261125_meeting_transcript_lease.sql`. Full detail in
`docs/MEETING_TRANSCRIPTION_PIPELINE.md`.

**`get_mtb_transcripts(p_mtb_id UUID) → SETOF meeting_transcripts + session_id`**
(`SECURITY DEFINER`, `20260924_get_mtb_transcripts_session_link.sql`) — read
side for `main/`'s Meeting History UI; owner-or-member gated, and lazily
auto-links `mtb_id` by time-window matching against `meeting_sessions`.
**Not yet applied to the live database** (checked 2026-09-25). Full detail,
including the access-gate fix it makes over the previous version of this
function: `docs/MEETING_TRANSCRIPTION_PIPELINE.md`.

**`effective_owner_id() → uuid`** (`STABLE`, invoker-rights,
`20260927_effective_owner_id_rls.sql`) — the SQL mirror of `AuthContext`'s
`effectiveOwnerId`: returns `COALESCE(linked_clinician_id, id)` for
`auth.uid()`, i.e. the linked clinician for a Site Data Coordinator and the
caller's own id for everyone else. Exists because the RLS policies added
earlier the same day encoded "the actor is the owner" (`auth.uid() =
owner_id`), which rejects every SDC write to `mtbs` and hides the clinician's
`mtb_cases` rows from them. Used by the `mtbs` INSERT/UPDATE policies, the
`mtb_cases` owner SELECT policy, the two case-owner DELETE policies, and —
since issue #92 — by the owner clauses of the `mtb_members`,
`meeting_sessions` and `meeting_participants` policies; deliberately **not**
used by the membership clauses (those are personal, `auth.uid()`-scoped) or
the `RESTRICTIVE` role-blocking policies, which are correctly actor-scoped.
**Applied live 2026-09-28** and verified via `pg_policies` at the time (the
`mtbs` INSERT/UPDATE, `mtb_cases` owner SELECT, and both case-owner DELETE
policies reference it); issue #92's three tables add to that set. Issue #91's
pending policies use it too for the case-table owner policies, the `mtb_cases`
INSERT/DELETE checks and the `cases_viewer_safe` name mask, as does
`can_view_case()`.

**Case edits and pipeline runs** — all `SECURITY DEFINER`, defined in
`20260918_case_pipeline_runs.sql` (+ `20260918_*` follow-ups) and
`20261129_issue65_create_case_with_initial_run.sql`. Owner-checked,
granted to `authenticated`: `commit_case_edits`, `create_case_with_initial_run`
(case creation: case + documents + initial pending run in one transaction),
`start_initial_run`, `start_regeneration` (the 5-per-case regenerate cap),
`retry_case_run`, `verify_case_summary`, `save_case_summary_edit`,
`get_case_run_state`. Called
by the Lambdas with the service-role key (granted to `service_role` only
since issue #90 — revoked from `anon`/`authenticated`/`PUBLIC`):
`pipeline_begin`,
`pipeline_is_current`, `pipeline_mark_step`, `pipeline_mark_anonymized`,
`pipeline_finish_anonymize`, `pipeline_write_summary`, `pipeline_fail`.
`pipeline_finish_anonymize` / `pipeline_mark_anonymized` also stamp
`case_documents.anonymized_generation` (issue #72). Error
codes and semantics: "Edits and pipeline runs" in
`docs/DOCUMENT_AI_PIPELINE.md`.

**`increment_summary_regeneration_count(p_case_id UUID) → INTEGER`**
(`20260915_…`) — the previous regenerate-cap RPC; **no longer called by the
app** (replaced by `start_regeneration`). Returns the new count, or NULL when
the cap is reached or the case isn't the caller's.

**`archive_case(p_case_id UUID) → SETOF cases`** (`SECURITY DEFINER`,
`20260916_case_archive_and_feedback_voice.sql`, owner check amended by
`20260928_sdc_archive_not_delete.sql`) — archives the caller's own active case
and deletes all of its `mtb_cases` rows in one transaction. Returns the
updated row, or no rows if nothing matched (not owned, missing, or already
archived). Matches on `owner_id = effective_owner_id()`, **not** `auth.uid()`:
with `auth.uid()` a Site Data Coordinator never matched, so archiving failed
for them with "Only the owner can archive this case". Restoring is a plain
owner-scoped update (`archived_at = NULL`) and deliberately does **not**
re-create MTB links. Granted to `authenticated`.

**`mark_onboarding_seen(p_key TEXT) → void`** (`SECURITY INVOKER`,
`20260918_profiles_onboarding.sql`) — merges `{p_key: now()}` into the
caller's `profiles.onboarding_seen`, so two tabs marking different walkthrough
parts can't overwrite each other. Runs under the caller's profiles RLS (own
row only). Granted to `authenticated`.

**`onboarding_test_restart_if_new_sign_in() → boolean`** (`SECURITY DEFINER`,
`search_path=''`, TEMPORARY, `20260919_onboarding_test_restart.sql`) — for the
caller only: if their profile has `onboarding_test_restart` and
`auth.users.last_sign_in_at` differs from `onboarding_test_reset_for`, clears
`onboarding_seen` / `onboarding_ended_at` and records the sign-in. Definer only
to read the caller's own `last_sign_in_at`. Granted to `authenticated`; revoked
from `anon`.

**Issue #93 account deletion and board handover RPCs** — see the dedicated
section above for the full list, rules and grants. Summary:
`account_deletion_preflight(uuid)`, `begin_account_deletion(uuid, text,
boolean, jsonb)`, `restore_account(uuid)`, `erase_account(uuid, timestamptz,
boolean)`, `mark_erasure_external_done(uuid, boolean, boolean, text)`,
`list_due_account_erasures(timestamptz)`, `purge_expired_legal_records(
timestamptz)` and `account_deletion_daily_job()` are `SECURITY DEFINER`,
revoked from `PUBLIC`/`anon`/`authenticated` and granted to `service_role`
only; `get_my_account_status()` and `get_mtb_members(uuid)` are granted to
`authenticated`; `set_mtb_co_owner(uuid, uuid, boolean)` and
`leave_mtb(uuid, uuid)` (old 1-arg overload dropped) are granted to
`authenticated`.

## Account deletion and board handover (issue #93)

Three paired migrations (rollbacks in `main/supabase/rollbacks/`, apply
rollbacks 3 → 2 → 1):

1. **`20270101_issue93_account_identity_and_helpers.sql`**
   - Lifecycle columns: `profiles.deleted_at` / `erased_at`,
     `cases.deleted_with_account_at`, `mtbs.closed_at`,
     `mtb_members.is_co_owner`.
   - **FK repointing:** `profiles.id` FK to `auth.users` dropped; all user
     FKs (`cases.owner_id`, `mtbs.owner_id`, `case_opinions.user_id`,
     `mtb_members.user_id`, `feedback.user_id`,
     `speech_transcriptions.user_id`, `case_follow_ups.created_by`,
     `case_document_redactions.{created_by,removed_by}`,
     `case_document_versions.created_by`,
     `meeting_join_tickets.user_id`, `meeting_participants.user_id`) now
     reference `profiles(id)` ON DELETE NO ACTION — deleting an auth user
     no longer cascades through dependent rows.
   - **Helpers** (`SECURITY DEFINER`, policy-callable where noted):
     `is_account_active(uuid DEFAULT auth.uid())` (profile exists, not
     Pending/erased, coordinator's clinician active), `is_account_frozen(uuid
     DEFAULT auth.uid())`, `profile_self_write_allowed(uuid)`,
     `effective_owner_id()` (now NULL for inactive/frozen accounts),
     `is_mtb_member(uuid)` (active-only), `is_mtb_owner(uuid)` (active,
     open board, effective owner), `can_edit_case(uuid)` (active effective
     owner, case not ticked), `can_view_case(uuid)` (active caller; owner or
     member/owner of an open/closed board the case is shared into; hidden
     ticked cases invisible), `get_deleted_account_ids(uuid[])`.
   - **Data access:** `profiles` RLS rewritten own-row active-only (above);
     `cases` owner policies use `effective_owner_id()` and exclude ticked
     cases; case/board/opinion/meeting policies updated to the new helpers
     and closed-board checks; `cases_viewer_safe` redefined with active-owner
     name mask + `owner_deleted`; case/board RPCs (`archive_case`,
     `restore_case`, `get_case_run_state`, etc.) updated for active-account
     and read-only deleted-owner cases; `get_my_account_status()` and
     `get_mtb_members(uuid)` added (the latter returns `is_active` and shows
     inactive/missing profiles as "Deleted user").
   - **Server-owned columns:** `cases_guard_account_deleted_column`,
     `profiles_guard_identity_columns`, `enforce_profile_role_immutable`
     updated.

2. **`20270102_issue93_board_history_and_handover.sql`**
   - `mtb_board_history` private table + history triggers/seed from existing
     owners/memberships.
   - Closed-board trigger on `mtb_cases`; `join_mtb_by_code`,
     `create_case_with_initial_run`, `get_mtb_transcripts`,
     `link_transcript_to_mtb`, `create_meeting_join_ticket` and opinion RLS
     refuse closed boards/inactive callers.
   - `_handover_mtb(mtb_id, owner_id, successor_id)` (internal):
     co-owner/member successor rules; closes board when none
     (`owner_id = NULL, closed_at = now()`); snapshots previous membership.
   - `set_mtb_co_owner(p_mtb_id, p_user_id, p_is_co_owner)` (void; owner
     only; active members only; closed board `BOARD_CLOSED`; rejects owner).
   - `leave_mtb(p_mtb_id, p_successor_user_id DEFAULT NULL)` (old 1-arg
     dropped) returns `{ok, role, outcome, successor_user_id,
     successor_was_co_owner}` with outcomes `handover`/`closed`/`left`/
     `not_member`/`not_found`/`already_closed`; raises `BOARD_CLOSED` /
     `INVALID_SUCCESSOR`.

3. **`20270103_issue93_account_deletion_and_jobs.sql`**
   - Private tables listed in the table reference above; all RLS on,
     no policies, `service_role` only.
   - `account_deletion_preflight(p_user_id uuid)` returns blockers
     (`CASE_PROCESSING`, `LIVE_MEETING`, `LIVE_BOARD_MEETING`,
     `ALREADY_PENDING`, `ACCOUNT_ERASED`, `NO_ACCOUNT`) or `{ok: true,
     cases, boards, ...}`; expires stale runs/meeting sessions first.
   - `begin_account_deletion(p_user_id uuid, p_proof_hash text,
     p_delete_owned_cases boolean DEFAULT false, p_board_successors jsonb
     DEFAULT '{}')`: consumes the 10-min single-use proof; sets
     `profiles.deleted_at`; hides ticked cases immediately; transfers/closes
     owned boards via `_handover_mtb` (recording each in
     `account_deletion_boards`); removes memberships; scrubs participant
     names (snapshot in `account_deletion_participant_snapshots`); builds
     `s3_purge_payload`; records the `requested` legal event.
   - `restore_account(p_user_id uuid)` reverses the above within the 30-day
     window (profile snapshot, ticked cases, boards/memberships/co-owner
     flags, participant names, removes deletion-tagged board history) and
     marks the request `restored`; returns `NO_PENDING_DELETION` /
     `RESTORE_EXPIRED`.
   - `erase_account(p_request_id uuid, p_now timestamptz DEFAULT now(),
     p_force boolean DEFAULT false)`: copies the 5-year legal record, deletes
     ticked cases + their child rows, nulls `patient_name` on kept cases,
     deletes `feedback`, `speech_transcriptions`, `meeting_join_tickets`,
     verification/snapshot rows and pending OTPs, scrubs the profile to
     `Deleted user` + sets `erased_at`; idempotent.
   - `mark_erasure_external_done(request_id, auth_cleanup_done,
     s3_cleanup_done, last_error)`, `list_due_account_erasures(now)`,
     `purge_expired_legal_records(now)` (deletes legal rows past
     `retain_until`), `account_deletion_daily_job()`.
   - `feedback` and `speech_transcriptions` RLS policies gated on
     `is_account_active()` and `anon` revoked; `pg_cron` schedules installed
     in a guarded block.
   - **RLS note:** `cases` (issue #91's owner policies are superseded by
     #93's active/effective-owner/ticked checks), `case_opinions` SELECT/
     INSERT/UPDATE policies, and the meeting/board policies all require an
     active account; a pending-deletion or frozen account reads/writes
     nothing.

Full product rules, Edge Function contract, S3 purge payload and deployment
steps: **`docs/ACCOUNT_DELETION.md`**. Paired rollbacks:
`main/supabase/rollbacks/2027010{1,2,3}_issue93_*_rollback.sql`.

## Known issue: a live secret is committed in the baseline migration

`main/supabase/migrations/20260801155807_remote_schema.sql` lines 585, 589,
593 contain the three commented-out notification triggers above, and each one
hardcodes, in plaintext, a full Supabase **service-role JWT** as a bearer
token, plus the target URL `https://togobilqdevoyijxrexc.supabase.co/...`.

Two things to flag here, not silently fix:
1. **A service-role key is committed to this git repository.** Treat it as
   compromised — rotate it in Supabase (Project Settings → API) regardless
   of whether the project it belongs to is even this one.
2. **The project ref in that URL/JWT is `togobilqdevoyijxrexc`** — the exact
   ID `docs/CLOUD_INVENTORY.md` identifies as **`VMTB-Amala`, a different,
   unrelated Supabase project in the same org.** This means either (a) this
   migration dump was taken from the wrong project and the triggers as
   written would never have fired against `vMTB-Veritas` in the first place,
   or (b) `vMTB-Veritas` and `VMTB-Amala`'s identities have been mixed up
   somewhere in this repo's history. This is the same project-ID confusion
   flagged in `docs/LOCAL_DEVELOPMENT.md` (which also references
   `togobilqdevoyijxrexc`) — it isn't an isolated typo, it traces back to
   this migration file. Needs a human decision, not a doc-only fix; see
   `docs/LEGACY_AND_KNOWN_ISSUES.md`.
