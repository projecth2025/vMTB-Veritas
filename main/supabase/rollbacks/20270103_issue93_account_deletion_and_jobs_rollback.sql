-- Rollback for 20270103_issue93_account_deletion_and_jobs.sql
--
-- Unschedules the #93 pg_cron jobs (if pg_cron is installed), drops the
-- deletion/legal tables and RPCs, and restores the pre-#93 feedback /
-- speech_transcriptions policies and grants. The Edge Function and UI that
-- call these RPCs must be rolled back with it.

BEGIN;

-- 1. Unschedule the jobs when pg_cron is present. The extension itself is
-- shared infrastructure and is left installed.
DO $$
BEGIN
    IF to_regprocedure('cron.unschedule(text)') IS NOT NULL THEN
        IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'issue93_account_deletion_daily') THEN
            PERFORM cron.unschedule('issue93_account_deletion_daily');
        END IF;
        IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'issue93_legal_record_purge') THEN
            PERFORM cron.unschedule('issue93_legal_record_purge');
        END IF;
    END IF;
END;
$$;

-- 2. Drop #93 functions and private tables.
DROP FUNCTION IF EXISTS public.account_deletion_daily_job();
DROP FUNCTION IF EXISTS public.purge_expired_legal_records(timestamptz);
DROP FUNCTION IF EXISTS public.list_due_account_erasures(timestamptz);
DROP FUNCTION IF EXISTS public.mark_erasure_external_done(uuid, boolean, boolean, text);
DROP FUNCTION IF EXISTS public.erase_account(uuid, timestamptz, boolean);
DROP FUNCTION IF EXISTS public.restore_account(uuid);
DROP FUNCTION IF EXISTS public.begin_account_deletion(uuid, text, boolean, jsonb);
DROP FUNCTION IF EXISTS public.account_deletion_preflight(uuid);
DROP FUNCTION IF EXISTS public._account_identity_json(uuid);

DROP TABLE IF EXISTS public.account_legal_board_history;
DROP TABLE IF EXISTS public.account_legal_opinions;
DROP TABLE IF EXISTS public.account_legal_events;
DROP TABLE IF EXISTS public.account_legal_records;
DROP TABLE IF EXISTS public.account_deletion_participant_snapshots;
DROP TABLE IF EXISTS public.account_deletion_boards;
DROP TABLE IF EXISTS public.account_deletion_verifications;
DROP TABLE IF EXISTS public.account_deletion_requests;

-- 3. Restore feedback policies/grants to their pre-#93 shape.
DROP POLICY IF EXISTS "Users can insert own feedback" ON public.feedback;
CREATE POLICY "Users can insert own feedback" ON public.feedback
    FOR INSERT WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "Users can view own feedback" ON public.feedback;
CREATE POLICY "Users can view own feedback" ON public.feedback
    FOR SELECT USING (auth.uid() = user_id);
GRANT ALL ON public.feedback TO anon, authenticated;

-- 4. Restore speech_transcriptions policies/grants.
DROP POLICY IF EXISTS "Users can view their own speech transcriptions" ON public.speech_transcriptions;
CREATE POLICY "Users can view their own speech transcriptions" ON public.speech_transcriptions
    FOR SELECT USING (auth.uid() = user_id);
DROP POLICY IF EXISTS "Users can create their own speech transcriptions" ON public.speech_transcriptions;
CREATE POLICY "Users can create their own speech transcriptions" ON public.speech_transcriptions
    FOR INSERT WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "Users can update their own speech transcriptions" ON public.speech_transcriptions;
CREATE POLICY "Users can update their own speech transcriptions" ON public.speech_transcriptions
    FOR UPDATE USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "Users can delete their own speech transcriptions" ON public.speech_transcriptions;
CREATE POLICY "Users can delete their own speech transcriptions" ON public.speech_transcriptions
    FOR DELETE USING (auth.uid() = user_id);
GRANT ALL ON public.speech_transcriptions TO anon, authenticated;

COMMIT;
