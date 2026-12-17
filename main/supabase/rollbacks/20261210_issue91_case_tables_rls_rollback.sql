-- Rollback for 20261210_issue91_case_tables_rls.sql.
--
-- Turns RLS back off on the seven case tables and restores exactly the
-- policies that existed before it. That re-opens every case in the system to
-- any signed-in user (and to anyone holding the anon key, through the blanket
-- GRANT ALL that this migration deliberately did not touch) -- including
-- `cases.patient_name`, which the app's own read paths will still mask through
-- cases_viewer_safe but a raw REST call no longer will.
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
-- Nothing here restores grants, because nothing in the migration changed any.

BEGIN;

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

COMMIT;
