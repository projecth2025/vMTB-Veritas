-- Issue #91: enable Row Level Security on the case tables, so the database
-- itself -- not just the shapes of the queries the app happens to issue --
-- decides who may read and change a case.
--
-- Up to now these tables have been protected only by app code: `cases` and
-- `case_documents` carry dormant policies from 20260801155807_remote_schema.sql
-- with RLS never switched on, and case_additional_documents / case_follow_ups /
-- case_treatment_plans / case_treatment_followups / opinion_answers have no
-- policies at all. The blanket `GRANT ALL ... TO anon, authenticated` on top of
-- that means any signed-in user (or anyone holding the anon key) could read and
-- write every case in the system. This migration closes that.
--
-- Two adjacent gaps an unrelated user could still read or write once those
-- seven tables are closed are tightened here too: `mtb_cases` INSERT/DELETE
-- were open to any signed-in user, and `case_opinions` / `case_questions`
-- still carried the dormant USING (true) SELECT policies (RLS has been on
-- there since 2026-09-27).
--
-- ---------------------------------------------------------------------------
-- DEPENDENCY -- read this before applying
-- ---------------------------------------------------------------------------
-- Applies only after issue #90 has been deployed: VMTB-OCR2ANO-V2,
-- VMTB-EXTRACT-SUMMARIZE-V2 and VMTB-APPLY-REDACTION-CHANGES-V2 still
-- authenticate with SUPABASE_ANON_KEY and read/write `cases`,
-- `case_documents`, `case_additional_documents` directly (redaction_core.py).
-- Turning RLS on first would fail every pipeline run. #90 moves those Lambdas
-- to the service-role key, which bypasses RLS.
--
-- The RPCs are not a risk: every one of them that touches these tables is
-- SECURITY DEFINER with owner `postgres` (commit_case_edits,
-- create_case_with_initial_run, verify_case_summary, save_case_summary_edit,
-- archive_case, restore_case, start_regeneration, retry_case_run,
-- get_case_run_state, expire_all_stale_runs, generate_case_name, start_initial_run
-- and every pipeline_*), so they run straight through RLS and keep carrying
-- their own ownership checks. That is what the issue means by "writes that
-- already go through RPCs stay RPC-only": no new direct-write policy is added
-- for anything the browser only ever writes through one of them.
--
-- ---------------------------------------------------------------------------
-- The two predicates used below
-- ---------------------------------------------------------------------------
-- OWNER -- `owner_id = (SELECT public.effective_owner_id())`. Not auth.uid():
-- a site_data_coordinator acts for their linked clinician, so the actor and
-- the owner are different accounts (20260927_effective_owner_id_rls.sql is the
-- long explanation; every owner-scoped policy in this schema means this).
--
-- VIEWER (owner OR MTB member) -- public.can_view_case(case_id), one
-- SECURITY DEFINER helper shared by every member policy. It checks the same
-- three branches get_case_run_state() already uses, and for the same reason:
--     the case's owner (effective_owner_id())
--  OR a row in mtb_members for a board the case is shared into
--  OR the owner of such a board (board owners are never inserted into
--     mtb_members -- see createMTB -- so without this branch a board owner
--     who did not create the case would see none of its child rows).
-- Membership stays on auth.uid(): joining a board is a personal act, not one
-- performed on the clinician's behalf (20260927_effective_owner_id_rls.sql).
--
-- The helper has to be SECURITY DEFINER, not an inline EXISTS: a policy's
-- subquery runs with the caller's rights and is itself subject to RLS. Once
-- `cases` has owner-only SELECT, `EXISTS (SELECT 1 FROM public.cases ...)`
-- inside a member policy returns false for every member -- the case row is
-- invisible to them -- so members would get zero rows from every child table
-- even though they could see the mtb_cases row. Running as the table owner
-- (which bypasses RLS) lets the predicate resolve the case row, while
-- auth.uid() and effective_owner_id() still answer for the caller.
-- EXECUTE is granted to authenticated only (not PUBLIC/anon/service_role).
--
-- ---------------------------------------------------------------------------
-- patient_name: the hard rule
-- ---------------------------------------------------------------------------
-- patient_name must never reach a non-owner, through REST or Realtime. A
-- row-level SELECT policy returns every column, so `cases` deliberately gets
-- NO member SELECT policy at all: members read through cases_viewer_safe
-- (20260922_cases_patient_name_read_guard.sql, `security_invoker = false`,
-- which runs as its owner and so keeps working with RLS on). The view is
-- defined below in this migration with `WHERE public.can_view_case(c.id)` so
-- an unrelated signed-in user gets zero rows, and its patient_name mask uses
-- effective_owner_id() so a linked coordinator still sees the name. That is
-- the issue's "members reading through a view" option.
--
-- Realtime: `cases` is in the supabase_realtime publication, and
-- realtime.apply_rls() evaluates the subscriber's SELECT policies for an
-- RLS-enabled table. With no member policy on `cases`, a member's
-- postgres_changes subscription receives no INSERT and no UPDATE at all --
-- so no patient_name, and no case row either. The owner's own subscription
-- (filter owner_id=eq.<effective owner>) still passes the owner policy, so
-- owners and their linked coordinators keep their live updates, now
-- server-enforced instead of merely filtered. DELETEs bypass the RLS check
-- entirely (apply_rls's `if not is_rls_enabled or action = 'DELETE'`), but
-- on an RLS-enabled table the old_record is stripped to primary-key columns
-- whatever the replica identity, so what anyone else receives is one bare
-- uuid -- no patient_name, no case data. See "Realtime publication" in
-- docs/DATABASE_SCHEMA.md.
--
-- ---------------------------------------------------------------------------
-- Deliberately not in this migration
-- ---------------------------------------------------------------------------
-- * RLS on case_document_redactions / case_document_versions /
--   case_document_retention is issue #90's (20261015_redaction_tables_rls_grants.sql,
--   which activates the SELECT policies from 20260914_manual_redaction_editor.sql).
--   This migration does replace those three SELECT policies at the end, because
--   they have the same two flaws: the inline cases subquery dies under owner-only
--   `cases` RLS, and their owner branch uses auth.uid() instead of
--   effective_owner_id(), so coordinators would read zero rows.
-- * `mtb_cases` and `case_opinions` / `case_questions` keep the RLS switched
--   on by 20260927, but their wide-open policies are tightened here: the
--   mtb_cases INSERT/DELETE policies become owner/member checks and the two
--   opinions/questions SELECT policies use can_view_case(). case_pipeline_runs,
--   mtb_members, meeting_sessions / _participants and whatsapp_otps are other
--   issues' scope entirely.
-- * Table grants: left untouched (RLS is what now gates them). The only grant
--   this file adds is EXECUTE on can_view_case for authenticated.
--
-- Paired rollback: ../rollbacks/20261210_issue91_case_tables_rls_rollback.sql

-- ===========================================================================
-- can_view_case(p_case_id): the one predicate every member policy shares
-- ===========================================================================
CREATE OR REPLACE FUNCTION public.can_view_case(p_case_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM public.cases c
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

COMMENT ON FUNCTION public.can_view_case(uuid) IS
    'True when the calling user may view the case: the case owner (or their linked coordinator via effective_owner_id()), a member of an MTB the case is shared into, or that MTB''s owner. SECURITY DEFINER so policies can resolve the case row past owner-only RLS on cases.';

REVOKE ALL ON FUNCTION public.can_view_case(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.can_view_case(uuid) TO authenticated;

-- ===========================================================================
-- cases
-- ===========================================================================
-- Replaces all four dormant baseline policies, including "Users can view all
-- cases" (USING (true)), which is what made the table world-readable the
-- moment RLS was switched on.
ALTER TABLE public.cases ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view all cases" ON public.cases;
DROP POLICY IF EXISTS "Users can insert their own cases" ON public.cases;
DROP POLICY IF EXISTS "Users can update their own cases" ON public.cases;
DROP POLICY IF EXISTS "Owners can delete own cases" ON public.cases;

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

-- No member SELECT policy on `cases` -- that is the patient_name rule above,
-- not an oversight. Members read the row through cases_viewer_safe.

-- ===========================================================================
-- mtb_cases: sharing a case is an owner action
-- ===========================================================================
-- RLS has been on since 20260927, but its INSERT and DELETE policies only
-- checked auth.uid() IS NOT NULL -- any signed-in user could add any case to
-- any board, or remove any case from any board. Tighten them to the actors the
-- app actually uses:
--   INSERT: the caller owns the case (effective_owner_id) and is the board
--           owner (effective_owner_id, so an SDC acting for the linked
--           clinician still works) or a member of that board.
--   DELETE: the case owner or the board owner.
-- Membership stays on auth.uid(), like can_view_case() above. The RESTRICTIVE
-- "MTB expert cannot add cases to MTB" policy from 20260927 stays in place.
DROP POLICY IF EXISTS "Any authenticated user can add a case to MTB" ON public.mtb_cases;
CREATE POLICY "Case owner can add a case to their MTB" ON public.mtb_cases
  FOR INSERT WITH CHECK (
    EXISTS (
      SELECT 1
      FROM public.cases c
      JOIN public.mtbs m ON m.id = mtb_cases.mtb_id
      WHERE c.id = mtb_cases.case_id
        AND c.owner_id = (SELECT public.effective_owner_id())
        AND (
          m.owner_id = (SELECT public.effective_owner_id())
          OR EXISTS (
            SELECT 1 FROM public.mtb_members mm
            WHERE mm.mtb_id = m.id AND mm.user_id = auth.uid()
          )
        )
    )
  );

DROP POLICY IF EXISTS "Any authenticated user can remove a case from MTB" ON public.mtb_cases;
CREATE POLICY "Case or MTB owner can remove a case from MTB" ON public.mtb_cases
  FOR DELETE USING (
    EXISTS (
      SELECT 1 FROM public.cases c
      WHERE c.id = mtb_cases.case_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
    OR EXISTS (
      SELECT 1 FROM public.mtbs m
      WHERE m.id = mtb_cases.mtb_id
        AND m.owner_id = (SELECT public.effective_owner_id())
    )
  );

-- ===========================================================================
-- case_documents
-- ===========================================================================
-- SELECT for owner and viewer: CasesContext.getCaseById and Reports' snapshot
-- mode both read it for a non-owner. INSERT is the dormant baseline policy,
-- re-pointed at effective_owner_id so an SDC writing their clinician's case
-- is not newly blocked. DELETE is new and is what deleteCase's direct cascade
-- cleanup needs (it deletes child rows itself before the cases row). UPDATE is
-- absent on purpose: the browser never writes this table directly,
-- commit_case_edits and create_case_with_initial_run do, and they are
-- SECURITY DEFINER.
ALTER TABLE public.case_documents ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view all case documents" ON public.case_documents;
DROP POLICY IF EXISTS "Users can insert case documents" ON public.case_documents;

DROP POLICY IF EXISTS "Case owner or MTB member can view documents" ON public.case_documents;
CREATE POLICY "Case owner or MTB member can view documents" ON public.case_documents
  FOR SELECT USING (public.can_view_case(case_documents.case_id));

DROP POLICY IF EXISTS "Case owner can insert documents" ON public.case_documents;
CREATE POLICY "Case owner can insert documents" ON public.case_documents
  FOR INSERT WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.cases c
      WHERE c.id = case_documents.case_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

DROP POLICY IF EXISTS "Case owner can delete documents" ON public.case_documents;
CREATE POLICY "Case owner can delete documents" ON public.case_documents
  FOR DELETE USING (
    EXISTS (
      SELECT 1 FROM public.cases c
      WHERE c.id = case_documents.case_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

-- ===========================================================================
-- case_additional_documents
-- ===========================================================================
-- No policies existed at all. Reads only: Reports' notes panel reads it for
-- any viewer who opens the tab outside snapshot mode, so owner AND viewer get
-- SELECT. Every write is RPC (commit_case_edits' p_additional_data,
-- create_case_with_initial_run's p_case_explanation) -- RPC-only.
ALTER TABLE public.case_additional_documents ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Case owner or MTB member can view additional documents" ON public.case_additional_documents;
CREATE POLICY "Case owner or MTB member can view additional documents" ON public.case_additional_documents
  FOR SELECT USING (public.can_view_case(case_additional_documents.case_id));

-- ===========================================================================
-- case_follow_ups
-- ===========================================================================
-- No policies existed at all. SELECT for owner and viewer because
-- CasesContext.getCaseById fetches follow-ups on every case page load, for a
-- non-owner exactly as for an owner. The writes are owner-only: addFollowUp
-- exists in the context today but is wired to nothing, and it has no owner
-- gate of its own -- the policy is what would enforce one if it is ever
-- connected.
ALTER TABLE public.case_follow_ups ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Case owner or MTB member can view follow-ups" ON public.case_follow_ups;
CREATE POLICY "Case owner or MTB member can view follow-ups" ON public.case_follow_ups
  FOR SELECT USING (public.can_view_case(case_follow_ups.case_id));

DROP POLICY IF EXISTS "Case owner can insert follow-ups" ON public.case_follow_ups;
CREATE POLICY "Case owner can insert follow-ups" ON public.case_follow_ups
  FOR INSERT WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.cases c
      WHERE c.id = case_follow_ups.case_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

DROP POLICY IF EXISTS "Case owner can update follow-ups" ON public.case_follow_ups;
CREATE POLICY "Case owner can update follow-ups" ON public.case_follow_ups
  FOR UPDATE USING (
    EXISTS (
      SELECT 1 FROM public.cases c
      WHERE c.id = case_follow_ups.case_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.cases c
      WHERE c.id = case_follow_ups.case_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

DROP POLICY IF EXISTS "Case owner can delete follow-ups" ON public.case_follow_ups;
CREATE POLICY "Case owner can delete follow-ups" ON public.case_follow_ups
  FOR DELETE USING (
    EXISTS (
      SELECT 1 FROM public.cases c
      WHERE c.id = case_follow_ups.case_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

-- ===========================================================================
-- case_treatment_plans / case_treatment_followups
-- ===========================================================================
-- No policies existed on either -- and docs/LEGACY_AND_KNOWN_ISSUES.md calls
-- out these two as holding clinical treatment data with nothing gating them.
--
-- SELECT is owner AND viewer on purpose: the Treatment & Follow-up tab is
-- rendered for non-owners too (ViewCase mounts it with isOwner, and the tab
-- unlocks on first verification rather than on ownership), and fetchData
-- reads both tables on mount before it ever looks at isOwner. The writes are
-- all guarded by isOwner in TreatmentPlanFollowUp, so they map to owner-only
-- policies here.
ALTER TABLE public.case_treatment_plans ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.case_treatment_followups ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Case owner or MTB member can view treatment plans" ON public.case_treatment_plans;
CREATE POLICY "Case owner or MTB member can view treatment plans" ON public.case_treatment_plans
  FOR SELECT USING (public.can_view_case(case_treatment_plans.case_id));

DROP POLICY IF EXISTS "Case owner can insert treatment plans" ON public.case_treatment_plans;
CREATE POLICY "Case owner can insert treatment plans" ON public.case_treatment_plans
  FOR INSERT WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.cases c
      WHERE c.id = case_treatment_plans.case_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

DROP POLICY IF EXISTS "Case owner can update treatment plans" ON public.case_treatment_plans;
CREATE POLICY "Case owner can update treatment plans" ON public.case_treatment_plans
  FOR UPDATE USING (
    EXISTS (
      SELECT 1 FROM public.cases c
      WHERE c.id = case_treatment_plans.case_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.cases c
      WHERE c.id = case_treatment_plans.case_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

DROP POLICY IF EXISTS "Case owner can delete treatment plans" ON public.case_treatment_plans;
CREATE POLICY "Case owner can delete treatment plans" ON public.case_treatment_plans
  FOR DELETE USING (
    EXISTS (
      SELECT 1 FROM public.cases c
      WHERE c.id = case_treatment_plans.case_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

-- case_treatment_followups has no case_id of its own -- it hangs off
-- treatment_plan_id, which is the only path from a follow-up row to its case
-- (ON DELETE CASCADE from case_treatment_plans), so every predicate below
-- hops through the plan first.
DROP POLICY IF EXISTS "Case owner or MTB member can view treatment follow-ups" ON public.case_treatment_followups;
CREATE POLICY "Case owner or MTB member can view treatment follow-ups" ON public.case_treatment_followups
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM public.case_treatment_plans p
      WHERE p.id = case_treatment_followups.treatment_plan_id
        AND public.can_view_case(p.case_id)
    )
  );

DROP POLICY IF EXISTS "Case owner can insert treatment follow-ups" ON public.case_treatment_followups;
CREATE POLICY "Case owner can insert treatment follow-ups" ON public.case_treatment_followups
  FOR INSERT WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.cases c
      JOIN public.case_treatment_plans p ON p.case_id = c.id
      WHERE p.id = case_treatment_followups.treatment_plan_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

DROP POLICY IF EXISTS "Case owner can update treatment follow-ups" ON public.case_treatment_followups;
CREATE POLICY "Case owner can update treatment follow-ups" ON public.case_treatment_followups
  FOR UPDATE USING (
    EXISTS (
      SELECT 1 FROM public.cases c
      JOIN public.case_treatment_plans p ON p.case_id = c.id
      WHERE p.id = case_treatment_followups.treatment_plan_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.cases c
      JOIN public.case_treatment_plans p ON p.case_id = c.id
      WHERE p.id = case_treatment_followups.treatment_plan_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

DROP POLICY IF EXISTS "Case owner can delete treatment follow-ups" ON public.case_treatment_followups;
CREATE POLICY "Case owner can delete treatment follow-ups" ON public.case_treatment_followups
  FOR DELETE USING (
    EXISTS (
      SELECT 1 FROM public.cases c
      JOIN public.case_treatment_plans p ON p.case_id = c.id
      WHERE p.id = case_treatment_followups.treatment_plan_id
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

-- ===========================================================================
-- opinion_answers
-- ===========================================================================
-- No policies existed at all, and the table is referenced by no application
-- code anywhere in the repo (only its DDL and its blanket grants) -- so the
-- member branch is left out: there is no member UI to serve. Owner-only CRUD
-- keeps the rows reachable for whoever wires it up, and unreachable for
-- everyone else, which is strictly better than today's GRANT ALL to anon.
--
-- The row's case is reached through opinion_id OR question_id (both foreign
-- keys are nullable, and the table carries no case_id of its own), hence the
-- two LEFT JOINs and COALESCE: an answer with neither pointer names no case,
-- so it resolves to no owner and stays invisible to everyone but service_role.
ALTER TABLE public.opinion_answers ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Case owner can view opinion answers" ON public.opinion_answers;
CREATE POLICY "Case owner can view opinion answers" ON public.opinion_answers
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM public.cases c
      LEFT JOIN public.case_opinions o ON o.id = opinion_answers.opinion_id
      LEFT JOIN public.case_questions q ON q.id = opinion_answers.question_id
      WHERE c.id = COALESCE(o.case_id, q.case_id)
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

DROP POLICY IF EXISTS "Case owner can insert opinion answers" ON public.opinion_answers;
CREATE POLICY "Case owner can insert opinion answers" ON public.opinion_answers
  FOR INSERT WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.cases c
      LEFT JOIN public.case_opinions o ON o.id = opinion_answers.opinion_id
      LEFT JOIN public.case_questions q ON q.id = opinion_answers.question_id
      WHERE c.id = COALESCE(o.case_id, q.case_id)
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

DROP POLICY IF EXISTS "Case owner can update opinion answers" ON public.opinion_answers;
CREATE POLICY "Case owner can update opinion answers" ON public.opinion_answers
  FOR UPDATE USING (
    EXISTS (
      SELECT 1 FROM public.cases c
      LEFT JOIN public.case_opinions o ON o.id = opinion_answers.opinion_id
      LEFT JOIN public.case_questions q ON q.id = opinion_answers.question_id
      WHERE c.id = COALESCE(o.case_id, q.case_id)
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.cases c
      LEFT JOIN public.case_opinions o ON o.id = opinion_answers.opinion_id
      LEFT JOIN public.case_questions q ON q.id = opinion_answers.question_id
      WHERE c.id = COALESCE(o.case_id, q.case_id)
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

DROP POLICY IF EXISTS "Case owner can delete opinion answers" ON public.opinion_answers;
CREATE POLICY "Case owner can delete opinion answers" ON public.opinion_answers
  FOR DELETE USING (
    EXISTS (
      SELECT 1 FROM public.cases c
      LEFT JOIN public.case_opinions o ON o.id = opinion_answers.opinion_id
      LEFT JOIN public.case_questions q ON q.id = opinion_answers.question_id
      WHERE c.id = COALESCE(o.case_id, q.case_id)
        AND c.owner_id = (SELECT public.effective_owner_id())
    )
  );

-- ===========================================================================
-- case_opinions / case_questions: scope SELECT to the case viewer
-- ===========================================================================
-- Both tables were enabled 2026-09-27 but kept the dormant USING (true)
-- SELECT policies from the baseline dump, so any signed-in user could read
-- every opinion and question in the system. Replace those two policies with
-- can_view_case(); their INSERT/DELETE/UPDATE policies are unchanged.
DROP POLICY IF EXISTS "Users can view all opinions" ON public.case_opinions;
CREATE POLICY "Case members can view opinions" ON public.case_opinions
  FOR SELECT USING (public.can_view_case(case_opinions.case_id));

DROP POLICY IF EXISTS "Users can view all case questions" ON public.case_questions;
CREATE POLICY "Case members can view case questions" ON public.case_questions
  FOR SELECT USING (public.can_view_case(case_questions.case_id));

-- ===========================================================================
-- case_document_* SELECT policies from issue #90 (#99)
-- ===========================================================================
-- These three tables belong to issue #90, which turns RLS on for them in
-- 20261015_redaction_tables_rls_grants.sql and thereby activates the SELECT
-- policies from 20260914_manual_redaction_editor.sql. Those policies ask
-- `EXISTS (SELECT 1 FROM public.cases ...)` under the caller's RLS -- the
-- same flaw as the child-table policies above, now that `cases` is owner-only
-- -- and their owner branch uses auth.uid(), so a linked coordinator reads
-- zero rows too. Replace them with the shared helper.
DROP POLICY IF EXISTS "Case members can view redactions" ON public.case_document_redactions;
CREATE POLICY "Case members can view redactions"
    ON public.case_document_redactions
    FOR SELECT
    USING (public.can_view_case(case_document_redactions.case_id));

DROP POLICY IF EXISTS "Case members can view document versions" ON public.case_document_versions;
CREATE POLICY "Case members can view document versions"
    ON public.case_document_versions
    FOR SELECT
    USING (public.can_view_case(case_document_versions.case_id));

DROP POLICY IF EXISTS "Case members can view document retention" ON public.case_document_retention;
CREATE POLICY "Case members can view document retention"
    ON public.case_document_retention
    FOR SELECT
    USING (public.can_view_case(case_document_retention.case_id));

-- ===========================================================================
-- cases_viewer_safe: scope rows to can_view_case, coordinator-aware name mask
-- ===========================================================================
-- The view is security_invoker = false, so it runs as its owner and reads
-- `cases` past RLS. Without a WHERE clause it would hand every case row (bar
-- patient_name) to every signed-in user -- exactly the hole enabling RLS on
-- `cases` is meant to close. The WHERE clause runs the same helper the
-- policies use, so an unrelated user gets zero rows and members/owners keep
-- the rows they had. The patient_name mask uses effective_owner_id() (not
-- auth.uid()) so a linked coordinator still sees their clinician's patient
-- names, matching every owner policy in this file.
CREATE OR REPLACE VIEW public.cases_viewer_safe
WITH (security_invoker = false)
AS
select
  c.id,
  c.owner_id,
  c.case_name,
  case when c.owner_id = public.effective_owner_id() then c.patient_name else null end as patient_name,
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
from public.cases c
where public.can_view_case(c.id);

COMMENT ON VIEW public.cases_viewer_safe IS
    'Read-only projection of cases for the signed-in caller: rows are scoped by public.can_view_case (owner/coordinator, MTB member, or board owner), and patient_name is nulled unless the caller is the effective owner.';
