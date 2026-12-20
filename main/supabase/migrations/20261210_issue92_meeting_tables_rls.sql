-- Issue #92: enable RLS on meeting_sessions, meeting_participants and
-- mtb_members.
--
-- All three tables have had dormant CREATE POLICY statements since the
-- 20260801155807 baseline, but RLS was never switched on, so none of them
-- ran: any client holding the public anon key could read and write every
-- row (docs/CLOUD_INVENTORY.md, docs/LEGACY_AND_KNOWN_ISSUES.md). The other
-- meeting tables (meeting_transcripts, meeting_transcript_segments,
-- meeting_join_tickets) already enforce RLS; this brings the remaining three
-- in line, with policies that match how they are actually used:
--
--   * MTB owner and members can read their MTB's sessions and participants.
--   * Members can read the membership of their own MTB (and the owner can
--     read who joined their board -- refetchMTBs counts members for every
--     board it lists, owned boards included).
--   * Membership changes go through the MTB owner (RLS) or a server path
--     (join_mtb_by_code / leave_mtb, both SECURITY DEFINER) only: the
--     self-INSERT and self-DELETE clauses are gone.
--   * Nothing outside an MTB can read its rows. No policy outside an MTB
--     matches, so anon and unrelated signed-in users get zero rows.
--
-- The writer that survey missed, and why the permissive write policies go:
-- jitsi-frontend (anon, no login) used to SELECT and UPDATE both meeting
-- tables directly -- session discovery through meeting_session_status, the
-- 30-second heartbeats, marking its own participant row left. Postgres
-- applies SELECT policies to an UPDATE's WHERE and RETURNING too (CREATE
-- POLICY docs), so leaving those policies in place behind a member-scoped
-- SELECT would have silently stopped every heartbeat: each tab would have
-- created a fresh session every 30 seconds, firing notify_meeting each time.
-- That access now goes through the meeting_participant_identity Edge
-- Function (service role, ticket-gated) -- see that file's session_sync /
-- session_heartbeat / participant_leave actions and jitsi-frontend's /
-- Android's meetingAnalytics.ts. Once both clients are on that path, no anon or
-- authenticated client writes either meeting table, and the "Service can
-- insert/update ..." policies are dropped rather than left as a hole.
--
-- Owner clauses compare against public.effective_owner_id(), not auth.uid(),
-- per docs/CASE_AND_MTB_WORKFLOW.md: an SDC's boards are owned by their
-- linked clinician, and refetchMTBs/MeetingDetail list them under the
-- effective owner. Membership clauses stay on auth.uid() -- membership is a
-- personal relationship (the ownUserId vs effectiveOwnerId split).
--
-- No table here is in the supabase_realtime publication, so there is no
-- Realtime half to this (unlike issue #91).
--
-- DEPLOY ORDER -- this file is applied LAST, or meetings break:
--   1. apply the additive migrations, anytime:
--      20261210_issue92_leave_mtb_rpc.sql
--      20261210_issue92_join_ticket_owner_gate.sql
--   2. deploy the meeting_participant_identity Edge Function
--   3. deploy jitsi-frontend
--   4. deploy main
--   5. deploy the Android app (release build with the issue #92 changes --
--      leave_mtb() and the ticket-gated session actions)
--   6. apply this migration
-- Steps 1-5 are all safe while RLS is off; the new code paths work either
-- way, so there is no window where any client write is denied.
--
-- Rollback: ../rollbacks/20261210_issue92_meeting_tables_rls_rollback.sql


-- ---------------------------------------------------------------------------
-- 1. is_mtb_member(): the membership test policies can share
-- ---------------------------------------------------------------------------
-- Needed rather than an inline EXISTS on mtb_members inside mtb_members' own
-- policy: a policy expression is appended to the caller's query, so its
-- sub-selects run with the caller's rights and are themselves subject to RLS
-- -- a self-referencing mtb_members policy recurses until Postgres refuses
-- ("infinite recursion detected in policy"). SECURITY DEFINER skips that:
-- it runs as the owner (the table owner, which bypasses RLS) while
-- auth.uid() still resolves to the caller's JWT sub.
CREATE OR REPLACE FUNCTION public.is_mtb_member(p_mtb_id UUID)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.mtb_members
        WHERE mtb_id = p_mtb_id
          AND user_id = auth.uid()
    );
$$;

COMMENT ON FUNCTION public.is_mtb_member(UUID) IS
    'True when the calling user holds a membership row for the MTB. SECURITY DEFINER so policies can ask it about mtb_members without recursing through mtb_members'' own policy.';

REVOKE EXECUTE ON FUNCTION public.is_mtb_member(UUID) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION public.is_mtb_member(UUID) TO anon, authenticated;


-- ---------------------------------------------------------------------------
-- 2. Switch RLS on (no policy is added before this point)
-- ---------------------------------------------------------------------------
ALTER TABLE public.meeting_sessions     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.meeting_participants ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.mtb_members          ENABLE ROW LEVEL SECURITY;

COMMENT ON TABLE public.meeting_sessions IS
    'One row per Jitsi meeting, written server-side by the meeting_participant_identity Edge Function from the join ticket. RLS: the MTB owner and members read their own boards; anon and unrelated users see nothing; no client writes (issue #92).';


-- ---------------------------------------------------------------------------
-- 3. meeting_sessions -- read: owner or member; write: nobody but service role
-- ---------------------------------------------------------------------------
-- The dormant baseline policy was members-only, which locks owners out:
-- owners are never inserted into mtb_members (only join-code members are).
DROP POLICY IF EXISTS "Users can view meeting sessions for their MTBs"
    ON public.meeting_sessions;

CREATE POLICY "MTB owner and members can view sessions"
    ON public.meeting_sessions
    FOR SELECT
    USING (
        EXISTS (
            SELECT 1 FROM public.mtbs m
            WHERE m.id = meeting_sessions.mtb_id
              AND m.owner_id = (SELECT public.effective_owner_id())
        )
        OR public.is_mtb_member(meeting_sessions.mtb_id)
    );

-- The widget's session writes moved to the Edge Function (service role,
-- which bypasses RLS), and nothing else writes this table from a browser or
-- a signed-in session: with no INSERT/UPDATE policy, both roles default-deny.
DROP POLICY IF EXISTS "Service can insert meeting sessions"
    ON public.meeting_sessions;
DROP POLICY IF EXISTS "Service can update meeting sessions"
    ON public.meeting_sessions;

-- No DELETE policy, and 20261010_p1 already revoked the DELETE grant from
-- anon/authenticated: only the reaper (SECURITY DEFINER) ends sessions.


-- ---------------------------------------------------------------------------
-- 4. meeting_participants -- read: owner or member via the session; write:
--    nobody but service role
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Users can view meeting participants for their MTBs"
    ON public.meeting_participants;

CREATE POLICY "MTB owner and members can view participants"
    ON public.meeting_participants
    FOR SELECT
    USING (
        EXISTS (
            SELECT 1 FROM public.meeting_sessions ms
            WHERE ms.id = meeting_participants.meeting_session_id
              AND (
                    EXISTS (
                        SELECT 1 FROM public.mtbs m
                        WHERE m.id = ms.mtb_id
                          AND m.owner_id = (SELECT public.effective_owner_id())
                    )
                    OR public.is_mtb_member(ms.mtb_id)
              )
        )
    );

-- Rows are created (and now heartbeat/left) server-side: the Edge Function
-- verifies the join ticket with the service-role key. The browser's
-- last_heartbeat / left_at column grants from 20261002 and 20261128 become
-- dead letters -- no policy lets those UPDATEs through any more -- and can
-- stay granted without effect.
DROP POLICY IF EXISTS "Service can insert meeting participants"
    ON public.meeting_participants;
DROP POLICY IF EXISTS "Service can update meeting participants"
    ON public.meeting_participants;

COMMENT ON TABLE public.meeting_participants IS
    'One row per participant join, created server-side by the meeting_participant_identity Edge Function after it verifies a join ticket; the same function heartbeats and closes the row now. RLS: the MTB owner and members read their own boards, everyone else sees nothing, and no client writes (issue #92). display_name records what the participant chose to show on their tile and is NOT trusted for transcript attribution -- verified_name/verified_profession are.';

-- Replaces the 20261128 wording ("refreshed ... by the browser that owns the
-- row"), which stopped being true with this migration.
COMMENT ON COLUMN public.meeting_participants.last_heartbeat IS
    'Freshness of THIS participant, refreshed every 30 s by the meeting_participant_identity Edge Function (session_heartbeat action) on behalf of the browser that owns the row -- since issue #92 that browser cannot write the column itself. A row whose tab died stops here and ages out after the 3-minute liveness cutoff; left_at is only set by a clean leave (participant_leave) or by _expire_stale_meeting_sessions().';


-- ---------------------------------------------------------------------------
-- 5. mtb_members -- read: own rows, peer rows of my MTBs, my boards' rows;
--    write: owner only, or a server path
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Users can view all MTB members" ON public.mtb_members;

-- Three clauses, all needed:
--   own row        -- refetchMTBs' "MTBs where I am a member" list;
--   owner of board -- the member count for every owned board (owners are not
--                    stored in mtb_members, so without this an owner counts
--                    only themselves);
--   peer of board  -- the member count / membership list of a board I joined
--                    (is_mtb_member, not an inline EXISTS: self-reference).
CREATE POLICY "MTB owner and members can view membership"
    ON public.mtb_members
    FOR SELECT
    USING (
        user_id = auth.uid()
        OR EXISTS (
            SELECT 1 FROM public.mtbs m
            WHERE m.id = mtb_members.mtb_id
              AND m.owner_id = (SELECT public.effective_owner_id())
        )
        OR public.is_mtb_member(mtb_members.mtb_id)
    );

-- Self-insert is gone: joining is join_mtb_by_code(), which checks the join
-- code and refuses your own board before it writes. The owner clause keeps
-- an owner adding somebody directly working (no UI does today, but it is the
-- half of "membership changes go through the MTB owner" RLS can enforce).
DROP POLICY IF EXISTS "Users can insert MTB members" ON public.mtb_members;

CREATE POLICY "MTB owner can add members"
    ON public.mtb_members
    FOR INSERT
    WITH CHECK (
        EXISTS (
            SELECT 1 FROM public.mtbs m
            WHERE m.id = mtb_members.mtb_id
              AND m.owner_id = (SELECT public.effective_owner_id())
        )
    );

-- Self-delete is gone with it: leaving is leave_mtb() (20261210 part 1).
DROP POLICY IF EXISTS "Users can delete own membership" ON public.mtb_members;

CREATE POLICY "MTB owner can remove members"
    ON public.mtb_members
    FOR DELETE
    USING (
        EXISTS (
            SELECT 1 FROM public.mtbs m
            WHERE m.id = mtb_members.mtb_id
              AND m.owner_id = (SELECT public.effective_owner_id())
        )
    );

COMMENT ON TABLE public.mtb_members IS
    'Membership join table (UNIQUE(mtb_id, user_id)). RLS: members and the owner read a board''s membership; only the owner writes it directly -- joining and leaving go through join_mtb_by_code() and leave_mtb() (issue #92).';
