-- ============================================
-- Meeting Analytics Schema for VMTB
-- ============================================
-- Run this SQL in your Supabase SQL Editor
-- This creates the tables needed for meeting analytics tracking
--
-- HISTORICAL REFERENCE: the live schema and its policies are tracked in
-- main/supabase/migrations/ (tables from 20260801155807_remote_schema.sql,
-- liveness from 20261128_issue67_meeting_session_liveness.sql). Since issue
-- #92 the RLS section below is the policy set applied by
-- 20261210_issue92_meeting_tables_rls.sql -- keep the two in step if you
-- edit either. Note `mtb_members` (not created here) is in the same
-- migration.

-- ============================================
-- 1. Meeting Sessions Table
-- Stores one row per meeting session
-- ============================================
CREATE TABLE IF NOT EXISTS meeting_sessions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    mtb_id UUID NOT NULL REFERENCES mtbs(id) ON DELETE CASCADE,
    room_name TEXT NOT NULL,
    started_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    ended_at TIMESTAMPTZ,
    total_duration_seconds INTEGER,
    max_participants INTEGER DEFAULT 0,
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'ended')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Index for fast lookups by room name and status (to check for active meetings)
CREATE INDEX IF NOT EXISTS idx_meeting_sessions_room_status 
    ON meeting_sessions(room_name, status);

-- Index for MTB analytics queries
CREATE INDEX IF NOT EXISTS idx_meeting_sessions_mtb_id 
    ON meeting_sessions(mtb_id);

-- Index for date range queries
CREATE INDEX IF NOT EXISTS idx_meeting_sessions_started_at 
    ON meeting_sessions(started_at);

-- ============================================
-- 2. Meeting Participants Table
-- Stores one row per participant join event
-- (same person rejoining = new row)
-- ============================================
CREATE TABLE IF NOT EXISTS meeting_participants (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    meeting_session_id UUID NOT NULL REFERENCES meeting_sessions(id) ON DELETE CASCADE,
    participant_id TEXT NOT NULL, -- Jitsi participant ID (anonymous identifier)
    display_name TEXT, -- Display name if available
    joined_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    left_at TIMESTAMPTZ,
    duration_seconds INTEGER,
    left_reason TEXT, -- 'normal', 'tab_closed', 'disconnected', 'unknown'
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Index for session participant lookups
CREATE INDEX IF NOT EXISTS idx_meeting_participants_session_id 
    ON meeting_participants(meeting_session_id);

-- Index for finding active participants
CREATE INDEX IF NOT EXISTS idx_meeting_participants_session_left 
    ON meeting_participants(meeting_session_id, left_at);

-- ============================================
-- 3. Enable Row Level Security (RLS)
-- ============================================
ALTER TABLE meeting_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE meeting_participants ENABLE ROW LEVEL SECURITY;

-- ============================================
-- 4. RLS Policies for meeting_sessions (issue #92)
-- ============================================

-- The MTB owner (effective_owner_id(), since owners are never in
-- mtb_members) or a member may read a session. Everyone else -- anon
-- included -- matches no policy and gets zero rows.
CREATE POLICY "MTB owner and members can view sessions"
    ON meeting_sessions FOR SELECT
    USING (
        EXISTS (
            SELECT 1 FROM mtbs m
            WHERE m.id = meeting_sessions.mtb_id
              AND m.owner_id = (SELECT public.effective_owner_id())
        )
        OR public.is_mtb_member(meeting_sessions.mtb_id)
    );

-- No INSERT/UPDATE/DELETE policy: no client writes this table any more.
-- The widget used to insert and heartbeat here with the anon key; that
-- moved to the meeting_participant_identity Edge Function (service role,
-- ticket-gated) when RLS went on, so the old "Service can insert/update"
-- policies -- which were open to every anon caller, not just the service
-- role -- are gone rather than left as a hole.

-- ============================================
-- 5. RLS Policies for meeting_participants (issue #92)
-- ============================================

-- Read through the session: the same owner-or-member test, one hop up.
CREATE POLICY "MTB owner and members can view participants"
    ON meeting_participants FOR SELECT
    USING (
        EXISTS (
            SELECT 1 FROM meeting_sessions ms
            WHERE ms.id = meeting_participants.meeting_session_id
              AND (
                    EXISTS (
                        SELECT 1 FROM mtbs m
                        WHERE m.id = ms.mtb_id
                          AND m.owner_id = (SELECT public.effective_owner_id())
                    )
                    OR public.is_mtb_member(ms.mtb_id)
              )
        )
    );

-- Same as above: rows are created, heartbeated and closed server-side by
-- the Edge Function after it verifies the join ticket, so there is no
-- client INSERT/UPDATE policy. The column grants the browser used to hold
-- (left_at/duration_seconds/left_reason, then last_heartbeat) still exist
-- but match no policy, i.e. they are dead letters.

-- ============================================
-- 6. Helper Functions
-- ============================================

-- Function to update the updated_at timestamp
CREATE OR REPLACE FUNCTION update_updated_at_column()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Trigger for meeting_sessions
DROP TRIGGER IF EXISTS update_meeting_sessions_updated_at ON meeting_sessions;
CREATE TRIGGER update_meeting_sessions_updated_at
    BEFORE UPDATE ON meeting_sessions
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at_column();

-- Trigger for meeting_participants
DROP TRIGGER IF EXISTS update_meeting_participants_updated_at ON meeting_participants;
CREATE TRIGGER update_meeting_participants_updated_at
    BEFORE UPDATE ON meeting_participants
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at_column();

-- ============================================
-- 7. Analytics Views (Optional but useful)
-- ============================================

-- View for MTB meeting statistics
CREATE OR REPLACE VIEW mtb_meeting_stats AS
SELECT 
    mtb_id,
    COUNT(*) AS total_meetings,
    COUNT(CASE WHEN status = 'ended' THEN 1 END) AS completed_meetings,
    ROUND(AVG(total_duration_seconds)::numeric, 0) AS avg_duration_seconds,
    SUM(total_duration_seconds) AS total_time_seconds,
    ROUND(AVG(max_participants)::numeric, 1) AS avg_participants,
    MAX(max_participants) AS peak_participants,
    MIN(started_at) AS first_meeting_at,
    MAX(started_at) AS last_meeting_at
FROM meeting_sessions
WHERE status = 'ended'
GROUP BY mtb_id;

-- ============================================
-- 8. Sample Queries for Analytics
-- ============================================
/*
-- Get all meetings for an MTB
SELECT * FROM meeting_sessions 
WHERE mtb_id = 'your-mtb-id' 
ORDER BY started_at DESC;

-- Get meeting statistics for an MTB
SELECT * FROM mtb_meeting_stats WHERE mtb_id = 'your-mtb-id';

-- Get participant details for a specific meeting
SELECT * FROM meeting_participants 
WHERE meeting_session_id = 'your-session-id' 
ORDER BY joined_at;

-- Get total time spent in meetings across all MTBs
SELECT 
    SUM(total_duration_seconds) / 3600 AS total_hours,
    COUNT(*) AS total_meetings
FROM meeting_sessions WHERE status = 'ended';

-- Get most active MTBs by meeting count
SELECT 
    m.name AS mtb_name,
    ms.total_meetings,
    ms.avg_duration_seconds / 60 AS avg_duration_minutes,
    ms.avg_participants
FROM mtb_meeting_stats ms
JOIN mtbs m ON m.id = ms.mtb_id
ORDER BY ms.total_meetings DESC
LIMIT 10;
*/
