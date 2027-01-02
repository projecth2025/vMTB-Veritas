import { useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { useAuth } from '../context/AuthContext';
import type { AccountRestriction } from '../auth/authState';

function formatDate(iso: string | null): string {
  if (!iso) return 'a later date';
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return 'a later date';
  return d.toLocaleDateString('en-US', { year: 'numeric', month: 'long', day: 'numeric' });
}

// Shown by the route guards while a signed-in account is pending deletion,
// frozen (linked clinician deleted) or erased (issue #93). The account cannot
// enter the app in any of these phases; the only actions are restoring within
// the 30-day window, deleting a frozen coordinator's own account, or signing
// out.
export function AccountStatusScreen({
  restriction,
  restoreDeadlineAt,
}: {
  restriction: AccountRestriction;
  restoreDeadlineAt: string | null;
}) {
  const { restoreAccount, logout } = useAuth();
  const navigate = useNavigate();
  const [restoring, setRestoring] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const handleKeepAccount = async () => {
    setError(null);
    setRestoring(true);
    try {
      const result = await restoreAccount();
      if (!result.ok) {
        setError(result.message || 'Your account could not be restored.');
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Your account could not be restored.');
    } finally {
      setRestoring(false);
    }
  };

  return (
    <div className="min-h-screen flex items-center justify-center bg-bg px-4">
      <div className="w-full max-w-md bg-surface rounded-2xl shadow-sm p-8 text-center">
        {restriction === 'pending_deletion' && (
          <>
            <h1 className="text-2xl font-semibold text-text mb-3">
              Your account will be deleted on {formatDate(restoreDeadlineAt)}.
            </h1>
            <p className="text-text-muted text-sm mb-6">
              Sign in before then and choose Keep my account to restore everything.
            </p>
            {error && (
              <div
                className="text-sm text-danger bg-danger-bg p-3 rounded-lg mb-4 text-left"
                role="alert"
              >
                {error}
              </div>
            )}
            <div className="space-y-3">
              <button
                type="button"
                onClick={handleKeepAccount}
                disabled={restoring}
                className="w-full text-on-solid py-2.5 rounded-lg font-medium transition bg-primary-solid hover:bg-primary-solid-hover disabled:opacity-50 disabled:cursor-not-allowed"
              >
                {restoring ? 'Restoring...' : 'Keep my account'}
              </button>
              <button
                type="button"
                onClick={() => logout()}
                disabled={restoring}
                className="w-full py-2.5 rounded-lg font-medium transition bg-surface hover:bg-bg text-text border border-border disabled:opacity-50"
              >
                Sign out
              </button>
            </div>
          </>
        )}

        {restriction === 'frozen' && (
          <>
            <h1 className="text-2xl font-semibold text-text mb-3">
              Your clinician's account has been deleted
            </h1>
            <p className="text-text-muted text-sm mb-6">
              Your account can no longer be used with that clinician. You can delete your own
              account.
            </p>
            <div className="space-y-3">
              <button
                type="button"
                onClick={() => navigate('/delete-account')}
                className="w-full text-on-solid py-2.5 rounded-lg font-medium transition bg-primary-solid hover:bg-primary-solid-hover"
              >
                Delete my account
              </button>
              <button
                type="button"
                onClick={() => logout()}
                className="w-full py-2.5 rounded-lg font-medium transition bg-surface hover:bg-bg text-text border border-border"
              >
                Sign out
              </button>
            </div>
          </>
        )}

        {restriction === 'erased' && (
          <>
            <h1 className="text-2xl font-semibold text-text mb-3">
              Your account has been permanently deleted
            </h1>
            <p className="text-text-muted text-sm mb-6">
              This account can no longer be used. You can sign up again with the same email or
              phone number if you want a new account.
            </p>
            <button
              type="button"
              onClick={() => logout()}
              className="w-full py-2.5 rounded-lg font-medium transition bg-surface hover:bg-bg text-text border border-border"
            >
              Sign out
            </button>
          </>
        )}
      </div>
    </div>
  );
}
