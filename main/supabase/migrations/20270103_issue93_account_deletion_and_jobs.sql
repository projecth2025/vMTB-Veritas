-- Issue #93, part 3: account deletion workflow, grace-period restore, legal
-- record, erasure and scheduled cleanup.
--
-- Implements:
--   * Private tables: account_deletion_requests (the restore snapshot /
--     choices / S3 purge payload), account_deletion_verifications (short-lived
--     single-use proof after OTP / fresh Google), participant and board
--     snapshots, the 5-year legal record tables, and the deletion event log.
--   * preflight -> begin_account_deletion -> restore_account -> erase_account
--     -> mark_erasure_external_done -> list_due_account_erasures.
--   * Day-30 erase: ticked cases deleted completely, patient names nulled on
--     kept cases, profile/TOTP/feedback/dictation/join-ticket cleanup, and a
--     legal snapshot copied before the patient data is removed.
--   * Year-5 purge of legal records.
--   * Guarded pg_cron scheduling: a daily HTTP call to the delete_account Edge
--     Function's run_due_jobs action (URL + shared secret in Supabase Vault),
--     plus a direct SQL purge of expired legal records.
--
-- Paired rollback: ../rollbacks/20270103_issue93_account_deletion_and_jobs_rollback.sql

-- ---------------------------------------------------------------------------
-- 1. Private tables (RLS on, no client policies; service_role only)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.account_deletion_requests (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE NO ACTION,
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'restored', 'erased')),
    requested_at timestamptz NOT NULL DEFAULT now(),
    restore_deadline_at timestamptz NOT NULL,
    restored_at timestamptz,
    erased_at timestamptz,
    delete_owned_cases boolean NOT NULL DEFAULT false,
    legal_retain_until timestamptz,
    s3_purge_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    profile_snapshot jsonb NOT NULL DEFAULT '{}'::jsonb,
    identity_snapshot jsonb NOT NULL DEFAULT '{}'::jsonb,
    auth_cleanup_done boolean NOT NULL DEFAULT false,
    s3_cleanup_done boolean NOT NULL DEFAULT false,
    last_error text
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_account_deletion_requests_pending
    ON public.account_deletion_requests (user_id)
    WHERE status = 'pending';
CREATE INDEX IF NOT EXISTS idx_account_deletion_requests_user
    ON public.account_deletion_requests (user_id, requested_at DESC);
CREATE INDEX IF NOT EXISTS idx_account_deletion_requests_due
    ON public.account_deletion_requests (restore_deadline_at)
    WHERE status = 'pending';

COMMENT ON TABLE public.account_deletion_requests IS
    'Private #93 deletion requests: status, dates, case-deletion choice, profile/identity snapshots for restore, S3 purge payload for day-30 cleanup and external cleanup flags.';

CREATE TABLE IF NOT EXISTS public.account_deletion_verifications (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE NO ACTION,
    method text NOT NULL CHECK (method IN ('whatsapp_otp', 'google')),
    proof_hash text NOT NULL UNIQUE,
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz NOT NULL,
    consumed_at timestamptz,
    request_id uuid REFERENCES public.account_deletion_requests(id) ON DELETE NO ACTION
);

CREATE INDEX IF NOT EXISTS idx_account_deletion_verifications_user
    ON public.account_deletion_verifications (user_id, created_at DESC);

COMMENT ON TABLE public.account_deletion_verifications IS
    'Private #93 verification proofs (hashed, single-use, 10 minute lifetime) minted by verify_whatsapp_otp/verify_google and consumed atomically by begin_account_deletion.';

CREATE TABLE IF NOT EXISTS public.account_deletion_participant_snapshots (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    request_id uuid NOT NULL REFERENCES public.account_deletion_requests(id) ON DELETE NO ACTION,
    participant_row_id uuid NOT NULL UNIQUE REFERENCES public.meeting_participants(id) ON DELETE CASCADE,
    previous_display_name text,
    previous_verified_name text,
    previous_verified_profession text,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_account_deletion_participant_snapshots_request
    ON public.account_deletion_participant_snapshots (request_id);

COMMENT ON TABLE public.account_deletion_participant_snapshots IS
    'Private #93 snapshot of past-meeting participant names so a restored account gets its original participant entries back.';

CREATE TABLE IF NOT EXISTS public.account_deletion_boards (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    request_id uuid NOT NULL REFERENCES public.account_deletion_requests(id) ON DELETE NO ACTION,
    mtb_id uuid NOT NULL REFERENCES public.mtbs(id) ON DELETE NO ACTION,
    was_owner boolean NOT NULL DEFAULT false,
    was_member boolean NOT NULL DEFAULT false,
    previous_joined_at timestamptz,
    previous_is_co_owner boolean NOT NULL DEFAULT false,
    successor_user_id uuid REFERENCES public.profiles(id) ON DELETE NO ACTION,
    successor_was_member boolean NOT NULL DEFAULT false,
    successor_joined_at timestamptz,
    successor_was_co_owner boolean NOT NULL DEFAULT false,
    board_closed boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (request_id, mtb_id)
);

CREATE INDEX IF NOT EXISTS idx_account_deletion_boards_request
    ON public.account_deletion_boards (request_id);

COMMENT ON TABLE public.account_deletion_boards IS
    'Private #93 per-board membership/ownership handover choices for a deletion request; used to restore boards exactly and copied into the legal record at erase.';

CREATE TABLE IF NOT EXISTS public.account_legal_records (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL,
    request_id uuid NOT NULL UNIQUE,
    identity jsonb NOT NULL,
    requested_at timestamptz NOT NULL,
    erased_at timestamptz NOT NULL,
    retain_until timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_account_legal_records_user
    ON public.account_legal_records (user_id);
CREATE INDEX IF NOT EXISTS idx_account_legal_records_retain
    ON public.account_legal_records (retain_until);

COMMENT ON TABLE public.account_legal_records IS
    'Private #93 5-year legal record of a permanently deleted doctor: identity, request date, final deletion date, retention deadline. Never includes patient names.';

CREATE TABLE IF NOT EXISTS public.account_legal_board_history (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    legal_record_id uuid NOT NULL REFERENCES public.account_legal_records(id) ON DELETE CASCADE,
    user_id uuid NOT NULL,
    mtb_id uuid NOT NULL,
    board_name text NOT NULL,
    event text NOT NULL,
    history_user_id uuid,
    actor_user_id uuid,
    occurred_at timestamptz NOT NULL,
    request_id uuid,
    details jsonb NOT NULL DEFAULT '{}'::jsonb,
    retain_until timestamptz NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_account_legal_board_history_record
    ON public.account_legal_board_history (legal_record_id);
CREATE INDEX IF NOT EXISTS idx_account_legal_board_history_retain
    ON public.account_legal_board_history (retain_until);

COMMENT ON TABLE public.account_legal_board_history IS
    'Private #93 legal copy of board ownership/membership/co-owner history for the boards a deleted doctor belonged to.';

CREATE TABLE IF NOT EXISTS public.account_legal_opinions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    legal_record_id uuid NOT NULL REFERENCES public.account_legal_records(id) ON DELETE CASCADE,
    user_id uuid NOT NULL,
    author_user_id uuid,
    author_identity jsonb NOT NULL,
    case_code text,
    mtb_id uuid,
    board_name text,
    opinion_id uuid,
    parent_opinion_id uuid,
    opinion_text text NOT NULL,
    posted_at timestamptz NOT NULL,
    is_reply boolean NOT NULL DEFAULT false,
    is_from_deleted_case boolean NOT NULL DEFAULT false,
    retain_until timestamptz NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_account_legal_opinions_record
    ON public.account_legal_opinions (legal_record_id);
CREATE INDEX IF NOT EXISTS idx_account_legal_opinions_retain
    ON public.account_legal_opinions (retain_until);

COMMENT ON TABLE public.account_legal_opinions IS
    'Private #93 legal copy of opinions/replies by the deleted doctor plus every opinion/reply on their ticked-for-deletion cases. Case code/board/time only; no patient names.';

CREATE TABLE IF NOT EXISTS public.account_legal_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL,
    request_id uuid NOT NULL,
    event text NOT NULL CHECK (event IN ('requested', 'restored', 'erased')),
    occurred_at timestamptz NOT NULL DEFAULT now(),
    retain_until timestamptz NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_account_legal_events_request
    ON public.account_legal_events (request_id);
CREATE INDEX IF NOT EXISTS idx_account_legal_events_retain
    ON public.account_legal_events (retain_until);

COMMENT ON TABLE public.account_legal_events IS
    'Private #93 audit log of deletion steps (requested, restored, erased) with account id and timestamp.';

-- Lock every new table down to service_role / SECURITY DEFINER owners.
ALTER TABLE public.account_deletion_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_deletion_verifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_deletion_participant_snapshots ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_deletion_boards ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_legal_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_legal_board_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_legal_opinions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_legal_events ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.account_deletion_requests FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.account_deletion_verifications FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.account_deletion_participant_snapshots FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.account_deletion_boards FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.account_legal_records FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.account_legal_board_history FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.account_legal_opinions FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.account_legal_events FROM PUBLIC, anon, authenticated;

GRANT ALL ON public.account_deletion_requests TO service_role;
GRANT ALL ON public.account_deletion_verifications TO service_role;
GRANT ALL ON public.account_deletion_participant_snapshots TO service_role;
GRANT ALL ON public.account_deletion_boards TO service_role;
GRANT ALL ON public.account_legal_records TO service_role;
GRANT ALL ON public.account_legal_board_history TO service_role;
GRANT ALL ON public.account_legal_opinions TO service_role;
GRANT ALL ON public.account_legal_events TO service_role;

-- ---------------------------------------------------------------------------
-- 2. Identity snapshot helper
-- ---------------------------------------------------------------------------
-- Returns the real identity for an active or frozen (non-deleted, non-erased)
-- account; for a pending/erased account it falls back to the request identity
-- snapshot or the latest legal record, and only scrubbed values if neither
-- exists. The legal record uses this for every opinion author.
CREATE OR REPLACE FUNCTION public._account_identity_json(p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_profile public.profiles;
    v_auth record;
    v_snapshot jsonb;
    v_legal jsonb;
BEGIN
    SELECT * INTO v_profile FROM public.profiles WHERE id = p_user_id;

    IF v_profile.id IS NOT NULL
       AND v_profile.deleted_at IS NULL
       AND v_profile.erased_at IS NULL THEN
        SELECT u.email, u.phone, u.created_at, u.last_sign_in_at
          INTO v_auth
        FROM auth.users u
        WHERE u.id = p_user_id;

        RETURN jsonb_build_object(
            'user_id', p_user_id,
            'full_name', v_profile.full_name,
            'profession', v_profile.profession,
            'hospital', v_profile.hospital,
            'role', v_profile.role,
            'whatsapp_number', v_profile.whatsapp_number,
            'whatsapp_verified', v_profile.whatsapp_verified,
            'linked_clinician_id', v_profile.linked_clinician_id,
            'profile_created_at', v_profile.created_at,
            'email', v_auth.email,
            'phone', v_auth.phone,
            'signup_at', v_auth.created_at,
            'last_sign_in_at', v_auth.last_sign_in_at
        );
    END IF;

    SELECT r.identity_snapshot
      INTO v_snapshot
    FROM public.account_deletion_requests r
    WHERE r.user_id = p_user_id
      AND r.identity_snapshot <> '{}'::jsonb
    ORDER BY r.requested_at DESC
    LIMIT 1;
    IF v_snapshot IS NOT NULL THEN
        RETURN v_snapshot;
    END IF;

    SELECT lr.identity
      INTO v_legal
    FROM public.account_legal_records lr
    WHERE lr.user_id = p_user_id
    ORDER BY lr.erased_at DESC
    LIMIT 1;
    IF v_legal IS NOT NULL THEN
        RETURN v_legal;
    END IF;

    RETURN jsonb_build_object(
        'user_id', p_user_id,
        'full_name', coalesce(v_profile.full_name, 'Deleted user'),
        'profession', NULL,
        'hospital', NULL,
        'role', v_profile.role,
        'whatsapp_number', NULL,
        'whatsapp_verified', false,
        'linked_clinician_id', v_profile.linked_clinician_id,
        'profile_created_at', v_profile.created_at,
        'email', NULL,
        'phone', NULL,
        'signup_at', NULL,
        'last_sign_in_at', NULL
    );
END;
$$;

REVOKE ALL ON FUNCTION public._account_identity_json(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._account_identity_json(uuid) TO service_role;

-- ---------------------------------------------------------------------------
-- 3. Preflight
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.account_deletion_preflight(p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_profile public.profiles;
    v_case public.cases;
    v_live boolean;
BEGIN
    IF p_user_id IS NULL THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'NO_ACCOUNT', 'message', 'Account not found.'
        );
    END IF;

    SELECT * INTO v_profile FROM public.profiles WHERE id = p_user_id;
    IF v_profile.id IS NULL THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'NO_ACCOUNT', 'message', 'Account not found.'
        );
    END IF;
    IF v_profile.erased_at IS NOT NULL THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'ACCOUNT_ERASED',
            'message', 'This account has already been permanently deleted.'
        );
    END IF;
    IF v_profile.deleted_at IS NOT NULL THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'ALREADY_PENDING',
            'message', 'This account is already scheduled for deletion.'
        );
    END IF;

    -- Treat runs/sessions that have already died as finished before deciding
    -- whether anything is currently "still being processed" or "live".
    PERFORM public.expire_all_stale_runs();
    PERFORM public._expire_stale_meeting_sessions();

    SELECT * INTO v_case
    FROM public.cases c
    WHERE c.owner_id = p_user_id
      AND c.deleted_with_account_at IS NULL
      AND (
          c.summary_status = 'processing'
          OR EXISTS (
              SELECT 1 FROM public.case_pipeline_runs r
              WHERE r.case_id = c.id AND r.status IN ('pending', 'running')
          )
      )
    ORDER BY c.created_at ASC, c.id ASC
    LIMIT 1;
    IF v_case.id IS NOT NULL THEN
        RETURN jsonb_build_object(
            'ok', false,
            'code', 'CASE_PROCESSING',
            'case_name', v_case.case_name,
            'message', format(
                'Try again in a few minutes: case %s is still being processed.',
                v_case.case_name
            )
        );
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM public.meeting_participants mp
        JOIN public.meeting_sessions ms ON ms.id = mp.meeting_session_id
        WHERE mp.user_id = p_user_id
          AND mp.left_at IS NULL
          AND ms.status = 'active'
          AND coalesce(ms.last_heartbeat, ms.started_at) >= now() - interval '3 minutes'
    ) INTO v_live;
    IF v_live THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'LIVE_MEETING',
            'message', 'Try again in a few minutes: you are in a live meeting.'
        );
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM public.mtbs m
        JOIN public.meeting_sessions ms ON ms.mtb_id = m.id
        WHERE m.owner_id = p_user_id
          AND ms.status = 'active'
          AND coalesce(ms.last_heartbeat, ms.started_at) >= now() - interval '3 minutes'
    ) INTO v_live;
    IF v_live THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'LIVE_BOARD_MEETING',
            'message', 'Try again in a few minutes: a meeting is live in a board you own.'
        );
    END IF;

    RETURN jsonb_build_object('ok', true, 'code', NULL, 'message', NULL);
END;
$$;

REVOKE ALL ON FUNCTION public.account_deletion_preflight(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.account_deletion_preflight(uuid) TO service_role;

-- ---------------------------------------------------------------------------
-- 4. Begin deletion
-- ---------------------------------------------------------------------------
-- p_board_successors is a JSON object { "<mtb_id>": "<successor_user_id>" }.
-- A missing/null entry means "use the section 4 default" (earliest co-owner,
-- else earliest Clinician member, else close the board). The handover rules
-- themselves live in _handover_mtb() and reject an ineligible choice.
CREATE OR REPLACE FUNCTION public.begin_account_deletion(
    p_user_id uuid,
    p_proof_hash text,
    p_delete_owned_cases boolean DEFAULT false,
    p_board_successors jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_profile public.profiles;
    v_pre jsonb;
    v_verification_id uuid;
    v_req_id uuid := gen_random_uuid();
    v_now timestamptz := now();
    v_deadline timestamptz := v_now + interval '30 days';
    v_board public.mtbs;
    v_result jsonb;
    v_successor uuid;
    v_payload jsonb;
BEGIN
    IF p_user_id IS NULL OR coalesce(btrim(p_proof_hash), '') = '' THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'INVALID_VERIFICATION',
            'message', 'Verify it is you before deleting your account.'
        );
    END IF;

    SELECT * INTO v_profile
    FROM public.profiles
    WHERE id = p_user_id
    FOR UPDATE;
    IF v_profile.id IS NULL THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'NO_ACCOUNT', 'message', 'Account not found.'
        );
    END IF;
    IF v_profile.erased_at IS NOT NULL THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'ACCOUNT_ERASED',
            'message', 'This account has already been permanently deleted.'
        );
    END IF;
    IF v_profile.deleted_at IS NOT NULL THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'ALREADY_PENDING',
            'message', 'This account is already scheduled for deletion.'
        );
    END IF;

    v_pre := public.account_deletion_preflight(p_user_id);
    IF NOT coalesce((v_pre->>'ok')::boolean, false) THEN
        RETURN v_pre;
    END IF;

    UPDATE public.account_deletion_verifications
    SET consumed_at = v_now
    WHERE user_id = p_user_id
      AND proof_hash = p_proof_hash
      AND consumed_at IS NULL
      AND expires_at > v_now
    RETURNING id INTO v_verification_id;
    IF v_verification_id IS NULL THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'INVALID_VERIFICATION',
            'message', 'Verify it is you before deleting your account.'
        );
    END IF;

    -- Tag every board-history row created by this deletion so restore can
    -- remove exactly those rows, and let deletion-internal writes through the
    -- server-owned column / closed-board guards.
    PERFORM set_config('app.account_deletion', 'on', true);
    PERFORM set_config('app.account_deletion_request_id', v_req_id::text, true);

    INSERT INTO public.account_deletion_requests (
        id, user_id, status, requested_at, restore_deadline_at,
        delete_owned_cases, profile_snapshot, identity_snapshot
    ) VALUES (
        v_req_id,
        p_user_id,
        'pending',
        v_now,
        v_deadline,
        coalesce(p_delete_owned_cases, false),
        jsonb_build_object(
            'full_name', v_profile.full_name,
            'profession', v_profile.profession,
            'hospital', v_profile.hospital,
            'avatar_key', v_profile.avatar_key,
            'theme_preference', v_profile.theme_preference,
            'onboarding_seen', v_profile.onboarding_seen,
            'onboarding_ended_at', v_profile.onboarding_ended_at,
            'onboarding_test_restart', v_profile.onboarding_test_restart,
            'onboarding_test_reset_for', v_profile.onboarding_test_reset_for,
            'whatsapp_number', v_profile.whatsapp_number,
            'whatsapp_opt_in', v_profile.whatsapp_opt_in,
            'whatsapp_verified', v_profile.whatsapp_verified,
            'role', v_profile.role,
            'linked_clinician_id', v_profile.linked_clinician_id
        ),
        public._account_identity_json(p_user_id)
    );

    UPDATE public.account_deletion_verifications
    SET request_id = v_req_id
    WHERE id = v_verification_id;

    INSERT INTO public.account_legal_events (user_id, request_id, event, occurred_at, retain_until)
    VALUES (p_user_id, v_req_id, 'requested', v_now, v_now + interval '5 years');

    -- Snapshot every board where the account owns or is a member.
    INSERT INTO public.account_deletion_boards (
        request_id, mtb_id, was_owner, was_member
    )
    SELECT v_req_id, m.id, true, false
    FROM public.mtbs m
    WHERE m.owner_id = p_user_id;

    INSERT INTO public.account_deletion_boards (
        request_id, mtb_id, was_member, previous_joined_at, previous_is_co_owner
    )
    SELECT v_req_id, mm.mtb_id, true, mm.joined_at, mm.is_co_owner
    FROM public.mtb_members mm
    WHERE mm.user_id = p_user_id
    ON CONFLICT (request_id, mtb_id) DO UPDATE
    SET was_member = true,
        previous_joined_at = EXCLUDED.previous_joined_at,
        previous_is_co_owner = EXCLUDED.previous_is_co_owner;

    -- Hand over owned boards using the section 4 rules.
    FOR v_board IN
        SELECT * FROM public.mtbs
        WHERE owner_id = p_user_id
        ORDER BY created_at ASC, id ASC
    LOOP
        v_successor := NULLIF(btrim(coalesce(p_board_successors->>v_board.id::text, '')), '')::uuid;
        v_result := public._handover_mtb(v_board.id, p_user_id, v_successor);

        UPDATE public.account_deletion_boards
        SET successor_user_id = NULLIF(v_result->>'successor_user_id', '')::uuid,
            successor_was_member = (v_result->>'successor_user_id' IS NOT NULL),
            successor_joined_at = NULLIF(v_result->>'successor_joined_at', '')::timestamptz,
            successor_was_co_owner = coalesce((v_result->>'successor_was_co_owner')::boolean, false),
            board_closed = coalesce((v_result->>'outcome') = 'closed', false)
        WHERE request_id = v_req_id
          AND mtb_id = v_board.id;
    END LOOP;

    -- Remove memberships/co-ownerships on all remaining boards.
    DELETE FROM public.mtb_members WHERE user_id = p_user_id;

    -- Past meeting participant entries become "Deleted user".
    INSERT INTO public.account_deletion_participant_snapshots (
        request_id, participant_row_id,
        previous_display_name, previous_verified_name, previous_verified_profession
    )
    SELECT v_req_id, mp.id,
           mp.display_name, mp.verified_name, mp.verified_profession
    FROM public.meeting_participants mp
    WHERE mp.user_id = p_user_id;

    UPDATE public.meeting_participants
    SET display_name = 'Deleted user',
        verified_name = 'Deleted user',
        verified_profession = NULL
    WHERE user_id = p_user_id;

    -- Ticked cases disappear now.
    IF coalesce(p_delete_owned_cases, false) THEN
        UPDATE public.cases
        SET deleted_with_account_at = v_now
        WHERE owner_id = p_user_id
          AND deleted_with_account_at IS NULL;
    END IF;

    -- Build the S3 purge payload before the ticked cases are finally erased.
    v_payload := jsonb_build_object(
        'user_id', p_user_id,
        'delete_prefixes', coalesce((
            SELECT jsonb_agg(DISTINCT 'uploads/' || c.request_id || '/')
            FROM public.cases c
            WHERE c.owner_id = p_user_id
              AND c.deleted_with_account_at IS NOT NULL
              AND c.request_id IS NOT NULL
              AND btrim(c.request_id) <> ''
        ), '[]'::jsonb),
        'kept_upload_prefixes', coalesce((
            SELECT jsonb_agg(DISTINCT 'uploads/' || c.request_id || '/')
            FROM public.cases c
            WHERE c.owner_id = p_user_id
              AND c.deleted_with_account_at IS NULL
              AND c.request_id IS NOT NULL
              AND btrim(c.request_id) <> ''
        ), '[]'::jsonb),
        'delete_keys', coalesce((
            SELECT jsonb_agg(DISTINCT k)
            FROM (
                SELECT d.storage_path AS k
                FROM public.case_documents d
                JOIN public.cases c ON c.id = d.case_id
                WHERE c.owner_id = p_user_id
                UNION
                SELECT d.deleted_s3_key AS k
                FROM public.case_documents d
                JOIN public.cases c ON c.id = d.case_id
                WHERE c.owner_id = p_user_id
                UNION
                SELECT v.s3_key AS k
                FROM public.case_document_versions v
                JOIN public.cases c ON c.id = v.case_id
                WHERE c.owner_id = p_user_id
                  AND c.deleted_with_account_at IS NOT NULL
            ) kk
            WHERE kk.k IS NOT NULL AND btrim(kk.k) <> ''
        ), '[]'::jsonb),
        'avatar_prefixes', jsonb_build_array('profile-pics/' || p_user_id::text || '/'),
        'recording_prefixes', jsonb_build_array('recordings/' || p_user_id::text || '/')
    );

    UPDATE public.account_deletion_requests
    SET s3_purge_payload = v_payload
    WHERE id = v_req_id;

    -- Scrub the visible identity last, once everything needed from the
    -- original profile row has been snapshotted.
    UPDATE public.profiles
    SET full_name = 'Deleted user',
        profession = NULL,
        hospital = NULL,
        avatar_key = NULL,
        deleted_at = v_now
    WHERE id = p_user_id;

    PERFORM set_config('app.account_deletion_request_id', '', true);
    PERFORM set_config('app.account_deletion', '', true);

    RETURN jsonb_build_object(
        'ok', true,
        'request_id', v_req_id,
        'restore_deadline_at', v_deadline
    );
END;
$$;

REVOKE ALL ON FUNCTION public.begin_account_deletion(uuid, text, boolean, jsonb)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.begin_account_deletion(uuid, text, boolean, jsonb)
    TO service_role;

-- ---------------------------------------------------------------------------
-- 5. Restore (during the 30-day window)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.restore_account(p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_req public.account_deletion_requests;
    v_snapshot jsonb;
    v_bs public.account_deletion_boards;
    v_now timestamptz := now();
BEGIN
    IF p_user_id IS NULL THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'NO_ACCOUNT', 'message', 'Account not found.'
        );
    END IF;

    SELECT * INTO v_req
    FROM public.account_deletion_requests
    WHERE user_id = p_user_id AND status = 'pending'
    ORDER BY requested_at DESC
    LIMIT 1
    FOR UPDATE;

    IF v_req.id IS NULL THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'NO_PENDING_DELETION',
            'message', 'There is no pending deletion for this account.'
        );
    END IF;

    IF v_now >= v_req.restore_deadline_at THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'RESTORE_EXPIRED',
            'message', 'The 30-day period to keep this account has ended.',
            'restore_deadline_at', v_req.restore_deadline_at
        );
    END IF;

    PERFORM set_config('app.account_deletion', 'on', true);
    PERFORM set_config('app.suppress_board_history', 'on', true);

    v_snapshot := v_req.profile_snapshot;

    UPDATE public.profiles p
    SET full_name = v_snapshot->>'full_name',
        profession = v_snapshot->>'profession',
        hospital = v_snapshot->>'hospital',
        avatar_key = v_snapshot->>'avatar_key',
        theme_preference = v_snapshot->>'theme_preference',
        onboarding_seen = coalesce(v_snapshot->'onboarding_seen', '{}'::jsonb),
        onboarding_ended_at = NULLIF(v_snapshot->>'onboarding_ended_at', '')::timestamptz,
        onboarding_test_restart = coalesce((v_snapshot->>'onboarding_test_restart')::boolean, false),
        onboarding_test_reset_for = NULLIF(v_snapshot->>'onboarding_test_reset_for', '')::timestamptz,
        whatsapp_number = v_snapshot->>'whatsapp_number',
        whatsapp_opt_in = coalesce((v_snapshot->>'whatsapp_opt_in')::boolean, false),
        whatsapp_verified = coalesce((v_snapshot->>'whatsapp_verified')::boolean, false),
        role = coalesce(v_snapshot->>'role', p.role),
        linked_clinician_id = NULLIF(v_snapshot->>'linked_clinician_id', '')::uuid,
        deleted_at = NULL,
        erased_at = NULL
    WHERE p.id = p_user_id;

    UPDATE public.meeting_participants mp
    SET display_name = s.previous_display_name,
        verified_name = s.previous_verified_name,
        verified_profession = s.previous_verified_profession
    FROM public.account_deletion_participant_snapshots s
    WHERE s.request_id = v_req.id
      AND mp.id = s.participant_row_id;

    DELETE FROM public.account_deletion_participant_snapshots
    WHERE request_id = v_req.id;

    UPDATE public.cases
    SET deleted_with_account_at = NULL
    WHERE owner_id = p_user_id
      AND deleted_with_account_at IS NOT NULL;

    FOR v_bs IN
        SELECT * FROM public.account_deletion_boards
        WHERE request_id = v_req.id
        ORDER BY was_owner DESC, created_at ASC
    LOOP
        IF v_bs.was_owner THEN
            UPDATE public.mtbs
            SET owner_id = p_user_id,
                closed_at = NULL
            WHERE id = v_bs.mtb_id;

            IF v_bs.successor_user_id IS NOT NULL AND v_bs.successor_was_member THEN
                INSERT INTO public.mtb_members (mtb_id, user_id, joined_at, is_co_owner)
                VALUES (
                    v_bs.mtb_id,
                    v_bs.successor_user_id,
                    coalesce(v_bs.successor_joined_at, v_now),
                    coalesce(v_bs.successor_was_co_owner, false)
                )
                ON CONFLICT (mtb_id, user_id) DO UPDATE
                SET joined_at = EXCLUDED.joined_at,
                    is_co_owner = EXCLUDED.is_co_owner;
            END IF;
        END IF;

        IF v_bs.was_member AND NOT v_bs.was_owner THEN
            INSERT INTO public.mtb_members (mtb_id, user_id, joined_at, is_co_owner)
            VALUES (
                v_bs.mtb_id,
                p_user_id,
                coalesce(v_bs.previous_joined_at, v_now),
                coalesce(v_bs.previous_is_co_owner, false)
            )
            ON CONFLICT (mtb_id, user_id) DO UPDATE
            SET joined_at = EXCLUDED.joined_at,
                is_co_owner = EXCLUDED.is_co_owner;
        END IF;
    END LOOP;

    DELETE FROM public.mtb_board_history WHERE request_id = v_req.id;

    UPDATE public.account_deletion_requests
    SET status = 'restored',
        restored_at = v_now,
        profile_snapshot = '{}'::jsonb,
        identity_snapshot = '{}'::jsonb,
        s3_purge_payload = '{}'::jsonb,
        last_error = NULL
    WHERE id = v_req.id;

    DELETE FROM public.account_deletion_boards WHERE request_id = v_req.id;

    INSERT INTO public.account_legal_events (user_id, request_id, event, occurred_at, retain_until)
    VALUES (p_user_id, v_req.id, 'restored', v_now, v_now + interval '5 years');

    PERFORM set_config('app.suppress_board_history', '', true);
    PERFORM set_config('app.account_deletion', '', true);

    RETURN jsonb_build_object('ok', true, 'restored', true, 'request_id', v_req.id);
END;
$$;

REVOKE ALL ON FUNCTION public.restore_account(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.restore_account(uuid) TO service_role;

-- ---------------------------------------------------------------------------
-- 6. Erase (day 30, or forced for testing)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.erase_account(
    p_request_id uuid,
    p_now timestamptz DEFAULT now(),
    p_force boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_req public.account_deletion_requests;
    v_profile public.profiles;
    v_now timestamptz := coalesce(p_now, now());
    v_erased_at timestamptz;
    v_retain_until timestamptz;
    v_legal_id uuid;
    v_was_erased boolean := false;
    v_phone text;
    v_auth_phone text;
    v_final public.account_deletion_requests;
BEGIN
    SELECT * INTO v_req
    FROM public.account_deletion_requests
    WHERE id = p_request_id
    FOR UPDATE;
    IF v_req.id IS NULL THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'NOT_FOUND', 'message', 'Deletion request not found.'
        );
    END IF;
    IF v_req.status = 'restored' THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'RESTORED',
            'message', 'This account was restored and cannot be erased.'
        );
    END IF;
    IF v_req.status = 'pending'
       AND NOT p_force
       AND v_now < v_req.restore_deadline_at THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'NOT_DUE',
            'restore_deadline_at', v_req.restore_deadline_at
        );
    END IF;

    PERFORM set_config('app.account_deletion', 'on', true);
    PERFORM set_config('app.account_deletion_request_id', v_req.id::text, true);

    IF v_req.status = 'pending' THEN
        v_erased_at := v_now;
        v_retain_until := v_now + interval '5 years';

        INSERT INTO public.account_legal_records (
            user_id, request_id, identity, requested_at, erased_at, retain_until
        ) VALUES (
            v_req.user_id,
            v_req.id,
            coalesce(
                nullif(v_req.identity_snapshot, '{}'::jsonb),
                public._account_identity_json(v_req.user_id)
            ),
            v_req.requested_at,
            v_erased_at,
            v_retain_until
        )
        ON CONFLICT (request_id) DO NOTHING
        RETURNING id INTO v_legal_id;

        IF v_legal_id IS NOT NULL THEN
            -- Board ownership/membership/co-owner history for every board this
            -- account touched.
            INSERT INTO public.account_legal_board_history (
                legal_record_id, user_id, mtb_id, board_name, event,
                history_user_id, actor_user_id, occurred_at, request_id,
                details, retain_until
            )
            SELECT v_legal_id,
                   v_req.user_id,
                   h.mtb_id,
                   coalesce(m.name, 'Unknown board'),
                   h.event,
                   h.user_id,
                   h.actor_user_id,
                   h.occurred_at,
                   h.request_id,
                   h.details,
                   v_retain_until
            FROM public.mtb_board_history h
            LEFT JOIN public.mtbs m ON m.id = h.mtb_id
            WHERE h.mtb_id IN (
                SELECT b.mtb_id
                FROM public.account_deletion_boards b
                WHERE b.request_id = v_req.id
                UNION
                SELECT h2.mtb_id
                FROM public.mtb_board_history h2
                WHERE h2.user_id = v_req.user_id
                UNION
                SELECT h3.mtb_id
                FROM public.mtb_board_history h3
                WHERE h3.actor_user_id = v_req.user_id
            );

            -- Every opinion/reply the doctor posted anywhere, plus every
            -- opinion/reply on the cases ticked for deletion.
            INSERT INTO public.account_legal_opinions (
                legal_record_id, user_id, author_user_id, author_identity,
                case_code, mtb_id, board_name, opinion_id, parent_opinion_id,
                opinion_text, posted_at, is_reply, is_from_deleted_case, retain_until
            )
            SELECT v_legal_id,
                   v_req.user_id,
                   o.user_id,
                   public._account_identity_json(o.user_id),
                   c.case_name,
                   o.mtb_id,
                   m.name,
                   o.id,
                   o.parent_id,
                   o.opinion_text,
                   coalesce(o.created_at, v_now),
                   (o.parent_id IS NOT NULL),
                   (c.owner_id = v_req.user_id AND c.deleted_with_account_at IS NOT NULL),
                   v_retain_until
            FROM public.case_opinions o
            JOIN public.cases c ON c.id = o.case_id
            LEFT JOIN public.mtbs m ON m.id = o.mtb_id
            WHERE o.user_id = v_req.user_id
               OR (c.owner_id = v_req.user_id AND c.deleted_with_account_at IS NOT NULL);

            UPDATE public.account_legal_events
            SET retain_until = v_retain_until
            WHERE request_id = v_req.id;

            INSERT INTO public.account_legal_events (
                user_id, request_id, event, occurred_at, retain_until
            ) VALUES (
                v_req.user_id, v_req.id, 'erased', v_erased_at, v_retain_until
            );
        END IF;

        UPDATE public.account_deletion_requests
        SET status = 'erased',
            erased_at = v_erased_at,
            legal_retain_until = v_retain_until
        WHERE id = v_req.id;
    ELSE
        v_was_erased := true;
        v_erased_at := v_req.erased_at;
        v_retain_until := v_req.legal_retain_until;
    END IF;

    SELECT * INTO v_profile
    FROM public.profiles
    WHERE id = v_req.user_id
    FOR UPDATE;

    v_phone := coalesce(
        nullif(v_req.profile_snapshot->>'whatsapp_number', ''),
        v_profile.whatsapp_number
    );
    v_auth_phone := nullif(v_req.identity_snapshot->>'phone', '');

    IF v_phone IS NOT NULL THEN
        DELETE FROM public.whatsapp_otps
        WHERE phone = ANY (public.phone_variants(v_phone));
    END IF;
    IF v_auth_phone IS NOT NULL THEN
        DELETE FROM public.whatsapp_otps
        WHERE phone = ANY (public.phone_variants(v_auth_phone));
    END IF;

    -- Ticked cases vanish completely; kept cases lose the patient name.
    DELETE FROM public.cases
    WHERE owner_id = v_req.user_id
      AND deleted_with_account_at IS NOT NULL;

    UPDATE public.cases
    SET patient_name = NULL
    WHERE owner_id = v_req.user_id
      AND deleted_with_account_at IS NULL;

    DELETE FROM public.feedback WHERE user_id = v_req.user_id;
    DELETE FROM public.speech_transcriptions WHERE user_id = v_req.user_id;
    DELETE FROM public.meeting_join_tickets WHERE user_id = v_req.user_id;
    DELETE FROM public.account_deletion_verifications WHERE user_id = v_req.user_id;
    DELETE FROM public.account_deletion_participant_snapshots WHERE request_id = v_req.id;

    IF v_profile.id IS NOT NULL THEN
        UPDATE public.profiles
        SET full_name = 'Deleted user',
            profession = NULL,
            hospital = NULL,
            avatar_key = NULL,
            theme_preference = NULL,
            onboarding_seen = '{}'::jsonb,
            onboarding_ended_at = NULL,
            onboarding_test_restart = false,
            onboarding_test_reset_for = NULL,
            whatsapp_number = NULL,
            whatsapp_opt_in = false,
            whatsapp_verified = false,
            deleted_at = coalesce(deleted_at, v_req.requested_at),
            erased_at = coalesce(erased_at, v_erased_at)
        WHERE id = v_req.user_id;
    END IF;

    -- Clear the restore/identity snapshots now the legal record holds what is
    -- needed. Keep s3_purge_payload until the Edge cleanup succeeds.
    UPDATE public.account_deletion_requests
    SET profile_snapshot = '{}'::jsonb,
        identity_snapshot = '{}'::jsonb
    WHERE id = v_req.id;

    PERFORM set_config('app.account_deletion_request_id', '', true);
    PERFORM set_config('app.account_deletion', '', true);

    SELECT * INTO v_final
    FROM public.account_deletion_requests
    WHERE id = v_req.id;

    RETURN jsonb_build_object(
        'ok', true,
        'request_id', v_final.id,
        'user_id', v_final.user_id,
        'status', v_final.status,
        'erased_at', v_final.erased_at,
        'legal_retain_until', v_final.legal_retain_until,
        'already_erased', v_was_erased,
        's3_purge_payload', coalesce(v_final.s3_purge_payload, '{}'::jsonb),
        'auth_cleanup_done', v_final.auth_cleanup_done,
        's3_cleanup_done', v_final.s3_cleanup_done
    );
END;
$$;

REVOKE ALL ON FUNCTION public.erase_account(uuid, timestamptz, boolean)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.erase_account(uuid, timestamptz, boolean)
    TO service_role;

-- ---------------------------------------------------------------------------
-- 7. Day-30 external cleanup tracking and due-list
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mark_erasure_external_done(
    p_request_id uuid,
    p_auth_done boolean DEFAULT NULL,
    p_s3_done boolean DEFAULT NULL,
    p_error text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_row public.account_deletion_requests;
BEGIN
    UPDATE public.account_deletion_requests r
    SET auth_cleanup_done = r.auth_cleanup_done OR coalesce(p_auth_done, false),
        s3_cleanup_done = r.s3_cleanup_done OR coalesce(p_s3_done, false),
        last_error = p_error,
        s3_purge_payload = CASE
            WHEN (r.auth_cleanup_done OR coalesce(p_auth_done, false))
             AND (r.s3_cleanup_done OR coalesce(p_s3_done, false))
                THEN '{}'::jsonb
            ELSE r.s3_purge_payload
        END
    WHERE r.id = p_request_id
      AND r.status = 'erased'
    RETURNING * INTO v_row;

    IF v_row.id IS NULL THEN
        RETURN jsonb_build_object(
            'ok', false, 'code', 'NOT_FOUND',
            'message', 'No erased deletion request with that id.'
        );
    END IF;

    RETURN jsonb_build_object(
        'ok', true,
        'auth_cleanup_done', v_row.auth_cleanup_done,
        's3_cleanup_done', v_row.s3_cleanup_done
    );
END;
$$;

REVOKE ALL ON FUNCTION public.mark_erasure_external_done(uuid, boolean, boolean, text)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_erasure_external_done(uuid, boolean, boolean, text)
    TO service_role;

CREATE OR REPLACE FUNCTION public.list_due_account_erasures(p_now timestamptz DEFAULT now())
RETURNS TABLE (
    request_id uuid,
    user_id uuid,
    status text,
    restore_deadline_at timestamptz,
    erased_at timestamptz,
    auth_cleanup_done boolean,
    s3_cleanup_done boolean,
    s3_purge_payload jsonb,
    last_error text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT r.id,
           r.user_id,
           r.status,
           r.restore_deadline_at,
           r.erased_at,
           r.auth_cleanup_done,
           r.s3_cleanup_done,
           r.s3_purge_payload,
           r.last_error
    FROM public.account_deletion_requests r
    WHERE (r.status = 'pending' AND r.restore_deadline_at <= coalesce(p_now, now()))
       OR (
           r.status = 'erased'
           AND (NOT r.auth_cleanup_done OR NOT r.s3_cleanup_done)
       )
    ORDER BY r.requested_at ASC, r.id ASC;
$$;

REVOKE ALL ON FUNCTION public.list_due_account_erasures(timestamptz)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.list_due_account_erasures(timestamptz)
    TO service_role;

-- ---------------------------------------------------------------------------
-- 8. Legal retention purge (5 years after final deletion)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.purge_expired_legal_records(p_now timestamptz DEFAULT now())
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_now timestamptz := coalesce(p_now, now());
    v_history integer;
    v_opinions integer;
    v_events integer;
    v_records integer;
BEGIN
    DELETE FROM public.account_legal_board_history
    WHERE retain_until <= v_now;
    GET DIAGNOSTICS v_history = ROW_COUNT;

    DELETE FROM public.account_legal_opinions
    WHERE retain_until <= v_now;
    GET DIAGNOSTICS v_opinions = ROW_COUNT;

    DELETE FROM public.account_legal_events
    WHERE retain_until <= v_now;
    GET DIAGNOSTICS v_events = ROW_COUNT;

    DELETE FROM public.account_legal_records
    WHERE retain_until <= v_now;
    GET DIAGNOSTICS v_records = ROW_COUNT;

    RETURN jsonb_build_object(
        'legal_records_deleted', v_records,
        'board_history_deleted', v_history,
        'opinions_deleted', v_opinions,
        'events_deleted', v_events
    );
END;
$$;

REVOKE ALL ON FUNCTION public.purge_expired_legal_records(timestamptz)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.purge_expired_legal_records(timestamptz)
    TO service_role;

-- ---------------------------------------------------------------------------
-- 9. Tighten the remaining account-scoped tables for inactive accounts
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Users can insert own feedback" ON public.feedback;
CREATE POLICY "Users can insert own feedback" ON public.feedback
    FOR INSERT WITH CHECK (
        auth.uid() = user_id AND public.is_account_active()
    );
DROP POLICY IF EXISTS "Users can view own feedback" ON public.feedback;
CREATE POLICY "Users can view own feedback" ON public.feedback
    FOR SELECT USING (
        auth.uid() = user_id AND public.is_account_active()
    );
REVOKE ALL ON public.feedback FROM anon;

DROP POLICY IF EXISTS "Users can view their own speech transcriptions" ON public.speech_transcriptions;
CREATE POLICY "Users can view their own speech transcriptions" ON public.speech_transcriptions
    FOR SELECT USING (
        auth.uid() = user_id AND public.is_account_active()
    );
DROP POLICY IF EXISTS "Users can create their own speech transcriptions" ON public.speech_transcriptions;
CREATE POLICY "Users can create their own speech transcriptions" ON public.speech_transcriptions
    FOR INSERT WITH CHECK (
        auth.uid() = user_id AND public.is_account_active()
    );
DROP POLICY IF EXISTS "Users can update their own speech transcriptions" ON public.speech_transcriptions;
CREATE POLICY "Users can update their own speech transcriptions" ON public.speech_transcriptions
    FOR UPDATE USING (
        auth.uid() = user_id AND public.is_account_active()
    )
    WITH CHECK (
        auth.uid() = user_id AND public.is_account_active()
    );
DROP POLICY IF EXISTS "Users can delete their own speech transcriptions" ON public.speech_transcriptions;
CREATE POLICY "Users can delete their own speech transcriptions" ON public.speech_transcriptions
    FOR DELETE USING (
        auth.uid() = user_id AND public.is_account_active()
    );
REVOKE ALL ON public.speech_transcriptions FROM anon;

-- ---------------------------------------------------------------------------
-- 10. Scheduling (pg_cron + pg_net, secrets read from Supabase Vault)
-- ---------------------------------------------------------------------------
-- pg_cron is not enabled in the baseline. Try to enable it; on environments
-- without the extension (local PGlite tests) the guarded DO block below is a
-- no-op. pg_net and supabase_vault are already enabled by the baseline.
CREATE EXTENSION IF NOT EXISTS pg_cron;

-- Daily call to the delete_account Edge Function's run_due_jobs action. The
-- URL and shared secret are NOT stored in this migration: operators create
-- two Vault secrets named account_deletion_cron_url and
-- account_deletion_cron_secret (the Edge Function reads the same value from
-- its DELETE_ACCOUNT_CRON_SECRET environment variable).
CREATE OR REPLACE FUNCTION public.account_deletion_daily_job()
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    v_url text;
    v_secret text;
BEGIN
    SELECT decrypted_secret INTO v_url
    FROM vault.decrypted_secrets
    WHERE name = 'account_deletion_cron_url'
    LIMIT 1;

    SELECT decrypted_secret INTO v_secret
    FROM vault.decrypted_secrets
    WHERE name = 'account_deletion_cron_secret'
    LIMIT 1;

    IF coalesce(btrim(v_url), '') = '' THEN
        RAISE NOTICE 'account_deletion_daily_job: vault secret account_deletion_cron_url is missing';
        RETURN NULL;
    END IF;

    RETURN net.http_post(
        url := v_url,
        body := jsonb_build_object('action', 'run_due_jobs'),
        headers := jsonb_build_object(
            'Content-Type', 'application/json',
            'x-cron-secret', coalesce(v_secret, '')
        ),
        timeout_milliseconds := 120000
    );
END;
$$;

REVOKE ALL ON FUNCTION public.account_deletion_daily_job() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.account_deletion_daily_job() TO service_role;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron')
       OR to_regprocedure('cron.schedule(text,text,text)') IS NOT NULL THEN
        PERFORM cron.schedule(
            'issue93_account_deletion_daily',
            '15 2 * * *',
            'SELECT public.account_deletion_daily_job();'
        );
        PERFORM cron.schedule(
            'issue93_legal_record_purge',
            '45 2 * * *',
            'SELECT public.purge_expired_legal_records();'
        );
    END IF;
END;
$$;
