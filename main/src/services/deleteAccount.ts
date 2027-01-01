import { supabase } from '../Supabase/client';

/**
 * Client wrappers for the `delete_account` Edge Function (issue #93).
 *
 * Kept separate like the other service wrappers so every response shape and
 * error code is typed in one place. The function returns HTTP 200 with
 * `{ ok: false, code, message }` for user-facing refusals (blockers, restore
 * failures) and non-2xx with `{ error, code? }` for request/auth failures;
 * both are turned into DeleteAccountError where the caller only needs the
 * failure, and the preflight/restore/delete results keep the `ok: false` shape
 * for the wizard to handle.
 */

export type AccountStatusValue = 'active' | 'pending_deletion' | 'frozen' | 'erased';

export interface AccountStatus {
  status: AccountStatusValue;
  deletedAt: string | null;
  erasedAt: string | null;
  frozen: boolean;
  requestedAt: string | null;
  restoreDeadlineAt: string | null;
  hasVerifiedWhatsapp: boolean;
  fullName: string | null;
}

export interface OwnedCaseSummary {
  id: string;
  caseName: string;
  archived: boolean;
  archivedAt: string | null;
  createdAt: string | null;
}

export interface BoardMemberOption {
  userId: string;
  fullName: string | null;
  role: string | null;
  profession: string | null;
  joinedAt: string | null;
  isCoOwner: boolean;
}

export type BoardSuccessorMode = 'auto_co_owner' | 'choose_co_owner' | 'choose_member' | 'close';

export interface BoardSummary {
  id: string;
  name: string;
  createdAt: string | null;
  mode: BoardSuccessorMode;
  options: BoardMemberOption[];
  defaultSuccessorUserId: string | null;
  willCloseWithoutChoice: boolean;
}

export interface DeletionBlocker {
  ok: false;
  code: string;
  message: string;
  caseName?: string;
  restoreDeadlineAt?: string;
}

export type PreflightResult =
  | {
      ok: true;
      cases: OwnedCaseSummary[];
      caseCount: number;
      activeCaseCount: number;
      archivedCaseCount: number;
      boards: BoardSummary[];
      ownedBoardCount: number;
      hasVerifiedWhatsapp: boolean;
      hasGoogle: boolean;
    }
  | DeletionBlocker;

export type DeleteAccountResult =
  | {
      ok: true;
      requestId: string;
      restoreDeadlineAt: string;
      signedOut: boolean;
    }
  | DeletionBlocker;

export type RestoreAccountResult =
  | { ok: true; restored: true; requestId: string }
  | DeletionBlocker;

export class DeleteAccountError extends Error {
  code: string;
  caseName?: string;
  restoreDeadlineAt?: string;
  status?: number;

  constructor(params: {
    message: string;
    code?: string;
    caseName?: string;
    restoreDeadlineAt?: string;
    status?: number;
  }) {
    super(params.message);
    this.name = 'DeleteAccountError';
    this.code = params.code ?? 'UNKNOWN';
    this.caseName = params.caseName;
    this.restoreDeadlineAt = params.restoreDeadlineAt;
    this.status = params.status;
  }
}

/** Reads the JSON body of an Edge Function error once without consuming it. */
async function readErrorBody(error: any): Promise<Record<string, any> | null> {
  if (!error) return null;
  try {
    if (error.context && typeof error.context.clone === 'function') {
      const parsed = await error.context.clone().json();
      if (parsed && typeof parsed === 'object') return parsed as Record<string, any>;
    }
  } catch {
    // Not a JSON body.
  }
  return null;
}

function bodyToError(body: Record<string, any> | null, fallback: string): DeleteAccountError {
  const message =
    (typeof body?.error === 'string' && body.error) ||
    (typeof body?.message === 'string' && body.message) ||
    fallback;
  return new DeleteAccountError({
    message,
    code: typeof body?.code === 'string' ? body.code : undefined,
    caseName: typeof body?.case_name === 'string' ? body.case_name : undefined,
    restoreDeadlineAt:
      typeof body?.restore_deadline_at === 'string' ? body.restore_deadline_at : undefined,
  });
}

async function invokeDeleteAccount<T>(
  body: Record<string, unknown>,
  fallbackError: string,
): Promise<T> {
  const { data, error } = await supabase.functions.invoke('delete_account', { body });
  if (error) {
    const parsed = await readErrorBody(error);
    throw bodyToError(parsed, fallbackError);
  }
  if (data && typeof data === 'object' && typeof data.error === 'string' && data.error) {
    throw bodyToError(data as Record<string, any>, fallbackError);
  }
  return data as T;
}

export async function getAccountStatus(): Promise<AccountStatus> {
  const raw = await invokeDeleteAccount<Record<string, any>>(
    { action: 'status' },
    'Could not load your account status. Please try again.',
  );
  return {
    status: raw.status,
    deletedAt: raw.deleted_at ?? null,
    erasedAt: raw.erased_at ?? null,
    frozen: raw.frozen === true,
    requestedAt: raw.requested_at ?? null,
    restoreDeadlineAt: raw.restore_deadline_at ?? null,
    hasVerifiedWhatsapp: raw.has_verified_whatsapp === true,
    fullName: raw.full_name ?? null,
  };
}

export async function getDeletionPreflight(): Promise<PreflightResult> {
  const raw = await invokeDeleteAccount<Record<string, any>>(
    { action: 'preflight' },
    'Could not check whether your account can be deleted.',
  );
  if (raw.ok !== true) {
    return {
      ok: false,
      code: typeof raw.code === 'string' ? raw.code : 'BLOCKED',
      message:
        typeof raw.message === 'string'
          ? raw.message
          : 'This account cannot be deleted right now.',
      ...(typeof raw.case_name === 'string' ? { caseName: raw.case_name } : {}),
    };
  }
  return {
    ok: true,
    cases: ((raw.cases ?? []) as Array<Record<string, any>>).map((c) => ({
      id: c.id,
      caseName: c.case_name ?? '',
      archived: c.archived === true,
      archivedAt: c.archived_at ?? null,
      createdAt: c.created_at ?? null,
    })),
    caseCount: Number(raw.case_count ?? 0),
    activeCaseCount: Number(raw.active_case_count ?? 0),
    archivedCaseCount: Number(raw.archived_case_count ?? 0),
    boards: ((raw.boards ?? []) as Array<Record<string, any>>).map((b) => ({
      id: b.id,
      name: b.name ?? 'Untitled board',
      createdAt: b.created_at ?? null,
      mode: b.mode,
      options: ((b.options ?? []) as Array<Record<string, any>>).map((o) => ({
        userId: o.user_id,
        fullName: o.full_name ?? null,
        role: o.role ?? null,
        profession: o.profession ?? null,
        joinedAt: o.joined_at ?? null,
        isCoOwner: o.is_co_owner === true,
      })),
      defaultSuccessorUserId: b.default_successor_user_id ?? null,
      willCloseWithoutChoice: b.will_close_without_choice === true,
    })),
    ownedBoardCount: Number(raw.owned_board_count ?? 0),
    hasVerifiedWhatsapp: raw.has_verified_whatsapp === true,
    hasGoogle: raw.has_google === true,
  };
}

export async function verifyGoogleForDeleteAccount(): Promise<{
  proof: string;
  expiresAt: string;
}> {
  const raw = await invokeDeleteAccount<Record<string, any>>(
    { action: 'verify_google' },
    'Google verification failed. Please try again.',
  );
  return { proof: raw.proof, expiresAt: raw.expires_at };
}

export async function deleteAccount(params: {
  proof: string;
  deleteOwnedCases: boolean;
  boardSuccessors: Record<string, string>;
}): Promise<DeleteAccountResult> {
  const raw = await invokeDeleteAccount<Record<string, any>>(
    {
      action: 'delete',
      proof: params.proof,
      delete_owned_cases: params.deleteOwnedCases,
      board_successors: params.boardSuccessors,
    },
    'Could not schedule your account for deletion.',
  );
  if (raw.ok !== true) {
    return {
      ok: false,
      code: typeof raw.code === 'string' ? raw.code : 'DELETION_REFUSED',
      message:
        typeof raw.message === 'string'
          ? raw.message
          : 'This account cannot be deleted right now.',
      ...(typeof raw.case_name === 'string' ? { caseName: raw.case_name } : {}),
      ...(typeof raw.restore_deadline_at === 'string'
        ? { restoreDeadlineAt: raw.restore_deadline_at }
        : {}),
    };
  }
  return {
    ok: true,
    requestId: raw.request_id,
    restoreDeadlineAt: raw.restore_deadline_at,
    signedOut: raw.signed_out === true,
  };
}

export async function restoreAccount(): Promise<RestoreAccountResult> {
  const raw = await invokeDeleteAccount<Record<string, any>>(
    { action: 'restore' },
    'Could not restore your account.',
  );
  if (raw.ok !== true) {
    return {
      ok: false,
      code: typeof raw.code === 'string' ? raw.code : 'RESTORE_FAILED',
      message: typeof raw.message === 'string' ? raw.message : 'Your account could not be restored.',
      ...(typeof raw.restore_deadline_at === 'string'
        ? { restoreDeadlineAt: raw.restore_deadline_at }
        : {}),
    };
  }
  return { ok: true, restored: true, requestId: raw.request_id };
}
