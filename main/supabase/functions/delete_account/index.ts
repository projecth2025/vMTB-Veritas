// ============================================================================
// delete_account (issue #93)
// ============================================================================
// Server-side account deletion, grace-period restore and the day-30 erasure
// job. Called by the web app, the Android app and the pg_cron HTTP job.
//
// Actions (POST JSON body, `action` required):
//
//   { action: "status" } -> { status: "active" | "pending_deletion" |
//       "frozen" | "erased", deleted_at, erased_at, frozen, requested_at,
//       restore_deadline_at, has_verified_whatsapp, full_name }
//     Requires the caller's Supabase JWT in Authorization.
//
//   { action: "preflight" } -> { ok: true, cases, case_count,
//       active_case_count, archived_case_count, boards, owned_board_count,
//       has_verified_whatsapp, has_google } or
//       { ok: false, code, message, case_name? }
//     Lists the caller's owned cases/boards and the handover options for each
//     board; SQL blockers (case still processing, live meeting, etc.) are
//     returned with their "Try again in a few minutes" message.
//
//   { action: "verify_google" } -> { success: true, proof, expires_at }
//     Requires a fresh Google session (OAuth amr + JWT iat within 10 min) and
//     mints a single-use hashed proof.
//
//   { action: "delete", proof, delete_owned_cases?, board_successors? }
//       -> { ok: true, request_id, restore_deadline_at, signed_out } or
//          { ok: false, code, message }
//     Consumes the proof via begin_account_deletion, then revokes the
//     account's sessions globally.
//
//   { action: "restore" } -> { ok: true, restored: true, request_id }
//     Restores everything inside the 30-day window.
//
//   { action: "run_due_jobs", now?, user_id?, dry_run?, force? }
//     Requires the x-cron-secret header matching DELETE_ACCOUNT_CRON_SECRET.
//     Erases pending requests whose 30 days are up, deletes the auth user,
//     purges S3 objects, and records cleanup progress so failures retry.
//     `now` (ISO timestamp) and `user_id` + `force: true` let operators run
//     the day-30 job on demand without waiting; `dry_run: true` only reports.
//
// Edge Function environment:
//   SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY (automatic)
//   BUCKET_NAME, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY
//   AWS_REGION (default ap-south-1), S3_ENDPOINT (optional, path-style)
//   RECORDINGS_FOLDER (default recordings)
//   DELETE_ACCOUNT_CRON_SECRET (same value as the Vault secret
//   account_deletion_cron_secret)
// ============================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { type AdminClient, createHandler } from "./handler.ts";
import { createS3Purger } from "./s3.ts";

const supabaseAdmin = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  { auth: { persistSession: false } },
);

const purgeS3 = createS3Purger({
  bucketName: Deno.env.get("BUCKET_NAME"),
  accessKeyId: Deno.env.get("AWS_ACCESS_KEY_ID"),
  secretAccessKey: Deno.env.get("AWS_SECRET_ACCESS_KEY"),
  region: Deno.env.get("AWS_REGION"),
  endpoint: Deno.env.get("S3_ENDPOINT"),
  recordingsFolder: Deno.env.get("RECORDINGS_FOLDER"),
});

const handler = createHandler(supabaseAdmin as unknown as AdminClient, {
  now: () => new Date(),
  cronSecret: Deno.env.get("DELETE_ACCOUNT_CRON_SECRET"),
  purgeS3,
});

Deno.serve(handler);
