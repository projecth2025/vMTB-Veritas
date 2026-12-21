-- Scenario tests for 20261210_issue91_case_tables_rls.sql (RLS on cases,
-- case_documents, case_additional_documents, case_follow_ups,
-- case_treatment_plans, case_treatment_followups and opinion_answers, plus
-- the can_view_case helper, the three case_document_* SELECT policies it
-- replaces, the scoped cases_viewer_safe view, the mtb_cases INSERT/DELETE
-- checks and the scoped case_opinions/case_questions SELECT policies), run
-- against a database without leaving any trace:
-- the migration and this block run inside one transaction, and the block
-- ends by raising TEST_RESULTS <json>, which aborts it -- seeing that ERROR
-- (with no assertion failure before it) is a PASS; any other error is a
-- failure. Every check below is an ASSERT, so a wrong answer aborts before
-- the raise.
--
-- LOCAL STACK ONLY, never `--linked`: the migration takes ACCESS EXCLUSIVE
-- locks on these tables, and those locks are held for the whole transaction
-- even though it rolls back.
--
--   supabase start            (once)
--   { echo "BEGIN;"; \
--     cat ../migrations/20261210_issue91_case_tables_rls.sql; \
--     cat case_tables_rls_test.sql; echo "ROLLBACK;"; } > /tmp/run.sql
--   supabase db query -f /tmp/run.sql
--
-- (Once the migration is applied, run just "BEGIN;" + this file +
-- "ROLLBACK;". The three case_document_* tables and their RLS come from
-- issue #90's 20260914_manual_redaction_editor.sql and
-- 20261015_redaction_tables_rls_grants.sql.)
--
-- Needs a Supabase-shaped database: `auth.uid()`, the `request.jwt.claims`
-- setting and the `anon`/`authenticated`/`service_role` roles are all used
-- below. Every row is rolled back with everything else.
--
-- The issue's "Done when" is T6 (a signed-in user with no relation to a case
-- gets zero rows everywhere) plus T1/T7 (anon cannot read around it), and the
-- review fixes are T1-T6 (the helper resolves for every viewer role, not just
-- the owner), T4/T5 (cases_viewer_safe still shows owners/coordinators their
-- name), T8 (only owners/coordinators can write what the app writes
-- directly) and T10 (an outsider cannot share a case they do not own, cannot
-- remove someone else's share, and sees zero opinions/questions).
--
-- Shape of the fixture: one case owned by `owner` and shared into one MTB
-- owned by `board_owner`, with `member` in mtb_members (so the member branch
-- of can_view_case is distinct from the board-owner branch), `sdc` a
-- site_data_coordinator linked to `owner`, and `outsider` in NO relation to
-- either. Every child table has one row for the case (opinion_answers has two,
-- one hung off an opinion and one off a question), so a viewer role seeing the
-- row is a positive scoping result rather than "policy never matched".
DO $test$
DECLARE
    res    jsonb := '{}'::jsonb;
    owner       CONSTANT uuid := '9edb105e-6319-4cb1-a200-ec517144716f';
    member      CONSTANT uuid := '7c1f5b6a-9d24-4e11-8f77-2b0a5c9e1d31';
    board_owner CONSTANT uuid := 'b4a2e7d0-51c8-4a93-9c66-8e1f0a3b7d52';
    outsider    CONSTANT uuid := '0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d';
    sdc         CONSTANT uuid := 'a5b6c7d8-e9f0-4a1b-8c2d-3e4f5a6b7c8d';
    board       CONSTANT uuid := 'c0e1d2a3-b4f5-4697-8899-aabbccddeeff';
    outsider_board CONSTANT uuid := '3c4d5e6f-7a8b-4c9d-8e0f-1a2b3c4d5e6f';
    owner_board    CONSTANT uuid := '4d5e6f7a-8b9c-4d0e-9f1a-2b3c4d5e6f7a';
    cid         CONSTANT uuid := 'e2a3b4c5-d6f7-4890-8123-456789abcdef';
    member_case CONSTANT uuid := '5e6f7a8b-9c0d-4e1f-8a2b-3c4d5e6f7a8b';
    plan_id     CONSTANT uuid := 'f1e2d3c4-b5a6-4789-9012-3456789abcde';
    opinion_id  CONSTANT uuid := '1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d';
    question_id CONSTANT uuid := '2b3c4d5e-6f7a-4b8c-9d0e-1f2a3b4c5d6e';
    r     jsonb;
    b     boolean;
    n     integer := -1;
    err   text := '';
BEGIN
    -- ---------------------------------------------------------------------
    -- Fixture (as the table owner, so RLS does not apply to the seeding).
    -- The ids must exist as auth users: cases.owner_id, mtbs.owner_id,
    -- mtb_members.user_id and profiles.id all reference auth.users.
    -- ---------------------------------------------------------------------
    INSERT INTO auth.users
        (id, instance_id, aud, role, email, encrypted_password,
         email_confirmed_at, raw_app_meta_data, raw_user_meta_data,
         created_at, updated_at)
    VALUES
        (owner,       '00000000-0000-0000-0000-000000000000', 'authenticated',
         'authenticated', 'issue91-owner@example.test', '', now(), '{}'::jsonb,
         '{}'::jsonb, now(), now()),
        (member,      '00000000-0000-0000-0000-000000000000', 'authenticated',
         'authenticated', 'issue91-member@example.test', '', now(), '{}'::jsonb,
         '{}'::jsonb, now(), now()),
        (board_owner, '00000000-0000-0000-0000-000000000000', 'authenticated',
         'authenticated', 'issue91-board-owner@example.test', '', now(), '{}'::jsonb,
         '{}'::jsonb, now(), now()),
        (outsider,    '00000000-0000-0000-0000-000000000000', 'authenticated',
         'authenticated', 'issue91-outsider@example.test', '', now(), '{}'::jsonb,
         '{}'::jsonb, now(), now()),
        (sdc,         '00000000-0000-0000-0000-000000000000', 'authenticated',
         'authenticated', 'issue91-sdc@example.test', '', now(), '{}'::jsonb,
         '{}'::jsonb, now(), now())
    ON CONFLICT (id) DO NOTHING;

    -- effective_owner_id() reads profiles, so every role in the policies below
    -- only resolves for a user who has a profile row. The SDC fixture is
    -- linked to `owner`, so effective_owner_id() = owner for the SDC.
    INSERT INTO public.profiles (id, full_name) VALUES
        (owner,       'issue91-owner'),
        (member,      'issue91-member'),
        (board_owner, 'issue91-board-owner'),
        (outsider,    'issue91-outsider')
    ON CONFLICT (id) DO UPDATE SET full_name = EXCLUDED.full_name;

    INSERT INTO public.profiles (id, full_name, role, linked_clinician_id)
    VALUES (sdc, 'issue91-sdc', 'site_data_coordinator', owner)
    ON CONFLICT (id) DO UPDATE
       SET full_name = EXCLUDED.full_name,
           role = EXCLUDED.role,
           linked_clinician_id = EXCLUDED.linked_clinician_id;

    INSERT INTO public.mtbs (id, owner_id, name, join_code)
    VALUES
        (board, board_owner, 'issue91-board', 'ISS91TST'),
        (outsider_board, outsider, 'issue91-outsider-board', 'ISS91OUT'),
        (owner_board, owner, 'issue91-owner-board', 'ISS91OWN');

    INSERT INTO public.mtb_members (mtb_id, user_id)
    VALUES (board, member);          -- member of the board, not its owner

    INSERT INTO public.cases (id, owner_id, case_name, patient_name, cancer_type, request_id)
    VALUES
        (cid, owner, 'issue91-target', 'Issue91 Patient', 'Test', 'issue91-req'),
        (member_case, member, 'issue91-member-target', null, 'Test', 'issue91-member-req');

    INSERT INTO public.mtb_cases (mtb_id, case_id)
    VALUES (board, cid);

    INSERT INTO public.case_documents (case_id, file_name)
    VALUES (cid, 'issue91-doc.pdf');

    INSERT INTO public.case_additional_documents (case_id, document_title, document_data)
    VALUES (cid, 'issue91-note', 'issue91 additional data');

    INSERT INTO public.case_follow_ups (case_id, follow_up)
    VALUES (cid, 'issue91 follow-up');

    INSERT INTO public.case_treatment_plans
        (id, case_id, vmtb_discussion_date, is_treatment_implemented)
    VALUES (plan_id, cid, current_date, true);

    INSERT INTO public.case_treatment_followups
        (treatment_plan_id, followup_date, current_patient_status)
    VALUES (plan_id, current_date, 'Alive');

    INSERT INTO public.case_opinions (id, case_id, user_id, opinion_text)
    VALUES (opinion_id, cid, owner, 'issue91 opinion');

    INSERT INTO public.case_questions (id, case_id, question_text)
    VALUES (question_id, cid, 'issue91 question');

    INSERT INTO public.opinion_answers (opinion_id, answer_text)
    VALUES (opinion_id, 'issue91 answer via opinion');

    INSERT INTO public.opinion_answers (question_id, answer_text)
    VALUES (question_id, 'issue91 answer via question');

    INSERT INTO public.case_document_redactions
        (case_id, request_id, document_name, page_number, bbox, source)
    VALUES (cid, 'issue91-req', 'issue91-doc', 1,
            '{"x0":0.1,"y0":0.1,"x1":0.2,"y1":0.2}'::jsonb, 'manual');

    INSERT INTO public.case_document_versions
        (case_id, request_id, document_name, version, s3_key)
    VALUES (cid, 'issue91-req', 'issue91-doc', 1,
            'uploads/issue91-req/data/issue91-doc.pdf');

    INSERT INTO public.case_document_retention (case_id, request_id, document_name)
    VALUES (cid, 'issue91-req', 'issue91-doc');

    -- ---------------------------------------------------------------------
    -- T1 can_view_case: true for every viewer branch (owner, linked
    --    coordinator via effective_owner_id, MTB member, board owner), false
    --    for a signed-in user with no relation, and refused for anon (EXECUTE
    --    is granted to authenticated only).
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', owner, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT public.can_view_case(cid) INTO b;
    RESET ROLE;
    ASSERT b IS TRUE, format('T1 owner can_view_case=%s, want true', b);

    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', sdc, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT public.can_view_case(cid) INTO b;
    RESET ROLE;
    ASSERT b IS TRUE, format('T1 coordinator can_view_case=%s, want true', b);

    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', member, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT public.can_view_case(cid) INTO b;
    RESET ROLE;
    ASSERT b IS TRUE, format('T1 member can_view_case=%s, want true', b);

    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', board_owner, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT public.can_view_case(cid) INTO b;
    RESET ROLE;
    ASSERT b IS TRUE, format('T1 board owner can_view_case=%s, want true', b);

    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', outsider, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT public.can_view_case(cid) INTO b;
    RESET ROLE;
    ASSERT b IS FALSE, format('T1 outsider can_view_case=%s, want false', b);

    err := '';
    PERFORM set_config('request.jwt.claims', '{"role":"anon"}'::text, true);
    SET LOCAL ROLE anon;
    BEGIN
        PERFORM public.can_view_case(cid);
        err := 'accepted';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT err LIKE '%permission denied%', format('T1 anon can_view_case: %s', err);
    res := res || jsonb_build_object('T1_can_view_case', 'ok');

    -- ---------------------------------------------------------------------
    -- T2 the MTB member reads every child table (via can_view_case), not the
    --    raw cases row (no member policy: patient_name) and not the
    --    owner-only opinion_answers table. The view returns the case with
    --    patient_name masked.
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', member, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT jsonb_build_object(
        'documents', (SELECT count(*) FROM public.case_documents WHERE case_id = cid),
        'additional', (SELECT count(*) FROM public.case_additional_documents WHERE case_id = cid),
        'followups', (SELECT count(*) FROM public.case_follow_ups WHERE case_id = cid),
        'plans', (SELECT count(*) FROM public.case_treatment_plans WHERE case_id = cid),
        'tfollowups', (SELECT count(*) FROM public.case_treatment_followups tf
                         JOIN public.case_treatment_plans tp ON tp.id = tf.treatment_plan_id
                        WHERE tp.case_id = cid),
        'opinion_answers', (SELECT count(*) FROM public.opinion_answers),
        'raw_cases', (SELECT count(*) FROM public.cases WHERE id = cid),
        'view_rows', (SELECT count(*) FROM public.cases_viewer_safe WHERE id = cid),
        'view_name', (SELECT patient_name FROM public.cases_viewer_safe WHERE id = cid),
        'redactions', (SELECT count(*) FROM public.case_document_redactions WHERE case_id = cid),
        'versions', (SELECT count(*) FROM public.case_document_versions WHERE case_id = cid),
        'retention', (SELECT count(*) FROM public.case_document_retention WHERE case_id = cid)
    ) INTO r;
    RESET ROLE;
    ASSERT (r->>'documents')::int = 1, format('T2 member case_documents=%s, want 1', r->>'documents');
    ASSERT (r->>'additional')::int = 1, format('T2 member case_additional_documents=%s, want 1', r->>'additional');
    ASSERT (r->>'followups')::int = 1, format('T2 member case_follow_ups=%s, want 1', r->>'followups');
    ASSERT (r->>'plans')::int = 1, format('T2 member case_treatment_plans=%s, want 1', r->>'plans');
    ASSERT (r->>'tfollowups')::int = 1, format('T2 member case_treatment_followups=%s, want 1', r->>'tfollowups');
    ASSERT (r->>'opinion_answers')::int = 0, format('T2 member opinion_answers=%s, want 0', r->>'opinion_answers');
    ASSERT (r->>'raw_cases')::int = 0, format('T2 member raw cases=%s, want 0', r->>'raw_cases');
    ASSERT (r->>'view_rows')::int = 1, format('T2 member view rows=%s, want 1', r->>'view_rows');
    ASSERT (r->>'view_name') IS NULL, format('T2 member view patient_name=%s, want NULL', r->>'view_name');
    ASSERT (r->>'redactions')::int = 1, format('T2 member redactions=%s, want 1', r->>'redactions');
    ASSERT (r->>'versions')::int = 1, format('T2 member versions=%s, want 1', r->>'versions');
    ASSERT (r->>'retention')::int = 1, format('T2 member retention=%s, want 1', r->>'retention');
    res := res || jsonb_build_object('T2_member_reads', 'ok');

    -- ---------------------------------------------------------------------
    -- T3 the board owner (not in mtb_members) reads the same rows: the
    --    board-owner branch of can_view_case, not the membership branch.
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', board_owner, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT jsonb_build_object(
        'documents', (SELECT count(*) FROM public.case_documents WHERE case_id = cid),
        'additional', (SELECT count(*) FROM public.case_additional_documents WHERE case_id = cid),
        'followups', (SELECT count(*) FROM public.case_follow_ups WHERE case_id = cid),
        'plans', (SELECT count(*) FROM public.case_treatment_plans WHERE case_id = cid),
        'tfollowups', (SELECT count(*) FROM public.case_treatment_followups tf
                         JOIN public.case_treatment_plans tp ON tp.id = tf.treatment_plan_id
                        WHERE tp.case_id = cid),
        'opinion_answers', (SELECT count(*) FROM public.opinion_answers),
        'raw_cases', (SELECT count(*) FROM public.cases WHERE id = cid),
        'view_rows', (SELECT count(*) FROM public.cases_viewer_safe WHERE id = cid),
        'view_name', (SELECT patient_name FROM public.cases_viewer_safe WHERE id = cid),
        'redactions', (SELECT count(*) FROM public.case_document_redactions WHERE case_id = cid),
        'versions', (SELECT count(*) FROM public.case_document_versions WHERE case_id = cid),
        'retention', (SELECT count(*) FROM public.case_document_retention WHERE case_id = cid)
    ) INTO r;
    RESET ROLE;
    ASSERT (r->>'documents')::int = 1, format('T3 board owner case_documents=%s, want 1', r->>'documents');
    ASSERT (r->>'additional')::int = 1, format('T3 board owner case_additional_documents=%s, want 1', r->>'additional');
    ASSERT (r->>'followups')::int = 1, format('T3 board owner case_follow_ups=%s, want 1', r->>'followups');
    ASSERT (r->>'plans')::int = 1, format('T3 board owner case_treatment_plans=%s, want 1', r->>'plans');
    ASSERT (r->>'tfollowups')::int = 1, format('T3 board owner case_treatment_followups=%s, want 1', r->>'tfollowups');
    ASSERT (r->>'opinion_answers')::int = 0, format('T3 board owner opinion_answers=%s, want 0', r->>'opinion_answers');
    ASSERT (r->>'raw_cases')::int = 0, format('T3 board owner raw cases=%s, want 0', r->>'raw_cases');
    ASSERT (r->>'view_rows')::int = 1, format('T3 board owner view rows=%s, want 1', r->>'view_rows');
    ASSERT (r->>'view_name') IS NULL, format('T3 board owner view patient_name=%s, want NULL', r->>'view_name');
    ASSERT (r->>'redactions')::int = 1, format('T3 board owner redactions=%s, want 1', r->>'redactions');
    ASSERT (r->>'versions')::int = 1, format('T3 board owner versions=%s, want 1', r->>'versions');
    ASSERT (r->>'retention')::int = 1, format('T3 board owner retention=%s, want 1', r->>'retention');
    res := res || jsonb_build_object('T3_board_owner_reads', 'ok');

    -- ---------------------------------------------------------------------
    -- T4 the case owner reads everything, including the raw cases row and
    --    both opinion_answers rows; the view shows the patient name.
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', owner, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT jsonb_build_object(
        'documents', (SELECT count(*) FROM public.case_documents WHERE case_id = cid),
        'additional', (SELECT count(*) FROM public.case_additional_documents WHERE case_id = cid),
        'followups', (SELECT count(*) FROM public.case_follow_ups WHERE case_id = cid),
        'plans', (SELECT count(*) FROM public.case_treatment_plans WHERE case_id = cid),
        'tfollowups', (SELECT count(*) FROM public.case_treatment_followups tf
                         JOIN public.case_treatment_plans tp ON tp.id = tf.treatment_plan_id
                        WHERE tp.case_id = cid),
        'opinion_answers', (SELECT count(*) FROM public.opinion_answers),
        'raw_cases', (SELECT count(*) FROM public.cases WHERE id = cid),
        'view_rows', (SELECT count(*) FROM public.cases_viewer_safe WHERE id = cid),
        'view_name', (SELECT patient_name FROM public.cases_viewer_safe WHERE id = cid),
        'redactions', (SELECT count(*) FROM public.case_document_redactions WHERE case_id = cid),
        'versions', (SELECT count(*) FROM public.case_document_versions WHERE case_id = cid),
        'retention', (SELECT count(*) FROM public.case_document_retention WHERE case_id = cid)
    ) INTO r;
    RESET ROLE;
    ASSERT (r->>'documents')::int = 1, format('T4 owner case_documents=%s, want 1', r->>'documents');
    ASSERT (r->>'additional')::int = 1, format('T4 owner case_additional_documents=%s, want 1', r->>'additional');
    ASSERT (r->>'followups')::int = 1, format('T4 owner case_follow_ups=%s, want 1', r->>'followups');
    ASSERT (r->>'plans')::int = 1, format('T4 owner case_treatment_plans=%s, want 1', r->>'plans');
    ASSERT (r->>'tfollowups')::int = 1, format('T4 owner case_treatment_followups=%s, want 1', r->>'tfollowups');
    ASSERT (r->>'opinion_answers')::int = 2, format('T4 owner opinion_answers=%s, want 2', r->>'opinion_answers');
    ASSERT (r->>'raw_cases')::int = 1, format('T4 owner raw cases=%s, want 1', r->>'raw_cases');
    ASSERT (r->>'view_rows')::int = 1, format('T4 owner view rows=%s, want 1', r->>'view_rows');
    ASSERT r->>'view_name' = 'Issue91 Patient',
        format('T4 owner view patient_name=%s, want Issue91 Patient', r->>'view_name');
    ASSERT (r->>'redactions')::int = 1, format('T4 owner redactions=%s, want 1', r->>'redactions');
    ASSERT (r->>'versions')::int = 1, format('T4 owner versions=%s, want 1', r->>'versions');
    ASSERT (r->>'retention')::int = 1, format('T4 owner retention=%s, want 1', r->>'retention');
    res := res || jsonb_build_object('T4_owner_reads', 'ok');

    -- ---------------------------------------------------------------------
    -- T5 the linked site_data_coordinator reads everything, and the view
    --    still gives them patient_name: both owner paths use
    --    effective_owner_id(), not auth.uid().
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', sdc, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT jsonb_build_object(
        'documents', (SELECT count(*) FROM public.case_documents WHERE case_id = cid),
        'additional', (SELECT count(*) FROM public.case_additional_documents WHERE case_id = cid),
        'followups', (SELECT count(*) FROM public.case_follow_ups WHERE case_id = cid),
        'plans', (SELECT count(*) FROM public.case_treatment_plans WHERE case_id = cid),
        'tfollowups', (SELECT count(*) FROM public.case_treatment_followups tf
                         JOIN public.case_treatment_plans tp ON tp.id = tf.treatment_plan_id
                        WHERE tp.case_id = cid),
        'opinion_answers', (SELECT count(*) FROM public.opinion_answers),
        'raw_cases', (SELECT count(*) FROM public.cases WHERE id = cid),
        'view_rows', (SELECT count(*) FROM public.cases_viewer_safe WHERE id = cid),
        'view_name', (SELECT patient_name FROM public.cases_viewer_safe WHERE id = cid),
        'redactions', (SELECT count(*) FROM public.case_document_redactions WHERE case_id = cid),
        'versions', (SELECT count(*) FROM public.case_document_versions WHERE case_id = cid),
        'retention', (SELECT count(*) FROM public.case_document_retention WHERE case_id = cid)
    ) INTO r;
    RESET ROLE;
    ASSERT (r->>'documents')::int = 1, format('T5 coordinator case_documents=%s, want 1', r->>'documents');
    ASSERT (r->>'additional')::int = 1, format('T5 coordinator case_additional_documents=%s, want 1', r->>'additional');
    ASSERT (r->>'followups')::int = 1, format('T5 coordinator case_follow_ups=%s, want 1', r->>'followups');
    ASSERT (r->>'plans')::int = 1, format('T5 coordinator case_treatment_plans=%s, want 1', r->>'plans');
    ASSERT (r->>'tfollowups')::int = 1, format('T5 coordinator case_treatment_followups=%s, want 1', r->>'tfollowups');
    ASSERT (r->>'opinion_answers')::int = 2, format('T5 coordinator opinion_answers=%s, want 2', r->>'opinion_answers');
    ASSERT (r->>'raw_cases')::int = 1, format('T5 coordinator raw cases=%s, want 1', r->>'raw_cases');
    ASSERT (r->>'view_rows')::int = 1, format('T5 coordinator view rows=%s, want 1', r->>'view_rows');
    ASSERT r->>'view_name' = 'Issue91 Patient',
        format('T5 coordinator view patient_name=%s, want Issue91 Patient', r->>'view_name');
    ASSERT (r->>'redactions')::int = 1, format('T5 coordinator redactions=%s, want 1', r->>'redactions');
    ASSERT (r->>'versions')::int = 1, format('T5 coordinator versions=%s, want 1', r->>'versions');
    ASSERT (r->>'retention')::int = 1, format('T5 coordinator retention=%s, want 1', r->>'retention');
    res := res || jsonb_build_object('T5_coordinator_reads', 'ok');

    -- ---------------------------------------------------------------------
    -- T6 the headline: a signed-in user with no relation to the case gets
    --    ZERO rows from every table and the view.
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', outsider, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT jsonb_build_object(
        'documents', (SELECT count(*) FROM public.case_documents WHERE case_id = cid),
        'additional', (SELECT count(*) FROM public.case_additional_documents WHERE case_id = cid),
        'followups', (SELECT count(*) FROM public.case_follow_ups WHERE case_id = cid),
        'plans', (SELECT count(*) FROM public.case_treatment_plans WHERE case_id = cid),
        'tfollowups', (SELECT count(*) FROM public.case_treatment_followups tf
                         JOIN public.case_treatment_plans tp ON tp.id = tf.treatment_plan_id
                        WHERE tp.case_id = cid),
        'opinion_answers', (SELECT count(*) FROM public.opinion_answers),
        'raw_cases', (SELECT count(*) FROM public.cases WHERE id = cid),
        'view_rows', (SELECT count(*) FROM public.cases_viewer_safe WHERE id = cid),
        'redactions', (SELECT count(*) FROM public.case_document_redactions WHERE case_id = cid),
        'versions', (SELECT count(*) FROM public.case_document_versions WHERE case_id = cid),
        'retention', (SELECT count(*) FROM public.case_document_retention WHERE case_id = cid)
    ) INTO r;
    RESET ROLE;
    ASSERT (r->>'documents')::int = 0, format('T6 outsider case_documents=%s, want 0', r->>'documents');
    ASSERT (r->>'additional')::int = 0, format('T6 outsider case_additional_documents=%s, want 0', r->>'additional');
    ASSERT (r->>'followups')::int = 0, format('T6 outsider case_follow_ups=%s, want 0', r->>'followups');
    ASSERT (r->>'plans')::int = 0, format('T6 outsider case_treatment_plans=%s, want 0', r->>'plans');
    ASSERT (r->>'tfollowups')::int = 0, format('T6 outsider case_treatment_followups=%s, want 0', r->>'tfollowups');
    ASSERT (r->>'opinion_answers')::int = 0, format('T6 outsider opinion_answers=%s, want 0', r->>'opinion_answers');
    ASSERT (r->>'raw_cases')::int = 0, format('T6 outsider raw cases=%s, want 0', r->>'raw_cases');
    ASSERT (r->>'view_rows')::int = 0, format('T6 outsider view rows=%s, want 0', r->>'view_rows');
    ASSERT (r->>'redactions')::int = 0, format('T6 outsider redactions=%s, want 0', r->>'redactions');
    ASSERT (r->>'versions')::int = 0, format('T6 outsider versions=%s, want 0', r->>'versions');
    ASSERT (r->>'retention')::int = 0, format('T6 outsider retention=%s, want 0', r->>'retention');
    res := res || jsonb_build_object('T6_outsider_rows', 0);

    -- ---------------------------------------------------------------------
    -- T7 anon: no JWT at all. Either zero rows or an outright denial is
    --    acceptable -- what must never happen is a row coming back. The
    --    child-table policies call can_view_case() (EXECUTE revoked from anon)
    --    and the view's SELECT is revoked from anon.
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims', '{"role":"anon"}'::text, true);

    n := -1; err := '';
    SET LOCAL ROLE anon;
    BEGIN
        SELECT count(*) INTO n FROM public.case_documents WHERE case_id = cid;
        err := 'read';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT (err = 'read' AND n = 0) OR err LIKE '%permission denied%',
        format('T7 anon case_documents: err=%s n=%s', err, n);

    n := -1; err := '';
    SET LOCAL ROLE anon;
    BEGIN
        SELECT count(*) INTO n FROM public.cases WHERE id = cid;
        err := 'read';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT (err = 'read' AND n = 0) OR err LIKE '%permission denied%',
        format('T7 anon cases: err=%s n=%s', err, n);

    n := -1; err := '';
    SET LOCAL ROLE anon;
    BEGIN
        SELECT count(*) INTO n FROM public.cases_viewer_safe WHERE id = cid;
        err := 'read';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT (err = 'read' AND n = 0) OR err LIKE '%permission denied%',
        format('T7 anon cases_viewer_safe: err=%s n=%s', err, n);

    n := -1; err := '';
    SET LOCAL ROLE anon;
    BEGIN
        SELECT count(*) INTO n FROM public.opinion_answers;
        err := 'read';
    EXCEPTION WHEN OTHERS THEN err := SQLERRM;
    END;
    RESET ROLE;
    ASSERT (err = 'read' AND n = 0) OR err LIKE '%permission denied%',
        format('T7 anon opinion_answers: err=%s n=%s', err, n);
    res := res || jsonb_build_object('T7_anon_no_rows', 'ok');

    -- ---------------------------------------------------------------------
    -- T8 writes: an outsider and a member cannot create or change rows, the
    --    owner/coordinator can write the tables the app writes directly, and
    --    even the owner cannot write the RPC-only tables (no write policy).
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', outsider, 'role', 'authenticated')::text, true);

    err := '';
    SET LOCAL ROLE authenticated;
    BEGIN
        INSERT INTO public.case_documents (case_id, file_name)
        VALUES (cid, 'issue91-outsider.pdf');
        err := 'accepted';
    EXCEPTION WHEN insufficient_privilege THEN err := 'denied';
    END;
    RESET ROLE;
    ASSERT err = 'denied', format('T8 outsider case_documents INSERT: %s', err);

    err := '';
    SET LOCAL ROLE authenticated;
    BEGIN
        INSERT INTO public.case_follow_ups (case_id, follow_up)
        VALUES (cid, 'issue91-outsider-followup');
        err := 'accepted';
    EXCEPTION WHEN insufficient_privilege THEN err := 'denied';
    END;
    RESET ROLE;
    ASSERT err = 'denied', format('T8 outsider case_follow_ups INSERT: %s', err);

    err := '';
    SET LOCAL ROLE authenticated;
    BEGIN
        INSERT INTO public.opinion_answers (opinion_id, answer_text)
        VALUES (opinion_id, 'issue91-outsider-answer');
        err := 'accepted';
    EXCEPTION WHEN insufficient_privilege THEN err := 'denied';
    END;
    RESET ROLE;
    ASSERT err = 'denied', format('T8 outsider opinion_answers INSERT: %s', err);

    err := '';
    SET LOCAL ROLE authenticated;
    BEGIN
        INSERT INTO public.cases (owner_id, case_name)
        VALUES (owner, 'issue91-outsider-case');
        err := 'accepted';
    EXCEPTION WHEN insufficient_privilege THEN err := 'denied';
    END;
    RESET ROLE;
    ASSERT err = 'denied', format('T8 outsider cases INSERT (owner_id=owner): %s', err);

    SET LOCAL ROLE authenticated;
    UPDATE public.cases SET case_name = 'issue91-hacked' WHERE id = cid;
    RESET ROLE;
    ASSERT (SELECT case_name FROM public.cases WHERE id = cid) = 'issue91-target',
        'T8 outsider UPDATE of cases must change nothing';

    SET LOCAL ROLE authenticated;
    DELETE FROM public.case_documents WHERE case_id = cid;
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.case_documents WHERE case_id = cid) = 1,
        'T8 outsider DELETE of case_documents must remove no rows';

    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', member, 'role', 'authenticated')::text, true);

    err := '';
    SET LOCAL ROLE authenticated;
    BEGIN
        INSERT INTO public.case_documents (case_id, file_name)
        VALUES (cid, 'issue91-member.pdf');
        err := 'accepted';
    EXCEPTION WHEN insufficient_privilege THEN err := 'denied';
    END;
    RESET ROLE;
    ASSERT err = 'denied', format('T8 member case_documents INSERT: %s', err);

    err := '';
    SET LOCAL ROLE authenticated;
    BEGIN
        INSERT INTO public.case_follow_ups (case_id, follow_up)
        VALUES (cid, 'issue91-member-followup');
        err := 'accepted';
    EXCEPTION WHEN insufficient_privilege THEN err := 'denied';
    END;
    RESET ROLE;
    ASSERT err = 'denied', format('T8 member case_follow_ups INSERT: %s', err);

    SET LOCAL ROLE authenticated;
    UPDATE public.case_follow_ups SET follow_up = 'issue91-hacked' WHERE case_id = cid;
    RESET ROLE;
    ASSERT (SELECT follow_up FROM public.case_follow_ups WHERE case_id = cid) = 'issue91 follow-up',
        'T8 member UPDATE of case_follow_ups must change nothing';

    SET LOCAL ROLE authenticated;
    DELETE FROM public.case_documents WHERE case_id = cid;
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.case_documents WHERE case_id = cid) = 1,
        'T8 member DELETE of case_documents must remove no rows';

    -- The owner's coordinator can write what the owner writes directly.
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', sdc, 'role', 'authenticated')::text, true);

    SET LOCAL ROLE authenticated;
    INSERT INTO public.case_follow_ups (case_id, follow_up)
    VALUES (cid, 'issue91-sdc-followup');
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.case_follow_ups
             WHERE case_id = cid AND follow_up = 'issue91-sdc-followup') = 1,
        'T8 coordinator case_follow_ups INSERT must succeed';

    SET LOCAL ROLE authenticated;
    UPDATE public.cases SET case_name = 'issue91-target-sdc' WHERE id = cid;
    RESET ROLE;
    ASSERT (SELECT case_name FROM public.cases WHERE id = cid) = 'issue91-target-sdc',
        'T8 coordinator UPDATE of cases must succeed via effective_owner_id()';

    SET LOCAL ROLE authenticated;
    INSERT INTO public.case_treatment_followups
        (treatment_plan_id, followup_date, current_patient_status)
    VALUES (plan_id, current_date, 'Alive');
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.case_treatment_followups WHERE treatment_plan_id = plan_id) = 2,
        'T8 coordinator case_treatment_followups INSERT must succeed';

    SET LOCAL ROLE authenticated;
    INSERT INTO public.opinion_answers (opinion_id, answer_text)
    VALUES (opinion_id, 'issue91-sdc-answer');
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.opinion_answers
             WHERE answer_text = 'issue91-sdc-answer') = 1,
        'T8 coordinator opinion_answers INSERT must succeed';

    -- The owner can insert/delete a document (those policies exist) but
    -- cannot write case_additional_documents (RPC-only, no write policy).
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', owner, 'role', 'authenticated')::text, true);

    err := '';
    SET LOCAL ROLE authenticated;
    BEGIN
        INSERT INTO public.case_additional_documents (case_id, document_title, document_data)
        VALUES (cid, 'issue91-owner-note', 'issue91-owner-data');
        err := 'accepted';
    EXCEPTION WHEN insufficient_privilege THEN err := 'denied';
    END;
    RESET ROLE;
    ASSERT err = 'denied', format('T8 owner case_additional_documents INSERT: %s', err);

    SET LOCAL ROLE authenticated;
    INSERT INTO public.case_documents (case_id, file_name)
    VALUES (cid, 'issue91-owner-upload.pdf');
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.case_documents
             WHERE case_id = cid AND file_name = 'issue91-owner-upload.pdf') = 1,
        'T8 owner case_documents INSERT must succeed';

    SET LOCAL ROLE authenticated;
    DELETE FROM public.case_documents
     WHERE case_id = cid AND file_name = 'issue91-owner-upload.pdf';
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.case_documents
             WHERE case_id = cid AND file_name = 'issue91-owner-upload.pdf') = 0,
        'T8 owner case_documents DELETE must succeed';
    res := res || jsonb_build_object('T8_writes', 'ok');

    -- ---------------------------------------------------------------------
    -- T9 the service-role writers still work: service_role bypasses RLS, and
    --    the document Lambdas (#90) depend on that for every direct write to
    --    these tables. Skipped only if the local stack has no BYPASSRLS
    --    service_role, in which case nothing here could assert it anyway.
    -- ---------------------------------------------------------------------
    IF EXISTS (SELECT 1 FROM pg_roles
                WHERE rolname = 'service_role' AND rolbypassrls) THEN
        PERFORM set_config('request.jwt.claims',
                           json_build_object('sub', owner, 'role', 'service_role')::text, true);
        SET LOCAL ROLE service_role;
        UPDATE public.cases SET summary = 'issue91-service' WHERE id = cid;
        INSERT INTO public.case_documents (case_id, file_name)
        VALUES (cid, 'issue91-service.pdf');
        UPDATE public.case_documents SET file_name = 'issue91-service-renamed.pdf'
         WHERE case_id = cid AND file_name = 'issue91-service.pdf';
        RESET ROLE;
        ASSERT (SELECT summary FROM public.cases WHERE id = cid) = 'issue91-service',
            'T9 service role must still update cases';
        ASSERT (SELECT count(*) FROM public.case_documents
                 WHERE case_id = cid AND file_name = 'issue91-service-renamed.pdf') = 1,
            'T9 service role must still write case_documents';
        res := res || jsonb_build_object('T9_service_role', 'ok');
    END IF;

    -- ---------------------------------------------------------------------
    -- T10 mtb_cases sharing + opinions/questions scoping (second review):
    --     an outsider cannot add a case they do not own to their own board,
    --     cannot remove someone else's share, and sees 0 opinions/questions.
    --     The app's real add/remove paths still work: a member who owns the
    --     case can add it to their board, the owner and their linked
    --     coordinator can add/remove the case on the owner's board, and the
    --     board owner can remove a case from their board.
    -- ---------------------------------------------------------------------
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', outsider, 'role', 'authenticated')::text, true);

    err := '';
    SET LOCAL ROLE authenticated;
    BEGIN
        INSERT INTO public.mtb_cases (mtb_id, case_id)
        VALUES (outsider_board, cid);
        err := 'accepted';
    EXCEPTION WHEN insufficient_privilege THEN err := 'denied';
    END;
    RESET ROLE;
    ASSERT err = 'denied',
        format('T10 outsider mtb_cases INSERT of non-owned case: %s', err);
    ASSERT (SELECT count(*) FROM public.mtb_cases
             WHERE mtb_id = outsider_board AND case_id = cid) = 0,
        'T10 outsider must not add a case they do not own to their board';

    SET LOCAL ROLE authenticated;
    SELECT jsonb_build_object(
        'opinions', (SELECT count(*) FROM public.case_opinions WHERE case_id = cid),
        'questions', (SELECT count(*) FROM public.case_questions WHERE case_id = cid)
    ) INTO r;
    RESET ROLE;
    ASSERT (r->>'opinions')::int = 0,
        format('T10 outsider case_opinions=%s, want 0', r->>'opinions');
    ASSERT (r->>'questions')::int = 0,
        format('T10 outsider case_questions=%s, want 0', r->>'questions');

    SET LOCAL ROLE authenticated;
    DELETE FROM public.mtb_cases WHERE mtb_id = board AND case_id = cid;
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_cases
             WHERE mtb_id = board AND case_id = cid) = 1,
        'T10 outsider DELETE of mtb_cases must remove no rows';

    -- The owner still sees opinions/questions (scoped, not empty).
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', owner, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT jsonb_build_object(
        'opinions', (SELECT count(*) FROM public.case_opinions WHERE case_id = cid),
        'questions', (SELECT count(*) FROM public.case_questions WHERE case_id = cid)
    ) INTO r;
    RESET ROLE;
    ASSERT (r->>'opinions')::int = 1,
        format('T10 owner case_opinions=%s, want 1', r->>'opinions');
    ASSERT (r->>'questions')::int = 1,
        format('T10 owner case_questions=%s, want 1', r->>'questions');

    -- A member who owns the case can share it with the board they joined.
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', member, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    INSERT INTO public.mtb_cases (mtb_id, case_id)
    VALUES (board, member_case);
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_cases
             WHERE mtb_id = board AND case_id = member_case) = 1,
        'T10 board member who owns the case must be able to add it';

    SET LOCAL ROLE authenticated;
    DELETE FROM public.mtb_cases WHERE mtb_id = board AND case_id = member_case;
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_cases
             WHERE mtb_id = board AND case_id = member_case) = 0,
        'T10 case owner must be able to remove their case from an MTB';

    -- The owner can add/remove their case on a board they own.
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', owner, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    INSERT INTO public.mtb_cases (mtb_id, case_id)
    VALUES (owner_board, cid);
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_cases
             WHERE mtb_id = owner_board AND case_id = cid) = 1,
        'T10 owner must be able to add their case to their board';

    SET LOCAL ROLE authenticated;
    DELETE FROM public.mtb_cases WHERE mtb_id = owner_board AND case_id = cid;
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_cases
             WHERE mtb_id = owner_board AND case_id = cid) = 0,
        'T10 owner must be able to remove their case from their board';

    -- A linked SDC acts for the clinician on both sides: case owner and
    -- board owner via effective_owner_id().
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', sdc, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    INSERT INTO public.mtb_cases (mtb_id, case_id)
    VALUES (owner_board, cid);
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_cases
             WHERE mtb_id = owner_board AND case_id = cid) = 1,
        'T10 linked coordinator must be able to add the case to the clinician''s board';

    SET LOCAL ROLE authenticated;
    DELETE FROM public.mtb_cases WHERE mtb_id = owner_board AND case_id = cid;
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_cases
             WHERE mtb_id = owner_board AND case_id = cid) = 0,
        'T10 linked coordinator must be able to remove the case from the clinician''s board';

    -- The board owner can remove a case they do not own from their board.
    PERFORM set_config('request.jwt.claims',
                       json_build_object('sub', board_owner, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    DELETE FROM public.mtb_cases WHERE mtb_id = board AND case_id = cid;
    RESET ROLE;
    ASSERT (SELECT count(*) FROM public.mtb_cases
             WHERE mtb_id = board AND case_id = cid) = 0,
        'T10 MTB owner must be able to remove a case from their board';
    res := res || jsonb_build_object('T10_sharing_and_opinions', 'ok');

    res := res || jsonb_build_object('passed', true);
    RAISE EXCEPTION 'TEST_RESULTS %', res;
END;
$test$;
