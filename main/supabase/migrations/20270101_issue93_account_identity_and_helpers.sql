-- Issue #93, part 1: account identity anchor and active-account gating.
--
-- Account deletion must not delete (or cascade through) the data other people
-- depend on. The account's profiles row becomes the permanent anchor for every
-- row the account touched: user foreign keys point at profiles(id) with NO
-- ACTION instead of auth.users(id) with CASCADE, and the profiles row itself
-- survives deletion of the auth.users row (the scrubbed "Deleted user" row).
--
-- This part lays the foundation:
--   * profiles.deleted_at / erased_at, and the helper predicates the database
--     uses to hide deleted, frozen and pending accounts.
--   * Repointed foreign keys (no CASCADE from auth.users, no blocking FKs).
--   * cases.deleted_with_account_at for "delete my cases" (hidden immediately).
--   * mtbs.closed_at and mtb_members.is_co_owner columns (rules in part 2).
--   * RLS/helper changes so a deleted account can read/change nothing, hidden
--     cases are invisible, kept cases are read-only, and patient_name is
--     masked for everyone but an active effective owner.
--
-- Paired rollback: ../rollbacks/20270101_issue93_account_identity_and_helpers_rollback.sql

-- ---------------------------------------------------------------------------
-- 1. New columns
-- ---------------------------------------------------------------------------
ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS deleted_at timestamptz,
  ADD COLUMN IF NOT EXISTS erased_at timestamptz;

ALTER TABLE public.cases
  ADD COLUMN IF NOT EXISTS deleted_with_account_at timestamptz;

ALTER TABLE public.mtbs
  ADD COLUMN IF NOT EXISTS closed_at timestamptz;

ALTER TABLE public.mtb_members
  ADD COLUMN IF NOT EXISTS is_co_owner boolean NOT NULL DEFAULT false;

COMMENT ON COLUMN public.profiles.deleted_at IS
  'Set immediately when the account starts deletion (pending 30-day restore window); NULL otherwise.';
COMMENT ON COLUMN public.profiles.erased_at IS
  'Set on day 30 when the account is permanently erased; profile row remains scrubbed as the row id anchor.';
COMMENT ON COLUMN public.cases.deleted_with_account_at IS
  'Set when the owner ticked "delete my cases" during account deletion: hidden immediately, erased on day 30.';
COMMENT ON COLUMN public.mtbs.closed_at IS
  'Set when a board closed after its owner left with no eligible successor. Closed boards are read-only.';
COMMENT ON COLUMN public.mtb_members.is_co_owner IS
  'Co-owner flag; co-owners have member powers and are first in line for ownership handover.';

-- ---------------------------------------------------------------------------
-- 2. Repoint user foreign keys at profiles(id), ON DELETE NO ACTION
-- ---------------------------------------------------------------------------
-- profiles.id itself is no longer tied to auth.users: removing the sign-in
-- account on day 30 must leave the scrubbed profile row behind.
ALTER TABLE public.profiles DROP CONSTRAINT IF EXISTS profiles_id_fkey;

ALTER TABLE public.cases DROP CONSTRAINT IF EXISTS cases_owner_id_fkey;
ALTER TABLE public.cases
  ADD CONSTRAINT cases_owner_id_fkey
  FOREIGN KEY (owner_id) REFERENCES public.profiles(id) ON DELETE NO ACTION;

ALTER TABLE public.mtbs DROP CONSTRAINT IF EXISTS mtbs_owner_id_fkey;
ALTER TABLE public.mtbs
  ADD CONSTRAINT mtbs_owner_id_fkey
  FOREIGN KEY (owner_id) REFERENCES public.profiles(id) ON DELETE NO ACTION;

-- case_opinions historically carried two identical CASCADE FKs to auth.users.
ALTER TABLE public.case_opinions DROP CONSTRAINT IF EXISTS case_opinions_user_id_fkey;
ALTER TABLE public.case_opinions DROP CONSTRAINT IF EXISTS fk_case_opinions_user;
ALTER TABLE public.case_opinions
  ADD CONSTRAINT case_opinions_user_id_fkey
  FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE NO ACTION;

ALTER TABLE public.mtb_members DROP CONSTRAINT IF EXISTS mtb_members_user_id_fkey;
ALTER TABLE public.mtb_members
  ADD CONSTRAINT mtb_members_user_id_fkey
  FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE NO ACTION;

ALTER TABLE public.feedback DROP CONSTRAINT IF EXISTS feedback_user_id_fkey;
ALTER TABLE public.feedback
  ADD CONSTRAINT feedback_user_id_fkey
  FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE NO ACTION;

ALTER TABLE public.speech_transcriptions DROP CONSTRAINT IF EXISTS speech_transcriptions_user_id_fkey;
ALTER TABLE public.speech_transcriptions
  ADD CONSTRAINT speech_transcriptions_user_id_fkey
  FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE NO ACTION;

ALTER TABLE public.case_follow_ups DROP CONSTRAINT IF EXISTS case_follow_ups_created_by_fkey;
ALTER TABLE public.case_follow_ups
  ADD CONSTRAINT case_follow_ups_created_by_fkey
  FOREIGN KEY (created_by) REFERENCES public.profiles(id) ON DELETE NO ACTION;

ALTER TABLE public.case_document_redactions DROP CONSTRAINT IF EXISTS case_document_redactions_created_by_fkey;
ALTER TABLE public.case_document_redactions
  ADD CONSTRAINT case_document_redactions_created_by_fkey
  FOREIGN KEY (created_by) REFERENCES public.profiles(id) ON DELETE NO ACTION;

ALTER TABLE public.case_document_redactions DROP CONSTRAINT IF EXISTS case_document_redactions_removed_by_fkey;
ALTER TABLE public.case_document_redactions
  ADD CONSTRAINT case_document_redactions_removed_by_fkey
  FOREIGN KEY (removed_by) REFERENCES public.profiles(id) ON DELETE NO ACTION;

ALTER TABLE public.case_document_versions DROP CONSTRAINT IF EXISTS case_document_versions_created_by_fkey;
ALTER TABLE public.case_document_versions
  ADD CONSTRAINT case_document_versions_created_by_fkey
  FOREIGN KEY (created_by) REFERENCES public.profiles(id) ON DELETE NO ACTION;

ALTER TABLE public.meeting_join_tickets DROP CONSTRAINT IF EXISTS meeting_join_tickets_user_id_fkey;
ALTER TABLE public.meeting_join_tickets
  ADD CONSTRAINT meeting_join_tickets_user_id_fkey
  FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE NO ACTION;

ALTER TABLE public.meeting_participants DROP CONSTRAINT IF EXISTS meeting_participants_user_id_fkey;
ALTER TABLE public.meeting_participants
  ADD CONSTRAINT meeting_participants_user_id_fkey
  FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE NO ACTION;

-- ---------------------------------------------------------------------------
-- 3. Account-state helpers
-- ---------------------------------------------------------------------------
-- All SECURITY DEFINER: RLS policies call them, and policies must be able to
-- resolve profiles/cases rows without recursing through the caller's own RLS.
CREATE OR REPLACE FUNCTION public.is_account_active(p_user_id uuid DEFAULT auth.uid())
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM public.profiles p
        WHERE p.id = p_user_id
          AND p.deleted_at IS NULL
          AND p.erased_at IS NULL
          AND (
              p.role <> 'site_data_coordinator'
              OR EXISTS (
                  SELECT 1 FROM public.profiles c
                  WHERE c.id = p.linked_clinician_id
                    AND c.deleted_at IS NULL
                    AND c.erased_at IS NULL
              )
          )
    );
$$;

COMMENT ON FUNCTION public.is_account_active(uuid) IS
    'True when the profile exists, is not pending deletion/erased, and (for a coordinator) its linked clinician is still active.';

CREATE OR REPLACE FUNCTION public.is_account_frozen(p_user_id uuid DEFAULT auth.uid())
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM public.profiles p
        WHERE p.id = p_user_id
          AND p.deleted_at IS NULL
          AND p.erased_at IS NULL
          AND p.role = 'site_data_coordinator'
          AND NOT EXISTS (
              SELECT 1 FROM public.profiles c
              WHERE c.id = p.linked_clinician_id
                AND c.deleted_at IS NULL
                AND c.erased_at IS NULL
          )
    );
$$;

CREATE OR REPLACE FUNCTION public.profile_self_write_allowed(p_user_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT NOT EXISTS (
        SELECT 1 FROM public.profiles p
        WHERE p.id = p_user_id
          AND (p.deleted_at IS NOT NULL OR p.erased_at IS NOT NULL)
    );
$$;

CREATE OR REPLACE FUNCTION public.effective_owner_id()
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT CASE
        WHEN p.deleted_at IS NOT NULL OR p.erased_at IS NOT NULL THEN NULL
        WHEN p.role = 'site_data_coordinator' THEN (
            SELECT c.id
            FROM public.profiles c
            WHERE c.id = p.linked_clinician_id
              AND c.deleted_at IS NULL
              AND c.erased_at IS NULL
        )
        ELSE p.id
    END
    FROM public.profiles p
    WHERE p.id = auth.uid();
$$;

COMMENT ON FUNCTION public.effective_owner_id() IS
    'The active account a request acts as: the caller for clinicians/experts, the linked clinician for an active coordinator; NULL when the caller is deleted, pending deletion, erased or frozen.';

CREATE OR REPLACE FUNCTION public.is_mtb_member(p_mtb_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT public.is_account_active()
       AND EXISTS (
           SELECT 1 FROM public.mtb_members
           WHERE mtb_id = p_mtb_id
             AND user_id = auth.uid()
       );
$$;

CREATE OR REPLACE FUNCTION public.is_mtb_owner(p_mtb_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT public.is_account_active()
       AND EXISTS (
           SELECT 1 FROM public.mtbs m
           WHERE m.id = p_mtb_id
             AND m.closed_at IS NULL
             AND m.owner_id = public.effective_owner_id()
       );
$$;

CREATE OR REPLACE FUNCTION public.can_edit_case(p_case_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT public.is_account_active()
       AND EXISTS (
           SELECT 1 FROM public.cases c
           WHERE c.id = p_case_id
             AND c.deleted_with_account_at IS NULL
             AND c.owner_id = public.effective_owner_id()
       );
$$;

CREATE OR REPLACE FUNCTION public.can_view_case(p_case_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT public.is_account_active()
       AND EXISTS (
           SELECT 1
           FROM public.cases c
           WHERE c.id = p_case_id
             AND c.deleted_with_account_at IS NULL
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

CREATE OR REPLACE FUNCTION public.get_deleted_account_ids(p_user_ids uuid[])
RETURNS SETOF uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT x
    FROM unnest(coalesce(p_user_ids, '{}'::uuid[])) AS x
    WHERE NOT EXISTS (
        SELECT 1 FROM public.profiles p
        WHERE p.id = x
          AND p.deleted_at IS NULL
          AND p.erased_at IS NULL
    );
$$;

-- Policy helpers are callable by both signed-in and anon roles so an anon
-- query fails closed (zero rows) instead of a permission error; the SQL
-- itself returns false without auth.uid().
GRANT EXECUTE ON FUNCTION public.is_account_active(uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_account_frozen(uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.profile_self_write_allowed(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.effective_owner_id() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_mtb_member(uuid) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_mtb_owner(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.can_edit_case(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.can_view_case(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_deleted_account_ids(uuid[]) TO authenticated;

-- ---------------------------------------------------------------------------
-- 4. Server-owned account columns and profile trigger updates
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.profiles_guard_identity_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
    v_is_server BOOLEAN := current_user IN ('service_role', 'postgres', 'supabase_admin');
BEGIN
    IF NOT v_is_server THEN
        IF TG_OP = 'INSERT' THEN
            NEW.role := 'clinician';
            NEW.linked_clinician_id := NULL;
            NEW.whatsapp_verified := false;
            NEW.whatsapp_number := NULL;
            NEW.deleted_at := NULL;
            NEW.erased_at := NULL;
            RETURN NEW;
        END IF;

        IF NEW.role                IS DISTINCT FROM OLD.role
        OR NEW.linked_clinician_id IS DISTINCT FROM OLD.linked_clinician_id
        OR NEW.whatsapp_verified   IS DISTINCT FROM OLD.whatsapp_verified
        OR NEW.whatsapp_number     IS DISTINCT FROM OLD.whatsapp_number
        OR NEW.deleted_at          IS DISTINCT FROM OLD.deleted_at
        OR NEW.erased_at           IS DISTINCT FROM OLD.erased_at THEN
            RAISE EXCEPTION
                'profiles: role, linked_clinician_id, whatsapp fields and account deletion fields are set server-side only'
                USING ERRCODE = '42501';
        END IF;

        RETURN NEW;
    END IF;

    -- Server-side writers: keep registration roles immutable, except during
    -- account erasure (which clears the coordinator link) or restore.
    IF TG_OP = 'UPDATE'
       AND OLD.whatsapp_verified IS TRUE
       AND coalesce(current_setting('app.account_deletion', true), '') <> 'on'
       AND NEW.erased_at IS NULL THEN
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
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF OLD.whatsapp_verified IS TRUE
       AND coalesce(current_setting('app.account_deletion', true), '') <> 'on'
       AND NEW.erased_at IS NULL THEN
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

-- profiles: enable RLS and make own-row access depend on the account being
-- active. A pending-deleted or frozen account reads/changes nothing.
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS profiles_select_own ON public.profiles;
DROP POLICY IF EXISTS profiles_insert_own ON public.profiles;
DROP POLICY IF EXISTS profiles_update_own ON public.profiles;
DROP POLICY IF EXISTS profiles_delete_own ON public.profiles;
DROP POLICY IF EXISTS "Users can view all profiles" ON public.profiles;
DROP POLICY IF EXISTS "Users can insert their own profile" ON public.profiles;
DROP POLICY IF EXISTS "Users can update their own profile" ON public.profiles;
DROP POLICY IF EXISTS "Users can update own profile" ON public.profiles;

CREATE POLICY profiles_select_own ON public.profiles
    FOR SELECT TO authenticated
    USING (id = (SELECT auth.uid()) AND public.is_account_active(id));

CREATE POLICY profiles_insert_own ON public.profiles
    FOR INSERT TO authenticated
    WITH CHECK (id = (SELECT auth.uid()) AND public.profile_self_write_allowed(id));

CREATE POLICY profiles_update_own ON public.profiles
    FOR UPDATE TO authenticated
    USING (id = (SELECT auth.uid()) AND public.is_account_active(id))
    WITH CHECK (id = (SELECT auth.uid()) AND public.is_account_active(id));

REVOKE DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.profiles FROM authenticated;
REVOKE ALL ON public.profiles FROM anon;
REVOKE ALL (id, full_name, profession, created_at, hospital, updated_at,
            whatsapp_number, whatsapp_opt_in, whatsapp_verified, avatar_key,
            onboarding_seen, onboarding_ended_at, theme_preference,
            onboarding_test_restart, onboarding_test_reset_for, role,
            linked_clinician_id, deleted_at, erased_at)
  ON public.profiles FROM anon;
-- New lifecycle columns stay ungranted to clients (RLS trigger also guards).
REVOKE INSERT (deleted_at, erased_at), UPDATE (deleted_at, erased_at)
  ON public.profiles FROM authenticated;

-- Prevent a client from marking its own case as deleted-with-account.
CREATE OR REPLACE FUNCTION public.cases_guard_account_deleted_column()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
    v_is_server BOOLEAN := current_user IN ('service_role', 'postgres', 'supabase_admin');
BEGIN
    IF NOT v_is_server THEN
        IF TG_OP = 'INSERT' THEN
            NEW.deleted_with_account_at := NULL;
        ELSIF NEW.deleted_with_account_at IS DISTINCT FROM OLD.deleted_with_account_at THEN
            RAISE EXCEPTION 'cases: deleted_with_account_at is set server-side only'
                USING ERRCODE = '42501';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_cases_guard_account_deleted_column ON public.cases;
CREATE TRIGGER trg_cases_guard_account_deleted_column
    BEFORE INSERT OR UPDATE ON public.cases
    FOR EACH ROW EXECUTE FUNCTION public.cases_guard_account_deleted_column();

-- ---------------------------------------------------------------------------
-- 5. Case RLS and view: activeness, hidden cases, masked patient name
-- ---------------------------------------------------------------------------
ALTER TABLE public.cases ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Case owner can view own cases" ON public.cases;
CREATE POLICY "Case owner can view own cases" ON public.cases
  FOR SELECT USING (
    deleted_with_account_at IS NULL
    AND owner_id = (SELECT public.effective_owner_id())
  );

DROP POLICY IF EXISTS "Case owner can insert own cases" ON public.cases;
CREATE POLICY "Case owner can insert own cases" ON public.cases
  FOR INSERT WITH CHECK (
    deleted_with_account_at IS NULL
    AND public.is_account_active()
    AND owner_id = (SELECT public.effective_owner_id())
  );

DROP POLICY IF EXISTS "Case owner can update own cases" ON public.cases;
CREATE POLICY "Case owner can update own cases" ON public.cases
  FOR UPDATE USING (
    deleted_with_account_at IS NULL
    AND owner_id = (SELECT public.effective_owner_id())
    AND public.is_account_active()
  )
  WITH CHECK (
    deleted_with_account_at IS NULL
    AND owner_id = (SELECT public.effective_owner_id())
    AND public.is_account_active()
  );

DROP POLICY IF EXISTS "Case owner can delete own cases" ON public.cases;
CREATE POLICY "Case owner can delete own cases" ON public.cases
  FOR DELETE USING (
    deleted_with_account_at IS NULL
    AND owner_id = (SELECT public.effective_owner_id())
    AND public.is_account_active()
  );

-- mtb_cases: hide ticked cases, require an active open board.
DROP POLICY IF EXISTS "MTB members can view MTB cases" ON public.mtb_cases;
CREATE POLICY "MTB members can view MTB cases" ON public.mtb_cases
  FOR SELECT USING (
    public.is_mtb_member(mtb_cases.mtb_id)
    AND EXISTS (
      SELECT 1 FROM public.cases c
      WHERE c.id = mtb_cases.case_id
        AND c.deleted_with_account_at IS NULL
    )
  );

DROP POLICY IF EXISTS "MTB owner can view own MTB cases" ON public.mtb_cases;
CREATE POLICY "MTB owner can view own MTB cases" ON public.mtb_cases
  FOR SELECT USING (
    EXISTS (
      SELECT 1
      FROM public.mtbs m
      JOIN public.cases c ON c.id = mtb_cases.case_id
      WHERE m.id = mtb_cases.mtb_id
        AND m.closed_at IS NULL
        AND m.owner_id = (SELECT public.effective_owner_id())
        AND c.deleted_with_account_at IS NULL
    )
  );

DROP POLICY IF EXISTS "Case owner can add a case to their MTB" ON public.mtb_cases;
CREATE POLICY "Case owner can add a case to their MTB" ON public.mtb_cases
  FOR INSERT WITH CHECK (
    public.is_account_active()
    AND EXISTS (
      SELECT 1
      FROM public.cases c
      JOIN public.mtbs m ON m.id = mtb_cases.mtb_id
      WHERE c.id = mtb_cases.case_id
        AND c.deleted_with_account_at IS NULL
        AND m.closed_at IS NULL
        AND c.owner_id = (SELECT public.effective_owner_id())
        AND (
          m.owner_id = (SELECT public.effective_owner_id())
          OR public.is_mtb_member(m.id)
        )
    )
  );

DROP POLICY IF EXISTS "Case or MTB owner can remove a case from MTB" ON public.mtb_cases;
CREATE POLICY "Case or MTB owner can remove a case from MTB" ON public.mtb_cases
  FOR DELETE USING (
    public.is_account_active()
    AND EXISTS (
      SELECT 1
      FROM public.mtbs m
      JOIN public.cases c ON c.id = mtb_cases.case_id
      WHERE m.id = mtb_cases.mtb_id
        AND m.closed_at IS NULL
        AND c.deleted_with_account_at IS NULL
        AND (
          c.owner_id = (SELECT public.effective_owner_id())
          OR (
            m.owner_id = (SELECT public.effective_owner_id())
            AND public.is_account_active(c.owner_id)
          )
        )
    )
  );

-- case_opinions: active members may post/reply on visible cases; a closed
-- board's opinions are frozen; kept cases owned by a deleted account stay
-- readable and open to opinions/replies (can_view_case), but never editable.
DROP POLICY IF EXISTS "Users can insert their own opinions" ON public.case_opinions;
CREATE POLICY "Users can insert their own opinions" ON public.case_opinions
  FOR INSERT WITH CHECK (
    auth.uid() IS NOT NULL
    AND auth.uid() = user_id
    AND public.is_account_active()
    AND public.can_view_case(case_id)
    AND (
      mtb_id IS NULL
      OR EXISTS (
        SELECT 1 FROM public.mtbs m
        WHERE m.id = case_opinions.mtb_id
          AND m.closed_at IS NULL
          AND (
            m.owner_id = (SELECT public.effective_owner_id())
            OR public.is_mtb_member(m.id)
          )
      )
    )
    AND (
      parent_id IS NULL
      OR NOT EXISTS (
        SELECT 1 FROM public.case_opinions p
        JOIN public.mtbs m ON m.id = p.mtb_id
        WHERE p.id = case_opinions.parent_id
          AND m.closed_at IS NOT NULL
      )
    )
  );

DROP POLICY IF EXISTS "Author can update own opinion" ON public.case_opinions;
CREATE POLICY "Author can update own opinion" ON public.case_opinions
  FOR UPDATE USING (
    auth.uid() IS NOT NULL
    AND auth.uid() = user_id
    AND public.is_account_active()
    AND public.can_view_case(case_id)
    AND (
      mtb_id IS NULL
      OR EXISTS (
        SELECT 1 FROM public.mtbs m
        WHERE m.id = case_opinions.mtb_id
          AND m.closed_at IS NULL
      )
    )
  )
  WITH CHECK (
    auth.uid() IS NOT NULL
    AND auth.uid() = user_id
    AND public.is_account_active()
    AND public.can_view_case(case_id)
    AND (
      mtb_id IS NULL
      OR EXISTS (
        SELECT 1 FROM public.mtbs m
        WHERE m.id = case_opinions.mtb_id
          AND m.closed_at IS NULL
      )
    )
  );

DROP POLICY IF EXISTS "Case owner can delete case opinions" ON public.case_opinions;
CREATE POLICY "Case owner can delete case opinions" ON public.case_opinions
  FOR DELETE USING (
    public.can_edit_case(case_id)
    AND (
      mtb_id IS NULL
      OR EXISTS (
        SELECT 1 FROM public.mtbs m
        WHERE m.id = case_opinions.mtb_id
          AND m.closed_at IS NULL
      )
    )
  );

-- case_questions: only the active case owner (or active linked coordinator).
DROP POLICY IF EXISTS "Users can insert case questions" ON public.case_questions;
CREATE POLICY "Users can insert case questions" ON public.case_questions
  FOR INSERT WITH CHECK (
    auth.uid() IS NOT NULL
    AND public.can_edit_case(case_id)
  );

DROP POLICY IF EXISTS "Case owner can delete case questions" ON public.case_questions;
CREATE POLICY "Case owner can delete case questions" ON public.case_questions
  FOR DELETE USING (public.can_edit_case(case_id));

-- case_pipeline_runs: only an active editable owner.
DROP POLICY IF EXISTS "Case owner can read pipeline runs" ON public.case_pipeline_runs;
CREATE POLICY "Case owner can read pipeline runs" ON public.case_pipeline_runs
  FOR SELECT USING (public.can_edit_case(case_id));

-- Child owner-write policies: replace auth.uid()/effective checks with
-- can_edit_case so a hidden or deleted-owner case is read-only everywhere.
DROP POLICY IF EXISTS "Case owner can insert documents" ON public.case_documents;
CREATE POLICY "Case owner can insert documents" ON public.case_documents
  FOR INSERT WITH CHECK (public.can_edit_case(case_id));
DROP POLICY IF EXISTS "Case owner can delete documents" ON public.case_documents;
CREATE POLICY "Case owner can delete documents" ON public.case_documents
  FOR DELETE USING (public.can_edit_case(case_id));

DROP POLICY IF EXISTS "Case owner can insert follow-ups" ON public.case_follow_ups;
CREATE POLICY "Case owner can insert follow-ups" ON public.case_follow_ups
  FOR INSERT WITH CHECK (public.can_edit_case(case_id));
DROP POLICY IF EXISTS "Case owner can update follow-ups" ON public.case_follow_ups;
CREATE POLICY "Case owner can update follow-ups" ON public.case_follow_ups
  FOR UPDATE USING (public.can_edit_case(case_id))
  WITH CHECK (public.can_edit_case(case_id));
DROP POLICY IF EXISTS "Case owner can delete follow-ups" ON public.case_follow_ups;
CREATE POLICY "Case owner can delete follow-ups" ON public.case_follow_ups
  FOR DELETE USING (public.can_edit_case(case_id));

DROP POLICY IF EXISTS "Case owner can insert treatment plans" ON public.case_treatment_plans;
CREATE POLICY "Case owner can insert treatment plans" ON public.case_treatment_plans
  FOR INSERT WITH CHECK (public.can_edit_case(case_id));
DROP POLICY IF EXISTS "Case owner can update treatment plans" ON public.case_treatment_plans;
CREATE POLICY "Case owner can update treatment plans" ON public.case_treatment_plans
  FOR UPDATE USING (public.can_edit_case(case_id))
  WITH CHECK (public.can_edit_case(case_id));
DROP POLICY IF EXISTS "Case owner can delete treatment plans" ON public.case_treatment_plans;
CREATE POLICY "Case owner can delete treatment plans" ON public.case_treatment_plans
  FOR DELETE USING (public.can_edit_case(case_id));

DROP POLICY IF EXISTS "Case owner can insert treatment follow-ups" ON public.case_treatment_followups;
CREATE POLICY "Case owner can insert treatment follow-ups" ON public.case_treatment_followups
  FOR INSERT WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.case_treatment_plans p
      WHERE p.id = case_treatment_followups.treatment_plan_id
        AND public.can_edit_case(p.case_id)
    )
  );
DROP POLICY IF EXISTS "Case owner can update treatment follow-ups" ON public.case_treatment_followups;
CREATE POLICY "Case owner can update treatment follow-ups" ON public.case_treatment_followups
  FOR UPDATE USING (
    EXISTS (
      SELECT 1 FROM public.case_treatment_plans p
      WHERE p.id = case_treatment_followups.treatment_plan_id
        AND public.can_edit_case(p.case_id)
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.case_treatment_plans p
      WHERE p.id = case_treatment_followups.treatment_plan_id
        AND public.can_edit_case(p.case_id)
    )
  );
DROP POLICY IF EXISTS "Case owner can delete treatment follow-ups" ON public.case_treatment_followups;
CREATE POLICY "Case owner can delete treatment follow-ups" ON public.case_treatment_followups
  FOR DELETE USING (
    EXISTS (
      SELECT 1 FROM public.case_treatment_plans p
      WHERE p.id = case_treatment_followups.treatment_plan_id
        AND public.can_edit_case(p.case_id)
    )
  );

-- opinion_answers: owner CRUD follows can_edit_case too.
DROP POLICY IF EXISTS "Case owner can insert opinion answers" ON public.opinion_answers;
CREATE POLICY "Case owner can insert opinion answers" ON public.opinion_answers
  FOR INSERT WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.cases c
      LEFT JOIN public.case_opinions o ON o.id = opinion_answers.opinion_id
      LEFT JOIN public.case_questions q ON q.id = opinion_answers.question_id
      WHERE c.id = COALESCE(o.case_id, q.case_id)
        AND public.can_edit_case(c.id)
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
        AND public.can_edit_case(c.id)
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1 FROM public.cases c
      LEFT JOIN public.case_opinions o ON o.id = opinion_answers.opinion_id
      LEFT JOIN public.case_questions q ON q.id = opinion_answers.question_id
      WHERE c.id = COALESCE(o.case_id, q.case_id)
        AND public.can_edit_case(c.id)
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
        AND public.can_edit_case(c.id)
    )
  );

-- cases_viewer_safe: mask patient_name unless the caller is an active
-- effective owner of an active account; expose owner_deleted for the UI.
CREATE OR REPLACE VIEW public.cases_viewer_safe
WITH (security_invoker = false)
AS
select
  c.id,
  c.owner_id,
  c.case_name,
  case
    when c.owner_id = public.effective_owner_id()
         and public.is_account_active(c.owner_id)
    then c.patient_name
    else null
  end as patient_name,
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
  c.case_state,
  (not public.is_account_active(c.owner_id)) as owner_deleted
from public.cases c
where public.can_view_case(c.id);

COMMENT ON VIEW public.cases_viewer_safe IS
    'Read-only projection of cases for the signed-in caller: rows are scoped by public.can_view_case (active owner/coordinator, MTB member, or board owner), patient_name is nulled unless the caller is the active effective owner, and owner_deleted marks deleted-owner (kept, read-only) cases.';

-- ---------------------------------------------------------------------------
-- 6. Board and meeting RLS: active accounts; closed boards stay readable
-- ---------------------------------------------------------------------------
-- mtbs: active owners/members can read their boards (the old blanket
-- USING true is gone); clients cannot rewrite ownership or close flags.
ALTER TABLE public.mtbs ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view all MTBs" ON public.mtbs;
DROP POLICY IF EXISTS "MTB owner and members can view MTB" ON public.mtbs;
CREATE POLICY "MTB owner and members can view MTB" ON public.mtbs
  FOR SELECT USING (
    public.is_account_active()
    AND (
      owner_id = (SELECT public.effective_owner_id())
      OR public.is_mtb_member(id)
    )
  );

DROP POLICY IF EXISTS "Owner or their coordinator can insert MTB" ON public.mtbs;
CREATE POLICY "Owner or their coordinator can insert MTB" ON public.mtbs
  FOR INSERT WITH CHECK (
    public.is_account_active()
    AND owner_id = (SELECT public.effective_owner_id())
  );

DROP POLICY IF EXISTS "MTB owner can update their MTB" ON public.mtbs;
CREATE POLICY "MTB owner can update their MTB" ON public.mtbs
  FOR UPDATE USING (
    public.is_account_active()
    AND closed_at IS NULL
    AND owner_id = (SELECT public.effective_owner_id())
  )
  WITH CHECK (
    public.is_account_active()
    AND closed_at IS NULL
    AND owner_id = (SELECT public.effective_owner_id())
  );

REVOKE ALL ON public.mtbs FROM anon;
REVOKE ALL ON public.mtbs FROM authenticated;
GRANT SELECT ON public.mtbs TO authenticated;
GRANT INSERT (owner_id, name, join_code, notification_enabled, created_at)
  ON public.mtbs TO authenticated;
GRANT UPDATE (name, notification_enabled) ON public.mtbs TO authenticated;
-- No client DELETE: boards are removed only by explicit server paths.
REVOKE DELETE ON public.mtbs FROM authenticated;

-- mtb_members: read for active users; writes via owner RLS or RPCs.
DROP POLICY IF EXISTS "MTB owner and members can view membership" ON public.mtb_members;
CREATE POLICY "MTB owner and members can view membership" ON public.mtb_members
  FOR SELECT USING (
    public.is_account_active()
    AND (
      user_id = auth.uid()
      OR EXISTS (
        SELECT 1 FROM public.mtbs m
        WHERE m.id = mtb_members.mtb_id
          AND m.owner_id = (SELECT public.effective_owner_id())
      )
      OR public.is_mtb_member(mtb_members.mtb_id)
    )
  );

DROP POLICY IF EXISTS "MTB owner can add members" ON public.mtb_members;
CREATE POLICY "MTB owner can add members" ON public.mtb_members
  FOR INSERT WITH CHECK (
    public.is_account_active()
    AND EXISTS (
      SELECT 1 FROM public.mtbs m
      WHERE m.id = mtb_members.mtb_id
        AND m.closed_at IS NULL
        AND m.owner_id = (SELECT public.effective_owner_id())
    )
  );

DROP POLICY IF EXISTS "MTB owner can remove members" ON public.mtb_members;
CREATE POLICY "MTB owner can remove members" ON public.mtb_members
  FOR DELETE USING (
    public.is_account_active()
    AND EXISTS (
      SELECT 1 FROM public.mtbs m
      WHERE m.id = mtb_members.mtb_id
        AND m.closed_at IS NULL
        AND m.owner_id = (SELECT public.effective_owner_id())
    )
  );

REVOKE ALL ON public.mtb_members FROM anon, authenticated;
GRANT SELECT ON public.mtb_members TO authenticated;
GRANT INSERT (mtb_id, user_id) ON public.mtb_members TO authenticated;
GRANT DELETE ON public.mtb_members TO authenticated;
-- is_co_owner cannot be changed directly by clients (RPCs are SECURITY DEFINER).

-- meeting_sessions / meeting_participants: active owner/members.
DROP POLICY IF EXISTS "MTB owner and members can view sessions" ON public.meeting_sessions;
CREATE POLICY "MTB owner and members can view sessions" ON public.meeting_sessions
  FOR SELECT USING (
    public.is_account_active()
    AND (
      EXISTS (
        SELECT 1 FROM public.mtbs m
        WHERE m.id = meeting_sessions.mtb_id
          AND m.owner_id = (SELECT public.effective_owner_id())
      )
      OR public.is_mtb_member(meeting_sessions.mtb_id)
    )
  );

DROP POLICY IF EXISTS "MTB owner and members can view participants" ON public.meeting_participants;
CREATE POLICY "MTB owner and members can view participants" ON public.meeting_participants
  FOR SELECT USING (
    public.is_account_active()
    AND EXISTS (
      SELECT 1 FROM public.meeting_sessions ms
      WHERE ms.id = meeting_participants.meeting_session_id
        AND (
          EXISTS (
            SELECT 1 FROM public.mtbs m
            WHERE m.id = ms.mtb_id
              AND m.owner_id = (SELECT public.effective_owner_id())
          )
          OR public.is_mtb_member(ms.mtb_id)
        )
    )
  );

DROP POLICY IF EXISTS "Members can view meeting transcripts for their MTBs" ON public.meeting_transcripts;
CREATE POLICY "Members can view meeting transcripts for their MTBs" ON public.meeting_transcripts
  FOR SELECT USING (
    public.is_account_active()
    AND mtb_id IS NOT NULL
    AND (
      public.is_mtb_member(mtb_id)
      OR EXISTS (
        SELECT 1 FROM public.mtbs m
        WHERE m.id = meeting_transcripts.mtb_id
          AND m.owner_id = (SELECT public.effective_owner_id())
      )
    )
  );

DROP POLICY IF EXISTS "Members can view transcript segments for their MTBs" ON public.meeting_transcript_segments;
CREATE POLICY "Members can view transcript segments for their MTBs" ON public.meeting_transcript_segments
  FOR SELECT USING (
    public.is_account_active()
    AND mtb_id IS NOT NULL
    AND (
      public.is_mtb_member(mtb_id)
      OR EXISTS (
        SELECT 1 FROM public.mtbs m
        WHERE m.id = meeting_transcript_segments.mtb_id
          AND m.owner_id = (SELECT public.effective_owner_id())
      )
    )
  );

-- ---------------------------------------------------------------------------
-- 7. RPC gates: hidden/read-only cases, active callers, deleted lookups
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._lock_owned_case(p_case_id uuid)
RETURNS public.cases
LANGUAGE plpgsql
SET search_path TO 'public'
AS $$
DECLARE
    v_case public.cases;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '28000';
    END IF;
    IF NOT public.is_account_active() THEN
        RAISE EXCEPTION 'ACCOUNT_INACTIVE' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO v_case FROM public.cases WHERE id = p_case_id FOR UPDATE;
    IF v_case.id IS NULL
       OR v_case.deleted_with_account_at IS NOT NULL
       OR v_case.owner_id IS DISTINCT FROM public.effective_owner_id() THEN
        RAISE EXCEPTION 'NOT_OWNER' USING ERRCODE = '42501';
    END IF;
    RETURN v_case;
END;
$$;

CREATE OR REPLACE FUNCTION public._run_json(r public.case_pipeline_runs, p_duplicate boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path TO 'public'
AS $$
BEGIN
    IF p_duplicate AND NOT EXISTS (
        SELECT 1 FROM public.cases c
        WHERE c.id = r.case_id
          AND c.deleted_with_account_at IS NULL
          AND c.owner_id = public.effective_owner_id()
          AND public.is_account_active()
    ) THEN
        RAISE EXCEPTION 'NOT_OWNER' USING ERRCODE = '42501';
    END IF;
    RETURN to_jsonb(r) || jsonb_build_object('duplicate', p_duplicate);
END;
$$;

CREATE OR REPLACE FUNCTION public.archive_case(p_case_id uuid)
RETURNS SETOF public.cases
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
    v_case public.cases;
BEGIN
    IF NOT public.is_account_active() THEN
        RETURN;
    END IF;
    IF EXISTS (
        SELECT 1 FROM public.mtb_cases mc
        JOIN public.mtbs m ON m.id = mc.mtb_id
        WHERE mc.case_id = p_case_id AND m.closed_at IS NOT NULL
    ) THEN
        RAISE EXCEPTION 'BOARD_CLOSED' USING ERRCODE = '55000';
    END IF;

    UPDATE public.cases
    SET archived_at = now()
    WHERE id = p_case_id
      AND deleted_with_account_at IS NULL
      AND owner_id = public.effective_owner_id()
      AND archived_at IS NULL
    RETURNING * INTO v_case;

    IF v_case.id IS NULL THEN
        RETURN;
    END IF;

    DELETE FROM public.mtb_cases WHERE case_id = p_case_id;

    RETURN NEXT v_case;
END;
$$;

CREATE OR REPLACE FUNCTION public.restore_case(p_case_id uuid)
RETURNS SETOF public.cases
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
BEGIN
    RETURN QUERY
    UPDATE public.cases
    SET archived_at = NULL
    WHERE id = p_case_id
      AND deleted_with_account_at IS NULL
      AND owner_id = public.effective_owner_id()
      AND public.is_account_active()
      AND archived_at IS NOT NULL
    RETURNING *;
END;
$$;

CREATE OR REPLACE FUNCTION public.increment_summary_regeneration_count(p_case_id uuid)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
    v_new_count INTEGER;
BEGIN
    UPDATE public.cases
    SET summary_regeneration_count = summary_regeneration_count + 1,
        summary_status = 'processing',
        report_status = 'not_ready'
    WHERE id = p_case_id
      AND deleted_with_account_at IS NULL
      AND owner_id = public.effective_owner_id()
      AND public.is_account_active()
      AND summary_regeneration_count < 5
    RETURNING summary_regeneration_count INTO v_new_count;

    RETURN v_new_count;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_case_run_state(p_case_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
    v_case public.cases;
    v_run public.case_pipeline_runs;
    v_superseded INTEGER;
    v_is_owner BOOLEAN;
    v_is_viewer BOOLEAN;
BEGIN
    SELECT * INTO v_case FROM public.cases WHERE id = p_case_id;
    IF v_case.id IS NULL OR v_case.deleted_with_account_at IS NOT NULL THEN
        RAISE EXCEPTION 'NOT_FOUND';
    END IF;

    v_is_viewer := public.can_view_case(p_case_id);
    IF NOT coalesce(v_is_viewer, false) THEN
        RAISE EXCEPTION 'NOT_FOUND';
    END IF;
    v_is_owner := v_case.owner_id = public.effective_owner_id() AND public.is_account_active();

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

CREATE OR REPLACE FUNCTION public.generate_case_name(p_abbreviation text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
    v_abbr TEXT := btrim(coalesce(p_abbreviation, ''));
    v_name TEXT;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '28000';
    END IF;
    IF NOT public.is_account_active() THEN
        RAISE EXCEPTION 'ACCOUNT_INACTIVE' USING ERRCODE = '42501';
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
SET search_path TO 'public'
AS $$
  update public.profiles
     set onboarding_seen = onboarding_seen || jsonb_build_object(p_key, now())
   where id = auth.uid()
     and public.is_account_active(id);
$$;

CREATE OR REPLACE FUNCTION public.onboarding_test_restart_if_new_sign_in()
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
declare
  v_sign_in timestamptz;
begin
  if not public.is_account_active() then
    return false;
  end if;
  select u.last_sign_in_at into v_sign_in from auth.users u where u.id = auth.uid();
  if v_sign_in is null then
    return false;
  end if;
  update public.profiles p
     set onboarding_seen = '{}'::jsonb,
         onboarding_ended_at = null,
         onboarding_test_reset_for = v_sign_in
   where p.id = auth.uid()
     and p.onboarding_test_restart
     and p.onboarding_test_reset_for is distinct from v_sign_in;
  return found;
end;
$$;

CREATE OR REPLACE FUNCTION public.find_clinician_by_phone(p_phone text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
    v_variants TEXT[] := public.phone_variants(p_phone);
    v_count    INTEGER;
    v_row      public.profiles;
BEGIN
    IF cardinality(v_variants) = 0 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_found');
    END IF;

    SELECT count(*) INTO v_count
    FROM public.profiles p
    WHERE p.whatsapp_number = ANY (v_variants)
      AND p.deleted_at IS NULL
      AND p.erased_at IS NULL;

    IF v_count = 0 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_found');
    END IF;

    IF v_count > 1 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous');
    END IF;

    SELECT * INTO v_row
    FROM public.profiles p
    WHERE p.whatsapp_number = ANY (v_variants)
      AND p.deleted_at IS NULL
      AND p.erased_at IS NULL;

    IF v_row.role IS DISTINCT FROM 'clinician' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_clinician');
    END IF;

    IF v_row.whatsapp_verified IS NOT TRUE THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unverified');
    END IF;

    RETURN jsonb_build_object(
        'ok', true,
        'id', v_row.id,
        'full_name', v_row.full_name
    );
END;
$$;

-- Supporting helpers for the frontend/Edge status and membership UI.
CREATE OR REPLACE FUNCTION public.get_my_account_status()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT coalesce(
        (
            SELECT jsonb_build_object(
                'status', CASE
                    WHEN p.erased_at IS NOT NULL THEN 'erased'
                    WHEN p.deleted_at IS NOT NULL THEN 'pending_deletion'
                    WHEN public.is_account_frozen(p.id) THEN 'frozen'
                    ELSE 'active'
                END,
                'deleted_at', p.deleted_at,
                'erased_at', p.erased_at,
                'frozen', public.is_account_frozen(p.id)
            )
            FROM public.profiles p
            WHERE p.id = auth.uid()
        ),
        jsonb_build_object('status', 'active', 'deleted_at', null, 'erased_at', null, 'frozen', false)
    );
$$;

CREATE OR REPLACE FUNCTION public.get_mtb_members(p_mtb_id uuid)
RETURNS TABLE(
    user_id uuid,
    full_name text,
    profession text,
    role text,
    is_owner boolean,
    is_co_owner boolean,
    joined_at timestamptz,
    is_you boolean,
    is_deleted boolean,
    is_active boolean
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT public.is_account_active() THEN
        RETURN;
    END IF;
    IF NOT (
        public.is_mtb_member(p_mtb_id)
        OR EXISTS (
            SELECT 1 FROM public.mtbs m
            WHERE m.id = p_mtb_id
              AND m.owner_id = public.effective_owner_id()
        )
    ) THEN
        RETURN;
    END IF;

    RETURN QUERY
    WITH people AS (
        SELECT
            m.owner_id AS uid,
            true AS owner_flag,
            false AS co_flag,
            m.created_at AS j_at
        FROM public.mtbs m
        WHERE m.id = p_mtb_id
          AND m.owner_id IS NOT NULL
        UNION ALL
        SELECT
            mm.user_id AS uid,
            false AS owner_flag,
            mm.is_co_owner AS co_flag,
            coalesce(mm.joined_at, now()) AS j_at
        FROM public.mtb_members mm
        WHERE mm.mtb_id = p_mtb_id
    )
    SELECT
        pe.uid,
        CASE
            WHEN p.id IS NULL OR p.deleted_at IS NOT NULL OR p.erased_at IS NOT NULL
                THEN 'Deleted user'
            ELSE coalesce(nullif(p.full_name, ''), 'Deleted user')
        END::text,
        CASE
            WHEN p.id IS NULL OR p.deleted_at IS NOT NULL OR p.erased_at IS NOT NULL
                THEN NULL
            ELSE p.profession
        END::text,
        CASE
            WHEN p.id IS NULL OR p.deleted_at IS NOT NULL OR p.erased_at IS NOT NULL
                THEN NULL
            ELSE p.role
        END::text,
        pe.owner_flag,
        pe.co_flag,
        pe.j_at,
        pe.uid = auth.uid(),
        (p.id IS NULL OR p.deleted_at IS NOT NULL OR p.erased_at IS NOT NULL),
        public.is_account_active(pe.uid)
    FROM people pe
    LEFT JOIN public.profiles p ON p.id = pe.uid
    ORDER BY pe.owner_flag DESC, pe.j_at ASC, pe.uid;
END;
$$;

REVOKE ALL ON FUNCTION public.get_my_account_status() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_account_status() TO authenticated;
REVOKE ALL ON FUNCTION public.get_mtb_members(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_mtb_members(uuid) TO authenticated;
