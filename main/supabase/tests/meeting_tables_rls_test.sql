-- Scenario tests for 20261210_issue92_meeting_tables_rls.sql (RLS on
-- meeting_sessions, meeting_participants and mtb_members) plus the issue #92
-- server paths it leans on (join_mtb_by_code from 20261010_p1, leave_mtb
-- and the join-ticket owner gate from 20261210), run against a database
-- without leaving any trace:
-- the migrations and this block run inside one transaction, and the block
-- ends by raising TEST_RESULTS <json>, which aborts it -- seeing that ERROR
-- (with no assertion failure before it) is a PASS; any other error is a
-- failure. Every check below is an ASSERT, so a wrong answer aborts before
-- the raise.
--
-- LOCAL STACK ONLY, never `--linked`: the migrations take ACCESS EXCLUSIVE
-- locks on the three tables, and those locks are held for the whole
-- transaction even though it rolls back.
--
--   supabase start            (once)
--   { echo "BEGIN;"; \
--     cat ../migrations/20261210_issue92_leave_mtb_rpc.sql; \
--     cat ../migrations/20261210_issue92_join_ticket_owner_gate.sql; \
--     cat ../migrations/20261210_issue92_meeting_tables_rls.sql; \
--     cat meeting_tables_rls_test.sql; echo "ROLLBACK;"; } > /tmp/run.sql
--   supabase db query -f /tmp/run.sql
--
-- (Once the migrations are applied, run just "BEGIN;" + this file +
-- "ROLLBACK;")
--
-- Needs a Supabase-shaped database: `auth.uid()`, the `request.jwt.claims`
-- setting and the `anon`/`authenticated`/`service_role` roles are all used
-- below. Every row is rolled back with everything else.
--
-- The issue's "Done when" is T3/T4 (a signed-in user who isn't in an MTB
-- gets zero rows from all three tables) and T5-T11 (the flows that must keep
-- working: meetings, adding and removing members, and the service-role
-- writers behind the Edge Functions and the backends).
--
-- Shape of the fixture: one MTB owned by `owner` with a live session and two
-- participant rows; `member` holds a membership row for it; `outsider` is in
-- NO relation to it -- but is a member of a second MTB, so "sees nothing of
-- this one" is a scoping result, not "the policy returns nothing ever".
DO $test$
DECLARE
    res   jsonb := '{}'::jsonb;
    owner CONSTANT uuid    := '9edb105e-6319-4cb1-a200-ec517144716f';
    member CONSTANT uuid   := '7c1f5b6a-9d24-4e11-8f77-2b0a5c9e1d31';
    outsider CONSTANT uuid := 'b4a2e7d0-51c8-4a93-9c66-8e1f0a3b7d52';
    sdc CONSTANT uuid      := 'a5b6c7d8-e9f0-4a1b-8c2d-3e4f5a6b7c8d';
    board CONSTANT uuid    := 'c0e1d2a3-b4f5-4697-8899-aabbccddeeff';
    other_board CONSTANT uuid := 'd1f2e3a4-b5c6-4789-9012-3456789abcde';
    session CONSTANT uuid  := 'e2a3b4c5-d6f7-4890-8123-456789abcdef';
    err text := '';
    n   integer := -1;
    v_token text := '';
BEGIN
    -- ---------------------------------------------------------------------
    -- Fixture (as the table owner, so RLS does not apply to the seeding).
    -- profiles.id references auth.users(id) (profiles_id_fkey), so the auth
    -- accounts have to exist before their profile rows.
    -- ---------------------------------------------------------------------
    INSERT INTO auth.users (id) VALUES
        (owner), (member), (outsider), (sdc);

    INSERT INTO public.profiles (id, full_name) VALUES
        (owner,    'issue92-owner'),
        (member,   'issue92-member'),
        (outsider, 'issue92-outsider');
    -- effective_owner_id() reads profiles, so the owner clause in every
    -- policy below only resolves for a user who has a profile row.

    INSERT INTO public.mtbs (id, owner_id, name, join_code) VALUES
        (board,       owner, 'issue92-board', 'ISS92TST'),
        (other_board, owner, 'issue92-other', 'ISS92OTH');

    INSERT INTO public.mtb_members (mtb_id, user_id) VALUES
        (board, member),          -- member of the board under test
        (other_board, outsider);  -- member of a DIFFERENT board only

    INSERT INTO public.meeting_sessions
        (id, mtb_id, room_name, status, max_participants, started_at, last_heartbeat)
    VALUES
        (session, board, 'issue92-room', 'active', 2, now(), now());

    INSERT INTO public.meeting_participants
        (meeting_session_id, participant_id, display_name, joined_at)
    VALUES
        (session, 'jitsi-p1', 'issue92-p1', now()),
        (session, 'jitsi-p2', 'issue92-p2', now());

    -- ---------------------------------------------------------------------
    -- T1 the MTB's member reads all three tables.
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', member, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT count(*) INTO n FROM public.meeting_sessions WHERE mtb_id = board;
    RESET ROLE;
    ASSERT n = 1, format('T1 member sessions=%s, want 1', n);
    res := res || jsonb_build_object('T1_member_sessions', n);

    SET LOCAL ROLE authenticated;
    SELECT count(*) INTO n FROM public.meeting_participants WHERE meeting_session_id = session;
    RESET ROLE;
    ASSERT n = 2, format('T1 member participants=%s, want 2', n);

    SET LOCAL ROLE authenticated;
    SELECT count(*) INTO n FROM public.mtb_members WHERE mtb_id = board;
    RESET ROLE;
    ASSERT n = 1, format('T1 member sees %s membership rows, want 1', n);

    -- ---------------------------------------------------------------------
    -- T2 the MTB OWNER reads them too. Owners are never inserted into
    --    mtb_members (createMTB doesn't), so this only works because the
    --    owner clause of every new policy is owner-inclusive -- the dormant
    --    baseline policy ("Users can view meeting sessions for their MTBs",
    --    members-only) is exactly what this replaces.
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', owner, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT count(*) INTO n FROM public.meeting_sessions WHERE mtb_id = board;
    RESET ROLE;
    ASSERT n = 1, format('T2 owner sessions=%s, want 1', n);

    SET LOCAL ROLE authenticated;
    SELECT count(*) INTO n FROM public.meeting_participants WHERE meeting_session_id = session;
    RESET ROLE;
    ASSERT n = 2, format('T2 owner participants=%s, want 2', n);

    SET LOCAL ROLE authenticated;
    SELECT count(*) INTO n FROM public.mtb_members WHERE mtb_id = board;
    RESET ROLE;
    ASSERT n = 1, format('T2 owner sees %s membership rows, want 1 (the member)', n);
    res := res || jsonb_build_object('T2_owner_sessions', 1);

    -- ---------------------------------------------------------------------
    -- T3 the headline: a signed-in user who isn't in the MTB gets ZERO rows
    --    from all three tables -- even though they are a member of another
    --    MTB (their own row of that one still reads, so this is scoping).
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', outsider, 'role', 'authenticated')::text, true);

    SET LOCAL ROLE authenticated;
    SELECT count(*) INTO n FROM public.meeting_sessions WHERE mtb_id = board;
    RESET ROLE;
    ASSERT n = 0, format('T3 outsider sessions of this MTB=%s, want 0', n);

    SET LOCAL ROLE authenticated;
    SELECT count(*) INTO n FROM public.meeting_participants WHERE meeting_session_id = session;
    RESET ROLE;
    ASSERT n = 0, format('T3 outsider participants of this MTB=%s, want 0', n);

    SET LOCAL ROLE authenticated;
    SELECT count(*) INTO n FROM public.mtb_members WHERE mtb_id = board;
    RESET ROLE;
    ASSERT n = 0, format('T3 outsider membership rows of this MTB=%s, want 0', n);

    -- ... and the same through the view the meeting UIs read liveness from
    -- (security_invoker = true, so it applies these same policies).
    SET LOCAL ROLE authenticated;
    SELECT count(*) INTO n FROM public.meeting_session_status WHERE mtb_id = board;
    RESET ROLE;
    ASSERT n = 0, format('T3 outsider sees %s live sessions via the view, want 0', n);

    -- The scoping half: their own membership elsewhere still reads, so T3
    -- above is "not in THIS MTB", not "policies that never match".
    SET LOCAL ROLE authenticated;
    SELECT count(*) INTO n FROM public.mtb_members WHERE user_id = outsider;
    RESET ROLE;
    ASSERT n = 1, format('T3 outsider own membership elsewhere=%s, want 1', n);
    res := res || jsonb_build_object('T3_outsider_rows', 0);

    -- ---------------------------------------------------------------------
    -- T4 anon: no JWT at all. Either zero rows or an outright denial is
    --    acceptable -- what must never happen is a row coming back. (anon
    --    cannot EXECUTE effective_owner_id() or SELECT profiles, so the
    --    owner clause errors rather than evaluating; that is the same
    --    behaviour the `cases` policies have had since 20260927.)
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims', '{"role":"anon"}'::text, true);
    n := -1;
    err := '';
    BEGIN
        SET LOCAL ROLE anon;
        SELECT count(*) INTO n FROM public.meeting_sessions WHERE mtb_id = board;
        err := 'read';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT (err = 'read' AND n = 0) OR err LIKE '%permission denied%',
        format('T4 anon sessions: err=%s n=%s', err, n);

    n := -1;
    err := '';
    BEGIN
        SET LOCAL ROLE anon;
        SELECT count(*) INTO n FROM public.mtb_members WHERE mtb_id = board;
        err := 'read';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT (err = 'read' AND n = 0) OR err LIKE '%permission denied%',
        format('T4 anon membership: err=%s n=%s', err, n);

    -- ---------------------------------------------------------------------
    -- T5 the outsider writes: every path into these tables is closed to
    --    them. INSERT/UPDATE raise (RLS WITH CHECK / no matching policy);
    --    DELETE silently matches nothing, so that one asserts the row is
    --    still there instead.
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', outsider, 'role', 'authenticated')::text, true);

    SET LOCAL ROLE authenticated;
    BEGIN
        INSERT INTO public.mtb_members (mtb_id, user_id) VALUES (board, outsider);
        err := 'accepted';
    EXCEPTION WHEN insufficient_privilege THEN err := 'denied';
    END;
    RESET ROLE;
    ASSERT err = 'denied', format('T5 outsider membership INSERT: %s', err);
    err := '';

    SET LOCAL ROLE authenticated;
    BEGIN
        INSERT INTO public.meeting_sessions (mtb_id, room_name) VALUES (board, 'issue92-forge');
        err := 'accepted';
    EXCEPTION WHEN insufficient_privilege THEN err := 'denied';
    END;
    RESET ROLE;
    ASSERT err = 'denied', format('T5 outsider session INSERT: %s', err);
    err := '';

    -- An UPDATE with no matching policy is not an error: Postgres filters
    -- the rows out and reports 0 affected, so assert ROW_COUNT and that the
    -- row is unchanged.
    n := -1;
    SET LOCAL ROLE authenticated;
    UPDATE public.meeting_sessions SET last_heartbeat = '2000-01-01T00:00:00Z'
     WHERE id = session;
    GET DIAGNOSTICS n = ROW_COUNT;
    RESET ROLE;
    ASSERT n = 0, format('T5 outsider session heartbeat updated %s rows, want 0', n);
    ASSERT (SELECT last_heartbeat FROM public.meeting_sessions WHERE id = session) > '2000-01-02',
        'T5 outsider session heartbeat must not change last_heartbeat';

    -- The heartbeat grant from 20261128 is still in place; RLS is what now
    -- stops it. This is the write jitsi-frontend used to make directly.
    n := -1;
    SET LOCAL ROLE authenticated;
    UPDATE public.meeting_participants SET last_heartbeat = '2000-01-01T00:00:00Z'
     WHERE meeting_session_id = session;
    GET DIAGNOSTICS n = ROW_COUNT;
    RESET ROLE;
    ASSERT n = 0, format('T5 outsider participant heartbeat updated %s rows, want 0', n);
    ASSERT NOT EXISTS (
        SELECT 1 FROM public.meeting_participants
        WHERE meeting_session_id = session AND last_heartbeat = '2000-01-01T00:00:00Z'
    ), 'T5 outsider participant heartbeat must not change last_heartbeat';

    n := -1;
    SET LOCAL ROLE authenticated;
    UPDATE public.meeting_participants
       SET left_at = now(), duration_seconds = 1, left_reason = 'normal'
     WHERE meeting_session_id = session;
    GET DIAGNOSTICS n = ROW_COUNT;
    RESET ROLE;
    ASSERT n = 0, format('T5 outsider participant leave updated %s rows, want 0', n);
    ASSERT (SELECT count(*) FROM public.meeting_participants
             WHERE meeting_session_id = session AND left_at IS NOT NULL) = 0,
        'T5 outsider participant leave must not close any row';

    SET LOCAL ROLE authenticated;
    DELETE FROM public.mtb_members WHERE mtb_id = board AND user_id = member;
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_members WHERE mtb_id = board) = 1,
        'T5 outsider DELETE must remove no rows';

    -- ---------------------------------------------------------------------
    -- T6 the member's own writes: leaving is not a client-side DELETE any
    --    more (leave_mtb does it in T10), and the heartbeat/leave column
    --    grants 20261002 and 20261128 handed the browser are dead letters
    --    now that no policy lets those UPDATEs through.
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', member, 'role', 'authenticated')::text, true);

    SET LOCAL ROLE authenticated;
    BEGIN
        INSERT INTO public.mtb_members (mtb_id, user_id) VALUES (board, outsider);
        err := 'accepted';
    EXCEPTION WHEN insufficient_privilege THEN err := 'denied';
    END;
    RESET ROLE;
    ASSERT err = 'denied', format('T6 member adding somebody else: %s', err);
    err := '';

    n := -1;
    SET LOCAL ROLE authenticated;
    UPDATE public.meeting_sessions SET last_heartbeat = '2000-01-01T00:00:00Z'
     WHERE id = session;
    GET DIAGNOSTICS n = ROW_COUNT;
    RESET ROLE;
    ASSERT n = 0, format('T6 member session heartbeat updated %s rows, want 0', n);
    ASSERT (SELECT last_heartbeat FROM public.meeting_sessions WHERE id = session) > '2000-01-02',
        'T6 member session heartbeat must not change last_heartbeat';

    n := -1;
    SET LOCAL ROLE authenticated;
    UPDATE public.meeting_participants SET last_heartbeat = '2000-01-01T00:00:00Z'
     WHERE meeting_session_id = session;
    GET DIAGNOSTICS n = ROW_COUNT;
    RESET ROLE;
    ASSERT n = 0, format('T6 member participant heartbeat updated %s rows, want 0', n);
    ASSERT NOT EXISTS (
        SELECT 1 FROM public.meeting_participants
        WHERE meeting_session_id = session AND last_heartbeat = '2000-01-01T00:00:00Z'
    ), 'T6 member participant heartbeat must not change last_heartbeat';

    SET LOCAL ROLE authenticated;
    BEGIN
        INSERT INTO public.meeting_sessions (mtb_id, room_name) VALUES (board, 'issue92-forge2');
        err := 'accepted';
    EXCEPTION WHEN insufficient_privilege THEN err := 'denied';
    END;
    RESET ROLE;
    ASSERT err = 'denied', format('T6 member session INSERT: %s', err);
    err := '';

    SET LOCAL ROLE authenticated;
    DELETE FROM public.mtb_members WHERE mtb_id = board AND user_id = member;
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_members WHERE mtb_id = board) = 1,
        'T6 member self-DELETE must remove no rows (that is leave_mtb''s job)';

    -- ---------------------------------------------------------------------
    -- T7 membership changes still work -- through the MTB owner. This is the
    --    half of "goes through the MTB owner" that RLS itself enforces, and
    --    the direct-insert path CasesContext used before issue #92.
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', owner, 'role', 'authenticated')::text, true);

    SET LOCAL ROLE authenticated;
    INSERT INTO public.mtb_members (mtb_id, user_id) VALUES (board, outsider);
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_members WHERE mtb_id = board
                                     AND user_id = outsider) = 1,
        'T7 owner adding a member must succeed';

    SET LOCAL ROLE authenticated;
    DELETE FROM public.mtb_members WHERE mtb_id = board AND user_id = outsider;
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_members WHERE mtb_id = board
                                     AND user_id = outsider) = 0,
        'T7 owner removing a member must succeed';
    res := res || jsonb_build_object('T7_owner_member_writes', 'ok');

    -- ---------------------------------------------------------------------
    -- T8 the service-role writers still work: every backends/Edge Function
    --    path (meeting_participant_identity, notify_meeting, the reaper)
    --    uses the service-role key, which bypasses RLS. This is what makes
    --    "starting and joining a meeting still works" true once the policies
    --    are on. Skipped only if the local stack has no BYPASSRLS
    --    service_role, in which case nothing here could assert it anyway.
    -- ---------------------------------------------------------------------
    IF EXISTS (SELECT 1 FROM pg_roles
                WHERE rolname = 'service_role' AND rolbypassrls) THEN
        PERFORM set_config('request.jwt.claims',
                           json_build_object('sub', owner, 'role', 'service_role')::text, true);
        SET LOCAL ROLE service_role;
        INSERT INTO public.meeting_sessions (mtb_id, room_name, status, last_heartbeat)
        VALUES (board, 'issue92-service', 'active', now());
        UPDATE public.meeting_sessions SET last_heartbeat = now() WHERE id = session;
        INSERT INTO public.meeting_participants (meeting_session_id, participant_id, joined_at)
        VALUES (session, 'jitsi-service', now());
        UPDATE public.meeting_participants SET last_heartbeat = now()
         WHERE meeting_session_id = session AND participant_id = 'jitsi-service';
        RESET ROLE;
        ASSERT (SELECT count(*) FROM public.meeting_sessions
                 WHERE mtb_id = board AND room_name = 'issue92-service') = 1,
            'T8 service role must still write meeting_sessions';
        ASSERT (SELECT count(*) FROM public.meeting_participants
                 WHERE meeting_session_id = session
                   AND participant_id = 'jitsi-service') = 1,
            'T8 service role must still write meeting_participants';
        res := res || jsonb_build_object('T8_service_role', 'ok');
    END IF;

    -- ---------------------------------------------------------------------
    -- T9 joining still works, and now only through the server path:
    --    join_mtb_by_code() checks the code, refuses your own board and
    --    writes the row as SECURITY DEFINER (the browser's direct INSERT is
    --    gone -- CasesContext.joinMTB calls this now).
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', outsider, 'role', 'authenticated')::text, true);

    SET LOCAL ROLE authenticated;
    ASSERT public.join_mtb_by_code('ISS92TST') = board,
        'T9 join_mtb_by_code must return the board it joined';
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_members WHERE mtb_id = board
                                     AND user_id = outsider) = 1,
        'T9 joining by code must insert exactly one membership row';

    SET LOCAL ROLE authenticated;
    PERFORM public.join_mtb_by_code('  ISS92TST  ');  -- trimmed, and a re-join
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_members WHERE mtb_id = board
                                     AND user_id = outsider) = 1,
        'T9 joining twice must not duplicate the membership row';

    err := '';
    SET LOCAL ROLE authenticated;
    BEGIN
        PERFORM public.join_mtb_by_code('NOPE-NOPE');
        err := 'accepted';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT err LIKE '%INVALID_JOIN_CODE%', format('T9 bad join code: %s', err);

    err := '';
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', owner, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    BEGIN
        PERFORM public.join_mtb_by_code('ISS92TST');
        err := 'accepted';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT err LIKE '%OWN_MTB%', format('T9 joining your own board: %s', err);
    res := res || jsonb_build_object('T9_join_mtb_by_code', 'ok');

    -- ---------------------------------------------------------------------
    -- T10 leaving still works, and now only through the server path:
    --     leave_mtb() deletes the caller's own row and nothing else.
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', member, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    PERFORM public.leave_mtb(board);
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_members WHERE mtb_id = board
                                     AND user_id = member) = 0,
        'T10 leave_mtb must remove the caller''s own membership row';

    -- Leaving again (already gone) or a board you were never in is a no-op,
    -- not an error.
    err := '';
    SET LOCAL ROLE authenticated;
    BEGIN
        PERFORM public.leave_mtb(board);
        PERFORM public.leave_mtb('00000000-0000-4000-8000-000000000000');
        err := 'ok';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT err = 'ok', format('T10 leaving twice / an unjoined board: %s', err);

    -- One user's leave must not touch another's row: `outsider` is still a
    -- member of this board from T9.
    ASSERT (SELECT count(*) FROM public.mtb_members WHERE mtb_id = board
                                     AND user_id = outsider) = 1,
        'T10 one member''s leave must not remove anybody else''s row';

    -- No JWT -> the RPC refuses before it touches anything.
    err := '';
    PERFORM set_config('request.jwt.claims', '{"role":"authenticated"}'::text, true);
    SET LOCAL ROLE authenticated;
    BEGIN
        PERFORM public.leave_mtb(board);
        err := 'accepted';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT err LIKE '%NOT_AUTHENTICATED%', format('T10 leave without a JWT: %s', err);

    -- And anon cannot reach it at all (EXECUTE revoked from PUBLIC/anon in
    -- the 20261210 part 1 migration).
    err := '';
    PERFORM set_config('request.jwt.claims', '{"role":"anon"}'::text, true);
    SET LOCAL ROLE anon;
    BEGIN
        PERFORM public.leave_mtb(board);
        err := 'accepted';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT err LIKE '%permission denied%', format('T10 anon leave_mtb: %s', err);

    res := res || jsonb_build_object('T10_leave_mtb', 'ok');

    -- ---------------------------------------------------------------------
    -- T11 the join-ticket gate (create_meeting_join_ticket): starting a
    --     meeting still works, and since this issue the owner half reads
    --     effective_owner_id() while membership and identity stay personal.
    --     The gate is what stands between any logged-in account and a
    --     meeting on a board it has no relation to.
    -- ---------------------------------------------------------------------
    -- The SDC fixture: linked to `owner`, so effective_owner_id() = owner
    -- and the board under test is "theirs" the same way refetchMTBs lists
    -- it. Server-side writer (postgres), so the identity-column guard lets
    -- the link through; the CHECKs want role + link set together.
    INSERT INTO public.profiles (id, full_name, role, linked_clinician_id)
    VALUES (sdc, 'issue92-sdc', 'site_data_coordinator', owner);

    -- A member of the board mints (outsider joined it in T9).
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', outsider, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    v_token := public.create_meeting_join_ticket(board, 'issue92-room');
    RESET ROLE;
    ASSERT v_token IS NOT NULL AND length(v_token) = 64,
        format('T11 member mint: token=%s, want 64 hex chars', left(coalesce(v_token, ''), 20));

    -- No relation to the other board -> refused, so the gate still closes.
    -- (Use `member`, who has no row on `other_board`; `outsider` holds a
    -- membership row on it from the fixture and legitimately may mint.)
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', member, 'role', 'authenticated')::text, true);
    err := '';
    SET LOCAL ROLE authenticated;
    BEGIN
        PERFORM public.create_meeting_join_ticket(other_board, 'issue92-room');
        err := 'accepted';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT err LIKE '%Not a member of this MTB%', format('T11 minting an unrelated board: %s', err);

    -- The SDC mints for the board their linked clinician owns -- the whole
    -- point of the gate change in 20261210_issue92_join_ticket_owner_gate.
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', sdc, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    v_token := public.create_meeting_join_ticket(board, 'issue92-room');
    RESET ROLE;
    ASSERT v_token IS NOT NULL AND length(v_token) = 64,
        format('T11 SDC mint for the linked clinician''s board: token=%s',
               left(coalesce(v_token, ''), 20));

    -- ... and the ticket still records the SDC, not the clinician: only the
    -- authorization check moved, identity stays auth.uid(). (meeting_join_tickets
    -- has RLS on with no policies; read as the table owner after RESET ROLE.)
    ASSERT (SELECT user_id FROM public.meeting_join_tickets WHERE token = v_token) = sdc,
        'T11 the ticket must bind the caller, not the effective owner';

    -- Membership is personal: `member` left the board in T10, so the gate
    -- closes for them even though the owner half now exists.
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', member, 'role', 'authenticated')::text, true);
    err := '';
    SET LOCAL ROLE authenticated;
    BEGIN
        PERFORM public.create_meeting_join_ticket(board, 'issue92-room');
        err := 'accepted';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT err LIKE '%Not a member of this MTB%', format('T11 left-member mint: %s', err);

    -- No JWT -> refused before anything else.
    err := '';
    PERFORM set_config('request.jwt.claims', '{"role":"authenticated"}'::text, true);
    SET LOCAL ROLE authenticated;
    BEGIN
        PERFORM public.create_meeting_join_ticket(board, 'issue92-room');
        err := 'accepted';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT err LIKE '%Not authenticated%', format('T11 mint without a JWT: %s', err);

    -- And anon cannot reach it at all (EXECUTE revoked in 20261001).
    err := '';
    PERFORM set_config('request.jwt.claims', '{"role":"anon"}'::text, true);
    SET LOCAL ROLE anon;
    BEGIN
        PERFORM public.create_meeting_join_ticket(board, 'issue92-room');
        err := 'accepted';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT err LIKE '%permission denied%', format('T11 anon mint: %s', err);

    res := res || jsonb_build_object('T11_join_ticket_gate', 'ok');
    res := res || jsonb_build_object('passed', true);

    RAISE EXCEPTION 'TEST_RESULTS %', res;
END;
$test$;
