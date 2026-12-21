// ============================================================================
// meeting_participant_identity
// ============================================================================
// Binds a Jitsi meeting participant to a verified vMTB account.
//
// Why this exists
// ---------------
// jitsi-frontend has no login (anon key, persistSession: false) and the Jitsi
// prejoin display name is freely editable, so nothing it reports about who a
// participant is can be trusted. Instead the authenticated main app mints an
// opaque join ticket (create_meeting_join_ticket), the ticket rides on the
// meeting URL, and this function -- running server-side with the service-role
// key -- is the only thing that turns a ticket back into an identity.
//
// The browser never asserts who it is. It presents a ticket and a Jitsi
// participant id; every identity field written to meeting_participants is read
// here from profiles. A caller that forges display_name changes only what is
// shown on their own video tile, never the transcript.
//
// Since issue #92 the same ticket also carries the widget's meeting-session
// writes (find-or-create, heartbeat, leave). Those used to be direct anon-key
// calls into meeting_sessions / meeting_participants; with RLS on those
// tables an unauthenticated browser sees no rows, so the whole flow moved
// behind the one credential the widget has: its join ticket.
//
// Actions
//   { action: "redeem", ticket }
//     -> { display_name, profession }   (to seed the prejoin box only)
//
//   { action: "bind", ticket, participant_id, meeting_session_id, display_name? }
//     -> { ok: true }
//
//   { action: "session_sync", ticket }
//     -> { session_id, max_participants }
//     Find (or create) the live meeting_sessions row for the ticket's board
//     and room. This is jitsi-frontend's join-or-create, which it used to do
//     itself against the anon key (issue #92: once meeting_sessions has RLS,
//     an unauthenticated widget sees no rows, so the lookup and the insert
//     moved here). mtb_id and room_name come from the ticket, never the
//     request, so a caller cannot file a session against someone else's board.
//
//   { action: "session_heartbeat", ticket, meeting_session_id,
//     participant_id?, participant_count? }
//     -> { session_active: boolean }
//     The 30-second heartbeat on the shared session (and, when named, on this
//     participant's own open row). session_active is false when the row is
//     gone or already 'ended' -- the tab slept past the 3-minute cut-off --
//     which is what tells the widget to join-or-create again.
//
//   { action: "participant_leave", ticket, meeting_session_id,
//     participant_id, reason? }
//     -> { ok: true }
//     Closes this participant's own open row (left_at, duration_seconds,
//     left_reason) -- the leave tracking meetingAnalytics used to write
//     itself.
//
// The ticket is NOT consumed on bind -- it stays valid until expires_at so a
// refresh or a rejoin re-binds cleanly. meeting_participants already treats a
// rejoin as a new row. The same lifetime covers the session actions above,
// which is why they all take the ticket rather than a session id alone. A
// live session_heartbeat moves expires_at forward by another 2 hours, so a
// meeting longer than the original 2-hour window keeps working; participant_leave
// still works at the end because the last beat refreshed the same ticket.
//
// Deploy note: called from the unauthenticated jitsi-frontend (anon key as
// its Authorization header, attached by supabase-js) and from the
// authenticated Android app (user JWT). The function itself requires no
// end-user JWT: the join ticket is the authority for every action, including
// the session_heartbeat / participant_leave calls Android makes with the same
// ticket.
// ============================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { type AdminClient, createHandler } from "./handler.ts";

const supabaseAdmin = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  { auth: { persistSession: false } },
);

Deno.serve(createHandler(supabaseAdmin as unknown as AdminClient));
