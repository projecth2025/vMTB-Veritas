-- Rollback for ../migrations/20261210_issue92_leave_mtb_rpc.sql
--
-- Drops leave_mtb(). Do not run it while a deployed main/ still calls
-- leaveMTB: that call would start failing with "function ... does not
-- exist". Roll the frontend back first (or run it only as part of rolling
-- back the whole of issue #92).

DROP FUNCTION IF EXISTS public.leave_mtb(UUID);
