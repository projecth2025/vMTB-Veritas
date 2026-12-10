-- Rollback for ../migrations/20261210_issue92_join_ticket_owner_gate.sql
--
-- Puts the ticket gate back on `owner_id = auth.uid()`: an SDC can then mint
-- a ticket only for a board they personally own or joined, not for one their
-- linked clinician owns. The function signature and grants are unchanged, so
-- nothing else needs restoring.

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

    -- Owner OR member. MTB owners are not stored in mtb_members (only
    -- join-code members are), so a members-only check would lock an owner out
    -- of their own board -- same gate as get_mtb_transcripts.
    IF NOT EXISTS (
        SELECT 1 FROM public.mtbs m
        WHERE m.id = p_mtb_id AND m.owner_id = v_user_id
    ) AND NOT EXISTS (
        SELECT 1 FROM public.mtb_members mm
        WHERE mm.mtb_id = p_mtb_id AND mm.user_id = v_user_id
    ) THEN
        RAISE EXCEPTION 'Not a member of this MTB';
    END IF;

    v_token := replace(gen_random_uuid()::text, '-', '')
            || replace(gen_random_uuid()::text, '-', '');

    INSERT INTO public.meeting_join_tickets (token, user_id, mtb_id, room_name)
    VALUES (v_token, v_user_id, p_mtb_id, p_room_name);

    DELETE FROM public.meeting_join_tickets
    WHERE expires_at < now() - INTERVAL '1 day';

    RETURN v_token;
END;
$$;
