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
// which is why they all take the ticket rather than a session id alone.
//
// Deploy note: called from the unauthenticated jitsi-frontend (anon key as
// its Authorization header, attached by supabase-js) and from the
// authenticated Android app (user JWT). The function itself requires no
// end-user JWT: the join ticket is the authority for every action, including
// the session_heartbeat / participant_leave calls Android makes with the same
// ticket.
// ============================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

const supabaseAdmin = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  { auth: { persistSession: false } },
);

// Jitsi endpoint ids are short hex strings; cap hard rather than trusting input.
const PARTICIPANT_ID_RE = /^[A-Za-z0-9_-]{1,64}$/;
const TOKEN_RE = /^[a-f0-9]{64}$/;

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

interface TicketRow {
  user_id: string;
  mtb_id: string;
  room_name: string;
  expires_at: string;
}

/** Look up a live ticket. Returns null for unknown, malformed or expired. */
async function loadTicket(token: unknown): Promise<TicketRow | null> {
  if (typeof token !== "string" || !TOKEN_RE.test(token)) return null;

  const { data, error } = await supabaseAdmin
    .from("meeting_join_tickets")
    .select("user_id, mtb_id, room_name, expires_at")
    .eq("token", token)
    .maybeSingle();

  if (error) {
    console.error("ticket lookup failed:", error.message);
    return null;
  }
  if (!data) return null;
  if (new Date(data.expires_at).getTime() <= Date.now()) return null;

  return data as TicketRow;
}

/** The authoritative identity for a ticket, read from profiles. */
async function loadProfile(userId: string) {
  const { data, error } = await supabaseAdmin
    .from("profiles")
    .select("full_name, profession")
    .eq("id", userId)
    .maybeSingle();

  if (error) {
    console.error("profile lookup failed:", error.message);
    return null;
  }
  return data;
}

interface SessionRow {
  id: string;
  mtb_id: string;
  status: string;
  max_participants: number | null;
}

/**
 * The session a ticket is allowed to touch, or the Response explaining why
 * not. Every session action starts here: the id comes from the request, the
 * authority from the ticket, so a ticket for one board can never heartbeat
 * or close another board's row. Status codes and messages match the check
 * `bind` used to do inline (which now calls this too).
 */
async function loadSessionForTicket(
  meetingSessionId: unknown,
  ticket: TicketRow,
): Promise<{ session: SessionRow } | { response: Response }> {
  if (typeof meetingSessionId !== "string" || !meetingSessionId) {
    return { response: json({ error: "Invalid meeting_session_id" }, 400) };
  }

  const { data, error } = await supabaseAdmin
    .from("meeting_sessions")
    .select("id, mtb_id, status, max_participants")
    .eq("id", meetingSessionId)
    .maybeSingle();

  if (error) {
    console.error("session lookup failed:", error.message);
    return { response: json({ error: "Could not verify meeting session" }, 500) };
  }
  if (!data) return { response: json({ error: "Unknown meeting session" }, 404) };
  if (data.mtb_id !== ticket.mtb_id) {
    return { response: json({ error: "Ticket does not match this meeting" }, 403) };
  }
  return { session: data as SessionRow };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }

  const action = body.action;

  // --------------------------------------------------------------------
  // redeem -- cosmetic only: what to pre-fill the prejoin box with.
  // Deliberately returns nothing but the two display fields; never the
  // user id, email or mtb, so a leaked ticket cannot be used to enumerate
  // an account.
  // --------------------------------------------------------------------
  if (action === "redeem") {
    const ticket = await loadTicket(body.ticket);
    if (!ticket) return json({ error: "Invalid or expired ticket" }, 401);

    const profile = await loadProfile(ticket.user_id);
    if (!profile) return json({ error: "Profile not found" }, 404);

    return json({
      display_name: profile.full_name ?? null,
      profession: profile.profession ?? null,
    });
  }

  // --------------------------------------------------------------------
  // bind -- the actual security boundary. Writes the participant row with
  // identity taken from profiles, never from the request.
  // --------------------------------------------------------------------
  if (action === "bind") {
    const ticket = await loadTicket(body.ticket);
    if (!ticket) return json({ error: "Invalid or expired ticket" }, 401);

    const participantId = body.participant_id;
    const meetingSessionId = body.meeting_session_id;

    if (typeof participantId !== "string" || !PARTICIPANT_ID_RE.test(participantId)) {
      return json({ error: "Invalid participant_id" }, 400);
    }
    if (typeof meetingSessionId !== "string" || !meetingSessionId) {
      return json({ error: "Invalid meeting_session_id" }, 400);
    }

    // The session must belong to the same board the ticket was minted for.
    // Without this, a ticket for a board you are in could be redeemed against
    // a session for a board you are not.
    const loaded = await loadSessionForTicket(meetingSessionId, ticket);
    if ("response" in loaded) return loaded.response;

    const profile = await loadProfile(ticket.user_id);
    if (!profile) return json({ error: "Profile not found" }, 404);

    // display_name is what the participant chose to show on their tile. It is
    // recorded as-is for analytics and is explicitly NOT used for attribution.
    const chosenName =
      typeof body.display_name === "string" ? body.display_name.slice(0, 200) : null;

    const verified = {
      user_id: ticket.user_id,
      verified_name: profile.full_name ?? null,
      verified_profession: profile.profession ?? null,
      verified_at: new Date().toISOString(),
      display_name: chosenName,
      updated_at: new Date().toISOString(),
    };

    // A rejoin legitimately produces a second row, so match only an open one
    // (left_at IS NULL) for this session + participant before inserting.
    const { data: existing, error: existingError } = await supabaseAdmin
      .from("meeting_participants")
      .select("id")
      .eq("meeting_session_id", meetingSessionId)
      .eq("participant_id", participantId)
      .is("left_at", null)
      .order("joined_at", { ascending: false })
      .limit(1)
      .maybeSingle();

    if (existingError) {
      console.error("participant lookup failed:", existingError.message);
      return json({ error: "Could not record participant" }, 500);
    }

    if (existing) {
      const { error } = await supabaseAdmin
        .from("meeting_participants")
        .update(verified)
        .eq("id", existing.id);
      if (error) {
        console.error("participant update failed:", error.message);
        return json({ error: "Could not record participant" }, 500);
      }
    } else {
      const { error } = await supabaseAdmin.from("meeting_participants").insert({
        meeting_session_id: meetingSessionId,
        participant_id: participantId,
        joined_at: new Date().toISOString(),
        ...verified,
      });
      if (error) {
        console.error("participant insert failed:", error.message);
        return json({ error: "Could not record participant" }, 500);
      }
    }

    return json({ ok: true });
  }

  // --------------------------------------------------------------------
  // session_sync -- join-or-create the live session for this ticket's board
  // and room. This is meetingAnalytics' getOrCreateMeetingSession, which the
  // widget used to run itself against the anon key; it moved here because
  // RLS on meeting_sessions (issue #92) means an unauthenticated browser can
  // no longer see -- or insert -- those rows. mtb_id and room_name come from
  // the ticket, never from the request.
  //
  // "Live" is the one definition from issue #67 (the meeting_session_status
  // view): status='active' with a heartbeat inside the 3-minute cut-off.
  // Stale rows are left alone; the reaper closes them.
  // --------------------------------------------------------------------
  if (action === "session_sync") {
    const ticket = await loadTicket(body.ticket);
    if (!ticket) return json({ error: "Invalid or expired ticket" }, 401);

    const { data: existing, error: lookupError } = await supabaseAdmin
      .from("meeting_session_status")
      .select("id, max_participants")
      .eq("mtb_id", ticket.mtb_id)
      .eq("room_name", ticket.room_name)
      .eq("effective_status", "live")
      .order("started_at", { ascending: false })
      .limit(1)
      .maybeSingle();

    if (lookupError) {
      console.error("session lookup failed:", lookupError.message);
      return json({ error: "Could not look up meeting session" }, 500);
    }
    if (existing) {
      return json({
        session_id: existing.id,
        max_participants: existing.max_participants ?? 0,
      });
    }

    const now = new Date().toISOString();
    const { data: created, error: createError } = await supabaseAdmin
      .from("meeting_sessions")
      .insert({
        mtb_id: ticket.mtb_id,
        room_name: ticket.room_name,
        started_at: now,
        last_heartbeat: now,
        status: "active",
        max_participants: 1,
      })
      .select("id, max_participants")
      .single();

    if (createError) {
      console.error("session insert failed:", createError.message);
      return json({ error: "Could not create meeting session" }, 500);
    }
    return json({
      session_id: created.id,
      max_participants: created.max_participants ?? 1,
    });
  }

  // --------------------------------------------------------------------
  // session_heartbeat -- the 30-second beat on the shared session and, when
  // named, on this participant's own open row. `session_active: false` means
  // the row is gone or the reaper already ended it, so the tab joins or
  // creates again instead of beating a dead row.
  // --------------------------------------------------------------------
  if (action === "session_heartbeat") {
    const ticket = await loadTicket(body.ticket);
    if (!ticket) return json({ error: "Invalid or expired ticket" }, 401);

    const loaded = await loadSessionForTicket(body.meeting_session_id, ticket);
    if ("response" in loaded) return loaded.response;
    const session = loaded.session;

    const participantId = body.participant_id;
    if (
      participantId !== null &&
      participantId !== undefined &&
      (typeof participantId !== "string" || !PARTICIPANT_ID_RE.test(participantId))
    ) {
      return json({ error: "Invalid participant_id" }, 400);
    }

    const participantCount =
      typeof body.participant_count === "number" && Number.isFinite(body.participant_count)
        ? Math.max(1, Math.floor(body.participant_count))
        : null;

    const now = new Date().toISOString();
    const patch: Record<string, unknown> = { last_heartbeat: now };
    if (participantCount !== null && participantCount > (session.max_participants ?? 0)) {
      patch.max_participants = participantCount;
    }

    // status='active' filter on purpose: a tab that slept past the cut-off
    // comes back to a row the reaper already ended, and beating it would
    // keep nobody informed while this tab thinks it is still in a live
    // meeting. No row back => session_active: false.
    const { data: updated, error: heartbeatError } = await supabaseAdmin
      .from("meeting_sessions")
      .update(patch)
      .eq("id", session.id)
      .eq("status", "active")
      .select("id");

    if (heartbeatError) {
      console.error("session heartbeat failed:", heartbeatError.message);
      return json({ error: "Could not heartbeat meeting session" }, 500);
    }

    if (typeof participantId === "string") {
      // Our own row only: bind wrote user_id from this same ticket, so no
      // other participant's row can be held open from here. A miss (the row
      // is not bound yet, or is already closed) is not an error -- the old
      // client-side beat matched the same way and carried on.
      const { error: participantError } = await supabaseAdmin
        .from("meeting_participants")
        .update({ last_heartbeat: now })
        .eq("meeting_session_id", session.id)
        .eq("participant_id", participantId)
        .eq("user_id", ticket.user_id)
        .is("left_at", null);

      if (participantError) {
        console.error("participant heartbeat failed:", participantError.message);
      }
    }

    return json({ session_active: (updated?.length ?? 0) > 0 });
  }

  // --------------------------------------------------------------------
  // participant_leave -- close OUR open row: left_at, duration_seconds,
  // left_reason. Looked up by (session, participant, this ticket's user)
  // rather than by row id: the browser never learns its row id, and this
  // browser is the only one that knows why it left.
  // --------------------------------------------------------------------
  if (action === "participant_leave") {
    const ticket = await loadTicket(body.ticket);
    if (!ticket) return json({ error: "Invalid or expired ticket" }, 401);

    const participantId = body.participant_id;
    if (typeof participantId !== "string" || !PARTICIPANT_ID_RE.test(participantId)) {
      return json({ error: "Invalid participant_id" }, 400);
    }

    const loaded = await loadSessionForTicket(body.meeting_session_id, ticket);
    if ("response" in loaded) return loaded.response;
    const session = loaded.session;

    // 'normal' (clean Jitsi leave) or 'tab_closed' (pagehide) today; any
    // other reported reason is kept verbatim -- it is this participant's own
    // row and their own account behind it.
    const reason =
      typeof body.reason === "string" && body.reason.trim()
        ? body.reason.slice(0, 40)
        : "normal";

    const { data: row, error: lookupError } = await supabaseAdmin
      .from("meeting_participants")
      .select("id, joined_at")
      .eq("meeting_session_id", session.id)
      .eq("participant_id", participantId)
      .eq("user_id", ticket.user_id)
      .is("left_at", null)
      .order("joined_at", { ascending: false })
      .limit(1)
      .maybeSingle();

    if (lookupError) {
      console.error("participant lookup failed:", lookupError.message);
      return json({ error: "Could not record participant" }, 500);
    }
    // Nothing open: a rejoin, a double leave, or the reaper got there first.
    if (!row) return json({ ok: true });

    const now = new Date();
    const joinedAt = new Date(row.joined_at).getTime();
    const durationSeconds = Number.isFinite(joinedAt)
      ? Math.max(0, Math.floor((now.getTime() - joinedAt) / 1000))
      : null;

    const { error: leaveError } = await supabaseAdmin
      .from("meeting_participants")
      .update({
        left_at: now.toISOString(),
        ...(durationSeconds !== null ? { duration_seconds: durationSeconds } : {}),
        left_reason: reason,
      })
      .eq("id", row.id);

    if (leaveError) {
      console.error("participant leave failed:", leaveError.message);
      return json({ error: "Could not record participant" }, 500);
    }
    return json({ ok: true });
  }

  return json({ error: "Unknown action" }, 400);
});
