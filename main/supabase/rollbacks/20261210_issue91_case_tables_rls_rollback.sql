-- Rollback for 20261210_issue91_case_tables_rls.sql.
--
-- Turns RLS back off on the seven case tables and restores exactly the
-- policies that existed before it. That re-opens every case in the system to
-- any signed-in user (and to anyone holding the anon key, through the blanket
-- GRANT ALL that this migration deliberately did not touch) -- including
-- `cases.patient_name`, which the app's own read paths will still mask through
-- cases_viewer_safe but a raw REST call no longer will.
--
-- Also restores the pre-#91 cases_viewer_safe (no WHERE clause, auth.uid()
-- name mask), the three case_document_* SELECT policies from
-- 20260914_manual_redaction_editor.sql, the 20260927 wide-open mtb_cases
-- INSERT/DELETE policies and the baseline USING (true) SELECT policies on
-- case_opinions/case_questions, and drops can_view_case(). The RLS those
-- tables already had (case_document_* from issue #90, mtb_cases and
-- case_opinions/case_questions from 20260927) is left enabled.
--
-- Run it only to unblock a path this migration broke, and re-apply the
-- migration as soon as that path is fixed forward -- the rollback restores
-- `cases` to USING (true), which is the finding the whole issue is about.
--
-- Note what this file does NOT undo: the front-end switch of Reports'
-- verified_snapshot read to cases_viewer_safe. That read works against the
-- view with or without RLS, so there is nothing to restore -- and leaving it
-- on the view is correct either way.
--
-- Nothing here restores grants, because nothing in the migration changed any
-- table/view grants (only can_view_case's EXECUTE, gone with the function).

BEGIN;

-- ---------------------------------------------------------------------------
-- cases_viewer_safe -- back to the 20261201 definition (unscoped, auth.uid())
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW public.cases_viewer_safe
WITH (security_invoker = false)
AS
select
  c.id,
  c.owner_id,
  c.case_name,
  case when c.owner_id = auth.uid() then c.patient_name else null end as patient_name,
  c.patient_age,
  c.patient_sex,
  c.cancer_type,
  c.summary,
  c.treatment_plan,
  c.created_at,
  c.summary_status,
  c.request_id,
  c.report_status,
  c.ai_generated_summary,
  c.first_verified_at,
  c.summary_regeneration_count,
  c.archived_at,
  c.content_generation,
  c.summary_generation,
  c.verified_generation,
  c.verified_snapshot,
  c.case_state
from public.cases c;

COMMENT ON VIEW public.cases_viewer_safe IS NULL;

-- ---------------------------------------------------------------------------
-- case_document_* SELECT policies -- back to the 20260914 definitions
-- (RLS on these three stays enabled; that is issue #90's migration)
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Case members can view redactions" ON public.case_document_redactions;
CREATE POLICY "Case members can view redactions"
    ON public.case_document_redactions
    FOR SELECT
    USING (
        EXISTS (
            SELECT 1 FROM public.cases c
            WHERE c.id = case_document_redactions.case_id
              AND (c.owner_id = auth.uid()
                   OR EXISTS (
                       SELECT 1 FROM public.mtb_cases mc
                       JOIN public.mtb_members mm ON mm.mtb_id = mc.mtb_id
                       WHERE mc.case_id = c.id AND mm.user_id = auth.uid()
                   ))
        )
    );

DROP POLICY IF EXISTS "Case members can view document versions" ON public.case_document_versions;
CREATE POLICY "Case members can view document versions"
    ON public.case_document_versions
    FOR SELECT
    USING (
        EXISTS (
            SELECT 1 FROM public.cases c
            WHERE c.id = case_document_versions.case_id
              AND (c.owner_id = auth.uid()
                   OR EXISTS (
                       SELECT 1 FROM public.mtb_cases mc
                       JOIN public.mtb_members mm ON mm.mtb_id = mc.mtb_id
                       WHERE mc.case_id = c.id AND mm.user_id = auth.uid()
                   ))
        )
    );

DROP POLICY IF EXISTS "Case members can view document retention" ON public.case_document_retention;
CREATE POLICY "Case members can view document retention"
    ON public.case_document_retention
    FOR SELECT
    USING (
        EXISTS (
            SELECT 1 FROM public.cases c
            WHERE c.id = case_document_retention.case_id
              AND (c.owner_id = auth.uid()
                   OR EXISTS (
                       SELECT 1 FROM public.mtb_cases mc
                       JOIN public.mtb_members mm ON mm.mtb_id = mc.mtb_id
                       WHERE mc.case_id = c.id AND mm.user_id = auth.uid()
                   ))
        )
    );

-- ---------------------------------------------------------------------------
-- cases -- back to the four dormant baseline policies
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Case owner can view own cases" ON public.cases;
DROP POLICY IF EXISTS "Case owner can insert own cases" ON public.cases;
DROP POLICY IF EXISTS "Case owner can update own cases" ON public.cases;
DROP POLICY IF EXISTS "Case owner can delete own cases" ON public.cases;

CREATE POLICY "Users can view all cases" ON public.cases
    FOR SELECT USING (true);

CREATE POLICY "Users can insert their own cases" ON public.cases
    FOR INSERT WITH CHECK (auth.uid() = owner_id);

CREATE POLICY "Users can update their own cases" ON public.cases
    FOR UPDATE USING (auth.uid() = owner_id);

CREATE POLICY "Owners can delete own cases" ON public.cases
    FOR DELETE USING (auth.uid() = owner_id);

ALTER TABLE public.cases DISABLE ROW LEVEL SECURITY;

-- ---------------------------------------------------------------------------
-- case_documents -- back to the two dormant baseline policies
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Case owner or MTB member can view documents" ON public.case_documents;
DROP POLICY IF EXISTS "Case owner can insert documents" ON public.case_documents;
DROP POLICY IF EXISTS "Case owner can delete documents" ON public.case_documents;

CREATE POLICY "Users can view all case documents" ON public.case_documents
    FOR SELECT USING (true);

CREATE POLICY "Users can insert case documents" ON public.case_documents
    FOR INSERT WITH CHECK (
        EXISTS (
            SELECT 1 FROM public.cases
            WHERE cases.id = case_documents.case_id
              AND cases.owner_id = auth.uid()
        )
    );

ALTER TABLE public.case_documents DISABLE ROW LEVEL SECURITY;

-- ---------------------------------------------------------------------------
-- The five tables that had no policies at all before: drop ours, switch RLS
-- off, leave nothing behind.
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Case owner or MTB member can view additional documents" ON public.case_additional_documents;
ALTER TABLE public.case_additional_documents DISABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Case owner or MTB member can view follow-ups" ON public.case_follow_ups;
DROP POLICY IF EXISTS "Case owner can insert follow-ups" ON public.case_follow_ups;
DROP POLICY IF EXISTS "Case owner can update follow-ups" ON public.case_follow_ups;
DROP POLICY IF EXISTS "Case owner can delete follow-ups" ON public.case_follow_ups;
ALTER TABLE public.case_follow_ups DISABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Case owner or MTB member can view treatment plans" ON public.case_treatment_plans;
DROP POLICY IF EXISTS "Case owner can insert treatment plans" ON public.case_treatment_plans;
DROP POLICY IF EXISTS "Case owner can update treatment plans" ON public.case_treatment_plans;
DROP POLICY IF EXISTS "Case owner can delete treatment plans" ON public.case_treatment_plans;
ALTER TABLE public.case_treatment_plans DISABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Case owner or MTB member can view treatment follow-ups" ON public.case_treatment_followups;
DROP POLICY IF EXISTS "Case owner can insert treatment follow-ups" ON public.case_treatment_followups;
DROP POLICY IF EXISTS "Case owner can update treatment follow-ups" ON public.case_treatment_followups;
DROP POLICY IF EXISTS "Case owner can delete treatment follow-ups" ON public.case_treatment_followups;
ALTER TABLE public.case_treatment_followups DISABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Case owner can view opinion answers" ON public.opinion_answers;
DROP POLICY IF EXISTS "Case owner can insert opinion answers" ON public.opinion_answers;
DROP POLICY IF EXISTS "Case owner can update opinion answers" ON public.opinion_answers;
DROP POLICY IF EXISTS "Case owner can delete opinion answers" ON public.opinion_answers;
ALTER TABLE public.opinion_answers DISABLE ROW LEVEL SECURITY;

-- ---------------------------------------------------------------------------
-- mtb_cases -- back to the 20260927 wide-open INSERT/DELETE policies
-- (RLS itself predates #91 and stays enabled)
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Case owner can add a case to their MTB" ON public.mtb_cases;
CREATE POLICY "Any authenticated user can add a case to MTB" ON public.mtb_cases
    FOR INSERT WITH CHECK (auth.uid() IS NOT NULL);

DROP POLICY IF EXISTS "Case or MTB owner can remove a case from MTB" ON public.mtb_cases;
CREATE POLICY "Any authenticated user can remove a case from MTB" ON public.mtb_cases
    FOR DELETE USING (auth.uid() IS NOT NULL);

-- ---------------------------------------------------------------------------
-- case_opinions / case_questions SELECT -- back to the baseline USING (true)
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Case members can view opinions" ON public.case_opinions;
CREATE POLICY "Users can view all opinions" ON public.case_opinions
    FOR SELECT USING (true);

DROP POLICY IF EXISTS "Case members can view case questions" ON public.case_questions;
CREATE POLICY "Users can view all case questions" ON public.case_questions
    FOR SELECT USING (true);

-- ---------------------------------------------------------------------------
-- can_view_case() -- no policies or view reference it any more
-- ---------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.can_view_case(uuid);

COMMIT;
