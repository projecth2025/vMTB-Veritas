-- Issue #92, part 1: leave_mtb() -- the server path for leaving an MTB.
--
-- #92 closes every client write on `mtb_members`: membership changes go
-- through the MTB owner (RLS) or a server path (SECURITY DEFINER RPC) only.
-- `join_mtb_by_code()` has been the server path for *joining* since
-- 20261010_p1_rpc_and_view_hardening.sql; this is its counterpart for
-- *leaving*, so CasesContext.leaveMTB stops deleting the row itself the
-- moment the RLS half lands.
--
-- ADDITIVE and safe to apply at any time: nothing reads it until the
-- frontend that calls it is deployed, and it changes no policy. The policy
-- half is 20261210_issue92_meeting_tables_rls.sql, which must be applied
-- LAST (see its header for the deploy order).

CREATE OR REPLACE FUNCTION public.leave_mtb(p_mtb_id UUID)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '28000';
    END IF;

    -- Membership rows are personal: only the caller's own row goes.
    -- Removing somebody else's is the MTB owner's call, through the DELETE
    -- policy the RLS migration leaves behind.
    DELETE FROM public.mtb_members
    WHERE mtb_id = p_mtb_id
      AND user_id = auth.uid();

    -- Leaving a board you were never in is a no-op, matching
    -- join_mtb_by_code's "joining twice is not an error".
END;
$$;

COMMENT ON FUNCTION public.leave_mtb(UUID) IS
    'Removes the caller from an MTB. Server path for CasesContext.leaveMTB, the counterpart of join_mtb_by_code(); the mtb_members DELETE policy only lets the MTB owner remove other people.';

-- Postgres grants EXECUTE to PUBLIC by default, which makes the function
-- reachable by the anon key via /rest/v1/rpc/. The auth.uid() guard above
-- makes an anonymous call fail safely, but it should not reach the body.
REVOKE EXECUTE ON FUNCTION public.leave_mtb(UUID) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.leave_mtb(UUID) TO authenticated;
