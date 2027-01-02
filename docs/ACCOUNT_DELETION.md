# Account Deletion and Board Handover (issue #93)

Self-service account deletion with a 30-day restore window, immediate
anonymisation as **"Deleted user"**, board co-owner/handover rules, closed
boards, and a private 5-year legal record. The product rules are issue #93;
this doc is the implementation map.

## Core rules

- Deletion takes effect **immediately** for everyone else.
- The person can **restore everything within 30 days** by signing in again.
- On **day 30** the account is erased for good.
- Other people see the person as **"Deleted user"**.
- A private legal record of doctors' identities and of who said what is kept
  for **5 years**. **Patient names are never kept.**
- The web app reaches the wizard at `/delete-account` (account/profile menu →
  **Delete account**, Edit Profile dialog, and the mobile menu). The Android
  app calls the same `delete_account` Edge Function; there is no separate
  Android-only server path.

## User-facing flow

1. **Cases** — lists every case the user owns (active and archived), with a
   count, and an **unticked** checkbox to also delete those cases after the
   30-day window. Leaving it unticked keeps the cases on vMTB.
2. **Boards** — lists the boards they own and says what will happen to each
   one (see [Board handover](#board-co-owners-handover-and-closed-boards)).
   Where the rules allow a choice, the owner picks a successor here.
3. **Verify it's them** — WhatsApp OTP when the account has a verified
   WhatsApp number; otherwise a fresh Google sign-in. The server checks this
   (see [Verification](#verification)).
4. **Type DELETE** to confirm.

On confirm the Edge Function starts deletion, revokes all sessions globally
(`signed_out` in the response reports whether that best-effort call
succeeded), and the UI shows the permanent-deletion date and signs the user
out.

Refusals return "Try again in a few minutes" and the reason:

- one of their cases is still being processed — names the case (`CASE_PROCESSING`),
- they are in a live meeting (`LIVE_MEETING`),
- a meeting is live in a board they own (`LIVE_BOARD_MEETING`).

Pending/erased accounts also get `ALREADY_PENDING` / `ACCOUNT_ERASED`.
Preflight treats already-stale pipeline runs and stale meeting sessions as
finished first (`expire_all_stale_runs()`, `_expire_stale_meeting_sessions()`),
so a dead run/heartbeat does not block deletion forever.

## Verification (server-enforced)

A proof is minted only by the server after a successful check, stored as a
SHA-256 hash in `account_deletion_verifications` (`method` `whatsapp_otp` or
`google`), valid for **10 minutes**, single-use, and consumed atomically by
`begin_account_deletion()`.

### WhatsApp OTP

- `send_whatsapp_otp` with `purpose: "delete_account"` requires the caller's
  `Authorization: Bearer <supabase access token>`, an existing profile, and a
  verified WhatsApp number on that profile. The destination is forced to the
  stored number (a mismatched body `phone` is rejected 403); an unverified or
  empty number returns 400 `{error, code: "no_verified_whatsapp"}`.
- `verify_whatsapp_otp` with `action: "delete_account_verify"` likewise
  requires the caller's JWT and the active verified-phone profile, claims the
  OTP against purpose `delete_account`, and on success returns
  `{success: true, proof, expires_at}`. The raw proof is only in that
  response; the database stores its hash.
- Client wrappers: `verifyWhatsAppOTPForDeleteAccount()` in
  `main/src/services/whatsappOtp.ts`.

### Fresh Google sign-in

- The wizard calls `AuthContext.signInWithGoogle('delete-account')`, which
  opens Google OAuth with `prompt=select_account&max_age=0`; `AuthCallback`
  handles `?flow=delete-account`, calls `delete_account` action
  `verify_google`, and returns to `/delete-account` with the stored proof.
- `verify_google` checks the caller's Google identity and requires a fresh
  session in the JWT: `sub` matches the caller, `iat` is within 10 minutes,
  `amr` has an `oauth` entry within 10 minutes, and GoTrue's
  `last_sign_in_at` (when present) is also within 10 minutes. It returns
  `{success: true, proof, expires_at}` or 403
  `{error, code: "google_sign_in_required"}`.
- A missing proof, an expired/used proof, or a mismatched user makes
  `begin_account_deletion` return `INVALID_VERIFICATION`.

## What happens immediately

### Profile and names

- `profiles.deleted_at` is set, and the database hides the account:
  `is_account_active()` is false, `effective_owner_id()` is NULL, and RLS
  stops the pending account reading or changing anything. `AuthContext` sees
  `pending_deletion` on sign-in and shows the status screen instead of the
  app.
- Other users see **"Deleted user"** in opinions/replies, follow-ups, member
  lists, meeting participant lists, case owner labels, and `profiles`
  reads. This is enforced in the database:
  - `profiles_select_own` only exposes the active caller's own row; the old
    view-all policy is gone. A pending/erased profile's real identity is not
    readable through the API. `get_deleted_account_ids()` lets the app flag
    deleted authors on visible opinions.
  - `get_mtb_members()` returns `full_name = 'Deleted user'`, null
    profession/role, `is_deleted = true` for missing/pending/erased profiles.
  - `meeting_participants` display/verified names are scrubbed through the
    Edge Function / live view and restored from
    `account_deletion_participant_snapshots` on restore.

### Cases they own

- **Checkbox unticked (default):** the case stays and is visible, the owner
  is shown as "Deleted user" (`cases_viewer_safe.owner_deleted`), and the
  case is **read-only**: nobody can edit, verify, regenerate, change
  documents, or add it to another board. It stays in the boards it is already
  in; members can open it, and **opinions and replies are still allowed**.
  The patient's name is masked immediately (`cases_viewer_safe` nulls it
  unless the caller is the active effective owner) and the base
  `cases.patient_name` is set to NULL on day 30.
- **Checkbox ticked:** `cases.deleted_with_account_at` is set immediately, so
  the case disappears for everyone (including boards). On day 30 it is
  deleted completely — documents in S3 and the database, patient name, and
  everything else — leaving only the legal record. Existing edits on a
  deleted case go with the case.
- **No one can mark a case `deleted_with_account_at` directly**:
  `cases_guard_account_deleted_column` rejects client writes to it.
- Cases a linked Site Data Coordinator edited are not owned by the
  coordinator; the coordinator's edits remain and show "Deleted user".

### Opinions, replies and edits

Opinions/replies the deleted account posted stay and show "Deleted user".
Edits on cases that remain (follow-ups, redaction changes, document versions)
also stay, attributed to "Deleted user". Existing free-text names inside
summaries, documents and meeting minutes are explicitly out of scope for
issue #93 (see `docs/LEGACY_AND_KNOWN_ISSUES.md`).

### Boards they own or belong to

- Owned boards are handed over immediately using the rules below.
- Boards where the account is only a member/co-owner remove its
  `mtb_members` row immediately; the deletion request snapshots the previous
  membership (`joined_at`, `is_co_owner`) for restore.
- Past meetings stay; the person's participant entry reads "Deleted user"
  (and is restored from the participant snapshot if the account is kept).

### Linked Site Data Coordinators

When a **Clinician** deletes, every linked coordinator (same
`linked_clinician_id`) becomes **frozen** immediately: `is_account_frozen()`
is true, `is_account_active()` is false, and they lose access to the app's
data and meeting tickets. They can still sign in, but only see the "Your
clinician's account has been deleted" screen with **Delete my account** (the
same wizard) and **Sign out**. Restoring the Clinician unfreezes them; their
profile itself was not changed.

A coordinator deleting their own account does not touch the clinician or the
clinician's cases.

## Board co-owners, handover and closed boards

### Co-owner role

- The board owner can make any active member a co-owner (any account role)
  and revoke it at any time, through `set_mtb_co_owner(p_mtb_id, p_user_id,
  p_is_co_owner)` (the Members tab in `MTBDetail`). Only the owner (via
  `effective_owner_id()`) can do this.
- A co-owner has **no extra powers** — same as a member. It only decides who
  takes over when the owner leaves/deletes.
- Taking over does not change account-role limits (e.g. an MTB Expert owner
  still cannot add cases).
- Closed boards reject grants; revoking on a pending member is allowed so
  stale ownership can be cleaned up.

### Handover rules

Used by both account deletion and `leave_mtb`, via the shared
`_handover_mtb()`:

1. **One eligible co-owner:** they become owner automatically. Choosing
   someone else is rejected.
2. **Several co-owners:** the owner may pick one; otherwise the co-owner who
   joined the board first becomes owner.
3. **No co-owners:** the owner may pick any active member (who becomes owner,
   with or without making them co-owner first); otherwise the earliest-joined
   active Clinician-role member becomes owner.
4. **No successor available:** the board is **closed** — `owner_id = NULL`,
   `closed_at = now()`. It is kept for legal purposes.

Pending-deletion, erased, frozen-coordinator and missing accounts are **not
eligible** as successors. When a member becomes owner their `mtb_members` row
is deleted (owners are not members), with the previous membership snapshot
recorded so restore can put them back exactly as they were.

`leave_mtb(p_mtb_id, p_successor_user_id default null)` returns
`{ok, role, outcome, successor_user_id, successor_was_co_owner}`; outcomes are
`handover`, `closed`, `left`, `not_member`, `not_found`, `already_closed`.
The old 1-argument overload is dropped. Invalid successors raise
`INVALID_SUCCESSOR`; closed boards raise `BOARD_CLOSED`. Members just leave
the row (no handover).

### Closed boards are read-only

`mtbs.closed_at` is set and the board has no owner. Members can still read
the board, its cases, its member list and past meetings/transcripts, but:

- no member add/remove/join by code, no co-owner changes, no leave;
- no case add/remove (`mtb_cases` trigger + RLS), no board settings update;
- no live meetings or join tickets (`create_meeting_join_ticket` and the
  `meeting_participant_identity` Edge Function reject closed boards with 403
  `{error: "Board is closed"}`);
- no board-specific opinions/replies and no transcript linking
  (`join_mtb_by_code`, `create_case_with_initial_run` board checks,
  `link_transcript_to_mtb`, opinion RLS);
- existing cases (including kept deleted-owner cases) remain readable and
  their opinions/replies follow the normal read/write rules.

### Board history

`mtb_board_history` is a private append-only log recording `owner_added`,
`owner_removed`, `board_closed`, `board_reopened`, `member_joined`,
`member_left`, `co_owner_granted`, `co_owner_revoked` from triggers on
`mtbs` and `mtb_members`. Events caused by a deletion are tagged with the
deletion request id (`app.account_deletion_request_id`), so restore can
delete exactly those events. The migration seeds history for existing
owners/memberships. The legal snapshot copies this history at erasure.

## The 30-day grace period and restore

Signing in during the 30 days (Google, phone + password, or WhatsApp OTP)
routes to the status screen: "Your account will be deleted on {date}." with
**Keep my account** and **Sign out**. The account is never restored without
that explicit action, and until restored/erased it can read or change nothing
(enforced in RLS/helpers, not just the UI).

**Keep my account** calls `delete_account` action `restore` →
`restore_account(user_id)`, which restores:

- the profile and name (from `profile_snapshot`);
- all owned cases, ticked or not (`deleted_with_account_at = NULL`);
- board memberships (including `joined_at` / co-owner flags);
- board ownership, with the successor demoted back to their previous
  membership (or removed from `mtb_members` if they were not a member before);
- closed boards (`closed_at = NULL`);
- frozen coordinators (by clearing the Clinician's `deleted_at`, which makes
  `is_account_active()`/`is_account_frozen()` flip back);
- past-meeting participant names (from participant snapshots).

Opinions others added in the meantime stay. Board-history rows tagged with
the request id are removed and the request is marked `restored`.
`restore_account` returns `NO_PENDING_DELETION` or `RESTORE_EXPIRED` when
applicable; the Edge Function maps both to HTTP 200
`{ok: false, code, message, restore_deadline_at?}`.

## Day 30: permanent erasure

A daily `pg_cron` HTTP job calls the `delete_account` Edge Function's
`run_due_jobs` action. For each request at/past its deadline
(`list_due_account_erasures`), the handler calls `erase_account` and then
performs external cleanup. It retries requests whose `auth_cleanup_done` or
`s3_cleanup_done` is still false on subsequent runs, recording `last_error`.

`erase_account` (SQL):

1. Copies the legal record **before** removing patient/case data (see
   [Legal record](#legal-record-private-5-years)).
2. Deletes ticked cases completely (`cases` rows and their children/S3
   payload); sets `patient_name = NULL` on kept cases.
3. Deletes the sign-in account's remaining data:
   `feedback`, `speech_transcriptions` (voice-dictation audio rows; the text
   of dictated opinions stays), `meeting_join_tickets`, verification rows,
   pending `whatsapp_otps` for the phone/auth phone, participant snapshots.
4. Scrubs the profiles row to `full_name = 'Deleted user'`, clears
   profession/hospital/avatar/theme/whatsapp/onboarding fields, sets
   `erased_at`, and clears restore snapshots while keeping
   `s3_purge_payload` until S3 cleanup succeeds.

Edge Function external cleanup:

- `auth.admin.deleteUser(user_id)` removes the Supabase sign-in account so
  the same Google account or phone can sign up fresh with any role. A 404 /
  "not found" is treated as already done.
- S3 purge via `s3.ts` (SigV4 Web Crypto fetch, path-style URLs, individual
  `DELETE` requests; 404 is treated as success). It deletes from
  `s3_purge_payload`:

```json
{
  "user_id": "…",
  "delete_prefixes": ["uploads/<request_id>/… (ticked cases)"],
  "kept_upload_prefixes": ["uploads/<request_id>/… (kept cases)"],
  "delete_keys": ["legacy deleted_s3_key / document storage keys / ticked version keys"],
  "avatar_prefixes": ["profile-pics/<user_id>/"],
  "recording_prefixes": ["recordings/<user_id>/"]
}
```

- For **ticked** cases: the whole `uploads/{request_id}/` prefix is deleted
  plus stored legacy keys (`case_documents.storage_path`,
  `deleted_s3_key`, ticked-case version keys).
- For **kept** cases: `uploads/{request_id}/` is preserved selectively —
  top-level anonymised PDFs (`data/ANO_NNCMFAGSSS_22246_*.pdf`) and
  `versions/` stay; unredacted uploads, page images, `originals/`, `results/`
  and `data/DELETE_…` files are deleted. Preserved kept-case keys are never
  deleted even if also listed in `delete_keys`.
- Profile photos: `profile-pics/{user_id}/` (matches the profile photo S3
  layout). Voice-dictation audio: `{RECORDINGS_FOLDER}/{user_id}/…`, where
  `RECORDINGS_FOLDER` defaults to `recordings`.

After day 30, signing up with the same Google account or phone creates a
brand-new account with nothing restored.

## Legal record (private, 5 years)

Private tables (RLS enabled, no policies; `service_role` only — never visible
in the app) hold:

- `account_legal_records` — the deleted doctor's legal identity
  (`identity` jsonb: name, profession, hospital, role, phone, email), signup
  date, deletion request date, final deletion date, `retain_until`.
- `account_legal_board_history` — the boards they were in, with join/leave
  dates and owner/co-owner history (copied from `mtb_board_history` for
  boards they owned/belonged to).
- `account_legal_opinions` — every opinion/reply the doctor posted with text,
  case code, board and time, **plus every opinion/reply from all doctors on
  cases ticked for deletion** (`is_from_deleted_case = true`), with author
  identity.
- `account_legal_events` — audit log of each step (`requested`, `restored`,
  `erased`) with account id and time.

**Never kept:** patient names, documents, or anything else about the patient.
Case references are the case code (`cases.case_name`), blog/board name and
timestamps only.

A second daily `pg_cron` job calls `purge_expired_legal_records()`, which
deletes legal-record rows whose `retain_until` (5 years after final deletion)
has passed.

## Edge Function contract (`delete_account`)

`main/supabase/functions/delete_account/` — POST JSON with required
`action`; `index.ts` holds the contract. Caller actions require the
Supabase JWT in `Authorization`.

- **`status`** → `{status, deleted_at, erased_at, frozen, requested_at,
  restore_deadline_at, has_verified_whatsapp, full_name}`. `status` is
  `active | pending_deletion | frozen | erased`; a missing profile returns
  `active` defaults.
- **`preflight`** → `{ok: true, cases, case_count, active_case_count,
  archived_case_count, boards, owned_board_count, has_verified_whatsapp,
  has_google}` or HTTP 200 `{ok: false, code, message, case_name?}`.
  `cases` items: `{id, case_name, archived, archived_at, created_at}`.
  `boards` items: `{id, name, created_at, mode, options,
  default_successor_user_id, will_close_without_choice}`, where `mode` is
  `auto_co_owner | choose_co_owner | choose_member | close` and `options`
  are active members `{user_id, full_name, role, profession, joined_at,
  is_co_owner}`. Pending/erased accounts and blockers return `ok:false`.
- **`verify_google`** → `{success: true, proof, expires_at}` or 403
  `{error, code: "google_sign_in_required"}` (409 already pending, 403
  erased, 404 missing).
- **`delete`** — body `{proof, delete_owned_cases?, board_successors?}`;
  `delete_owned_cases` must be boolean if present; `board_successors` must
  be a non-array object mapping board UUID → successor UUID (missing entries
  mean default rules; invalid UUIDs are 400). Returns HTTP 200
  `{ok: true, request_id, restore_deadline_at, signed_out}` or
  `{ok: false, code, message, case_name?, restore_deadline_at?}`.
- **`restore`** → HTTP 200 `{ok: true, restored: true, request_id}` or
  `{ok: false, code, message, restore_deadline_at?}`.
- **`run_due_jobs`** — requires header `x-cron-secret` matching
  `DELETE_ACCOUNT_CRON_SECRET`. Body may carry `now` (ISO timestamp),
  `dry_run` (report only), `user_id` (limit to one account) and `force: true`
  (only with `user_id`; erases a pending request before day 30 for testing).
  Returns `{ok, dry_run, now, counts, processed}`; `counts` has
  `total`/`would_erase`/`would_cleanup`/`failed` for dry run and
  `total`/`erased`/`cleaned`/`failed` for real runs.

## Scheduled jobs and deployment setup

The migrations install the two jobs when `pg_cron` is available (local
PGlite tests stub this as a no-op):

| Job | Schedule (UTC) | Action |
|---|---|---|
| `issue93_account_deletion_daily` | `15 2 * * *` daily | `account_deletion_daily_job()` → `net.http_post` to the Edge Function with `{"action":"run_due_jobs"}` |
| `issue93_legal_record_purge` | `45 2 * * *` daily | `purge_expired_legal_records()` directly in SQL |

Secrets are **never stored in migration SQL**:

1. Apply the three migrations in order:
   `20270101_issue93_account_identity_and_helpers.sql`,
   `20270102_issue93_board_history_and_handover.sql`,
   `20270103_issue93_account_deletion_and_jobs.sql`. They pair with the three
   rollbacks in `main/supabase/rollbacks/` (apply rollbacks in reverse order
   3 → 2 → 1). See `main/supabase/rollbacks/README.md`.
2. Deploy the Edge Functions from `main/`:
   `delete_account`, `send_whatsapp_otp`, `verify_whatsapp_otp`,
   `meeting_participant_identity` (the last two OTP functions and the meeting
   identity function have #93 changes and must be redeployed with
   `delete_account`).
3. Set the `delete_account` function environment:

   | Variable | Purpose |
   |---|---|
   | `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY` | Automatic Supabase Edge env |
   | `BUCKET_NAME` | S3 bucket (e.g. `vmtb-bedrock-qwen-bucket-v2`) |
   | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | S3 purge credentials (least privilege delete/list on the bucket prefixes) |
   | `AWS_REGION` | S3 region, default `ap-south-1` |
   | `S3_ENDPOINT` | Optional custom endpoint (path-style; e.g. local/minio) |
   | `RECORDINGS_FOLDER` | Optional top folder for voice-dictation audio, default `recordings` |
   | `DELETE_ACCOUNT_CRON_SECRET` | Shared secret matching the Vault secret |

4. Create two Supabase **Vault** secrets (SQL editor / dashboard):
   - `account_deletion_cron_url` — the deployed `delete_account` function URL
     (`https://<project-ref>.supabase.co/functions/v1/delete_account`)
   - `account_deletion_cron_secret` — same random value as
     `DELETE_ACCOUNT_CRON_SECRET`

   Grant the `service_role`/job path access to the Vault secrets if your
   project restricts `vault.decrypted_secrets`; the job function is
   `SECURITY DEFINER`, owned by the migration role, and reads them at runtime.

### Running the day-30 job on demand (testing)

Call the Edge Function with the cron secret (never commit the real secret):

```sh
curl -X POST "$DELETE_ACCOUNT_URL" \
  -H "Content-Type: application/json" \
  -H "x-cron-secret: $DELETE_ACCOUNT_CRON_SECRET" \
  -d '{"action":"run_due_jobs"}'
```

Useful test payloads:

```json
{"action":"run_due_jobs","dry_run":true}
{"action":"run_due_jobs","now":"2027-02-15T00:00:00Z"}
{"action":"run_due_jobs","user_id":"<uuid>","force":true}
```

The legal-record purge can be run directly in SQL as service role:
`SELECT public.purge_expired_legal_records();` (or with a future `p_now`).

## Database map

Migrations:

- `main/supabase/migrations/20270101_issue93_account_identity_and_helpers.sql`
  — lifecycle columns (`profiles.deleted_at/erased_at`,
  `cases.deleted_with_account_at`, `mtbs.closed_at`,
  `mtb_members.is_co_owner`); FKs repointed from `auth.users` to
  `profiles(id) ON DELETE NO ACTION` (and `profiles.id` FK to `auth.users`
  dropped); active/frozen/ownership/visibility helpers; profile/case/board/
  meeting RLS and `cases_viewer_safe`; `get_my_account_status`,
  `get_mtb_members`.
- `main/supabase/migrations/20270102_issue93_board_history_and_handover.sql`
  — `mtb_board_history` + triggers/seed, closed-board guard on `mtb_cases`,
  `_handover_mtb`, `set_mtb_co_owner`, handover-aware `leave_mtb`, and
  closed-board/active-account gates in board/case/transcript/opinion RPCs.
- `main/supabase/migrations/20270103_issue93_account_deletion_and_jobs.sql`
  — private deletion/verification/snapshot/legal tables, preflight/begin/
  restore/erase/external-done/due-list/purge RPCs, `feedback` and
  `speech_transcriptions` active-account RLS, `pg_cron` schedules.

Full table/function/RLS reference: `docs/DATABASE_SCHEMA.md` ("Account
deletion and board handover (issue #93)"). Rollback: reverse order, see
`main/supabase/rollbacks/README.md`.

## Deliberately out of scope / known limits

- Notifying board members that someone left or deleted their account.
- Admin-side deletion of other users.
- Backups.
- Names inside free-text meeting-minutes/transcripts, summaries, documents
  or opinion text (only structured identity fields are scrubbed).
- A coordinator linking to a new clinician.
- Manual (dashboard) deletion of an auth user does not run the #93 erasure
  pipeline; use the app/Edge job so the legal record and S3 cleanup happen.
- The legal record is only reachable with the Supabase service role and is
  not surfaced anywhere in the web app.
