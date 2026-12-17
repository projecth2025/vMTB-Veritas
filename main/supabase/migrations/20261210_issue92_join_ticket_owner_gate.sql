-- Issue #92: create_meeting_join_ticket's owner gate reads the effective
-- owner, not auth.uid().
--
-- The gate was written as `owner_id = auth.uid()` in 20261001. Every owner
-- check added since 2026-09-27 compares against effective_owner_id() instead,
-- because an SDC's boards are owned by their linked clinician: refetchMTBs
-- lists them under the SDC, the mtbs RLS policies let the SDC read and rename
-- them, and the meeting modal on one of those boards calls this function to
-- mint the ticket. With auth.uid() the SDC failed the owner clause and could
-- only mint while personally a join-code member of the board -- so starting a
-- meeting from their own board list could fail with "Not a member of this
-- MTB".
--
-- Only the authorization check moves. The member clause stays on auth.uid()
-- and so does the ticket's user_id: membership and identity are personal (see
-- docs/CASE_AND_MTB_WORKFLOW.md), so an SDC's ticket still records the SDC,
-- not the clinician.
--
-- ADDITIVE (CREATE OR REPLACE, same signature, same grants) and safe at any
-- point in the issue #92 deploy order.
--
-- Rollback: ../rollbacks/20261210_issue92_join_ticket_owner_gate_rollback.sql

CREATE OR REPLACE FUNCTION public.create_meeting_join_ticket(
    p_mtb_id    UUID,
    p_room_name TEXT
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_user_id UUID := auth.uid();
    v_token   TEXT;
BEGIN
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;

    -- Owner OR member. The owner half compares against the effective owner,
    -- same as every owner check since 20260927 (an SDC acts as their linked
    -- clinician on these boards). The member half stays personal: a
    -- membership row is recorded for auth.uid(), never for the effective
    -- owner. Owners are not stored in mtb_members (only join-code members
    -- are), so a members-only check would lock an owner out of their own
    -- board -- same gate as get_mtb_transcripts.
    IF NOT EXISTS (
        SELECT 1 FROM public.mtbs m
        WHERE m.id = p_mtb_id
          AND m.owner_id = (SELECT public.effective_owner_id())
    ) AND NOT EXISTS (
        SELECT 1 FROM public.mtb_members mm
        WHERE mm.mtb_id = p_mtb_id AND mm.user_id = v_user_id
    ) THEN
        RAISE EXCEPTION 'Not a member of this MTB';
    END IF;

    -- 64 hex chars / 256 bits from two gen_random_uuid() calls, which is
    -- built in on PG13+. Avoids depending on pgcrypto's gen_random_bytes
    -- being present in the search_path on this project.
    v_token := replace(gen_random_uuid()::text, '-', '')
            || replace(gen_random_uuid()::text, '-', '');

    INSERT INTO public.meeting_join_tickets (token, user_id, mtb_id, room_name)
    VALUES (v_token, v_user_id, p_mtb_id, p_room_name);

    -- Opportunistic cleanup; tickets are worthless once expired.
    DELETE FROM public.meeting_join_tickets
    WHERE expires_at < now() - INTERVAL '1 day';

    RETURN v_token;
END;
$$;

-- Restated from 20261001/20261003 (CREATE OR REPLACE keeps the existing
-- ACLs; re-issuing keeps the privilege picture readable in one place).
REVOKE EXECUTE ON FUNCTION public.create_meeting_join_ticket(UUID, TEXT) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.create_meeting_join_ticket(UUID, TEXT) TO authenticated;
