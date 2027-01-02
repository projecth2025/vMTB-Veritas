-- Rollback for 20270101_issue93_account_identity_and_helpers.sql
--
-- Restores the pre-#93 foreign keys (back to auth.users with their old delete
-- actions), drops the account lifecycle columns/helpers and restores the old
-- profile/case/board policies. Any scrubbed or deleted-account rows left by
-- #93 remain: profiles_id_fkey is re-added NOT VALID so orphan profiles do
-- not block the rollback. This re-opens the cascading-delete behaviour #93
-- removed.

BEGIN;

-- 1. Drop new triggers/helpers.
DROP TRIGGER IF EXISTS trg_cases_guard_account_deleted_column ON public.cases;
DROP FUNCTION IF EXISTS public.cases_guard_account_deleted_column();
DROP FUNCTION IF EXISTS public.get_mtb_members(uuid);
DROP FUNCTION IF EXISTS public.get_my_account_status();
DROP FUNCTION IF EXISTS public.get_deleted_account_ids(uuid[]);

-- Restore old effective_owner_id / is_mtb_member / can_view_case bodies.
CREATE OR REPLACE FUNCTION public.effective_owner_id()
RETURNS uuid LANGUAGE sql STABLE SET search_path TO 'public' AS $$
  SELECT COALESCE(p.linked_clinician_id, p.id)
  FROM public.profiles p
  WHERE p.id = auth.uid();
$$;

CREATE OR REPLACE FUNCTION public.is_mtb_member(p_mtb_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.mtb_members
        WHERE mtb_id = p_mtb_id AND user_id = auth.uid()
    );
$$;

CREATE OR REPLACE FUNCTION public.can_view_case(p_case_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.cases c
        WHERE c.id = p_case_id
          AND (
            c.owner_id = public.effective_owner_id()
            OR EXISTS (
                SELECT 1 FROM public.mtb_cases mc
                JOIN public.mtb_members mm ON mm.mtb_id = mc.mtb_id
                WHERE mc.case_id = c.id AND mm.user_id = auth.uid()
            )
            OR EXISTS (
                SELECT 1 FROM public.mtb_cases mc
                JOIN public.mtbs m ON m.id = mc.mtb_id
                WHERE mc.case_id = c.id
                  AND m.owner_id = public.effective_owner_id()
            )
          )
    );
$$;

-- Profiles: back to pre-#93 own-row SELECT only (RLS stays off as it was).
ALTER TABLE public.profiles DISABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS profiles_select_own ON public.profiles;
DROP POLICY IF EXISTS profiles_insert_own ON public.profiles;
DROP POLICY IF EXISTS profiles_update_own ON public.profiles;
DROP POLICY IF EXISTS profiles_delete_own ON public.profiles;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.profiles TO authenticated;
GRANT ALL ON public.profiles TO anon;

CREATE OR REPLACE FUNCTION public.profiles_guard_identity_columns()
RETURNS trigger LANGUAGE plpgsql SET search_path TO 'public' AS $$
DECLARE
    v_is_server BOOLEAN := current_user IN ('service_role', 'postgres', 'supabase_admin');
BEGIN
    IF NOT v_is_server THEN
        IF TG_OP = 'INSERT' THEN
            NEW.role := 'clinician';
            NEW.linked_clinician_id := NULL;
            NEW.whatsapp_verified := false;
            NEW.whatsapp_number := NULL;
            RETURN NEW;
        END IF;
        IF NEW.role IS DISTINCT FROM OLD.role
        OR NEW.linked_clinician_id IS DISTINCT FROM OLD.linked_clinician_id
        OR NEW.whatsapp_verified IS DISTINCT FROM OLD.whatsapp_verified
        OR NEW.whatsapp_number IS DISTINCT FROM OLD.whatsapp_number THEN
            RAISE EXCEPTION 'profiles: role, linked_clinician_id, whatsapp_number and whatsapp_verified are set server-side only'
                USING ERRCODE = '42501';
        END IF;
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE' AND OLD.whatsapp_verified IS TRUE THEN
        IF NEW.role IS DISTINCT FROM OLD.role THEN
            RAISE EXCEPTION 'role cannot be changed once registration is complete';
        END IF;
        IF NEW.linked_clinician_id IS DISTINCT FROM OLD.linked_clinician_id THEN
            RAISE EXCEPTION 'linked_clinician_id cannot be changed once registration is complete';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_profile_role_immutable()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN
  IF OLD.whatsapp_verified IS TRUE THEN
    IF NEW.role IS DISTINCT FROM OLD.role THEN
      RAISE EXCEPTION 'role cannot be changed once registration is complete';
    END IF;
    IF NEW.linked_clinician_id IS DISTINCT FROM OLD.linked_clinician_id THEN
      RAISE EXCEPTION 'linked_clinician_id cannot be changed once registration is complete';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

-- 3. Cases / boards / meetings policies back to pre-#93 shape.
DROP POLICY IF EXISTS "Case owner can view own cases" ON public.cases;
CREATE POLICY "Case owner can view own cases" ON public.cases
  FOR SELECT USING (owner_id = (SELECT public.effective_owner_id()));
DROP POLICY IF EXISTS "Case owner can insert own cases" ON public.cases;
CREATE POLICY "Case owner can insert own cases" ON public.cases
  FOR INSERT WITH CHECK (owner_id = (SELECT public.effective_owner_id()));
DROP POLICY IF EXISTS "Case owner can update own cases" ON public.cases;
CREATE POLICY "Case owner can update own cases" ON public.cases
  FOR UPDATE USING (owner_id = (SELECT public.effective_owner_id()))
  WITH CHECK (owner_id = (SELECT public.effective_owner_id()));
DROP POLICY IF EXISTS "Case owner can delete own cases" ON public.cases;
CREATE POLICY "Case owner can delete own cases" ON public.cases
  FOR DELETE USING (owner_id = (SELECT public.effective_owner_id()));

DROP POLICY IF EXISTS "MTB members can view MTB cases" ON public.mtb_cases;
CREATE POLICY "MTB members can view MTB cases" ON public.mtb_cases
  FOR SELECT USING (public.is_mtb_member(mtb_cases.mtb_id));
DROP POLICY IF EXISTS "MTB owner can view own MTB cases" ON public.mtb_cases;
CREATE POLICY "MTB owner can view own MTB cases" ON public.mtb_cases
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM public.mtbs
      WHERE mtbs.id = mtb_cases.mtb_id
        AND mtbs.owner_id = (SELECT public.effective_owner_id())
    )
  );
DROP POLICY IF EXISTS "Case owner can add a case to their MTB" ON public.mtb_cases;
CREATE POLICY "Case owner can add a case to their MTB" ON public.mtb_cases
  FOR INSERT WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.cases c JOIN public.mtbs m ON m.id = mtb_cases.mtb_id
      WHERE c.id = mtb_cases.case_id
        AND c.owner_id = (SELECT public.effective_owner_id())
        AND (m.owner_id = (SELECT public.effective_owner_id())
             OR EXISTS (SELECT 1 FROM public.mtb_members mm
                        WHERE mm.mtb_id = m.id AND mm.user_id = auth.uid()))
    )
  );
DROP POLICY IF EXISTS "Case or MTB owner can remove a case from MTB" ON public.mtb_cases;
CREATE POLICY "Case or MTB owner can remove a case from MTB" ON public.mtb_cases
  FOR DELETE USING (
    EXISTS (SELECT 1 FROM public.cases c
            WHERE c.id = mtb_cases.case_id
              AND c.owner_id = (SELECT public.effective_owner_id()))
    OR EXISTS (SELECT 1 FROM public.mtbs m
               WHERE m.id = mtb_cases.mtb_id
                 AND m.owner_id = (SELECT public.effective_owner_id()))
  );

DROP POLICY IF EXISTS "Users can insert their own opinions" ON public.case_opinions;
CREATE POLICY "Users can insert their own opinions" ON public.case_opinions
  FOR INSERT WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "Author can update own opinion" ON public.case_opinions;
CREATE POLICY "Author can update own opinion" ON public.case_opinions
  FOR UPDATE USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "Case owner can delete case opinions" ON public.case_opinions;
CREATE POLICY "Case owner can delete case opinions" ON public.case_opinions
  FOR DELETE USING (
    EXISTS (SELECT 1 FROM public.cases
            WHERE cases.id = case_opinions.case_id
              AND cases.owner_id = (SELECT public.effective_owner_id()))
  );
DROP POLICY IF EXISTS "Users can insert case questions" ON public.case_questions;
CREATE POLICY "Users can insert case questions" ON public.case_questions
  FOR INSERT WITH CHECK (
    EXISTS (SELECT 1 FROM public.cases
            WHERE cases.id = case_questions.case_id
              AND cases.owner_id = auth.uid())
  );
DROP POLICY IF EXISTS "Case owner can delete case questions" ON public.case_questions;
CREATE POLICY "Case owner can delete case questions" ON public.case_questions
  FOR DELETE USING (
    EXISTS (SELECT 1 FROM public.cases
            WHERE cases.id = case_questions.case_id
              AND cases.owner_id = (SELECT public.effective_owner_id()))
  );
DROP POLICY IF EXISTS "Case owner can read pipeline runs" ON public.case_pipeline_runs;
CREATE POLICY "Case owner can read pipeline runs" ON public.case_pipeline_runs
  FOR SELECT USING (
    EXISTS (SELECT 1 FROM public.cases c
            WHERE c.id = case_pipeline_runs.case_id
              AND c.owner_id = (SELECT public.effective_owner_id()))
  );

DROP POLICY IF EXISTS "Case owner can insert documents" ON public.case_documents;
CREATE POLICY "Case owner can insert documents" ON public.case_documents
  FOR INSERT WITH CHECK (
    EXISTS (SELECT 1 FROM public.cases c WHERE c.id = case_documents.case_id
            AND c.owner_id = (SELECT public.effective_owner_id())));
DROP POLICY IF EXISTS "Case owner can delete documents" ON public.case_documents;
CREATE POLICY "Case owner can delete documents" ON public.case_documents
  FOR DELETE USING (
    EXISTS (SELECT 1 FROM public.cases c WHERE c.id = case_documents.case_id
            AND c.owner_id = (SELECT public.effective_owner_id())));

DROP POLICY IF EXISTS "Case owner can insert follow-ups" ON public.case_follow_ups;
CREATE POLICY "Case owner can insert follow-ups" ON public.case_follow_ups
  FOR INSERT WITH CHECK (EXISTS (SELECT 1 FROM public.cases c WHERE c.id = case_follow_ups.case_id AND c.owner_id = (SELECT public.effective_owner_id())));
DROP POLICY IF EXISTS "Case owner can update follow-ups" ON public.case_follow_ups;
CREATE POLICY "Case owner can update follow-ups" ON public.case_follow_ups
  FOR UPDATE USING (EXISTS (SELECT 1 FROM public.cases c WHERE c.id = case_follow_ups.case_id AND c.owner_id = (SELECT public.effective_owner_id())))
  WITH CHECK (EXISTS (SELECT 1 FROM public.cases c WHERE c.id = case_follow_ups.case_id AND c.owner_id = (SELECT public.effective_owner_id())));
DROP POLICY IF EXISTS "Case owner can delete follow-ups" ON public.case_follow_ups;
CREATE POLICY "Case owner can delete follow-ups" ON public.case_follow_ups
  FOR DELETE USING (EXISTS (SELECT 1 FROM public.cases c WHERE c.id = case_follow_ups.case_id AND c.owner_id = (SELECT public.effective_owner_id())));

DROP POLICY IF EXISTS "Case owner can insert treatment plans" ON public.case_treatment_plans;
CREATE POLICY "Case owner can insert treatment plans" ON public.case_treatment_plans
  FOR INSERT WITH CHECK (EXISTS (SELECT 1 FROM public.cases c WHERE c.id = case_treatment_plans.case_id AND c.owner_id = (SELECT public.effective_owner_id())));
DROP POLICY IF EXISTS "Case owner can update treatment plans" ON public.case_treatment_plans;
CREATE POLICY "Case owner can update treatment plans" ON public.case_treatment_plans
  FOR UPDATE USING (EXISTS (SELECT 1 FROM public.cases c WHERE c.id = case_treatment_plans.case_id AND c.owner_id = (SELECT public.effective_owner_id())))
  WITH CHECK (EXISTS (SELECT 1 FROM public.cases c WHERE c.id = case_treatment_plans.case_id AND c.owner_id = (SELECT public.effective_owner_id())));
DROP POLICY IF EXISTS "Case owner can delete treatment plans" ON public.case_treatment_plans;
CREATE POLICY "Case owner can delete treatment plans" ON public.case_treatment_plans
  FOR DELETE USING (EXISTS (SELECT 1 FROM public.cases c WHERE c.id = case_treatment_plans.case_id AND c.owner_id = (SELECT public.effective_owner_id())));

DROP POLICY IF EXISTS "Case owner can insert treatment follow-ups" ON public.case_treatment_followups;
CREATE POLICY "Case owner can insert treatment follow-ups" ON public.case_treatment_followups
  FOR INSERT WITH CHECK (EXISTS (SELECT 1 FROM public.cases c JOIN public.case_treatment_plans p ON p.case_id = c.id WHERE p.id = case_treatment_followups.treatment_plan_id AND c.owner_id = (SELECT public.effective_owner_id())));
DROP POLICY IF EXISTS "Case owner can update treatment follow-ups" ON public.case_treatment_followups;
CREATE POLICY "Case owner can update treatment follow-ups" ON public.case_treatment_followups
  FOR UPDATE USING (EXISTS (SELECT 1 FROM public.cases c JOIN public.case_treatment_plans p ON p.case_id = c.id WHERE p.id = case_treatment_followups.treatment_plan_id AND c.owner_id = (SELECT public.effective_owner_id())))
  WITH CHECK (EXISTS (SELECT 1 FROM public.cases c JOIN public.case_treatment_plans p ON p.case_id = c.id WHERE p.id = case_treatment_followups.treatment_plan_id AND c.owner_id = (SELECT public.effective_owner_id())));
DROP POLICY IF EXISTS "Case owner can delete treatment follow-ups" ON public.case_treatment_followups;
CREATE POLICY "Case owner can delete treatment follow-ups" ON public.case_treatment_followups
  FOR DELETE USING (EXISTS (SELECT 1 FROM public.cases c JOIN public.case_treatment_plans p ON p.case_id = c.id WHERE p.id = case_treatment_followups.treatment_plan_id AND c.owner_id = (SELECT public.effective_owner_id())));

DROP POLICY IF EXISTS "Case owner can insert opinion answers" ON public.opinion_answers;
CREATE POLICY "Case owner can insert opinion answers" ON public.opinion_answers
  FOR INSERT WITH CHECK (EXISTS (SELECT 1 FROM public.cases c LEFT JOIN public.case_opinions o ON o.id = opinion_answers.opinion_id LEFT JOIN public.case_questions q ON q.id = opinion_answers.question_id WHERE c.id = COALESCE(o.case_id, q.case_id) AND c.owner_id = (SELECT public.effective_owner_id())));
DROP POLICY IF EXISTS "Case owner can update opinion answers" ON public.opinion_answers;
CREATE POLICY "Case owner can update opinion answers" ON public.opinion_answers
  FOR UPDATE USING (EXISTS (SELECT 1 FROM public.cases c LEFT JOIN public.case_opinions o ON o.id = opinion_answers.opinion_id LEFT JOIN public.case_questions q ON q.id = opinion_answers.question_id WHERE c.id = COALESCE(o.case_id, q.case_id) AND c.owner_id = (SELECT public.effective_owner_id())))
  WITH CHECK (EXISTS (SELECT 1 FROM public.cases c LEFT JOIN public.case_opinions o ON o.id = opinion_answers.opinion_id LEFT JOIN public.case_questions q ON q.id = opinion_answers.question_id WHERE c.id = COALESCE(o.case_id, q.case_id) AND c.owner_id = (SELECT public.effective_owner_id())));
DROP POLICY IF EXISTS "Case owner can delete opinion answers" ON public.opinion_answers;
CREATE POLICY "Case owner can delete opinion answers" ON public.opinion_answers
  FOR DELETE USING (EXISTS (SELECT 1 FROM public.cases c LEFT JOIN public.case_opinions o ON o.id = opinion_answers.opinion_id LEFT JOIN public.case_questions q ON q.id = opinion_answers.question_id WHERE c.id = COALESCE(o.case_id, q.case_id) AND c.owner_id = (SELECT public.effective_owner_id())));


DROP VIEW IF EXISTS public.cases_viewer_safe;
CREATE VIEW public.cases_viewer_safe
WITH (security_invoker = false)
AS
select
  c.id, c.owner_id, c.case_name,
  case when c.owner_id = public.effective_owner_id() then c.patient_name else null end as patient_name,
  c.patient_age, c.patient_sex, c.cancer_type, c.summary, c.treatment_plan,
  c.created_at, c.summary_status, c.request_id, c.report_status,
  c.ai_generated_summary, c.first_verified_at, c.summary_regeneration_count,
  c.archived_at, c.content_generation, c.summary_generation,
  c.verified_generation, c.verified_snapshot, c.case_state
from public.cases c
where public.can_view_case(c.id);

REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.cases_viewer_safe FROM anon, authenticated;
REVOKE SELECT ON public.cases_viewer_safe FROM anon;
GRANT SELECT ON public.cases_viewer_safe TO authenticated;

-- mtbs/members/meetings back to their pre-#93 policies/grants.
DROP POLICY IF EXISTS "MTB owner and members can view MTB" ON public.mtbs;
CREATE POLICY "Users can view all MTBs" ON public.mtbs FOR SELECT USING (true);
REVOKE ALL ON public.mtbs FROM anon, authenticated;
GRANT ALL ON public.mtbs TO anon, authenticated;
DROP POLICY IF EXISTS "Owner or their coordinator can insert MTB" ON public.mtbs;
CREATE POLICY "Owner or their coordinator can insert MTB" ON public.mtbs
  FOR INSERT WITH CHECK (owner_id = (SELECT public.effective_owner_id()));
DROP POLICY IF EXISTS "MTB owner can update their MTB" ON public.mtbs;
CREATE POLICY "MTB owner can update their MTB" ON public.mtbs
  FOR UPDATE USING (owner_id = (SELECT public.effective_owner_id()))
  WITH CHECK (owner_id = (SELECT public.effective_owner_id()));

DROP POLICY IF EXISTS "MTB owner and members can view membership" ON public.mtb_members;
CREATE POLICY "MTB owner and members can view membership" ON public.mtb_members
  FOR SELECT USING (
    user_id = auth.uid()
    OR EXISTS (SELECT 1 FROM public.mtbs m WHERE m.id = mtb_members.mtb_id AND m.owner_id = (SELECT public.effective_owner_id()))
    OR public.is_mtb_member(mtb_members.mtb_id)
  );
DROP POLICY IF EXISTS "MTB owner can add members" ON public.mtb_members;
CREATE POLICY "MTB owner can add members" ON public.mtb_members
  FOR INSERT WITH CHECK (EXISTS (SELECT 1 FROM public.mtbs m WHERE m.id = mtb_members.mtb_id AND m.owner_id = (SELECT public.effective_owner_id())));
DROP POLICY IF EXISTS "MTB owner can remove members" ON public.mtb_members;
CREATE POLICY "MTB owner can remove members" ON public.mtb_members
  FOR DELETE USING (EXISTS (SELECT 1 FROM public.mtbs m WHERE m.id = mtb_members.mtb_id AND m.owner_id = (SELECT public.effective_owner_id())));
REVOKE ALL ON public.mtb_members FROM anon, authenticated;
GRANT ALL ON public.mtb_members TO anon, authenticated;

DROP POLICY IF EXISTS "MTB owner and members can view sessions" ON public.meeting_sessions;
CREATE POLICY "MTB owner and members can view sessions" ON public.meeting_sessions
  FOR SELECT USING (
    EXISTS (SELECT 1 FROM public.mtbs m WHERE m.id = meeting_sessions.mtb_id AND m.owner_id = (SELECT public.effective_owner_id()))
    OR public.is_mtb_member(meeting_sessions.mtb_id)
  );
DROP POLICY IF EXISTS "MTB owner and members can view participants" ON public.meeting_participants;
CREATE POLICY "MTB owner and members can view participants" ON public.meeting_participants
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM public.meeting_sessions ms
      WHERE ms.id = meeting_participants.meeting_session_id
        AND (EXISTS (SELECT 1 FROM public.mtbs m WHERE m.id = ms.mtb_id AND m.owner_id = (SELECT public.effective_owner_id()))
             OR public.is_mtb_member(ms.mtb_id))
    )
  );
DROP POLICY IF EXISTS "Members can view meeting transcripts for their MTBs" ON public.meeting_transcripts;
CREATE POLICY "Members can view meeting transcripts for their MTBs" ON public.meeting_transcripts
  FOR SELECT USING (mtb_id IS NOT NULL AND mtb_id IN (SELECT mtb_members.mtb_id FROM public.mtb_members WHERE mtb_members.user_id = auth.uid()));
DROP POLICY IF EXISTS "Members can view transcript segments for their MTBs" ON public.meeting_transcript_segments;
CREATE POLICY "Members can view transcript segments for their MTBs" ON public.meeting_transcript_segments
  FOR SELECT USING (mtb_id IS NOT NULL AND mtb_id IN (SELECT mtb_members.mtb_id FROM public.mtb_members WHERE mtb_members.user_id = auth.uid()));

-- Restore pre-#93 RPC bodies.
CREATE OR REPLACE FUNCTION public._lock_owned_case(p_case_id uuid)
RETURNS public.cases LANGUAGE plpgsql SET search_path TO 'public' AS $$
DECLARE v_case public.cases;
BEGIN
    IF auth.uid() IS NULL THEN RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '28000'; END IF;
    SELECT * INTO v_case FROM public.cases WHERE id = p_case_id FOR UPDATE;
    IF v_case.id IS NULL OR v_case.owner_id IS DISTINCT FROM public.effective_owner_id() THEN
        RAISE EXCEPTION 'NOT_OWNER' USING ERRCODE = '42501';
    END IF;
    RETURN v_case;
END; $$;

CREATE OR REPLACE FUNCTION public.archive_case(p_case_id uuid)
RETURNS SETOF public.cases LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE v_case public.cases;
BEGIN
    UPDATE public.cases SET archived_at = now()
    WHERE id = p_case_id AND owner_id = public.effective_owner_id() AND archived_at IS NULL
    RETURNING * INTO v_case;
    IF v_case.id IS NULL THEN RETURN; END IF;
    DELETE FROM public.mtb_cases WHERE case_id = p_case_id;
    RETURN NEXT v_case;
END; $$;

CREATE OR REPLACE FUNCTION public.restore_case(p_case_id uuid)
RETURNS SETOF public.cases LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN
    RETURN QUERY UPDATE public.cases SET archived_at = NULL
    WHERE id = p_case_id AND owner_id = public.effective_owner_id() AND archived_at IS NOT NULL
    RETURNING *;
END; $$;

CREATE OR REPLACE FUNCTION public.increment_summary_regeneration_count(p_case_id uuid)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE v_new_count INTEGER;
BEGIN
    UPDATE public.cases
    SET summary_regeneration_count = summary_regeneration_count + 1,
        summary_status = 'processing', report_status = 'not_ready'
    WHERE id = p_case_id AND owner_id = auth.uid() AND summary_regeneration_count < 5
    RETURNING summary_regeneration_count INTO v_new_count;
    RETURN v_new_count;
END; $$;

CREATE OR REPLACE FUNCTION public.find_clinician_by_phone(p_phone text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE
    v_variants TEXT[] := public.phone_variants(p_phone);
    v_count INTEGER;
    v_row public.profiles;
BEGIN
    IF cardinality(v_variants) = 0 THEN RETURN jsonb_build_object('ok', false, 'reason', 'not_found'); END IF;
    SELECT count(*) INTO v_count FROM public.profiles p WHERE p.whatsapp_number = ANY (v_variants);
    IF v_count = 0 THEN RETURN jsonb_build_object('ok', false, 'reason', 'not_found'); END IF;
    IF v_count > 1 THEN RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous'); END IF;
    SELECT * INTO v_row FROM public.profiles p WHERE p.whatsapp_number = ANY (v_variants);
    IF v_row.role IS DISTINCT FROM 'clinician' THEN RETURN jsonb_build_object('ok', false, 'reason', 'not_clinician'); END IF;
    IF v_row.whatsapp_verified IS NOT TRUE THEN RETURN jsonb_build_object('ok', false, 'reason', 'unverified'); END IF;
    RETURN jsonb_build_object('ok', true, 'id', v_row.id, 'full_name', v_row.full_name);
END; $$;


-- Restore the remaining functions whose #93 bodies referenced the dropped
-- account columns/helpers.
CREATE OR REPLACE FUNCTION public._run_json(r public.case_pipeline_runs, p_duplicate boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = public
AS $$
BEGIN
    IF p_duplicate AND NOT EXISTS (
        SELECT 1 FROM public.cases c
        WHERE c.id = r.case_id
          AND c.owner_id = public.effective_owner_id()
    ) THEN
        RAISE EXCEPTION 'NOT_OWNER' USING ERRCODE = '42501';
    END IF;
    RETURN to_jsonb(r) || jsonb_build_object('duplicate', p_duplicate);
END;
$$;

CREATE OR REPLACE FUNCTION public.get_case_run_state(p_case_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_case public.cases;
    v_run public.case_pipeline_runs;
    v_superseded INTEGER;
    v_is_owner BOOLEAN;
    v_is_viewer BOOLEAN;
BEGIN
    SELECT * INTO v_case FROM public.cases WHERE id = p_case_id;
    IF v_case.id IS NULL THEN
        RAISE EXCEPTION 'NOT_FOUND';
    END IF;

    v_is_owner := coalesce(v_case.owner_id = public.effective_owner_id(), false);
    v_is_viewer := v_is_owner
        OR EXISTS (SELECT 1 FROM public.mtb_cases mc
                   JOIN public.mtb_members mm ON mm.mtb_id = mc.mtb_id
                   WHERE mc.case_id = p_case_id AND mm.user_id = auth.uid())
        OR EXISTS (SELECT 1 FROM public.mtb_cases mc
                   JOIN public.mtbs m ON m.id = mc.mtb_id
                   WHERE mc.case_id = p_case_id
                     AND m.owner_id = public.effective_owner_id());
    IF NOT coalesce(v_is_viewer, false) THEN
        RAISE EXCEPTION 'NOT_FOUND';
    END IF;

    PERFORM public._expire_stale_runs(p_case_id);
    SELECT * INTO v_case FROM public.cases WHERE id = p_case_id;

    SELECT * INTO v_run FROM public.case_pipeline_runs
    WHERE case_id = p_case_id ORDER BY generation DESC LIMIT 1;

    SELECT count(*) INTO v_superseded FROM public.case_pipeline_runs
    WHERE case_id = p_case_id AND status = 'superseded'
      AND v_run.id IS NOT NULL AND finished_at >= v_run.created_at - interval '5 seconds';

    RETURN jsonb_build_object(
        'content_generation', v_case.content_generation,
        'summary_generation', v_case.summary_generation,
        'verified_generation', v_case.verified_generation,
        'summary_status', v_case.summary_status,
        'case_state', v_case.case_state,
        'report_status', v_case.report_status,
        'reports_pending', v_run.id IS NOT NULL
            AND v_run.status IN ('pending', 'running')
            AND v_run.has_uploads AND NOT v_run.anonymize_done,
        'archived_at', v_case.archived_at,
        'run', CASE WHEN v_run.id IS NULL OR NOT v_is_owner THEN NULL ELSE to_jsonb(v_run) END,
        'replaced_runs', CASE WHEN v_is_owner THEN v_superseded ELSE 0 END
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.generate_case_name(p_abbreviation TEXT)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_abbr TEXT := btrim(coalesce(p_abbreviation, ''));
    v_name TEXT;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '28000';
    END IF;

    IF v_abbr !~ '^[A-Za-z][A-Za-z0-9-]{0,31}$' THEN
        RAISE EXCEPTION 'INVALID_ABBREVIATION';
    END IF;

    FOR i IN 1..20 LOOP
        v_name := v_abbr || (10000 + floor(random() * 90000))::INT::TEXT;
        IF NOT EXISTS (SELECT 1 FROM public.cases WHERE case_name = v_name) THEN
            RETURN v_name;
        END IF;
    END LOOP;

    FOR i IN 1..20 LOOP
        v_name := v_abbr || (1000000 + floor(random() * 9000000))::INT::TEXT;
        IF NOT EXISTS (SELECT 1 FROM public.cases WHERE case_name = v_name) THEN
            RETURN v_name;
        END IF;
    END LOOP;

    RAISE EXCEPTION 'CASE_NAME_EXHAUSTED';
END;
$$;

CREATE OR REPLACE FUNCTION public.mark_onboarding_seen(p_key text)
RETURNS void
LANGUAGE sql
SECURITY INVOKER
SET search_path = public
AS $$
  update public.profiles
     set onboarding_seen = onboarding_seen || jsonb_build_object(p_key, now())
   where id = auth.uid();
$$;

CREATE OR REPLACE FUNCTION public.onboarding_test_restart_if_new_sign_in()
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_sign_in timestamptz;
BEGIN
  SELECT u.last_sign_in_at INTO v_sign_in FROM auth.users u WHERE u.id = auth.uid();
  IF v_sign_in IS NULL THEN
    RETURN false;
  END IF;
  UPDATE public.profiles p
     SET onboarding_seen = '{}'::jsonb,
         onboarding_ended_at = NULL,
         onboarding_test_reset_for = v_sign_in
   WHERE p.id = auth.uid()
     AND p.onboarding_test_restart
     AND p.onboarding_test_reset_for IS DISTINCT FROM v_sign_in;
  RETURN found;
END;
$$;

-- 4. Drop remaining #93 helpers and columns now no policy/view/function uses them.
DROP FUNCTION IF EXISTS public.profile_self_write_allowed(uuid);
DROP FUNCTION IF EXISTS public.is_account_frozen(uuid);
DROP FUNCTION IF EXISTS public.is_account_active(uuid);
DROP FUNCTION IF EXISTS public.can_edit_case(uuid);
DROP FUNCTION IF EXISTS public.is_mtb_owner(uuid);

ALTER TABLE public.profiles DROP COLUMN IF EXISTS deleted_at;
ALTER TABLE public.profiles DROP COLUMN IF EXISTS erased_at;
ALTER TABLE public.cases DROP COLUMN IF EXISTS deleted_with_account_at;
ALTER TABLE public.mtbs DROP COLUMN IF EXISTS closed_at;
ALTER TABLE public.mtb_members DROP COLUMN IF EXISTS is_co_owner;

-- Profile grants back to the pre-#93 table shape.
GRANT SELECT, INSERT, UPDATE, DELETE ON public.profiles TO authenticated;
GRANT ALL ON public.profiles TO anon;

-- 4. Foreign keys back to auth.users (NOT VALID for profiles so orphaned
-- scrubbed rows do not block rollback; future rows still enforced).
ALTER TABLE public.profiles
  ADD CONSTRAINT profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE NOT VALID;

ALTER TABLE public.cases DROP CONSTRAINT IF EXISTS cases_owner_id_fkey;
ALTER TABLE public.cases ADD CONSTRAINT cases_owner_id_fkey
  FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE;
ALTER TABLE public.mtbs DROP CONSTRAINT IF EXISTS mtbs_owner_id_fkey;
ALTER TABLE public.mtbs ADD CONSTRAINT mtbs_owner_id_fkey
  FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE;
ALTER TABLE public.case_opinions DROP CONSTRAINT IF EXISTS case_opinions_user_id_fkey;
ALTER TABLE public.case_opinions ADD CONSTRAINT case_opinions_user_id_fkey
  FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;
ALTER TABLE public.case_opinions ADD CONSTRAINT fk_case_opinions_user
  FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;
ALTER TABLE public.mtb_members DROP CONSTRAINT IF EXISTS mtb_members_user_id_fkey;
ALTER TABLE public.mtb_members ADD CONSTRAINT mtb_members_user_id_fkey
  FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;
ALTER TABLE public.feedback DROP CONSTRAINT IF EXISTS feedback_user_id_fkey;
ALTER TABLE public.feedback ADD CONSTRAINT feedback_user_id_fkey
  FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;
ALTER TABLE public.speech_transcriptions DROP CONSTRAINT IF EXISTS speech_transcriptions_user_id_fkey;
ALTER TABLE public.speech_transcriptions ADD CONSTRAINT speech_transcriptions_user_id_fkey
  FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;
ALTER TABLE public.case_follow_ups DROP CONSTRAINT IF EXISTS case_follow_ups_created_by_fkey;
ALTER TABLE public.case_follow_ups ADD CONSTRAINT case_follow_ups_created_by_fkey
  FOREIGN KEY (created_by) REFERENCES auth.users(id);
ALTER TABLE public.case_document_redactions DROP CONSTRAINT IF EXISTS case_document_redactions_created_by_fkey;
ALTER TABLE public.case_document_redactions ADD CONSTRAINT case_document_redactions_created_by_fkey
  FOREIGN KEY (created_by) REFERENCES auth.users(id);
ALTER TABLE public.case_document_redactions DROP CONSTRAINT IF EXISTS case_document_redactions_removed_by_fkey;
ALTER TABLE public.case_document_redactions ADD CONSTRAINT case_document_redactions_removed_by_fkey
  FOREIGN KEY (removed_by) REFERENCES auth.users(id);
ALTER TABLE public.case_document_versions DROP CONSTRAINT IF EXISTS case_document_versions_created_by_fkey;
ALTER TABLE public.case_document_versions ADD CONSTRAINT case_document_versions_created_by_fkey
  FOREIGN KEY (created_by) REFERENCES auth.users(id);
ALTER TABLE public.meeting_join_tickets DROP CONSTRAINT IF EXISTS meeting_join_tickets_user_id_fkey;
ALTER TABLE public.meeting_join_tickets ADD CONSTRAINT meeting_join_tickets_user_id_fkey
  FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;
ALTER TABLE public.meeting_participants DROP CONSTRAINT IF EXISTS meeting_participants_user_id_fkey;
ALTER TABLE public.meeting_participants ADD CONSTRAINT meeting_participants_user_id_fkey
  FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE SET NULL;
COMMIT;
