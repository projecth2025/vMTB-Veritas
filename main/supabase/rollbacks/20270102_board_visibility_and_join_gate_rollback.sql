-- Rollback for ../migrations/20270102_board_visibility_and_join_gate.sql
--
-- Restores the previous board read policy, anon's table privileges on mtbs,
-- the ungated profile insert policy and join_mtb_by_code(). This re-opens
-- board reads to every caller, so fix forward if at all possible.

DROP POLICY IF EXISTS "MTB owner and members can view MTB" ON public.mtbs;
DROP POLICY IF EXISTS "Users can view all MTBs" ON public.mtbs;
CREATE POLICY "Users can view all MTBs" ON public.mtbs FOR SELECT USING (true);
GRANT ALL ON public.mtbs TO anon;

DROP POLICY IF EXISTS profiles_insert_own ON public.profiles;
CREATE POLICY profiles_insert_own ON public.profiles
    FOR INSERT TO authenticated
    WITH CHECK (id = auth.uid());

CREATE OR REPLACE FUNCTION public.join_mtb_by_code(p_join_code text)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_mtb public.mtbs;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '28000';
    END IF;

    SELECT * INTO v_mtb FROM public.mtbs WHERE join_code = btrim(coalesce(p_join_code, ''));
    IF v_mtb.id IS NULL THEN
        RAISE EXCEPTION 'INVALID_JOIN_CODE';
    END IF;
    IF v_mtb.owner_id IS NOT DISTINCT FROM public.effective_owner_id() THEN
        RAISE EXCEPTION 'OWN_MTB';
    END IF;

    INSERT INTO public.mtb_members (mtb_id, user_id)
    VALUES (v_mtb.id, auth.uid())
    ON CONFLICT (mtb_id, user_id) DO NOTHING;

    RETURN v_mtb.id;
END;
$$;

DROP FUNCTION IF EXISTS public.caller_is_google_linked();
