-- Rollback for 20270102_issue93_board_history_and_handover.sql
--
-- Restores the pre-#93 board RPC bodies, removes the private board history
-- table/triggers and the closed-board mtb_cases guard, and reinstates the
-- old 1-argument leave_mtb(uuid). Run this before the part 1 rollback: several
-- restored bodies and dropped triggers reference the deleted_at/closed_at/
-- is_co_owner columns dropped by part 1's rollback.

BEGIN;

-- 1. Board history triggers/table and closed-board guard.
DROP TRIGGER IF EXISTS trg_mtb_cases_guard_closed_board ON public.mtb_cases;
DROP FUNCTION IF EXISTS public.mtb_cases_guard_closed_board();

DROP TRIGGER IF EXISTS trg_mtb_board_history_on_mtbs ON public.mtbs;
DROP TRIGGER IF EXISTS trg_mtb_board_history_on_members ON public.mtb_members;
DROP FUNCTION IF EXISTS public.mtb_history_on_mtbs();
DROP FUNCTION IF EXISTS public.mtb_history_on_members();
DROP FUNCTION IF EXISTS public.mtb_history_request_id();
DROP FUNCTION IF EXISTS public.mtb_history_suppressed();
DROP TABLE IF EXISTS public.mtb_board_history;

-- 2. Handover helpers/RPCs added by #93.
DROP FUNCTION IF EXISTS public._handover_mtb(uuid, uuid, uuid);
DROP FUNCTION IF EXISTS public.set_mtb_co_owner(uuid, uuid, boolean);
DROP FUNCTION IF EXISTS public.leave_mtb(uuid, uuid);

-- Reinstate the pre-#93 1-argument leave_mtb (from 20261210_issue92_leave_mtb_rpc.sql).
CREATE FUNCTION public.leave_mtb(p_mtb_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '28000';
    END IF;

    DELETE FROM public.mtb_members
    WHERE mtb_id = p_mtb_id
      AND user_id = auth.uid();
END;
$$;

REVOKE EXECUTE ON FUNCTION public.leave_mtb(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.leave_mtb(uuid) TO authenticated;

-- 3. Restore replaced RPC bodies.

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

CREATE OR REPLACE FUNCTION public.create_case_with_initial_run(
    p_case_name TEXT,
    p_cancer_type TEXT,
    p_patient_name TEXT DEFAULT NULL,
    p_patient_age INTEGER DEFAULT NULL,
    p_patient_sex TEXT DEFAULT NULL,
    p_summary TEXT DEFAULT NULL,
    p_request_id TEXT DEFAULT NULL,
    p_documents JSONB DEFAULT '[]'::jsonb,
    p_questions TEXT[] DEFAULT '{}',
    p_mtb_ids UUID[] DEFAULT '{}',
    p_case_explanation TEXT DEFAULT NULL,
    p_session_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_owner UUID;
    v_case public.cases;
    v_run public.case_pipeline_runs;
    v_files TEXT[];
    v_doc JSONB;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '28000';
    END IF;
    IF p_session_id IS NULL THEN
        RAISE EXCEPTION 'SESSION_REQUIRED';
    END IF;
    IF btrim(coalesce(p_case_name, '')) = '' THEN
        RAISE EXCEPTION 'CASE_NAME_REQUIRED';
    END IF;

    SELECT * INTO v_run FROM public.case_pipeline_runs WHERE id = p_session_id;
    IF v_run.id IS NOT NULL THEN
        SELECT * INTO v_case FROM public.cases WHERE id = v_run.case_id;
        RETURN jsonb_build_object(
            'case', to_jsonb(v_case),
            'run', public._run_json(v_run, true)
        );
    END IF;

    v_owner := public.effective_owner_id();
    IF v_owner IS NULL THEN
        RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '28000';
    END IF;

    INSERT INTO public.cases (
        owner_id, case_name, patient_name, patient_age, patient_sex,
        cancer_type, summary, summary_status, request_id
    ) VALUES (
        v_owner, btrim(p_case_name), p_patient_name, p_patient_age, p_patient_sex,
        p_cancer_type, p_summary, 'processing', p_request_id
    )
    RETURNING * INTO v_case;

    FOR v_doc IN SELECT * FROM jsonb_array_elements(coalesce(p_documents, '[]'::jsonb))
    LOOP
        INSERT INTO public.case_documents (case_id, type, file_name, size, storage_path)
        VALUES (
            v_case.id,
            v_doc->>'type',
            v_doc->>'file_name',
            v_doc->>'size',
            coalesce(v_doc->>'storage_path', '')
        );
    END LOOP;

    IF cardinality(coalesce(p_questions, '{}')) > 0 THEN
        IF EXISTS (
            SELECT 1 FROM public.profiles
            WHERE id = auth.uid() AND role = 'site_data_coordinator'
        ) THEN
            RAISE EXCEPTION 'NOT_ALLOWED' USING ERRCODE = '42501';
        END IF;
        INSERT INTO public.case_questions (case_id, question_text)
        SELECT v_case.id, t.q FROM unnest(p_questions) AS t(q);
    END IF;

    IF cardinality(coalesce(p_mtb_ids, '{}')) > 0 THEN
        IF EXISTS (
            SELECT 1 FROM public.profiles
            WHERE id = auth.uid() AND role = 'mtb_expert'
        ) THEN
            RAISE EXCEPTION 'NOT_ALLOWED' USING ERRCODE = '42501';
        END IF;
        INSERT INTO public.mtb_cases (case_id, mtb_id)
        SELECT v_case.id, t.mtb_id
        FROM unnest(p_mtb_ids) AS t(mtb_id)
        WHERE EXISTS (SELECT 1 FROM public.mtbs mt WHERE mt.id = t.mtb_id);
    END IF;

    IF p_case_explanation IS NOT NULL AND btrim(p_case_explanation) <> '' THEN
        INSERT INTO public.case_additional_documents (case_id, document_title, document_data)
        VALUES (v_case.id, 'Case Explanation', p_case_explanation);
    END IF;

    SELECT coalesce(array_agg(file_name), '{}') INTO v_files
    FROM public.case_documents WHERE case_id = v_case.id AND deleted_at IS NULL;

    INSERT INTO public.case_pipeline_runs (
        id, case_id, generation, kind, status, has_uploads, upload_files,
        materialize_done, anonymize_done, summary_done, documents_added, created_by)
    VALUES (
        p_session_id, v_case.id, 1, 'initial', 'pending', cardinality(v_files) > 0, v_files,
        true, cardinality(v_files) = 0, false, cardinality(v_files), auth.uid())
    RETURNING * INTO v_run;

    UPDATE public.case_documents SET added_generation = 1 WHERE case_id = v_case.id;
    UPDATE public.cases
    SET content_generation = 1, summary_status = 'processing',
        report_status = CASE WHEN cardinality(v_files) > 0 THEN 'not_ready' ELSE 'verified' END
    WHERE id = v_case.id
    RETURNING * INTO v_case;

    RETURN jsonb_build_object(
        'case', to_jsonb(v_case),
        'run', public._run_json(v_run, false)
    );
END;
$$;

DROP FUNCTION IF EXISTS public.get_mtb_transcripts(UUID);
CREATE FUNCTION public.get_mtb_transcripts(p_mtb_id UUID)
RETURNS TABLE (
    id                      UUID,
    meeting_id              TEXT,
    mtb_id                  UUID,
    status                  TEXT,
    transcript_object_key   TEXT,
    transcript_version      INTEGER,
    mom                     JSONB,
    started_at              TIMESTAMPTZ,
    completed_at            TIMESTAMPTZ,
    error_message           TEXT,
    created_at              TIMESTAMPTZ,
    updated_at              TIMESTAMPTZ,
    session_id              UUID
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    PERFORM public._expire_stale_meeting_sessions();

    IF NOT EXISTS (
        SELECT 1 FROM public.mtbs m
        WHERE m.id = p_mtb_id AND m.owner_id = auth.uid()
    ) AND NOT EXISTS (
        SELECT 1 FROM public.mtb_members mm
        WHERE mm.mtb_id = p_mtb_id AND mm.user_id = auth.uid()
    ) THEN
        RETURN;
    END IF;

    UPDATE public.meeting_transcripts t
    SET mtb_id = p_mtb_id,
        updated_at = now()
    FROM (
        SELECT DISTINCT ON (t2.id) t2.id AS transcript_id
        FROM public.meeting_transcripts t2
        JOIN public.meeting_sessions ms
          ON ms.mtb_id = p_mtb_id
         AND t2.started_at IS NOT NULL
         AND t2.started_at >= ms.started_at - INTERVAL '5 minutes'
         AND (
                ms.ended_at IS NULL
                OR t2.started_at <= ms.ended_at + INTERVAL '60 minutes'
         )
        WHERE t2.mtb_id IS NULL
        ORDER BY t2.id, abs(EXTRACT(EPOCH FROM (ms.started_at - t2.started_at)))
    ) m
    WHERE t.id = m.transcript_id
      AND t.mtb_id IS NULL;

    RETURN QUERY
    SELECT
        t.id,
        t.meeting_id,
        t.mtb_id,
        t.status,
        t.transcript_object_key,
        t.transcript_version,
        t.mom,
        t.started_at,
        t.completed_at,
        t.error_message,
        t.created_at,
        t.updated_at,
        ms.id AS session_id
    FROM public.meeting_transcripts t
    LEFT JOIN LATERAL (
        SELECT ms2.id
        FROM public.meeting_sessions ms2
        WHERE ms2.mtb_id = p_mtb_id
          AND t.started_at IS NOT NULL
          AND t.started_at >= ms2.started_at - INTERVAL '5 minutes'
          AND (
                ms2.ended_at IS NULL
                OR t.started_at <= ms2.ended_at + INTERVAL '60 minutes'
          )
        ORDER BY abs(EXTRACT(EPOCH FROM (ms2.started_at - t.started_at)))
        LIMIT 1
    ) ms ON TRUE
    WHERE t.mtb_id = p_mtb_id
    ORDER BY t.created_at DESC;
END;
$$;

GRANT EXECUTE ON FUNCTION public.get_mtb_transcripts(UUID) TO authenticated;

CREATE OR REPLACE FUNCTION public.link_transcript_to_mtb(
    p_meeting_id TEXT,
    p_mtb_id UUID
)
RETURNS public.meeting_transcripts
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_row public.meeting_transcripts;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM public.mtbs m
        WHERE m.id = p_mtb_id AND m.owner_id = auth.uid()
    ) AND NOT EXISTS (
        SELECT 1 FROM public.mtb_members mm
        WHERE mm.mtb_id = p_mtb_id AND mm.user_id = auth.uid()
    ) THEN
        RAISE EXCEPTION 'Not a member of this MTB';
    END IF;

    IF EXISTS (
        SELECT 1 FROM public.meeting_transcripts t
        WHERE t.meeting_id = p_meeting_id
          AND t.mtb_id IS NOT NULL
          AND t.mtb_id <> p_mtb_id
    ) THEN
        RAISE EXCEPTION 'Transcript is already linked to a different MTB';
    END IF;

    UPDATE public.meeting_transcripts
    SET mtb_id = p_mtb_id,
        updated_at = now()
    WHERE meeting_id = p_meeting_id
      AND (mtb_id IS NULL OR mtb_id != p_mtb_id)
    RETURNING * INTO v_row;

    IF v_row IS NULL THEN
        SELECT * INTO v_row FROM public.meeting_transcripts WHERE meeting_id = p_meeting_id;
    END IF;

    RETURN v_row;
END;
$$;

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

    v_token := replace(gen_random_uuid()::text, '-', '')
            || replace(gen_random_uuid()::text, '-', '');

    INSERT INTO public.meeting_join_tickets (token, user_id, mtb_id, room_name)
    VALUES (v_token, v_user_id, p_mtb_id, p_room_name);

    DELETE FROM public.meeting_join_tickets
    WHERE expires_at < now() - INTERVAL '1 day';

    RETURN v_token;
END;
$$;

COMMIT;
