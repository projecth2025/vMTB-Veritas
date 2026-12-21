import { getSupabaseClient, isSupabaseConfigured } from '../lib/supabase';
import { FUNCTION_NAME, REQUEST_TIMEOUT_MS } from './meetingIdentity';

/**
 * Meeting Analytics Service - Correct Flow
 *
 * SINCE ISSUE #92 every call this file makes goes through the
 * meeting_participant_identity Edge Function with the join ticket (actions
 * `session_sync`, `session_heartbeat`, `participant_leave`). RLS on
 * meeting_sessions / meeting_participants means this page -- anon, no login
 * -- can no longer read or write those tables directly, and the server takes
 * the board and room from the ticket rather than from this page's URL params.
 * The rules below are unchanged; only the transport moved.
 *
 * PRINCIPLES:
 * 1. This page ONLY ever touches its OWN records -- and since #92 it does so
 *    by asking the Edge Function, never by writing a table itself: its own
 *    participant row's leave/heartbeat columns, and the shared session's
 *    heartbeat.
 * 2. This page NEVER asks to close or modify other meetings' rows, and never
 *    ends a session -- only the server-side reaper does that.
 * 3. "Is this meeting live?" is defined ONCE, in SQL: the
 *    meeting_session_status view (3-minute heartbeat cutoff), see
 *    main/supabase/migrations/20261128_issue67_meeting_session_liveness.sql.
 *    session_sync asks the server for a row that view calls 'live' instead of
 *    re-deriving liveness here.
 * 4. The session ends when the heartbeats stop, and only the server ends it
 *    (issue #67: a browser cannot prove the room is empty -- participant rows
 *    only exist for people who bound a ticket -- and one participant's leave
 *    used to set status='ended' for everybody, which split the meeting in two
 *    when someone joined late).
 * 5. Stale sessions (every tab died without a clean leave) are closed by the
 *    server-side reaper, never by this file.
 *
 * FLOW:
 * 1. User joins → session_sync: look for a session the server calls 'live'
 *    for this ticket's board and room
 *    - Found? Join that session
 *    - Not found? Create NEW session (stale ones are left alone; the reaper
 *      closes them)
 * 2. While in meeting → session_heartbeat every 30s on the session AND on our
 *    own participant row (that row is written server-side on join; we only
 *    ever update its heartbeat and leave columns). If the server comes back
 *    session_active: false -- this tab slept past the cut-off -- join-or-create
 *    runs again so we stop beating a dead row.
 * 3. User leaves (Jitsi event) or closes the tab → mark OUR participant row
 *    left. That's all. The session stays 'active' until the reaper closes it
 *    (~3 min after the last heartbeat).
 * 4. Tab dies without any of the above → heartbeats stop, and within the
 *    3-minute cutoff the server marks the session 'ended'
 *
 * SCOPE: meeting_sessions (its heartbeat and, when the room empties, its end)
 * plus the leave/heartbeat columns of OUR OWN meeting_participants row. Rows
 * themselves are written server-side by the
 * meeting_participant_identity Edge Function once it verifies this participant's
 * join ticket against profiles -- see services/meetingIdentity.ts. Writing them
 * from here was both a trust problem (the prejoin display name is whatever the
 * user typed, and it was being labelled a speaker on a clinical transcript) and
 * a duplication problem (every browser in the room inserted a row for everyone
 * else it saw). Remote participants are now counted for max_participants and
 * nothing more -- their row is theirs to heartbeat and to close.
 */

/**
 * The join-ticket responses the Edge Function returns for the session
 * actions (issue #92). The raw meeting_sessions / meeting_participants rows
 * are no longer fetched here at all, so there is no local row shape any more:
 * session_sync answers with just the id and the running head-count, and
 * session_heartbeat with whether the row is still alive.
 */
interface SessionSyncResponse {
  session_id: string;
  max_participants: number;
}

interface SessionHeartbeatResponse {
  session_active: boolean;
}

export interface MeetingParams {
  roomName: string;
  mtbId: string;
  mtbName?: string;
  /**
   * The opaque join ticket from the meeting URL (see meetingIdentity.ts).
   * Every call this service makes is gated on it (issue #92), so without one
   * analytics are disabled rather than attempted anonymously.
   */
  ticket: string | null;
}

// Heartbeat interval - send heartbeat every 30 seconds
const HEARTBEAT_INTERVAL_MS = 30 * 1000;

// The liveness cut-off itself lives in SQL, in public.meeting_session_status
// (main/supabase/migrations/20261128_issue67_meeting_session_liveness.sql):
// 3 minutes = 6 missed heartbeats. Nothing on this side computes it any more
// -- session_sync asks the Edge Function, which asks the view, and the reaper
// closes what ages out. The VM guards keep the same number as a constant
// (VM_ACTIVE_GRACE_MINUTES / VM_HEARTBEAT_GRACE_MINUTES, both 3).

export class MeetingAnalyticsService {
  private supabase = getSupabaseClient();
  private meetingSessionId: string | null = null;
  private currentParticipantId: string | null = null;
  private params: MeetingParams | null = null;
  /** The join ticket every Edge Function call is made with (issue #92). */
  private ticket: string | null = null;
  private participantCount: number = 0;
  private isTracking: boolean = false;
  private heartbeatInterval: ReturnType<typeof setInterval> | null = null;
  private hasEnded: boolean = false;

  constructor() {
    this.handleVisibilityChange = this.handleVisibilityChange.bind(this);
    this.handlePageHide = this.handlePageHide.bind(this);
  }

  /**
   * Initialize analytics tracking for a meeting
   */
  async initialize(params: MeetingParams): Promise<boolean> {
    // Debug logging removed for security (F9)
    
    if (!isSupabaseConfigured()) {
      console.error('[ANALYTICS] ❌ Supabase not configured, analytics disabled');
      return false;
    }

    if (!this.supabase) {
      console.error('[ANALYTICS] ❌ Supabase client is null');
      return false;
    }

    if (!params.mtbId || !params.roomName) {
      console.error('[ANALYTICS] ❌ Missing required params (mtbId or roomName)');
      return false;
    }

    // Every call this service makes is gated on the join ticket (issue #92):
    // without one there is no credential to present to the Edge Function, so
    // analytics are skipped instead of attempted anonymously. Links minted
    // before the ticket flow still exist and simply record no session.
    if (!params.ticket) {
      console.warn('[ANALYTICS] ⚠️ No join ticket; meeting analytics disabled');
      return false;
    }

    this.params = params;
    this.ticket = params.ticket;
    this.hasEnded = false;

    // Set up visibility change handler (for extra heartbeat when tab becomes hidden)
    document.addEventListener('visibilitychange', this.handleVisibilityChange);
    // Tab close / refresh without a clean Jitsi leave: best-effort close of
    // our own participant row. The session itself is left for the reaper --
    // this file never ends a session, so nothing here can close the room
    // under somebody who is still in it.
    window.addEventListener('pagehide', this.handlePageHide);

    this.isTracking = true;
    // Debug logging removed for security (F9)
    return true;
  }

  /**
   * Called when the local participant joins the Jitsi room.
   *
   * Creates or joins the meeting session. It deliberately does NOT write the
   * participant row: the join ticket is bound to this Jitsi participant id by
   * the meeting_participant_identity Edge Function, which reads name and
   * profession from profiles with the service-role key. A browser cannot
   * meaningfully assert who it is, so it does not try.
   *
   * Resolves only once the session exists, so the caller can read
   * getMeetingSessionId() straight afterwards -- the bind call needs it, and the
   * endpoint rejects a bind without one.
   */
  async onLocalParticipantJoined(participantId: string): Promise<void> {
    // Debug logging removed for security (F9)
    
    if (!this.isTracking || !this.params) {
      console.error('[ANALYTICS] ❌ Not tracking or missing params');
      return;
    }

    this.currentParticipantId = participantId;

    // Get or create meeting session (through the Edge Function, issue #92)
    await this.getOrCreateMeetingSession();

    if (!this.meetingSessionId) {
      console.error('[ANALYTICS] ❌ Failed to get/create meeting session');
      return;
    }

    // Update participant count -- carried by the first heartbeat, which
    // startHeartbeat fires immediately below.
    this.participantCount = 1;

    // Start heartbeat
    this.startHeartbeat();
    
    // Debug logging removed for security (F9)
  }

  /**
   * Get existing recent session OR create a new one, through the
   * meeting_participant_identity Edge Function (`session_sync`) -- issue #92:
   * with RLS on meeting_sessions this page can no longer read or insert those
   * rows itself, and the server takes the board and room from the ticket
   * rather than trusting this page's URL params.
   *
   * "Recent" is not decided here either: the server asks the
   * meeting_session_status view, which already computes effective_status from
   * the shared 3-minute cut-off, and joins only a row it calls 'live'. Stale
   * rows are left alone; the reaper closes them.
   */
  private async getOrCreateMeetingSession(): Promise<void> {
    if (!this.supabase || !this.ticket) return;

    try {
      const { data, error } = await this.supabase.functions.invoke(
        FUNCTION_NAME,
        {
          method: 'POST',
          body: { action: 'session_sync', ticket: this.ticket },
          timeout: REQUEST_TIMEOUT_MS,
        },
      );

      if (error) {
        console.error('[ANALYTICS] ❌ Error syncing meeting session:', error);
        return;
      }

      const session = data as SessionSyncResponse | null;
      if (!session?.session_id) {
        console.error('[ANALYTICS] ❌ session_sync returned no session id');
        return;
      }

      this.meetingSessionId = session.session_id;
      // Debug logging removed for security (F9)

    } catch (error) {
      console.error('[ANALYTICS] ❌ Exception in getOrCreateMeetingSession:', error);
    }
  }

  /**
   * Start sending heartbeats
   */
  private startHeartbeat(): void {
    this.stopHeartbeat(); // Clear any existing

    // Debug logging removed for security (F9)
    
    // First heartbeat immediately
    this.sendHeartbeat();
    
    // Then every 30 seconds
    this.heartbeatInterval = setInterval(() => {
      this.sendHeartbeat();
    }, HEARTBEAT_INTERVAL_MS);
  }

  /**
   * Stop sending heartbeats
   */
  private stopHeartbeat(): void {
    if (this.heartbeatInterval) {
      clearInterval(this.heartbeatInterval);
      this.heartbeatInterval = null;
    }
  }

  /**
   * Send a heartbeat update: the shared session row (so every reader sees the
   * room is alive) and our own participant row (so the reaper can tell that
   * this tab is still there -- issue #67). Both are done server-side by the
   * `session_heartbeat` action (issue #92), which beats the session only when
   * it is still 'active' -- a tab that slept past the cut-off comes back to a
   * row the reaper already ended, and beating it would keep nobody informed
   * while making this tab think it is still in a live session.
   *
   * `session_active: false` means the row is gone or ended: join-or-create
   * again, which starts a fresh one if nobody is there.
   *
   * The count goes along with the beat -- it is how max_participants is
   * maintained now that nothing here writes the session row (the server only
   * raises the stored value, never lowers it).
   */
  private async sendHeartbeat(): Promise<void> {
    if (!this.supabase || !this.ticket || !this.meetingSessionId || this.hasEnded) return;

    try {
      const { data, error } = await this.supabase.functions.invoke(
        FUNCTION_NAME,
        {
          method: 'POST',
          body: {
            action: 'session_heartbeat',
            ticket: this.ticket,
            meeting_session_id: this.meetingSessionId,
            participant_id: this.currentParticipantId,
            participant_count: Math.max(1, this.participantCount),
          },
          timeout: REQUEST_TIMEOUT_MS,
        },
      );

      if (error) {
        console.error('[ANALYTICS] Heartbeat error:', error.message);
        return;
      }

      const beat = data as SessionHeartbeatResponse | null;
      if (beat && beat.session_active === false) {
        // Row gone or already ended (our tab was away past the cut-off).
        // Re-join or start a session instead of heartbeating a dead row.
        // Debug logging removed for security (F9)
        await this.getOrCreateMeetingSession();
      }
    } catch (error) {
      console.error('[ANALYTICS] Heartbeat exception:', error);
    }
  }

  /**
   * Called when a remote participant joins.
   *
   * Count only. This browser writes nothing about anyone it can see: every
   * browser in the room used to insert a row for every other participant, which
   * is how duplicates accumulated, and a remote participant's identity is not
   * this browser's to record anyway -- their own tab binds their own ticket.
   */
  async onParticipantJoined(participantId: string): Promise<void> {
    if (!this.isTracking || !this.meetingSessionId) return;
    if (participantId === this.currentParticipantId) return; // Skip self

    // Debug logging removed for security (F9)

    // Count only -- the running total rides on the next session_heartbeat,
    // which the server folds into max_participants. Nothing here writes the
    // session row any more (issue #92).
    this.participantCount++;
  }

  /**
   * Called when a remote participant leaves.
   *
   * Count only. Their own tab closes their participant row (or the reaper
   * does, within the 3-minute cut-off): this browser cannot -- participant_leave
   * only ever reaches rows belonging to its own ticket's user (issue #92).
   */
  async onParticipantLeft(participantId: string): Promise<void> {
    if (!this.isTracking || !this.meetingSessionId) return;
    if (participantId === this.currentParticipantId) return; // Skip self

    // Debug logging removed for security (F9)

    this.participantCount = Math.max(0, this.participantCount - 1);
  }

  /**
   * Called when the local participant leaves via Jitsi event.
   *
   * Closes this participant's own row and stops the heartbeats. The session
   * itself is left alone -- it ends when the heartbeats stop (issue #67: any
   * single leave used to set status='ended' on the shared row, which made
   * every reader claim there was no meeting while the others were still
   * talking, and made the next joiner insert a second session for the same
   * room).
   */
  async onLocalParticipantLeft(reason: string = 'normal'): Promise<void> {
    if (!this.isTracking || this.hasEnded) {
      // Debug logging removed for security (F9)
      return;
    }
    
    this.hasEnded = true;
    // Debug logging removed for security (F9)
    // Debug logging removed for security (F9)

    // Stop heartbeat
    this.stopHeartbeat();

    // Mark local participant as left. Looked up by Jitsi participant id rather
    // than by row id: the row was created server-side by the bind call, so this
    // browser never learns its id. The lookup is the same (session, participant,
    // still-open row) that the remote path uses, and this browser is the only
    // one that knows the accurate left_reason -- 'normal' for a clean Jitsi
    // leave, tab_closed when the tab went away. Remote browsers do eventually
    // mark this row too, but only with their own guess at why.
    //
    // That is all a leave does now. The shared session is NOT ended here: rows
    // only exist for participants who bound a ticket, so this browser cannot
    // prove the room is empty, and ending it is what made one person's leave
    // kill the meeting for everyone (issue #67). The reaper closes the session
    // once the heartbeats stop -- within the same 3-minute grace the VM guards
    // already wait out.
    if (this.currentParticipantId) {
      await this.markParticipantLeft(this.currentParticipantId, reason);
    }

    // Cleanup
    this.cleanup();
  }

  /**
   * Mark a participant as left by Jitsi participant ID, through the
   * `participant_leave` action (issue #92).
   *
   * Only ever our own row: the server looks the row up by (session,
   * participant, the ticket's user), so even a mistaken call for somebody
   * else's id matches nothing. It also writes only the leave-time columns --
   * this path has no way to rewrite verified_name, verified_profession or
   * user_id, so a speaker's identity cannot be changed after the fact even in
   * principle.
   */
  private async markParticipantLeft(participantId: string, reason: string): Promise<void> {
    if (!this.supabase || !this.ticket || !this.meetingSessionId) return;

    try {
      const { error } = await this.supabase.functions.invoke(
        FUNCTION_NAME,
        {
          method: 'POST',
          body: {
            action: 'participant_leave',
            ticket: this.ticket,
            meeting_session_id: this.meetingSessionId,
            participant_id: participantId,
            reason,
          },
          timeout: REQUEST_TIMEOUT_MS,
        },
      );

      if (error) {
        console.error('[ANALYTICS] Error marking participant left:', error.message);
      }
    } catch (error) {
      console.error('[ANALYTICS] Error marking participant left:', error);
    }
  }

  /**
   * Handle visibility change - send heartbeat when tab becomes hidden
   */
  private handleVisibilityChange(): void {
    if (document.visibilityState === 'hidden' && this.isTracking && !this.hasEnded) {
      // Debug logging removed for security (F9)
      this.sendHeartbeat();
    }
  }

  /**
   * Page is going away (tab close, refresh, bfcache). One fire-and-forget
   * request to close OUR participant row. Nothing else: the session is not
   * ended here (see onLocalParticipantLeft), and a second request queued
   * behind this one would mostly be cut off by the unload anyway. Whatever
   * this misses -- a crashed tab, a killed OS process -- is closed by the
   * server-side reaper within the 3-minute cut-off.
   */
  private handlePageHide(): void {
    if (!this.isTracking || this.hasEnded || !this.meetingSessionId) return;
    // Debug logging removed for security (F9)
    this.hasEnded = true;
    this.stopHeartbeat();
    if (this.currentParticipantId) {
      void this.markParticipantLeft(this.currentParticipantId, 'tab_closed');
    }
  }

  /**
   * Cleanup resources
   */
  cleanup(): void {
    // Debug logging removed for security (F9)

    this.stopHeartbeat();
    document.removeEventListener('visibilitychange', this.handleVisibilityChange);
    window.removeEventListener('pagehide', this.handlePageHide);

this.isTracking = false;
    this.meetingSessionId = null;
    this.currentParticipantId = null;
    this.params = null;
    this.ticket = null;
    this.participantCount = 0;
  }

  getMeetingSessionId(): string | null {
    return this.meetingSessionId;
  }

  isActive(): boolean {
    return this.isTracking;
  }
}

// Export singleton instance
export const meetingAnalytics = new MeetingAnalyticsService();
