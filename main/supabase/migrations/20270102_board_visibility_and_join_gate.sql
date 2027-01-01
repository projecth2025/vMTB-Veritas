-- Boards are visible only to the people on them, and only a Google-linked
-- account can set up a profile or join a board.
--
-- 1. mtbs SELECT: the board's owner (for a Site Data Coordinator, the
--    linked clinician's boards, via effective_owner_id()) and its members
--    (is_mtb_member() is SECURITY DEFINER, so the mtb_members policies that
--    read mtbs don't recurse). Replaces the read policy carried over from
--    the initial schema. Every client read of mtbs is already scoped to
--    owned or joined boards (web CasesContext, Android src/lib/api/mtbs.ts),
--    joining goes through join_mtb_by_code(), and the Edge Functions and
--    Lambdas read mtbs with the service role. Policies on other tables only
--    look up boards the caller owns or belongs to, which stay visible.
-- 2. anon gets no privileges on mtbs: nothing signed out reads boards.
-- 3. Sign-up in both apps starts with Google, and password / WhatsApp-OTP
--    login signs in to that same account, so every real account has a
--    Google identity. Creating your profile (every case and board
--    permission builds on it through effective_owner_id()) and joining a
--    board now require one.
--
-- Rollback: ../rollbacks/20270102_board_visibility_and_join_gate_rollback.sql

-- 1 + 2 -------------------------------------------------------------------
DROP POLICY IF EXISTS "Users can view all MTBs" ON public.mtbs;
DROP POLICY IF EXISTS "MTB owner and members can view MTB" ON public.mtbs;
CREATE POLICY "MTB owner and members can view MTB" ON public.mtbs
  FOR SELECT TO authenticated
  USING (
    owner_id = (SELECT public.effective_owner_id())
    OR public.is_mtb_member(id)
  );

REVOKE ALL ON public.mtbs FROM anon;

-- 3 -----------------------------------------------------------------------
-- About the caller only, so it can't be used to look up other accounts.
CREATE OR REPLACE FUNCTION public.caller_is_google_linked()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
    SELECT EXISTS (
        SELECT 1 FROM auth.identities i
        WHERE i.user_id = auth.uid() AND i.provider = 'google'
    );
$$;

REVOKE EXECUTE ON FUNCTION public.caller_is_google_linked() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.caller_is_google_linked() TO authenticated;

DROP POLICY IF EXISTS profiles_insert_own ON public.profiles;
CREATE POLICY profiles_insert_own ON public.profiles
    FOR INSERT TO authenticated
    WITH CHECK (id = (SELECT auth.uid()) AND public.caller_is_google_linked());

-- Same as live, plus the profile + Google check.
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
    IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = auth.uid())
       OR NOT public.caller_is_google_linked() THEN
        RAISE EXCEPTION 'ACCOUNT_SETUP_INCOMPLETE' USING ERRCODE = '42501';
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

REVOKE EXECUTE ON FUNCTION public.join_mtb_by_code(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.join_mtb_by_code(text) TO authenticated;
