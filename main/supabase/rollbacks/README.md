# Rollbacks

One file per applied migration that tightens access, undoing exactly that
migration.

**These are not pending work.** Each file is the escape hatch for one
migration, to use only after that migration has been applied and turns out
to have broken a path we missed. (The 2026-10-03 and 2026-10-10 migrations
they pair with were written before being applied; check `list_migrations`
for what is live.) That is the opposite of `../migrations_deferred/`, which holds
tightenings that have *not* been applied yet — don't confuse the two
directories.

Nothing here is picked up by `supabase db push` or
`mcp__supabase__apply_migration`, because it sits outside `../migrations/`.

## Using one

1. Confirm the break is real and is caused by that migration. A failing path
   usually names the privilege or policy in its error, and the pre-launch
   hardening work recorded a privilege matrix per change to compare against.
2. Prefer fixing forward. Most breaks are one missing column grant or one
   policy that should have used `effective_owner_id()` instead of
   `auth.uid()` — a one-line follow-up migration beats re-opening the whole
   surface the rollback re-opens.
3. If you do run one, apply it as a normal migration (copy into
   `../migrations/` with today's `YYYYMMDD_` prefix, or run the SQL directly)
   and note it, because every file here deliberately restores an exposure
   that was closed on purpose.
4. Re-apply the original as soon as the blocking path is fixed.

## Contents

From the pre-launch hardening pass (2026-10-03, continued 2026-10-10).

- `20261003_profiles_identity_server_owned_rollback.sql` — restores
  blanket table grants on `profiles` and the old
  `enforce_profile_role_immutable` trigger, and gives clients back access to
  `whatsapp_otps`. Re-opens `role`, `linked_clinician_id`,
  `whatsapp_number` and `whatsapp_verified` to client writes, which is what
  decides whose cases a session can reach.
- `20261003_profiles_scope_select_rollback.sql` — makes `profiles`
  world-readable again (every user's name, hospital, phone number, role).
  The paired phone-lookup RPCs keep working either way, so this is only
  needed if some read path was missed.
- `20261003_revoke_public_execute_grants_rollback.sql` — restores the
  implicit PUBLIC execute grant on the case and meeting-transcript RPCs. If
  only one RPC is failing for signed-in users, grant that one to
  `authenticated` instead of running this.
- `20261010_p1_rpc_and_view_hardening_rollback.sql` — restores the old default
  privileges, the old `_run_json()` / `get_case_run_state()` bodies and the
  view and meeting-table grants, and drops `join_mtb_by_code` /
  `restore_case`. Re-opens run state to anyone holding a session id (and
  `get_case_run_state` to anon) and writes through `cases_viewer_safe`.

From the case state machine (2026-12-01, issue #68).

- `20261201_issue68_case_state_machine_rollback.sql` — drops the transition
  trigger, the computed `case_state` column and both status CHECK constraints,
  restores `summary_status`'s old `'verified'` default, blanket `UPDATE` on
  `cases` for `anon`/`authenticated`, the pre-#68 `get_case_run_state()` body
  and no `expire_all_stale_runs()`. Re-opens the lifecycle to any client
  write, so `processing → verified` becomes possible again (it also
  re-creates `cases_viewer_safe`, re-applying the 2026-10-10 grants that
  dropping the view would otherwise lose).

From the case-table RLS pass (2026-12-10, issue #91).

- `20261210_issue91_case_tables_rls_rollback.sql` — switches RLS back off on
  `cases`, `case_documents`, `case_additional_documents`, `case_follow_ups`,
  `case_treatment_plans`, `case_treatment_followups` and `opinion_answers`,
  drops the owner/viewer policies this pass added and restores `cases` /
  `case_documents` to their original `USING (true)` baseline policies. Also
  restores the pre-#91 `cases_viewer_safe` (no WHERE clause, `auth.uid()` name
  mask), the three `case_document_*` SELECT policies from 20260914, the
  20260927 wide-open `mtb_cases` INSERT/DELETE policies and the baseline
  `USING (true)` SELECT policies on `case_opinions`/`case_questions` (leaving
  all their RLS enabled — issue #90's for `case_document_*`, 20260927's for the
  rest), and drops `can_view_case()`. Re-opens every case to any signed-in user
  and to the anon key, `patient_name` included — a raw REST `select *` on
  `cases` reads it again even though the app's own paths still go through
  `cases_viewer_safe`. Table/view grants are untouched (the migration changed
  none), and the `Reports.tsx` switch to the view is deliberately left in place
  because it works either way.

From RLS on the meeting and membership tables (2026-12-10, issue #92).

- `20261210_issue92_meeting_tables_rls_rollback.sql` — drops the owner/member
  policies on `meeting_sessions`, `meeting_participants` and `mtb_members`,
  restores the baseline dormant ones (including the `USING (true)` membership
  read and the self-insert/self-delete clauses) and switches RLS back off.
  Re-opens all three tables to any client holding the anon key.
- `20261210_issue92_leave_mtb_rpc_rollback.sql` — drops `leave_mtb()`. Run it
  only once main/ is rolled back too, or `leaveMTB` starts failing.
- `20261210_issue92_join_ticket_owner_gate_rollback.sql` — puts
  `create_meeting_join_ticket`'s owner check back on `auth.uid()`, so an SDC
  can mint a ticket only for a board they personally own or joined rather
  than for their linked clinician's board.

From account deletion and board handover (issue #93). Apply the three
rollbacks in reverse order (part 3, then part 2, then part 1) because each
later part builds on columns, tables and helpers from the earlier ones; the
Edge Functions (`delete_account`, `send_whatsapp_otp`, `verify_whatsapp_otp`,
`meeting_participant_identity`) and the web/Android UI must be rolled back
with them.

- `20270103_issue93_account_deletion_and_jobs_rollback.sql` — unschedules the
  `issue93_account_deletion_daily` and `issue93_legal_record_purge` cron jobs
  when pg_cron is installed, drops the deletion-request / verification /
  snapshot / 5-year legal tables and their RPCs, and restores the pre-#93
  `feedback` and `speech_transcriptions` policies and anon grants.
- `20270102_issue93_board_history_and_handover_rollback.sql` — drops the
  private `mtb_board_history` table and triggers, the closed-board
  `mtb_cases` guard, `set_mtb_co_owner` and the handover-aware
  `leave_mtb(uuid, uuid)`, restores the old 1-argument `leave_mtb(uuid)` and
  puts the pre-#93 `join_mtb_by_code`, `create_case_with_initial_run`,
  `get_mtb_transcripts`, `link_transcript_to_mtb` and
  `create_meeting_join_ticket` bodies back.
- `20270101_issue93_account_identity_and_helpers_rollback.sql` — restores the
  pre-#93 foreign keys (back to `auth.users` with their old delete actions;
  `profiles_id_fkey` is re-added `NOT VALID` so scrubbed/orphan profiles do
  not block it), removes the account lifecycle columns (`profiles.deleted_at`,
  `erased_at`, `cases.deleted_with_account_at`, `mtbs.closed_at`,
  `mtb_members.is_co_owner`), disables profile RLS, restores the old profile,
  case, board and meeting policies/grants and the pre-#93 view and RPC
  bodies, and drops the active-account helper predicates. Re-opens cascading
  account deletion and makes deleted accounts' profiles/cases visible again.
