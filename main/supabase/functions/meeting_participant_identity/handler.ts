// Request handler for the meeting_participant_identity Edge Function.
// Kept separate from index.ts so the action logic can be tested against an
// in-memory fake client without importing the supabase-js runtime or starting
// a server. The function contract is documented in index.ts.

export const TICKET_TTL_MS = 2 * 60 * 60 * 1000;

export interface QueryResult<T = any> {
  data: T;
  error: { message: string } | null;
}

/**
 * Minimal structural shape of the service-role client used below. index.ts
 * passes the real supabase-js client; tests pass an in-memory fake.
 */
export interface QueryBuilder extends PromiseLike<QueryResult> {
  select(columns?: string): QueryBuilder;
  insert(values: Record<string, unknown> | Record<string, unknown>[]): QueryBuilder;
  update(values: Record<string, unknown>): QueryBuilder;
  eq(column: string, value: unknown): QueryBuilder;
  is(column: string, value: unknown): QueryBuilder;
  order(column: string, options?: { ascending?: boolean }): QueryBuilder;
  limit(count: number): QueryBuilder;
  maybeSingle(): Promise<QueryResult>;
  single(): Promise<QueryResult>;
}

export interface AdminClient {
  from(table: string): QueryBuilder;
}

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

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

interface SessionRow {
  id: string;
  mtb_id: string;
  status: string;
  max_participants: number | null;
}

export function createHandler(
  supabaseAdmin: AdminClient,
  now: () => Date = () => new Date(),
): (req: Request) => Promise<Response> {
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
    if (new Date(data.expires_at).getTime() <= now().getTime()) return null;

    return data as TicketRow;
  }

  /**
   * Ticket holders must still have an active account: pending deletion,
   * erased accounts and frozen Site Data Coordinators cannot join or drive a
   * meeting (issue #93). Returns the profile or the response to send.
   */
  async function loadActiveProfile(
    userId: string,
  ): Promise<{ profile: Record<string, any> } | { response: Response }> {
    const { data, error } = await supabaseAdmin
      .from("profiles")
      .select("full_name, profession, deleted_at, erased_at, role, linked_clinician_id")
      .eq("id", userId)
      .maybeSingle();

    if (error) {
      console.error("profile lookup failed:", error.message);
      return { response: json({ error: "Could not verify account" }, 500) };
    }
    if (!data) return { response: json({ error: "Profile not found" }, 404) };
    if (data.deleted_at || data.erased_at) {
      return { response: json({ error: "Account is not active" }, 403) };
    }
    if (data.role === "site_data_coordinator") {
      const linkedId = data.linked_clinician_id;
      if (!linkedId) {
        return { response: json({ error: "Account is not active" }, 403) };
      }
      const { data: linked, error: linkedError } = await supabaseAdmin
        .from("profiles")
        .select("deleted_at, erased_at")
        .eq("id", linkedId)
        .maybeSingle();
      if (linkedError) {
        console.error("linked clinician lookup failed:", linkedError.message);
        return { response: json({ error: "Could not verify account" }, 500) };
      }
      if (!linked || linked.deleted_at || linked.erased_at) {
        return { response: json({ error: "Account is not active" }, 403) };
      }
    }
    return { profile: data };
  }

  /** Closed boards cannot hold meetings or change meeting state (issue #93). */
  async function ensureBoardOpen(mtbId: string): Promise<Response | null> {
    const { data, error } = await supabaseAdmin
      .from("mtbs")
      .select("closed_at")
      .eq("id", mtbId)
      .maybeSingle();
    if (error) {
      console.error("board lookup failed:", error.message);
      return json({ error: "Could not verify board" }, 500);
    }
    if (!data) return json({ error: "Board not found" }, 404);
    if (data.closed_at) return json({ error: "Board is closed" }, 403);
    return null;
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

  return async (req) => {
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
      const closed = await ensureBoardOpen(ticket.mtb_id);
      if (closed) return closed;
      const active = await loadActiveProfile(ticket.user_id);
      if ("response" in active) return active.response;
      const profile = active.profile;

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
      const closed = await ensureBoardOpen(ticket.mtb_id);
      if (closed) return closed;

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

      const active = await loadActiveProfile(ticket.user_id);
      if ("response" in active) return active.response;
      const profile = active.profile;

      // display_name is what the participant chose to show on their tile. It is
      // recorded as-is for analytics and is explicitly NOT used for attribution.
      const chosenName =
        typeof body.display_name === "string" ? body.display_name.slice(0, 200) : null;

      const timestamp = now().toISOString();
      const verified = {
        user_id: ticket.user_id,
        verified_name: profile.full_name ?? null,
        verified_profession: profile.profession ?? null,
        verified_at: timestamp,
        display_name: chosenName,
        updated_at: timestamp,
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
          joined_at: timestamp,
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
      const closed = await ensureBoardOpen(ticket.mtb_id);
      if (closed) return closed;
      const active = await loadActiveProfile(ticket.user_id);
      if ("response" in active) return active.response;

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

      const timestamp = now().toISOString();
      const { data: created, error: createError } = await supabaseAdmin
        .from("meeting_sessions")
        .insert({
          mtb_id: ticket.mtb_id,
          room_name: ticket.room_name,
          started_at: timestamp,
          last_heartbeat: timestamp,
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
      const closed = await ensureBoardOpen(ticket.mtb_id);
      if (closed) return closed;
      const active = await loadActiveProfile(ticket.user_id);
      if ("response" in active) return active.response;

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

      const nowDate = now();
      const timestamp = nowDate.toISOString();
      const patch: Record<string, unknown> = { last_heartbeat: timestamp };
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
          .update({ last_heartbeat: timestamp })
          .eq("meeting_session_id", session.id)
          .eq("participant_id", participantId)
          .eq("user_id", ticket.user_id)
          .is("left_at", null);

        if (participantError) {
          console.error("participant heartbeat failed:", participantError.message);
        }
      }

      const sessionActive = (updated?.length ?? 0) > 0;

      // The ticket is minted with a 2-hour lifetime, but a meeting can run
      // longer and every session action (heartbeat, participant_leave)
      // authenticates with this same ticket. Move expires_at forward on every
      // live beat so it lapses only once nobody is beating any more. A beat on
      // an already-ended row (session_active: false) does not revive it.
      if (sessionActive) {
        const expiresAt = new Date(nowDate.getTime() + TICKET_TTL_MS).toISOString();
        const { error: expiryError } = await supabaseAdmin
          .from("meeting_join_tickets")
          .update({ expires_at: expiresAt })
          .eq("token", body.ticket);

        if (expiryError) {
          // Best effort: the heartbeat itself already succeeded.
          console.error("ticket expiry extension failed:", expiryError.message);
        }
      }

      return json({ session_active: sessionActive });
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
      const closed = await ensureBoardOpen(ticket.mtb_id);
      if (closed) return closed;
      const active = await loadActiveProfile(ticket.user_id);
      if ("response" in active) return active.response;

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

      const nowDate = now();
      const joinedAt = new Date(row.joined_at).getTime();
      const durationSeconds = Number.isFinite(joinedAt)
        ? Math.max(0, Math.floor((nowDate.getTime() - joinedAt) / 1000))
        : null;

      const { error: leaveError } = await supabaseAdmin
        .from("meeting_participants")
        .update({
          left_at: nowDate.toISOString(),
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
  };
}
