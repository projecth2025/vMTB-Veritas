-- Issue #93, part 2: board co-owners, ownership handover and closed boards.
--
-- Rules implemented here:
--   * Owner can grant/revoke co-owner on any active member. Co-owner has no
--     extra powers; it only orders handover.
--   * Owner can leave a board; account deletion uses the same handover:
--       1. one eligible co-owner -> that co-owner automatically
--       2. several co-owners -> chosen co-owner, else earliest-joined
--       3. no co-owners -> chosen active member, else earliest-joined
--          Clinician member
--       4. none of the above -> board closed (owner_id NULL, closed_at set)
--     Pending-deleted / erased / plain frozen / missing accounts are not
--     eligible.
--   * Closed boards are read-only: no member/case/meeting/opinion/board
--     changes, but members can still read the board and its history.
--   * mtb_board_history records owner/member/co-owner events (private; read
--     by service role / legal snapshot only). Rows created by a deletion are
--     tagged with the deletion request id so restore can remove them.
--
-- Paired rollback: ../rollbacks/20270102_issue93_board_history_and_handover_rollback.sql

-- ---------------------------------------------------------------------------
-- 1. Board history table (private: RLS on, no client policies)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.mtb_board_history (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    mtb_id uuid NOT NULL REFERENCES public.mtbs(id) ON DELETE CASCADE,
    user_id uuid REFERENCES public.profiles(id) ON DELETE NO ACTION,
    event text NOT NULL CHECK (event IN (
        'owner_added', 'owner_removed', 'board_closed', 'board_reopened',
        'member_joined', 'member_left', 'co_owner_granted', 'co_owner_revoked'
    )),
    actor_user_id uuid,
    occurred_at timestamptz NOT NULL DEFAULT now(),
    request_id uuid,
    details jsonb NOT NULL DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_mtb_board_history_mtb
  ON public.mtb_board_history (mtb_id, occurred_at);
CREATE INDEX IF NOT EXISTS idx_mtb_board_history_user
  ON public.mtb_board_history (user_id, occurred_at);
CREATE INDEX IF NOT EXISTS idx_mtb_board_history_request
  ON public.mtb_board_history (request_id) WHERE request_id IS NOT NULL;

ALTER TABLE public.mtb_board_history ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.mtb_board_history FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.mtb_board_history TO service_role;

COMMENT ON TABLE public.mtb_board_history IS
    'Private append-only board ownership/membership event log used for legal records. RLS on with no client policies; service_role/RPCs only.';

-- Trigger helpers (SECURITY DEFINER so the trigger can write the private log
-- while the outer statement runs as an authenticated client).
CREATE OR REPLACE FUNCTION public.mtb_history_request_id()
RETURNS uuid
LANGUAGE sql
STABLE
SET search_path = public
AS $$
    SELECT nullif(current_setting('app.account_deletion_request_id', true), '')::uuid;
$$;

CREATE OR REPLACE FUNCTION public.mtb_history_suppressed()
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = public
AS $$
    SELECT coalesce(current_setting('app.suppress_board_history', true), '') = 'on';
$$;

CREATE OR REPLACE FUNCTION public.mtb_history_on_mtbs()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_req uuid := public.mtb_history_request_id();
    v_actor uuid := auth.uid();
BEGIN
    IF public.mtb_history_suppressed() THEN
        RETURN COALESCE(NEW, OLD);
    END IF;

    IF TG_OP = 'INSERT' THEN
        IF NEW.owner_id IS NOT NULL THEN
            INSERT INTO public.mtb_board_history
                (mtb_id, user_id, event, actor_user_id, occurred_at, request_id)
            VALUES
                (NEW.id, NEW.owner_id, 'owner_added', coalesce(v_actor, NEW.owner_id),
                 coalesce(NEW.created_at, now()), v_req);
        END IF;
        RETURN NEW;
    END IF;

    IF TG_OP = 'UPDATE' THEN
        IF NEW.owner_id IS DISTINCT FROM OLD.owner_id THEN
            IF OLD.owner_id IS NOT NULL THEN
                INSERT INTO public.mtb_board_history
                    (mtb_id, user_id, event, actor_user_id, occurred_at, request_id)
                VALUES (NEW.id, OLD.owner_id, 'owner_removed', v_actor, now(), v_req);
            END IF;
            IF NEW.owner_id IS NOT NULL THEN
                INSERT INTO public.mtb_board_history
                    (mtb_id, user_id, event, actor_user_id, occurred_at, request_id)
                VALUES (NEW.id, NEW.owner_id, 'owner_added', v_actor, now(), v_req);
            END IF;
        END IF;

        IF OLD.closed_at IS NULL AND NEW.closed_at IS NOT NULL THEN
            INSERT INTO public.mtb_board_history
                (mtb_id, user_id, event, actor_user_id, occurred_at, request_id)
            VALUES (NEW.id, OLD.owner_id, 'board_closed', v_actor, now(), v_req);
        ELSIF OLD.closed_at IS NOT NULL AND NEW.closed_at IS NULL THEN
            INSERT INTO public.mtb_board_history
                (mtb_id, user_id, event, actor_user_id, occurred_at, request_id)
            VALUES (NEW.id, NEW.owner_id, 'board_reopened', v_actor, now(), v_req);
        END IF;
        RETURN NEW;
    END IF;

    RETURN COALESCE(NEW, OLD);
END;
$$;

CREATE OR REPLACE FUNCTION public.mtb_history_on_members()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_req uuid := public.mtb_history_request_id();
    v_actor uuid := auth.uid();
BEGIN
    IF public.mtb_history_suppressed() THEN
        RETURN COALESCE(NEW, OLD);
    END IF;

    IF TG_OP = 'INSERT' THEN
        INSERT INTO public.mtb_board_history
            (mtb_id, user_id, event, actor_user_id, occurred_at, request_id)
        VALUES (NEW.mtb_id, NEW.user_id, 'member_joined', coalesce(v_actor, NEW.user_id),
                coalesce(NEW.joined_at, now()), v_req);
        IF NEW.is_co_owner THEN
            INSERT INTO public.mtb_board_history
                (mtb_id, user_id, event, actor_user_id, occurred_at, request_id)
            VALUES (NEW.mtb_id, NEW.user_id, 'co_owner_granted', coalesce(v_actor, NEW.user_id), now(), v_req);
        END IF;
        RETURN NEW;
    END IF;

    IF TG_OP = 'UPDATE' THEN
        IF OLD.is_co_owner IS DISTINCT FROM NEW.is_co_owner THEN
            INSERT INTO public.mtb_board_history
                (mtb_id, user_id, event, actor_user_id, occurred_at, request_id)
            VALUES (NEW.mtb_id, NEW.user_id,
                    CASE WHEN NEW.is_co_owner THEN 'co_owner_granted' ELSE 'co_owner_revoked' END,
                    v_actor, now(), v_req);
        END IF;
        IF OLD.mtb_id IS DISTINCT FROM NEW.mtb_id OR OLD.user_id IS DISTINCT FROM NEW.user_id THEN
            INSERT INTO public.mtb_board_history
                (mtb_id, user_id, event, actor_user_id, occurred_at, request_id)
            VALUES (OLD.mtb_id, OLD.user_id, 'member_left', v_actor, now(), v_req);
            IF OLD.is_co_owner THEN
                INSERT INTO public.mtb_board_history
                    (mtb_id, user_id, event, actor_user_id, occurred_at, request_id)
                VALUES (OLD.mtb_id, OLD.user_id, 'co_owner_revoked', v_actor, now(), v_req);
            END IF;
            INSERT INTO public.mtb_board_history
                (mtb_id, user_id, event, actor_user_id, occurred_at, request_id)
            VALUES (NEW.mtb_id, NEW.user_id, 'member_joined', v_actor, now(), v_req);
            IF NEW.is_co_owner THEN
                INSERT INTO public.mtb_board_history
                    (mtb_id, user_id, event, actor_user_id, occurred_at, request_id)
                VALUES (NEW.mtb_id, NEW.user_id, 'co_owner_granted', v_actor, now(), v_req);
            END IF;
        END IF;
        RETURN NEW;
    END IF;

    IF TG_OP = 'DELETE' THEN
        INSERT INTO public.mtb_board_history
            (mtb_id, user_id, event, actor_user_id, occurred_at, request_id)
        VALUES (OLD.mtb_id, OLD.user_id, 'member_left', v_actor, now(), v_req);
        IF OLD.is_co_owner THEN
            INSERT INTO public.mtb_board_history
                (mtb_id, user_id, event, actor_user_id, occurred_at, request_id)
            VALUES (OLD.mtb_id, OLD.user_id, 'co_owner_revoked', v_actor, now(), v_req);
        END IF;
        RETURN OLD;
    END IF;

    RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_mtb_board_history_on_mtbs ON public.mtbs;
CREATE TRIGGER trg_mtb_board_history_on_mtbs
    AFTER INSERT OR UPDATE OF owner_id, closed_at ON public.mtbs
    FOR EACH ROW EXECUTE FUNCTION public.mtb_history_on_mtbs();

DROP TRIGGER IF EXISTS trg_mtb_board_history_on_members ON public.mtb_members;
CREATE TRIGGER trg_mtb_board_history_on_members
    AFTER INSERT OR UPDATE OR DELETE ON public.mtb_members
    FOR EACH ROW EXECUTE FUNCTION public.mtb_history_on_members();

-- Seed history from the boards/memberships that already exist.
INSERT INTO public.mtb_board_history (mtb_id, user_id, event, actor_user_id, occurred_at, details)
SELECT m.id, m.owner_id, 'owner_added', m.owner_id, coalesce(m.created_at, now()),
       jsonb_build_object('seeded', true)
FROM public.mtbs m
WHERE m.owner_id IS NOT NULL;

INSERT INTO public.mtb_board_history (mtb_id, user_id, event, actor_user_id, occurred_at, details)
SELECT mm.mtb_id, mm.user_id, 'member_joined', mm.user_id, coalesce(mm.joined_at, now()),
       jsonb_build_object('seeded', true)
FROM public.mtb_members mm;

-- ---------------------------------------------------------------------------
-- 2. Closed-board guards for mtb_cases (SECURITY DEFINER RPCs included)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mtb_cases_guard_closed_board()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
    IF coalesce(current_setting('app.account_deletion', true), '') = 'on' THEN
        RETURN COALESCE(NEW, OLD);
    END IF;
    IF EXISTS (
        SELECT 1 FROM public.mtbs m
        WHERE m.id = CASE WHEN TG_OP = 'DELETE' THEN OLD.mtb_id ELSE NEW.mtb_id END
          AND m.closed_at IS NOT NULL
    ) THEN
        RAISE EXCEPTION 'BOARD_CLOSED' USING ERRCODE = '55000';
    END IF;
    RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_mtb_cases_guard_closed_board ON public.mtb_cases;
CREATE TRIGGER trg_mtb_cases_guard_closed_board
    BEFORE INSERT OR DELETE ON public.mtb_cases
    FOR EACH ROW EXECUTE FUNCTION public.mtb_cases_guard_closed_board();

-- ---------------------------------------------------------------------------
-- 3. Handover core and owner/member RPCs
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._handover_mtb(
    p_mtb_id uuid,
    p_old_owner uuid,
    p_successor_user_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_mtb public.mtbs;
    v_coowners uuid[];
    v_coowner_count integer;
    v_successor uuid;
    v_member public.mtb_members;
BEGIN
    SELECT * INTO v_mtb FROM public.mtbs WHERE id = p_mtb_id FOR UPDATE;
    IF v_mtb.id IS NULL THEN
        RAISE EXCEPTION 'BOARD_NOT_FOUND';
    END IF;
    IF v_mtb.owner_id IS DISTINCT FROM p_old_owner THEN
        RAISE EXCEPTION 'NOT_OWNER' USING ERRCODE = '42501';
    END IF;
    IF v_mtb.closed_at IS NOT NULL THEN
        RETURN jsonb_build_object('outcome', 'already_closed', 'successor_user_id', NULL);
    END IF;

    -- Eligible co-owners: active accounts with a current membership row.
    SELECT coalesce(array_agg(mm.user_id ORDER BY mm.joined_at, mm.user_id), '{}'::uuid[]),
           count(*)
      INTO v_coowners, v_coowner_count
    FROM public.mtb_members mm
    WHERE mm.mtb_id = p_mtb_id
      AND mm.is_co_owner
      AND public.is_account_active(mm.user_id);

    IF v_coowner_count = 1 THEN
        IF p_successor_user_id IS NOT NULL AND p_successor_user_id <> v_coowners[1] THEN
            RAISE EXCEPTION 'INVALID_SUCCESSOR';
        END IF;
        v_successor := v_coowners[1];
    ELSIF v_coowner_count > 1 THEN
        IF p_successor_user_id IS NULL THEN
            v_successor := v_coowners[1];
        ELSIF p_successor_user_id = ANY (v_coowners) THEN
            v_successor := p_successor_user_id;
        ELSE
            RAISE EXCEPTION 'INVALID_SUCCESSOR';
        END IF;
    ELSE
        IF p_successor_user_id IS NOT NULL THEN
            SELECT * INTO v_member
            FROM public.mtb_members
            WHERE mtb_id = p_mtb_id AND user_id = p_successor_user_id
            FOR UPDATE;
            IF v_member.id IS NULL OR NOT public.is_account_active(p_successor_user_id) THEN
                RAISE EXCEPTION 'INVALID_SUCCESSOR';
            END IF;
            v_successor := p_successor_user_id;
        ELSE
            -- No co-owner chosen: earliest-joined active Clinician member.
            SELECT mm.user_id INTO v_successor
            FROM public.mtb_members mm
            JOIN public.profiles p ON p.id = mm.user_id
            WHERE mm.mtb_id = p_mtb_id
              AND p.role = 'clinician'
              AND p.deleted_at IS NULL
              AND p.erased_at IS NULL
              AND public.is_account_active(mm.user_id)
            ORDER BY mm.joined_at ASC, mm.user_id ASC
            LIMIT 1;
        END IF;
    END IF;

    IF v_successor IS NULL THEN
        -- Close the board: kept with its members, no owner, read-only.
        UPDATE public.mtbs
        SET owner_id = NULL, closed_at = now()
        WHERE id = p_mtb_id;
        RETURN jsonb_build_object('outcome', 'closed', 'successor_user_id', NULL);
    END IF;

    SELECT * INTO v_member
    FROM public.mtb_members
    WHERE mtb_id = p_mtb_id AND user_id = v_successor
    FOR UPDATE;

    IF v_member.id IS NOT NULL THEN
        DELETE FROM public.mtb_members
        WHERE mtb_id = p_mtb_id AND user_id = v_successor;
    END IF;

    -- Owners are never stored in mtb_members.
    DELETE FROM public.mtb_members
    WHERE mtb_id = p_mtb_id AND user_id = p_old_owner;

    UPDATE public.mtbs
    SET owner_id = v_successor, closed_at = NULL
    WHERE id = p_mtb_id;

    RETURN jsonb_build_object(
        'outcome', 'handover',
        'successor_user_id', v_successor,
        'successor_joined_at', v_member.joined_at,
        'successor_was_co_owner', coalesce(v_member.is_co_owner, false)
    );
END;
$$;

REVOKE ALL ON FUNCTION public._handover_mtb(uuid, uuid, uuid) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.set_mtb_co_owner(
    p_mtb_id uuid,
    p_user_id uuid,
    p_is_co_owner boolean
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_mtb public.mtbs;
    v_count integer;
BEGIN
    IF auth.uid() IS NULL OR NOT public.is_account_active() THEN
        RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '28000';
    END IF;
    SELECT * INTO v_mtb FROM public.mtbs WHERE id = p_mtb_id FOR UPDATE;
    IF v_mtb.id IS NULL THEN
        RAISE EXCEPTION 'BOARD_NOT_FOUND';
    END IF;
    IF v_mtb.closed_at IS NOT NULL THEN
        RAISE EXCEPTION 'BOARD_CLOSED' USING ERRCODE = '55000';
    END IF;
    IF v_mtb.owner_id IS DISTINCT FROM public.effective_owner_id() THEN
        RAISE EXCEPTION 'NOT_OWNER' USING ERRCODE = '42501';
    END IF;
    IF p_user_id = v_mtb.owner_id THEN
        RAISE EXCEPTION 'INVALID_MEMBER';
    END IF;
    IF p_is_co_owner AND NOT public.is_account_active(p_user_id) THEN
        RAISE EXCEPTION 'INVALID_MEMBER';
    END IF;

    UPDATE public.mtb_members
    SET is_co_owner = coalesce(p_is_co_owner, false)
    WHERE mtb_id = p_mtb_id AND user_id = p_user_id;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count = 0 THEN
        RAISE EXCEPTION 'INVALID_MEMBER';
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.set_mtb_co_owner(uuid, uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_mtb_co_owner(uuid, uuid, boolean) TO authenticated;

-- Replace the old 1-arg leave_mtb with the handover-aware version.
DROP FUNCTION IF EXISTS public.leave_mtb(uuid);
CREATE FUNCTION public.leave_mtb(p_mtb_id uuid, p_successor_user_id uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_mtb public.mtbs;
    v_is_member boolean;
BEGIN
    IF auth.uid() IS NULL OR NOT public.is_account_active() THEN
        RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '28000';
    END IF;

    SELECT * INTO v_mtb FROM public.mtbs WHERE id = p_mtb_id FOR UPDATE;
    IF v_mtb.id IS NULL THEN
        RETURN jsonb_build_object('ok', true, 'role', 'none', 'outcome', 'not_found');
    END IF;

    IF v_mtb.closed_at IS NOT NULL THEN
        RAISE EXCEPTION 'BOARD_CLOSED' USING ERRCODE = '55000';
    END IF;

    IF v_mtb.owner_id IS NOT NULL
       AND v_mtb.owner_id = public.effective_owner_id() THEN
        RETURN public._handover_mtb(p_mtb_id, v_mtb.owner_id, p_successor_user_id);
    END IF;

    DELETE FROM public.mtb_members
    WHERE mtb_id = p_mtb_id AND user_id = auth.uid();
    GET DIAGNOSTICS v_is_member = ROW_COUNT;
    -- Leaving a board you were never in is a no-op.
    RETURN jsonb_build_object(
        'ok', true,
        'role', CASE WHEN v_is_member THEN 'member' ELSE 'none' END,
        'outcome', CASE WHEN v_is_member THEN 'left' ELSE 'not_member' END
    );
END;
$$;

COMMENT ON FUNCTION public.leave_mtb(uuid, uuid) IS
    'Leaves an MTB. For an owner this runs the #93 handover rules (optional chosen successor); for a member it removes their own membership row. Closed boards refuse changes.';

REVOKE ALL ON FUNCTION public.leave_mtb(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.leave_mtb(uuid, uuid) TO authenticated;

-- join_mtb_by_code: refuse closed boards and inactive callers.
CREATE OR REPLACE FUNCTION public.join_mtb_by_code(p_join_code text)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_mtb public.mtbs;
BEGIN
    IF auth.uid() IS NULL OR NOT public.is_account_active() THEN
        RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '28000';
    END IF;

    SELECT * INTO v_mtb FROM public.mtbs WHERE join_code = btrim(coalesce(p_join_code, ''));
    IF v_mtb.id IS NULL THEN
        RAISE EXCEPTION 'INVALID_JOIN_CODE';
    END IF;
    IF v_mtb.closed_at IS NOT NULL OR v_mtb.owner_id IS NULL THEN
        RAISE EXCEPTION 'BOARD_CLOSED' USING ERRCODE = '55000';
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

-- create_case_with_initial_run: only open boards the caller owns/joined.
CREATE OR REPLACE FUNCTION public.create_case_with_initial_run(
    p_case_name text,
    p_cancer_type text,
    p_patient_name text DEFAULT NULL::text,
    p_patient_age integer DEFAULT NULL::integer,
    p_patient_sex text DEFAULT NULL::text,
    p_summary text DEFAULT NULL::text,
    p_request_id text DEFAULT NULL::text,
    p_documents jsonb DEFAULT '[]'::jsonb,
    p_questions text[] DEFAULT '{}'::text[],
    p_mtb_ids uuid[] DEFAULT '{}'::uuid[],
    p_case_explanation text DEFAULT NULL::text,
    p_session_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
    v_owner UUID;
    v_case public.cases;
    v_run public.case_pipeline_runs;
    v_files TEXT[];
    v_doc JSONB;
    v_bad uuid;
BEGIN
    IF auth.uid() IS NULL OR NOT public.is_account_active() THEN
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

    IF cardinality(coalesce(p_mtb_ids, '{}')) > 0 THEN
        IF EXISTS (
            SELECT 1 FROM public.profiles
            WHERE id = auth.uid() AND role = 'mtb_expert'
        ) THEN
            RAISE EXCEPTION 'NOT_ALLOWED' USING ERRCODE = '42501';
        END IF;
        SELECT ids.mtb_id INTO v_bad
        FROM unnest(p_mtb_ids) AS ids(mtb_id)
        LEFT JOIN public.mtbs m ON m.id = ids.mtb_id
        WHERE m.id IS NULL
           OR m.closed_at IS NOT NULL
           OR NOT (
                m.owner_id = v_owner
                OR EXISTS (
                    SELECT 1 FROM public.mtb_members mm
                    WHERE mm.mtb_id = m.id AND mm.user_id = auth.uid()
                )
           )
        LIMIT 1;
        IF v_bad IS NOT NULL THEN
            RAISE EXCEPTION 'NOT_ALLOWED' USING ERRCODE = '42501';
        END IF;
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

-- get_mtb_transcripts: effective owner + active, no auto-link on closed board.
CREATE OR REPLACE FUNCTION public.get_mtb_transcripts(p_mtb_id uuid)
RETURNS TABLE(id uuid, meeting_id text, mtb_id uuid, status text, transcript_object_key text, transcript_version integer, mom jsonb, started_at timestamp with time zone, completed_at timestamp with time zone, error_message text, created_at timestamp with time zone, updated_at timestamp with time zone, session_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
    v_closed_at timestamptz;
BEGIN
    PERFORM public._expire_stale_meeting_sessions();

    IF NOT public.is_account_active() THEN
        RETURN;
    END IF;

    SELECT m.closed_at INTO v_closed_at FROM public.mtbs m WHERE m.id = p_mtb_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;

    IF NOT (
        EXISTS (
            SELECT 1 FROM public.mtbs m
            WHERE m.id = p_mtb_id AND m.owner_id = public.effective_owner_id()
        )
        OR public.is_mtb_member(p_mtb_id)
    ) THEN
        RETURN;
    END IF;

    IF v_closed_at IS NULL THEN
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
    END IF;

    RETURN QUERY
    SELECT
        t.id, t.meeting_id, t.mtb_id, t.status, t.transcript_object_key,
        t.transcript_version, t.mom, t.started_at, t.completed_at,
        t.error_message, t.created_at, t.updated_at,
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

CREATE OR REPLACE FUNCTION public.link_transcript_to_mtb(p_meeting_id text, p_mtb_id uuid)
RETURNS public.meeting_transcripts
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
    v_row public.meeting_transcripts;
    v_mtb public.mtbs;
BEGIN
    IF auth.uid() IS NULL OR NOT public.is_account_active() THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;

    SELECT * INTO v_mtb FROM public.mtbs WHERE id = p_mtb_id;
    IF v_mtb.id IS NULL THEN
        RAISE EXCEPTION 'BOARD_NOT_FOUND';
    END IF;
    IF v_mtb.closed_at IS NOT NULL THEN
        RAISE EXCEPTION 'BOARD_CLOSED' USING ERRCODE = '55000';
    END IF;

    IF NOT (
        v_mtb.owner_id = public.effective_owner_id()
        OR public.is_mtb_member(p_mtb_id)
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

CREATE OR REPLACE FUNCTION public.create_meeting_join_ticket(p_mtb_id uuid, p_room_name text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
    v_user_id UUID := auth.uid();
    v_token   TEXT;
    v_mtb public.mtbs;
BEGIN
    IF v_user_id IS NULL OR NOT public.is_account_active() THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;

    SELECT * INTO v_mtb FROM public.mtbs WHERE id = p_mtb_id;
    IF v_mtb.id IS NULL THEN
        RAISE EXCEPTION 'BOARD_NOT_FOUND';
    END IF;
    IF v_mtb.closed_at IS NOT NULL THEN
        RAISE EXCEPTION 'BOARD_CLOSED' USING ERRCODE = '55000';
    END IF;

    IF NOT (
        v_mtb.owner_id = public.effective_owner_id()
        OR EXISTS (
            SELECT 1 FROM public.mtb_members mm
            WHERE mm.mtb_id = p_mtb_id AND mm.user_id = v_user_id
        )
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
