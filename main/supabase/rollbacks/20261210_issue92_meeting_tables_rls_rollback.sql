-- Rollback for ../migrations/20261210_issue92_meeting_tables_rls.sql
--
-- Undoes issue #92's policy half: the new owner/member policies go, the
-- baseline dormant policies come back, and RLS is switched off again -- the
-- exact pre-#92 state, where any client holding the anon key could read and
-- write all three tables. It does NOT touch data.
--
-- Run it only alongside rolling back the clients: the widget is on the
-- meeting_participant_identity Edge Function and join/leave are on RPCs by
-- then, which work either way, but the point of this file is to re-open the
-- surface on purpose, so note it in the PR/issue the way the other rollbacks
-- here are noted.
--
-- Partner: 20261210_issue92_leave_mtb_rpc_rollback.sql (drops leave_mtb).

-- ---------------------------------------------------------------------------
-- meeting_sessions
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "MTB owner and members can view sessions"
    ON public.meeting_sessions;
DROP POLICY IF EXISTS "Service can insert meeting sessions"
    ON public.meeting_sessions;
DROP POLICY IF EXISTS "Service can update meeting sessions"
    ON public.meeting_sessions;

CREATE POLICY "Users can view meeting sessions for their MTBs"
    ON public.meeting_sessions
    FOR SELECT
    USING ((mtb_id IN (
        SELECT mtb_members.mtb_id FROM public.mtb_members
        WHERE mtb_members.user_id = auth.uid())));

CREATE POLICY "Service can insert meeting sessions"
    ON public.meeting_sessions
    FOR INSERT WITH CHECK (true);

CREATE POLICY "Service can update meeting sessions"
    ON public.meeting_sessions
    FOR UPDATE USING (true) WITH CHECK (true);

ALTER TABLE public.meeting_sessions DISABLE ROW LEVEL SECURITY;

COMMENT ON TABLE public.meeting_sessions IS NULL;

-- ---------------------------------------------------------------------------
-- meeting_participants
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "MTB owner and members can view participants"
    ON public.meeting_participants;
DROP POLICY IF EXISTS "Service can insert meeting participants"
    ON public.meeting_participants;
DROP POLICY IF EXISTS "Service can update meeting participants"
    ON public.meeting_participants;

CREATE POLICY "Users can view meeting participants for their MTBs"
    ON public.meeting_participants
    FOR SELECT
    USING ((meeting_session_id IN (
        SELECT ms.id FROM (public.meeting_sessions ms
            JOIN public.mtb_members mm ON ms.mtb_id = mm.mtb_id)
        WHERE mm.user_id = auth.uid())));

CREATE POLICY "Service can insert meeting participants"
    ON public.meeting_participants
    FOR INSERT WITH CHECK (true);

CREATE POLICY "Service can update meeting participants"
    ON public.meeting_participants
    FOR UPDATE USING (true) WITH CHECK (true);

ALTER TABLE public.meeting_participants DISABLE ROW LEVEL SECURITY;

-- Restores the 20261002 wording (the #92 migration replaced it).
COMMENT ON TABLE public.meeting_participants IS
    'One row per participant join, created server-side by the meeting_participant_identity Edge Function after it verifies a join ticket. Clients may update only left_at/duration_seconds/left_reason. display_name records what the participant chose to show on their tile and is NOT trusted for transcript attribution -- verified_name/verified_profession are.';

-- Restores the 20261128 wording.
COMMENT ON COLUMN public.meeting_participants.last_heartbeat IS
    'Freshness of THIS participant, refreshed every 30 s by the browser that owns the row. A row whose tab died stops here and ages out after the 3-minute liveness cutoff; left_at is only set by a clean leave or by _expire_stale_meeting_sessions().';

-- ---------------------------------------------------------------------------
-- mtb_members
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "MTB owner and members can view membership"
    ON public.mtb_members;
DROP POLICY IF EXISTS "MTB owner can add members"
    ON public.mtb_members;
DROP POLICY IF EXISTS "MTB owner can remove members"
    ON public.mtb_members;

CREATE POLICY "Users can view all MTB members"
    ON public.mtb_members
    FOR SELECT USING (true);

CREATE POLICY "Users can insert MTB members"
    ON public.mtb_members
    FOR INSERT WITH CHECK ((auth.uid() = user_id OR EXISTS (
        SELECT 1 FROM public.mtbs
        WHERE mtbs.id = mtb_members.mtb_id
          AND mtbs.owner_id = auth.uid())));

CREATE POLICY "Users can delete own membership"
    ON public.mtb_members
    FOR DELETE USING (auth.uid() = user_id);

ALTER TABLE public.mtb_members DISABLE ROW LEVEL SECURITY;

COMMENT ON TABLE public.mtb_members IS NULL;

-- ---------------------------------------------------------------------------
-- The helper only exists for these policies.
-- ---------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.is_mtb_member(UUID);
