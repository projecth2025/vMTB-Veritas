import { useCallback, useEffect, useRef, useState, type ReactNode } from 'react';
import { useNavigate } from 'react-router-dom';
import { AlertTriangle, CheckCircle2, Loader2 } from 'lucide-react';
import { Layout } from '../components/Layout';
import { OtpCodeInput } from '../components/OtpCodeInput';
import { useAuth } from '../context/AuthContext';
import { useOtpFlow } from '../hooks/useOtpFlow';
import { sendWhatsAppOTP, verifyWhatsAppOTPForDeleteAccount } from '../services/whatsappOtp';
import {
  DeleteAccountError,
  deleteAccount,
  getDeletionPreflight,
  type BoardMemberOption,
  type BoardSummary,
  type PreflightResult,
} from '../services/deleteAccount';

// sessionStorage keys shared with AuthCallback.tsx and Login.tsx (issue #93).
const VERIFICATION_KEY = 'vmtb.deleteAccount.verification';
const AUTH_ERROR_KEY = 'vmtb.deleteAccount.authError';
const DRAFT_KEY = 'vmtb.deleteAccount.draft';
const SCHEDULED_KEY = 'vmtb.deleteAccount.scheduled';

type WizardStep = 'cases' | 'boards' | 'verify' | 'confirm';
const STEP_ORDER: WizardStep[] = ['cases', 'boards', 'verify', 'confirm'];
const STEP_LABELS: Record<WizardStep, string> = {
  cases: 'Cases',
  boards: 'Boards',
  verify: 'Verify',
  confirm: 'Confirm',
};

interface StoredVerification {
  proof: string;
  expires_at: string;
  user_id: string;
}

interface StoredDraft {
  userId: string;
  deleteOwnedCases: boolean;
  boardSuccessors: Record<string, string>;
  step: WizardStep;
}

function roleLabel(role: string | null | undefined): string {
  switch (role) {
    case 'clinician':
      return 'Clinician';
    case 'site_data_coordinator':
      return 'Site Data Coordinator';
    case 'mtb_expert':
      return 'MTB Expert';
    default:
      return '';
  }
}

function optionLabel(option: BoardMemberOption): string {
  const name = option.fullName?.trim() || 'Unnamed member';
  const meta = [option.profession, roleLabel(option.role)].filter(Boolean).join(', ');
  return meta ? `${name} (${meta})` : name;
}

function boardDefaultName(board: BoardSummary): string | null {
  if (!board.defaultSuccessorUserId) return null;
  const option = board.options.find((o) => o.userId === board.defaultSuccessorUserId);
  return option ? optionLabel(option) : null;
}

function readStoredJson<T>(key: string): T | null {
  try {
    const raw = window.sessionStorage.getItem(key);
    if (!raw) return null;
    return JSON.parse(raw) as T;
  } catch {
    return null;
  }
}

function removeStored(key: string) {
  try {
    window.sessionStorage.removeItem(key);
  } catch {
    // storage can be unavailable (private browsing)
  }
}

export function DeleteAccount() {
  const navigate = useNavigate();
  const { authState, user, signInWithGoogle, logout } = useAuth();
  const isFrozen = authState.phase === 'account_frozen';

  const [preflight, setPreflight] = useState<PreflightResult | null>(null);
  const [preflightLoading, setPreflightLoading] = useState(true);
  const [preflightError, setPreflightError] = useState<string | null>(null);
  const [retryNonce, setRetryNonce] = useState(0);

  const [step, setStep] = useState<WizardStep>('cases');
  const [deleteOwnedCases, setDeleteOwnedCases] = useState(false);
  const [boardSuccessors, setBoardSuccessors] = useState<Record<string, string>>({});

  const [proof, setProof] = useState<string | null>(null);
  const [proofExpiresAt, setProofExpiresAt] = useState<string | null>(null);
  const [verifyError, setVerifyError] = useState<string | null>(null);
  const [otpSent, setOtpSent] = useState(false);
  const [googleLoading, setGoogleLoading] = useState(false);

  const [confirmText, setConfirmText] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [submitError, setSubmitError] = useState<{
    message: string;
    caseName?: string;
    code?: string;
  } | null>(null);
  const [pendingDraft, setPendingDraft] = useState<StoredDraft | null>(null);
  const proofLoadedRef = useRef(false);

  // Restore verification proof / draft after a Google round-trip or a refresh.
  useEffect(() => {
    const userId = user?.id;
    if (!userId) return;

    try {
      const authErr = window.sessionStorage.getItem(AUTH_ERROR_KEY);
      if (authErr) {
        setVerifyError(authErr);
        window.sessionStorage.removeItem(AUTH_ERROR_KEY);
      }
    } catch {
      // ignore storage errors
    }

    const draft = readStoredJson<StoredDraft>(DRAFT_KEY);
    if (
      draft &&
      typeof draft === 'object' &&
      draft.userId === userId &&
      typeof draft.step === 'string' &&
      STEP_ORDER.includes(draft.step)
    ) {
      const successors =
        draft.boardSuccessors &&
        typeof draft.boardSuccessors === 'object' &&
        !Array.isArray(draft.boardSuccessors)
          ? draft.boardSuccessors
          : {};
      setPendingDraft({
        userId,
        deleteOwnedCases: draft.deleteOwnedCases === true,
        boardSuccessors: successors,
        step: draft.step,
      });
    } else if (draft) {
      removeStored(DRAFT_KEY);
    }

    if (!proofLoadedRef.current) {
      proofLoadedRef.current = true;
      const verification = readStoredJson<StoredVerification>(VERIFICATION_KEY);
      if (
        verification &&
        typeof verification.proof === 'string' &&
        verification.proof &&
        typeof verification.expires_at === 'string' &&
        verification.user_id === userId &&
        new Date(verification.expires_at).getTime() > Date.now()
      ) {
        setProof(verification.proof);
        setProofExpiresAt(verification.expires_at);
        if (!draft) setStep('verify');
      } else if (verification) {
        removeStored(VERIFICATION_KEY);
      }
    }
  }, [user?.id]);

  useEffect(() => {
    let cancelled = false;
    (async () => {
      setPreflightLoading(true);
      setPreflightError(null);
      setPreflight(null);
      try {
        const result = await getDeletionPreflight();
        if (!cancelled) setPreflight(result);
      } catch (err) {
        if (!cancelled) {
          setPreflightError(
            err instanceof Error ? err.message : 'Could not check whether your account can be deleted.'
          );
        }
      } finally {
        if (!cancelled) setPreflightLoading(false);
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [retryNonce]);

  // Apply a saved draft once the preflight confirms which boards/options exist.
  useEffect(() => {
    if (!pendingDraft || !preflight || !preflight.ok || !user?.id) return;
    if (pendingDraft.userId !== user.id) {
      setPendingDraft(null);
      return;
    }
    setDeleteOwnedCases(pendingDraft.deleteOwnedCases === true);
    const valid: Record<string, string> = {};
    for (const [boardId, successorId] of Object.entries(pendingDraft.boardSuccessors)) {
      const board = preflight.boards.find((b) => b.id === boardId);
      if (board && board.options.some((o) => o.userId === successorId)) {
        valid[boardId] = successorId;
      }
    }
    setBoardSuccessors(valid);
    setStep(pendingDraft.step);
    setPendingDraft(null);
    removeStored(DRAFT_KEY);
  }, [pendingDraft, preflight, user?.id]);

  const storeProof = useCallback(
    (newProof: string, expiresAt: string) => {
      setProof(newProof);
      setProofExpiresAt(expiresAt);
      setVerifyError(null);
      try {
        window.sessionStorage.setItem(
          VERIFICATION_KEY,
          JSON.stringify({ proof: newProof, expires_at: expiresAt, user_id: user?.id ?? '' })
        );
      } catch {
        // The proof still works for this page view; only refresh persistence is lost.
      }
    },
    [user?.id]
  );

  const clearProof = useCallback(() => {
    setProof(null);
    setProofExpiresAt(null);
    removeStored(VERIFICATION_KEY);
  }, []);

  const otpFlow = useOtpFlow({
    send: () => sendWhatsAppOTP('', 'delete_account'),
    verify: async (otp) => {
      const result = await verifyWhatsAppOTPForDeleteAccount({ otp });
      if (!result.success || !result.proof || !result.expires_at) {
        return {
          success: false,
          error: result.error || 'The code is incorrect or has expired. Please try again.',
        };
      }
      storeProof(result.proof, result.expires_at);
      return { success: true };
    },
  });

  const handleSendDeleteOtp = async () => {
    setVerifyError(null);
    const result = await otpFlow.sendOtp('');
    if (result.success) setOtpSent(true);
  };

  const handleResendDeleteOtp = async () => {
    if (!otpFlow.canResend) return;
    await otpFlow.resendOtp('');
  };

  const handleVerifyDeleteOtp = async () => {
    setVerifyError(null);
    await otpFlow.verifyOtp();
  };

  const handleGoogleVerify = async () => {
    if (!user?.id) return;
    setVerifyError(null);
    setGoogleLoading(true);
    try {
      const draft: StoredDraft = {
        userId: user.id,
        deleteOwnedCases,
        boardSuccessors,
        step: 'verify',
      };
      window.sessionStorage.setItem(DRAFT_KEY, JSON.stringify(draft));
      removeStored(AUTH_ERROR_KEY);
      await signInWithGoogle('delete-account');
      // The browser redirects to Google; keep the button in its loading state.
    } catch (err) {
      setVerifyError(
        err instanceof Error ? err.message : 'Failed to start Google verification. Please try again.'
      );
      setGoogleLoading(false);
    }
  };

  const handleVerifyNext = () => {
    if (!proof) {
      setVerifyError('Verify it is you before deleting your account.');
      return;
    }
    if (proofExpiresAt && new Date(proofExpiresAt).getTime() <= Date.now()) {
      clearProof();
      otpFlow.reset();
      setOtpSent(false);
      setVerifyError("Your verification has expired. Please verify it's you again.");
      return;
    }
    setVerifyError(null);
    setStep('confirm');
  };

  const handleDelete = async () => {
    if (!proof || confirmText !== 'DELETE' || submitting) return;
    if (proofExpiresAt && new Date(proofExpiresAt).getTime() <= Date.now()) {
      clearProof();
      otpFlow.reset();
      setOtpSent(false);
      setVerifyError("Your verification has expired. Please verify it's you again.");
      setStep('verify');
      return;
    }

    setSubmitting(true);
    setSubmitError(null);
    try {
      const result = await deleteAccount({ proof, deleteOwnedCases, boardSuccessors });
      if (result.ok) {
        clearProof();
        otpFlow.reset();
        removeStored(DRAFT_KEY);
        try {
          window.sessionStorage.setItem(SCHEDULED_KEY, result.restoreDeadlineAt);
        } catch {
          // Login also receives the deadline through router state.
        }
        navigate('/login', {
          replace: true,
          state: { accountDeletionScheduled: result.restoreDeadlineAt },
        });
        await logout();
        return;
      }
      if (result.code === 'INVALID_VERIFICATION') {
        clearProof();
        otpFlow.reset();
        setOtpSent(false);
        setVerifyError(result.message);
        setStep('verify');
        return;
      }
      setSubmitError({
        message: result.message,
        caseName: result.caseName,
        code: result.code,
      });
    } catch (err) {
      if (err instanceof DeleteAccountError) {
        if (err.code === 'INVALID_VERIFICATION') {
          clearProof();
          otpFlow.reset();
          setOtpSent(false);
          setVerifyError(err.message);
          setStep('verify');
          return;
        }
        setSubmitError({ message: err.message, caseName: err.caseName, code: err.code });
      } else {
        setSubmitError({
          message: err instanceof Error ? err.message : 'Could not delete your account. Please try again.',
        });
      }
    } finally {
      setSubmitting(false);
    }
  };

  const shell = (body: ReactNode) =>
    isFrozen ? (
      <div className="min-h-screen bg-bg px-4 py-8">
        <div className="max-w-3xl mx-auto">{body}</div>
      </div>
    ) : (
      <Layout>
        <div className="max-w-3xl mx-auto">{body}</div>
      </Layout>
    );

  if (preflightLoading) {
    return shell(
      <div className="bg-surface border border-border rounded-xl p-8 text-center">
        <Loader2 className="w-8 h-8 text-primary animate-spin mx-auto mb-3" />
        <p className="text-text-muted">Checking your account...</p>
      </div>
    );
  }

  if (preflightError) {
    return shell(
      <div className="bg-surface border border-border rounded-xl p-8 text-center space-y-4">
        <h1 className="text-xl font-semibold text-text">Couldn't load your account</h1>
        <p className="text-sm text-text-muted">{preflightError}</p>
        <div className="flex flex-col sm:flex-row gap-3 justify-center">
          <button
            type="button"
            onClick={() => setRetryNonce((n) => n + 1)}
            className="px-5 py-2.5 rounded-lg font-medium text-on-solid bg-primary-solid hover:bg-primary-solid-hover transition"
          >
            Try again
          </button>
          <button
            type="button"
            onClick={() => navigate('/')}
            className="px-5 py-2.5 rounded-lg font-medium text-text border border-border bg-surface hover:bg-bg transition"
          >
            Back
          </button>
        </div>
      </div>
    );
  }

  if (!preflight) return null;

  if (!preflight.ok) {
    return shell(
      <div className="bg-surface border border-border rounded-xl p-8 space-y-4">
        <div className="flex items-start gap-3">
          <AlertTriangle className="w-6 h-6 text-warning flex-shrink-0 mt-0.5" />
          <div>
            <h1 className="text-xl font-semibold text-text mb-1">You can't delete your account right now</h1>
            <p className="text-sm text-text-muted">{preflight.message}</p>
            {preflight.caseName && (
              <p className="text-sm font-medium text-text mt-2">Case: {preflight.caseName}</p>
            )}
          </div>
        </div>
        <div className="flex flex-col sm:flex-row gap-3">
          <button
            type="button"
            onClick={() => setRetryNonce((n) => n + 1)}
            className="px-5 py-2.5 rounded-lg font-medium text-on-solid bg-primary-solid hover:bg-primary-solid-hover transition"
          >
            Try again
          </button>
          <button
            type="button"
            onClick={() => navigate('/')}
            className="px-5 py-2.5 rounded-lg font-medium text-text border border-border bg-surface hover:bg-bg transition"
          >
            Back
          </button>
        </div>
      </div>
    );
  }

  const stepIndex = STEP_ORDER.indexOf(step);
  const verifyErrorText = verifyError || otpFlow.error?.message || null;

  const setBoardSuccessor = (boardId: string, userId: string) => {
    setBoardSuccessors((prev) => {
      const next = { ...prev };
      if (userId) next[boardId] = userId;
      else delete next[boardId];
      return next;
    });
  };

  return shell(
    <div className="bg-surface border border-border rounded-xl p-6 sm:p-8">
      <h1 className="text-2xl font-semibold text-text mb-1">Delete account</h1>
      <p className="text-sm text-text-muted mb-6">
        Deleting takes effect immediately. You can restore everything within 30 days by signing in
        again.
      </p>

      <ol className="flex items-center gap-2 mb-8">
        {STEP_ORDER.map((s, idx) => {
          const active = s === step;
          const done = stepIndex > idx;
          return (
            <li key={s} className="flex items-center gap-2 flex-1 min-w-0">
              <span
                className={`w-7 h-7 flex-shrink-0 rounded-full flex items-center justify-center text-xs font-semibold border ${
                  active
                    ? 'bg-primary-solid text-on-solid border-primary-solid'
                    : done
                      ? 'bg-success-bg text-success border-success-border'
                      : 'bg-surface text-text-muted border-border'
                }`}
              >
                {idx + 1}
              </span>
              <span
                className={`text-sm truncate ${active ? 'text-text font-medium' : 'text-text-muted'}`}
              >
                {STEP_LABELS[s]}
              </span>
              {idx < STEP_ORDER.length - 1 && (
                <span className="flex-1 h-px bg-border min-w-[8px]" aria-hidden="true" />
              )}
            </li>
          );
        })}
      </ol>

      {step === 'cases' && (
        <div className="space-y-5">
          <h2 className="text-lg font-semibold text-text">Your cases</h2>
          <p className="text-sm text-text-muted">
            Your cases stay on vMTB so that the doctors and boards who reviewed them keep a complete
            record of each patient's discussion and care. Your name will be replaced with "Deleted
            user".
          </p>

          <div>
            <p className="text-sm font-medium text-text mb-2">
              You own {preflight.caseCount} {preflight.caseCount === 1 ? 'case' : 'cases'} (
              {preflight.activeCaseCount} active, {preflight.archivedCaseCount} archived)
            </p>
            {preflight.cases.length === 0 ? (
              <p className="text-sm text-text-muted">You don't own any cases.</p>
            ) : (
              <ul className="border border-border rounded-lg divide-y divide-border max-h-64 overflow-y-auto">
                {preflight.cases.map((c) => (
                  <li key={c.id} className="flex items-center justify-between gap-3 px-3 py-2">
                    <span className="text-sm text-text truncate">{c.caseName || 'Untitled case'}</span>
                    <span
                      className={`text-xs px-2 py-0.5 rounded-full flex-shrink-0 ${
                        c.archived
                          ? 'bg-surface-muted text-text-muted'
                          : 'bg-info-bg text-info-text'
                      }`}
                    >
                      {c.archived ? 'Archived' : 'Active'}
                    </span>
                  </li>
                ))}
              </ul>
            )}
          </div>

          {preflight.caseCount > 0 && (
            <div className="border border-danger-border bg-danger-bg rounded-lg p-4">
              <label className="flex items-start gap-3 cursor-pointer">
                <input
                  type="checkbox"
                  checked={deleteOwnedCases}
                  onChange={(e) => setDeleteOwnedCases(e.target.checked)}
                  className="mt-0.5 h-4 w-4 accent-danger-solid"
                />
                <span className="text-sm text-danger-text">
                  Also delete my {preflight.caseCount}{' '}
                  {preflight.caseCount === 1 ? 'case' : 'cases'}. After 30 days this can't be
                  undone.
                </span>
              </label>
            </div>
          )}

          <div className="flex justify-between pt-2">
            <button
              type="button"
              onClick={() => navigate('/')}
              className="px-5 py-2.5 rounded-lg font-medium text-text border border-border bg-surface hover:bg-bg transition"
            >
              Cancel
            </button>
            <button
              type="button"
              onClick={() => setStep('boards')}
              className="px-5 py-2.5 rounded-lg font-medium text-on-solid bg-primary-solid hover:bg-primary-solid-hover transition"
            >
              Continue
            </button>
          </div>
        </div>
      )}

      {step === 'boards' && (
        <div className="space-y-5">
          <h2 className="text-lg font-semibold text-text">Your boards</h2>
          <p className="text-sm text-text-muted">
            You'll also be removed from any boards where you're a member or co-owner.
          </p>

          {preflight.boards.length === 0 ? (
            <p className="text-sm text-text-muted">You don't own any boards.</p>
          ) : (
            <div className="space-y-4">
              {preflight.boards.map((board) => {
                const defaultName = boardDefaultName(board);
                const selected = boardSuccessors[board.id] ?? '';
                return (
                  <div key={board.id} className="border border-border rounded-lg p-4 space-y-3">
                    <p className="font-medium text-text">{board.name}</p>

                    {board.mode === 'auto_co_owner' && (
                      <p className="text-sm text-text-muted">
                        {defaultName ?? 'The co-owner'} will become the board owner.
                      </p>
                    )}

                    {board.mode === 'choose_co_owner' && (
                      <>
                        <p className="text-sm text-text-muted">
                          Choose which co-owner takes over the board. If you don't choose,{' '}
                          {defaultName ?? 'the earliest co-owner'} (the co-owner who joined first)
                          becomes the owner.
                        </p>
                        <select
                          aria-label={`Successor for ${board.name}`}
                          value={selected}
                          onChange={(e) => setBoardSuccessor(board.id, e.target.value)}
                          className="w-full px-3 py-2.5 border border-border rounded-lg bg-surface text-text text-sm focus:outline-none focus:ring-2 focus:ring-primary"
                        >
                          <option value="">No preference</option>
                          {board.options.map((o) => (
                            <option key={o.userId} value={o.userId}>
                              {optionLabel(o)} — co-owner
                            </option>
                          ))}
                        </select>
                      </>
                    )}

                    {board.mode === 'choose_member' && (
                      <>
                        <p className="text-sm text-text-muted">
                          {board.willCloseWithoutChoice && !selected
                            ? "You have no co-owners. Choose a member to take over the board. If you don't choose, this board will be closed: it will have no owner and become read-only, kept for legal purposes."
                            : `You have no co-owners. Choose a member to take over the board. If you don't choose, ${
                                defaultName ?? 'the earliest Clinician member'
                              } becomes the owner.`}
                        </p>
                        <select
                          aria-label={`Successor for ${board.name}`}
                          value={selected}
                          onChange={(e) => setBoardSuccessor(board.id, e.target.value)}
                          className="w-full px-3 py-2.5 border border-border rounded-lg bg-surface text-text text-sm focus:outline-none focus:ring-2 focus:ring-primary"
                        >
                          <option value="">No preference</option>
                          {board.options.map((o) => (
                            <option key={o.userId} value={o.userId}>
                              {optionLabel(o)}
                            </option>
                          ))}
                        </select>
                      </>
                    )}

                    {board.mode === 'close' && (
                      <p className="text-sm text-text-muted">
                        This board has no active members to take over, so it will be closed. It will
                        have no owner and become read-only, kept for legal purposes.
                      </p>
                    )}
                  </div>
                );
              })}
            </div>
          )}

          <div className="flex justify-between pt-2">
            <button
              type="button"
              onClick={() => setStep('cases')}
              className="px-5 py-2.5 rounded-lg font-medium text-text border border-border bg-surface hover:bg-bg transition"
            >
              Back
            </button>
            <button
              type="button"
              onClick={() => setStep('verify')}
              className="px-5 py-2.5 rounded-lg font-medium text-on-solid bg-primary-solid hover:bg-primary-solid-hover transition"
            >
              Continue
            </button>
          </div>
        </div>
      )}

      {step === 'verify' && (
        <div className="space-y-5">
          <h2 className="text-lg font-semibold text-text">Verify it's you</h2>

          {proof ? (
            <div className="flex items-start gap-3 p-4 rounded-lg bg-success-bg border border-success-border">
              <CheckCircle2 className="w-5 h-5 text-success flex-shrink-0 mt-0.5" />
              <p className="text-sm text-success-text">
                You're verified. You can continue to confirm the deletion.
              </p>
            </div>
          ) : preflight.hasVerifiedWhatsapp ? (
            <>
              <p className="text-sm text-text-muted">
                We'll send a 6-digit code to your verified WhatsApp number.
              </p>
              {verifyErrorText && (
                <div
                  className="flex items-start gap-2 p-3 rounded-lg bg-danger-bg border border-danger-border text-danger-text text-sm"
                  role="alert"
                >
                  <AlertTriangle className="w-4 h-4 flex-shrink-0 mt-0.5" />
                  <span>{verifyErrorText}</span>
                </div>
              )}
              {!otpSent ? (
                <button
                  type="button"
                  onClick={handleSendDeleteOtp}
                  disabled={otpFlow.isSending}
                  className="px-5 py-2.5 rounded-lg font-medium text-on-solid bg-primary-solid hover:bg-primary-solid-hover transition disabled:opacity-50 disabled:cursor-not-allowed"
                >
                  {otpFlow.isSending ? 'Sending...' : 'Send code on WhatsApp'}
                </button>
              ) : (
                <div className="space-y-4">
                  <p className="text-sm text-text-muted">Enter the 6-digit code sent to your WhatsApp.</p>
                  <OtpCodeInput
                    value={otpFlow.otp}
                    onChange={otpFlow.setOtp}
                    disabled={otpFlow.isVerifying}
                    autoFocus
                    size="md"
                    idPrefix="delete-account-otp"
                  />
                  <div className="flex flex-wrap items-center gap-4">
                    <button
                      type="button"
                      onClick={handleVerifyDeleteOtp}
                      disabled={otpFlow.isVerifying || !otpFlow.isComplete}
                      className="px-5 py-2.5 rounded-lg font-medium text-on-solid bg-primary-solid hover:bg-primary-solid-hover transition disabled:opacity-50 disabled:cursor-not-allowed"
                    >
                      {otpFlow.isVerifying ? 'Verifying...' : 'Verify code'}
                    </button>
                    <button
                      type="button"
                      onClick={handleResendDeleteOtp}
                      disabled={!otpFlow.canResend || otpFlow.busy}
                      className={`text-sm font-medium transition ${
                        !otpFlow.canResend ? 'text-text-subtle' : 'text-link'
                      }`}
                    >
                      {otpFlow.cooldown > 0 ? `Resend code in ${otpFlow.cooldown}s` : 'Resend code'}
                    </button>
                  </div>
                </div>
              )}
            </>
          ) : preflight.hasGoogle ? (
            <>
              <p className="text-sm text-text-muted">
                Confirm it's you by signing in with Google again.
              </p>
              {verifyErrorText && (
                <div
                  className="flex items-start gap-2 p-3 rounded-lg bg-danger-bg border border-danger-border text-danger-text text-sm"
                  role="alert"
                >
                  <AlertTriangle className="w-4 h-4 flex-shrink-0 mt-0.5" />
                  <span>{verifyErrorText}</span>
                </div>
              )}
              <button
                type="button"
                onClick={handleGoogleVerify}
                disabled={googleLoading}
                className="flex items-center justify-center gap-2 px-5 py-2.5 rounded-lg font-medium text-text border border-border bg-surface hover:bg-surface-hover transition disabled:opacity-50 disabled:cursor-not-allowed"
              >
                {googleLoading ? 'Redirecting to Google...' : 'Continue with Google'}
              </button>
            </>
          ) : (
            <div className="flex items-start gap-3 p-4 rounded-lg bg-warning-bg border border-warning-border">
              <AlertTriangle className="w-5 h-5 text-warning flex-shrink-0 mt-0.5" />
              <p className="text-sm text-warning-text">
                This account can't be verified for deletion because it has no verified WhatsApp
                number and isn't linked to Google. Add a verified WhatsApp number in your profile
                first.
              </p>
            </div>
          )}

          <div className="flex justify-between pt-2">
            <button
              type="button"
              onClick={() => setStep('boards')}
              className="px-5 py-2.5 rounded-lg font-medium text-text border border-border bg-surface hover:bg-bg transition"
            >
              Back
            </button>
            <button
              type="button"
              onClick={handleVerifyNext}
              disabled={!proof}
              className="px-5 py-2.5 rounded-lg font-medium text-on-solid bg-primary-solid hover:bg-primary-solid-hover transition disabled:opacity-50 disabled:cursor-not-allowed"
            >
              Continue
            </button>
          </div>
        </div>
      )}

      {step === 'confirm' && (
        <div className="space-y-5">
          <h2 className="text-lg font-semibold text-text">Type DELETE to confirm</h2>

          <div className="p-4 rounded-lg bg-warning-bg border border-warning-border text-sm text-warning-text space-y-1">
            <p className="font-medium">Your account will be deleted immediately on every device.</p>
            <p>
              You can sign back in within 30 days and choose Keep my account to restore it. After 30
              days the account and the data listed above are erased permanently.
            </p>
          </div>

          <div className="text-sm text-text-muted space-y-1">
            <p>
              {preflight.caseCount > 0
                ? deleteOwnedCases
                  ? `Your ${preflight.caseCount} ${
                      preflight.caseCount === 1 ? 'case' : 'cases'
                    } will be hidden now and permanently deleted after 30 days.`
                  : `Your ${preflight.caseCount} ${
                      preflight.caseCount === 1 ? 'case' : 'cases'
                    } will stay on vMTB and show you as "Deleted user".`
                : "You don't own any cases."}
            </p>
            <p>
              {preflight.ownedBoardCount > 0
                ? `Your ${preflight.ownedBoardCount} ${
                    preflight.ownedBoardCount === 1 ? 'board' : 'boards'
                  } will be handed over or closed as chosen above.`
                : "You don't own any boards."}
            </p>
          </div>

          {submitError && (
            <div
              className="flex items-start gap-2 p-3 rounded-lg bg-danger-bg border border-danger-border text-danger-text text-sm"
              role="alert"
            >
              <AlertTriangle className="w-4 h-4 flex-shrink-0 mt-0.5" />
              <div>
                <p>{submitError.message}</p>
                {submitError.caseName && (
                  <p className="font-medium mt-1">Case: {submitError.caseName}</p>
                )}
              </div>
            </div>
          )}

          <div>
            <label htmlFor="delete-confirm" className="block text-sm font-medium text-text mb-2">
              Type DELETE to confirm
            </label>
            <input
              id="delete-confirm"
              type="text"
              value={confirmText}
              onChange={(e) => setConfirmText(e.target.value)}
              placeholder="DELETE"
              autoComplete="off"
              spellCheck={false}
              disabled={submitting}
              className="w-full px-4 py-2.5 border border-border rounded-lg bg-surface text-text text-sm focus:outline-none focus:ring-2 focus:ring-danger"
            />
          </div>

          <div className="flex justify-between pt-2">
            <button
              type="button"
              onClick={() => {
                setSubmitError(null);
                setStep('verify');
              }}
              disabled={submitting}
              className="px-5 py-2.5 rounded-lg font-medium text-text border border-border bg-surface hover:bg-bg transition disabled:opacity-50"
            >
              Back
            </button>
            <button
              type="button"
              onClick={handleDelete}
              disabled={submitting || confirmText !== 'DELETE'}
              className="px-5 py-2.5 rounded-lg font-medium text-on-solid bg-danger-solid hover:bg-danger-solid-hover transition disabled:opacity-50 disabled:cursor-not-allowed"
            >
              {submitting ? 'Deleting...' : 'Delete my account'}
            </button>
          </div>
        </div>
      )}
    </div>
  );
}
