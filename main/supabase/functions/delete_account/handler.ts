// Request handler for the delete_account Edge Function (issue #93).
//
// Kept separate from index.ts so the action logic can be tested against an
// in-memory fake admin client, clock and S3 purger. The HTTP contract is
// documented in index.ts.

export interface EdgeError {
  message: string;
  code?: string;
  status?: number;
}

export interface QueryResult<T = any> {
  data: T;
  error: EdgeError | null;
}

/** Minimal structural shape of the supabase-js client used below. */
export interface QueryBuilder extends PromiseLike<QueryResult> {
  select(
    columns?: string,
    options?: { count?: "exact" | "planned" | "estimated"; head?: boolean },
  ): QueryBuilder;
  insert(values: Record<string, unknown> | Record<string, unknown>[]): QueryBuilder;
  update(values: Record<string, unknown>): QueryBuilder;
  delete(): QueryBuilder;
  eq(column: string, value: unknown): QueryBuilder;
  in(column: string, values: readonly unknown[]): QueryBuilder;
  lt(column: string, value: unknown): QueryBuilder;
  order(column: string, options?: { ascending?: boolean }): QueryBuilder;
  limit(count: number): QueryBuilder;
  maybeSingle(): Promise<QueryResult>;
  single(): Promise<QueryResult>;
}

export interface AuthUser {
  id: string;
  email?: string | null;
  app_metadata?: Record<string, unknown>;
  identities?: Array<{
    provider?: string;
    last_sign_in_at?: string | null;
    [key: string]: unknown;
  }>;
  last_sign_in_at?: string | null;
  [key: string]: unknown;
}

export interface AdminClient {
  from(table: string): QueryBuilder;
  rpc(name: string, args?: Record<string, unknown>): PromiseLike<QueryResult>;
  auth: {
    getUser(token: string): Promise<{
      data: { user: AuthUser | null };
      error: EdgeError | null;
    }>;
    signOut(
      jwt: string,
      scope?: string,
    ): Promise<{ data?: unknown; error: EdgeError | null }>;
    deleteUser(
      id: string,
      shouldSoftDelete?: boolean,
    ): Promise<{ data?: unknown; error: EdgeError | null }>;
  };
}

export interface S3PurgePayload {
  user_id?: string;
  delete_prefixes?: string[];
  kept_upload_prefixes?: string[];
  delete_keys?: string[];
  avatar_prefixes?: string[];
  recording_prefixes?: string[];
}

export interface S3PurgeResult {
  ok: boolean;
  error?: string;
  deleted?: number;
  preserved?: number;
}

export interface HandlerOptions {
  now?: () => Date;
  cronSecret?: string;
  purgeS3?: (payload: S3PurgePayload) => Promise<S3PurgeResult>;
}

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type, x-cron-secret",
};

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
// A Google session used to delete an account must be fresh (the client
// re-authenticates with prompt=select_account & max_age=0).
const FRESH_AUTH_MS = 10 * 60 * 1000;

function json(payload: unknown, status = 200): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

function normalisePhone(raw: unknown): string {
  return typeof raw === "string" ? raw.replace(/\D/g, "") : "";
}

function timingSafeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return diff === 0;
}

async function sha256Hex(input: string): Promise<string> {
  const data = new TextEncoder().encode(input);
  const digest = await crypto.subtle.digest("SHA-256", data);
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

function randomProof(): string {
  const bytes = new Uint8Array(32);
  crypto.getRandomValues(bytes);
  return Array.from(bytes)
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

function decodeJwtPayload(token: string): Record<string, any> | null {
  const parts = token.split(".");
  if (parts.length !== 3) return null;
  try {
    const base64 = parts[1].replace(/-/g, "+").replace(/_/g, "/");
    const padded = base64 + "=".repeat((4 - (base64.length % 4)) % 4);
    const binary = atob(padded);
    const bytes = Uint8Array.from(binary, (c) => c.charCodeAt(0));
    return JSON.parse(new TextDecoder().decode(bytes));
  } catch {
    return null;
  }
}

function amrEntries(amr: unknown): Array<{ method: string; timestamp: number | null }> {
  if (!Array.isArray(amr)) return [];
  const entries: Array<{ method: string; timestamp: number | null }> = [];
  for (const item of amr) {
    if (typeof item === "string") {
      entries.push({ method: item, timestamp: null });
    } else if (item && typeof item === "object") {
      const record = item as Record<string, unknown>;
      const method = typeof record.method === "string" ? record.method : "";
      const timestamp =
        typeof record.timestamp === "number"
          ? record.timestamp
          : typeof record.timestamp === "string" && record.timestamp.trim()
            ? Number(record.timestamp)
            : null;
      entries.push({
        method,
        timestamp: typeof timestamp === "number" && Number.isFinite(timestamp) ? timestamp : null,
      });
    }
  }
  return entries;
}

function hasFreshGoogleSession(
  user: AuthUser,
  payload: Record<string, any>,
  nowMs: number,
): boolean {
  const googleIdentity = (user.identities ?? []).find((identity) =>
    identity && identity.provider === "google"
  );
  const provider = typeof user.app_metadata?.provider === "string"
    ? user.app_metadata.provider
    : null;
  const providers = Array.isArray(user.app_metadata?.providers)
    ? (user.app_metadata!.providers as unknown[]).filter((p): p is string => typeof p === "string")
    : [];
  if (!googleIdentity && provider !== "google" && !providers.includes("google")) {
    return false;
  }

  // The JWT identifies this exact caller and records the authentication
  // method used to create the session (amr).
  if (typeof payload.sub !== "string" || payload.sub !== user.id) return false;

  const nowSeconds = nowMs / 1000;
  if (typeof payload.iat !== "number" || !Number.isFinite(payload.iat)) return false;
  const iatAgeMs = nowMs - payload.iat * 1000;
  if (iatAgeMs < -60_000 || iatAgeMs > FRESH_AUTH_MS) return false;

  const oauthEntry = amrEntries(payload.amr).find((entry) => entry.method === "oauth");
  if (!oauthEntry || oauthEntry.timestamp === null) return false;
  const oauthAgeMs = nowMs - oauthEntry.timestamp * 1000;
  if (oauthAgeMs < -60_000 || oauthAgeMs > FRESH_AUTH_MS) return false;

  // If GoTrue supplied a sign-in timestamp, it must also be fresh.
  if (typeof user.last_sign_in_at === "string" && user.last_sign_in_at) {
    const lastSignIn = Date.parse(user.last_sign_in_at);
    if (Number.isFinite(lastSignIn)) {
      const age = nowMs - lastSignIn;
      if (age < -60_000 || age > FRESH_AUTH_MS) return false;
    }
  }
  return true;
}

function parseTimeMs(value: unknown): number {
  if (typeof value !== "string" || !value) return Number.MAX_SAFE_INTEGER;
  const ms = Date.parse(value);
  return Number.isFinite(ms) ? ms : Number.MAX_SAFE_INTEGER;
}

function sortByJoined<T extends { joined_at?: string | null; user_id: string }>(items: T[]): T[] {
  return [...items].sort((a, b) => {
    const at = parseTimeMs(a.joined_at);
    const bt = parseTimeMs(b.joined_at);
    if (at !== bt) return at < bt ? -1 : 1;
    return a.user_id < b.user_id ? -1 : a.user_id > b.user_id ? 1 : 0;
  });
}

interface ProfileRow {
  id: string;
  full_name?: string | null;
  profession?: string | null;
  role?: string | null;
  deleted_at?: string | null;
  erased_at?: string | null;
  linked_clinician_id?: string | null;
  whatsapp_number?: string | null;
  whatsapp_verified?: boolean | null;
}

interface MemberRow {
  mtb_id: string;
  user_id: string;
  is_co_owner?: boolean | null;
  joined_at?: string | null;
}

interface MemberOption {
  user_id: string;
  full_name: string | null;
  role: string | null;
  profession: string | null;
  joined_at: string | null;
  is_co_owner: boolean;
}

function isProfileActive(
  profile: ProfileRow | undefined,
  profilesById: Map<string, ProfileRow>,
): boolean {
  if (!profile) return false;
  if (profile.deleted_at || profile.erased_at) return false;
  if (profile.role === "site_data_coordinator") {
    const linked = profile.linked_clinician_id
      ? profilesById.get(profile.linked_clinician_id)
      : undefined;
    if (!linked || linked.deleted_at || linked.erased_at) return false;
  }
  return true;
}

function isPayloadEmpty(payload: S3PurgePayload | null | undefined): boolean {
  if (!payload || typeof payload !== "object") return true;
  const lists = [
    payload.delete_prefixes,
    payload.kept_upload_prefixes,
    payload.delete_keys,
    payload.avatar_prefixes,
    payload.recording_prefixes,
  ];
  return lists.every((list) => !Array.isArray(list) || list.length === 0);
}

export function createHandler(
  supabaseAdmin: AdminClient,
  options: HandlerOptions = {},
): (req: Request) => Promise<Response> {
  const now = options.now ?? (() => new Date());
  const purgeS3 = options.purgeS3;
  const cronSecret = options.cronSecret;

  async function requireCaller(req: Request): Promise<
    | { userId: string; token: string; user: AuthUser }
    | { response: Response }
  > {
    const authHeader = req.headers.get("Authorization") ?? "";
    const token = authHeader.replace(/^Bearer\s+/i, "").trim();
    if (!token) {
      return { response: json({ error: "Authentication required." }, 401) };
    }
    const { data, error } = await supabaseAdmin.auth.getUser(token);
    if (error || !data?.user?.id) {
      return { response: json({ error: "Invalid or expired session. Please log in again." }, 401) };
    }
    return { userId: data.user.id, token, user: data.user };
  }

  async function loadProfile(userId: string): Promise<QueryResult<ProfileRow | null>> {
    const { data, error } = await supabaseAdmin
      .from("profiles")
      .select(
        "id, full_name, profession, role, deleted_at, erased_at, linked_clinician_id, whatsapp_number, whatsapp_verified",
      )
      .eq("id", userId)
      .maybeSingle();
    return { data: data as ProfileRow | null, error };
  }

  async function isFrozenProfile(profile: ProfileRow): Promise<boolean> {
    if (profile.deleted_at || profile.erased_at) return false;
    if (profile.role !== "site_data_coordinator") return false;
    if (!profile.linked_clinician_id) return true;
    const { data, error } = await supabaseAdmin
      .from("profiles")
      .select("id, deleted_at, erased_at")
      .eq("id", profile.linked_clinician_id)
      .maybeSingle();
    if (error) return true;
    if (!data) return true;
    return !!(data.deleted_at || data.erased_at);
  }

  async function handleStatus(req: Request): Promise<Response> {
    const caller = await requireCaller(req);
    if ("response" in caller) return caller.response;

    const profileResult = await loadProfile(caller.userId);
    if (profileResult.error) {
      console.error("[delete_account] status profile lookup failed:", profileResult.error.message);
      return json({ error: "Could not load account status." }, 500);
    }
    const profile = profileResult.data;
    if (!profile) {
      return json({
        status: "active",
        deleted_at: null,
        erased_at: null,
        frozen: false,
        restore_deadline_at: null,
        has_verified_whatsapp: false,
        full_name: null,
      });
    }

    const frozen = await isFrozenProfile(profile);
    let status: "active" | "pending_deletion" | "erased" | "frozen" = "active";
    if (profile.erased_at) status = "erased";
    else if (profile.deleted_at) status = "pending_deletion";
    else if (frozen) status = "frozen";

    let restoreDeadlineAt: string | null = null;
    let requestedAt: string | null = null;
    if (status === "pending_deletion") {
      const { data: pending, error: pendingErr } = await supabaseAdmin
        .from("account_deletion_requests")
        .select("requested_at, restore_deadline_at")
        .eq("user_id", caller.userId)
        .eq("status", "pending")
        .order("requested_at", { ascending: false })
        .limit(1)
        .maybeSingle();
      if (pendingErr) {
        console.error("[delete_account] status pending lookup failed:", pendingErr.message);
        return json({ error: "Could not load account status." }, 500);
      }
      restoreDeadlineAt = pending?.restore_deadline_at ?? null;
      requestedAt = pending?.requested_at ?? null;
    }

    const hasVerifiedWhatsapp =
      status !== "erased" &&
      profile.whatsapp_verified === true &&
      normalisePhone(profile.whatsapp_number) !== "";

    return json({
      status,
      deleted_at: profile.deleted_at ?? null,
      erased_at: profile.erased_at ?? null,
      frozen,
      requested_at: requestedAt,
      restore_deadline_at: restoreDeadlineAt,
      has_verified_whatsapp: hasVerifiedWhatsapp,
      full_name: profile.full_name ?? null,
    });
  }

  async function loadProfiles(ids: string[]): Promise<Map<string, ProfileRow>> {
    const unique = [...new Set(ids.filter((id) => typeof id === "string" && id))];
    if (unique.length === 0) return new Map();
    const { data, error } = await supabaseAdmin
      .from("profiles")
      .select("id, full_name, profession, role, deleted_at, erased_at, linked_clinician_id")
      .in("id", unique);
    if (error) throw new Error(error.message);
    const map = new Map<string, ProfileRow>();
    for (const row of (data ?? []) as ProfileRow[]) map.set(row.id, row);
    return map;
  }

  async function handlePreflight(req: Request): Promise<Response> {
    const caller = await requireCaller(req);
    if ("response" in caller) return caller.response;

    const { data: preflightData, error: preflightErr } = await supabaseAdmin.rpc(
      "account_deletion_preflight",
      { p_user_id: caller.userId },
    );
    if (preflightErr) {
      console.error("[delete_account] preflight RPC failed:", preflightErr.message);
      return json({ error: "Could not check whether the account can be deleted." }, 500);
    }
    const preflight = (preflightData ?? {}) as Record<string, any>;
    if (preflight.ok !== true) {
      return json({
        ok: false,
        code: preflight.code ?? "BLOCKED",
        message: preflight.message ?? "This account cannot be deleted right now.",
        ...(preflight.case_name ? { case_name: preflight.case_name } : {}),
      });
    }

    const profileResult = await loadProfile(caller.userId);
    if (profileResult.error || !profileResult.data) {
      console.error(
        "[delete_account] preflight profile lookup failed:",
        profileResult.error?.message ?? "missing profile",
      );
      return json({ error: "Could not load account." }, 500);
    }
    const profile = profileResult.data;

    const { data: caseRows, error: caseErr } = await supabaseAdmin
      .from("cases")
      .select("id, case_name, archived_at, created_at, deleted_with_account_at")
      .eq("owner_id", caller.userId);
    if (caseErr) {
      console.error("[delete_account] preflight cases lookup failed:", caseErr.message);
      return json({ error: "Could not load your cases." }, 500);
    }
    const ownedCases = ((caseRows ?? []) as Array<Record<string, any>>)
      .filter((row) => row.deleted_with_account_at == null)
      .map((row) => ({
        id: row.id as string,
        case_name: row.case_name as string,
        archived: row.archived_at != null,
        archived_at: row.archived_at ?? null,
        created_at: row.created_at ?? null,
      }))
      .sort((a, b) => {
        if (a.archived !== b.archived) return a.archived ? 1 : -1;
        const at = parseTimeMs(a.created_at);
        const bt = parseTimeMs(b.created_at);
        if (at !== bt) return at < bt ? -1 : 1;
        return a.case_name < b.case_name ? -1 : a.case_name > b.case_name ? 1 : 0;
      });

    const { data: boardRows, error: boardErr } = await supabaseAdmin
      .from("mtbs")
      .select("id, name, created_at, closed_at")
      .eq("owner_id", caller.userId);
    if (boardErr) {
      console.error("[delete_account] preflight boards lookup failed:", boardErr.message);
      return json({ error: "Could not load your boards." }, 500);
    }
    const ownedBoards = ((boardRows ?? []) as Array<Record<string, any>>).sort((a, b) => {
      const at = parseTimeMs(a.created_at);
      const bt = parseTimeMs(b.created_at);
      if (at !== bt) return at < bt ? -1 : 1;
      return String(a.id) < String(b.id) ? -1 : String(a.id) > String(b.id) ? 1 : 0;
    });

    const boardIds = ownedBoards.map((b) => String(b.id));
    let memberships: MemberRow[] = [];
    if (boardIds.length > 0) {
      const { data: memberRows, error: memberErr } = await supabaseAdmin
        .from("mtb_members")
        .select("mtb_id, user_id, is_co_owner, joined_at")
        .in("mtb_id", boardIds);
      if (memberErr) {
        console.error("[delete_account] preflight members lookup failed:", memberErr.message);
        return json({ error: "Could not load board members." }, 500);
      }
      memberships = (memberRows ?? []) as MemberRow[];
    }

    const profileMap = await loadProfiles(memberships.map((m) => m.user_id)).catch((err) => {
      console.error("[delete_account] preflight profiles lookup failed:", err?.message ?? err);
      return null;
    });
    if (!profileMap) {
      return json({ error: "Could not load board members." }, 500);
    }
    const missingLinkedIds: string[] = [];
    for (const p of profileMap.values()) {
      if (
        p.role === "site_data_coordinator" &&
        p.linked_clinician_id &&
        !profileMap.has(p.linked_clinician_id)
      ) {
        missingLinkedIds.push(p.linked_clinician_id);
      }
    }
    if (missingLinkedIds.length > 0) {
      const extra = await loadProfiles(missingLinkedIds).catch(() => null);
      if (extra) {
        for (const [id, row] of extra) profileMap.set(id, row);
      }
    }

    const membersByBoard = new Map<string, MemberRow[]>();
    for (const row of memberships) {
      const list = membersByBoard.get(row.mtb_id) ?? [];
      list.push(row);
      membersByBoard.set(row.mtb_id, list);
    }

    const boards = ownedBoards.map((board) => {
      const boardMembers = membersByBoard.get(String(board.id)) ?? [];
      const activeOptions: MemberOption[] = [];
      for (const member of boardMembers) {
        const memberProfile = profileMap.get(member.user_id);
        if (!isProfileActive(memberProfile, profileMap)) continue;
        activeOptions.push({
          user_id: member.user_id,
          full_name: memberProfile?.full_name ?? null,
          role: memberProfile?.role ?? null,
          profession: memberProfile?.profession ?? null,
          joined_at: member.joined_at ?? null,
          is_co_owner: member.is_co_owner === true,
        });
      }
      const sortedActive = sortByJoined(activeOptions);
      const coOwners = sortedActive.filter((m) => m.is_co_owner);

      let mode: "auto_co_owner" | "choose_co_owner" | "choose_member" | "close";
      let optionsForBoard: MemberOption[];
      let defaultSuccessor: string | null = null;
      let willCloseWithoutChoice = false;

      if (coOwners.length === 1) {
        mode = "auto_co_owner";
        optionsForBoard = coOwners;
        defaultSuccessor = coOwners[0].user_id;
      } else if (coOwners.length > 1) {
        mode = "choose_co_owner";
        optionsForBoard = coOwners;
        defaultSuccessor = coOwners[0].user_id;
      } else if (sortedActive.length === 0) {
        mode = "close";
        optionsForBoard = [];
        willCloseWithoutChoice = true;
      } else {
        mode = "choose_member";
        optionsForBoard = sortedActive;
        const firstClinician = sortedActive.find((m) => m.role === "clinician");
        defaultSuccessor = firstClinician ? firstClinician.user_id : null;
        willCloseWithoutChoice = defaultSuccessor === null;
      }

      return {
        id: String(board.id),
        name: (board.name as string) ?? "Untitled board",
        created_at: board.created_at ?? null,
        mode,
        options: optionsForBoard,
        default_successor_user_id: defaultSuccessor,
        will_close_without_choice: willCloseWithoutChoice,
      };
    });

    const hasVerifiedWhatsapp =
      profile.whatsapp_verified === true &&
      normalisePhone(profile.whatsapp_number) !== "";
    const googleIdentity = (caller.user.identities ?? []).some(
      (identity) => identity?.provider === "google",
    );
    const provider = caller.user.app_metadata?.provider;
    const hasGoogle = googleIdentity || provider === "google";

    return json({
      ok: true,
      cases: ownedCases,
      case_count: ownedCases.length,
      active_case_count: ownedCases.filter((c) => !c.archived).length,
      archived_case_count: ownedCases.filter((c) => c.archived).length,
      boards,
      owned_board_count: boards.length,
      has_verified_whatsapp: hasVerifiedWhatsapp,
      has_google: hasGoogle,
    });
  }

  async function mintVerification(
    userId: string,
    method: "whatsapp_otp" | "google",
  ): Promise<Response> {
    const proof = randomProof();
    const proofHash = await sha256Hex(proof);
    const expiresAt = new Date(now().getTime() + FRESH_AUTH_MS);
    const nowIso = now().toISOString();

    await supabaseAdmin
      .from("account_deletion_verifications")
      .delete()
      .eq("user_id", userId)
      .lt("expires_at", nowIso);

    const { error: insertErr } = await supabaseAdmin
      .from("account_deletion_verifications")
      .insert({
        user_id: userId,
        method,
        proof_hash: proofHash,
        expires_at: expiresAt.toISOString(),
      });
    if (insertErr) {
      console.error("[delete_account] could not store verification proof:", insertErr.message);
      return json({ error: "Verification is temporarily unavailable. Please try again." }, 503);
    }
    return json({
      success: true,
      proof,
      expires_at: expiresAt.toISOString(),
    });
  }

  async function handleVerifyGoogle(req: Request): Promise<Response> {
    const caller = await requireCaller(req);
    if ("response" in caller) return caller.response;

    const payload = decodeJwtPayload(caller.token);
    if (!payload || !hasFreshGoogleSession(caller.user, payload, now().getTime())) {
      return json(
        {
          error: "Sign in with Google again to verify it's you.",
          code: "google_sign_in_required",
        },
        403,
      );
    }

    const profileResult = await loadProfile(caller.userId);
    if (profileResult.error) {
      console.error("[delete_account] verify_google profile lookup failed:", profileResult.error.message);
      return json({ error: "Verification is temporarily unavailable. Please try again." }, 503);
    }
    if (!profileResult.data) {
      return json({ error: "Account not found." }, 404);
    }
    if (profileResult.data.erased_at) {
      return json({ error: "This account has already been permanently deleted." }, 403);
    }
    if (profileResult.data.deleted_at) {
      return json({ error: "This account is already scheduled for deletion." }, 409);
    }

    return mintVerification(caller.userId, "google");
  }

  async function handleDelete(
    req: Request,
    body: Record<string, unknown>,
  ): Promise<Response> {
    const caller = await requireCaller(req);
    if ("response" in caller) return caller.response;

    if (typeof body.proof !== "string" || !body.proof.trim()) {
      return json({ error: "Verify it is you before deleting your account." }, 400);
    }
    if (
      body.delete_owned_cases !== undefined &&
      body.delete_owned_cases !== null &&
      typeof body.delete_owned_cases !== "boolean"
    ) {
      return json({ error: "delete_owned_cases must be a boolean." }, 400);
    }
    const deleteOwnedCases = body.delete_owned_cases === true;

    const rawSuccessors = body.board_successors === undefined ? {} : body.board_successors;
    if (
      rawSuccessors === null ||
      typeof rawSuccessors !== "object" ||
      Array.isArray(rawSuccessors)
    ) {
      return json({ error: "board_successors must be an object." }, 400);
    }
    const successors: Record<string, string> = {};
    for (const [boardId, successorId] of Object.entries(
      rawSuccessors as Record<string, unknown>,
    )) {
      if (successorId === null || successorId === undefined || successorId === "") continue;
      if (
        typeof successorId !== "string" ||
        !UUID_RE.test(boardId) ||
        !UUID_RE.test(successorId)
      ) {
        return json({ error: "Invalid board successor." }, 400);
      }
      successors[boardId] = successorId;
    }

    const proofHash = await sha256Hex(body.proof);
    const { data: beginData, error: beginErr } = await supabaseAdmin.rpc(
      "begin_account_deletion",
      {
        p_user_id: caller.userId,
        p_proof_hash: proofHash,
        p_delete_owned_cases: deleteOwnedCases,
        p_board_successors: successors,
      },
    );
    if (beginErr) {
      console.error("[delete_account] begin_account_deletion failed:", beginErr.message);
      return json({ error: "Could not start account deletion." }, 500);
    }
    const result = (beginData ?? {}) as Record<string, any>;
    if (result.ok !== true) {
      return json({
        ok: false,
        code: result.code ?? "DELETION_REFUSED",
        message: result.message ?? "This account cannot be deleted right now.",
        ...(result.case_name ? { case_name: result.case_name } : {}),
        ...(result.restore_deadline_at
          ? { restore_deadline_at: result.restore_deadline_at }
          : {}),
      });
    }

    // Sign the account out on every device. Best effort: the profile is
    // already tagged deleted_at, so even a session that escapes revocation
    // cannot read or change anything, and the day-30 job deletes the auth
    // user outright.
    let signedOut = true;
    try {
      const { error: signOutErr } = await supabaseAdmin.auth.signOut(caller.token, "global");
      if (signOutErr) {
        signedOut = false;
        console.error("[delete_account] global sign-out failed:", signOutErr.message);
      }
    } catch (err) {
      signedOut = false;
      console.error("[delete_account] global sign-out threw:", err);
    }

    return json({
      ok: true,
      request_id: result.request_id,
      restore_deadline_at: result.restore_deadline_at,
      signed_out: signedOut,
    });
  }

  async function handleRestore(req: Request): Promise<Response> {
    const caller = await requireCaller(req);
    if ("response" in caller) return caller.response;

    const { data: restoreData, error: restoreErr } = await supabaseAdmin.rpc(
      "restore_account",
      { p_user_id: caller.userId },
    );
    if (restoreErr) {
      console.error("[delete_account] restore_account failed:", restoreErr.message);
      return json({ error: "Could not restore your account." }, 500);
    }
    const result = (restoreData ?? {}) as Record<string, any>;
    if (result.ok !== true) {
      return json({
        ok: false,
        code: result.code ?? "RESTORE_FAILED",
        message: result.message ?? "Your account could not be restored.",
        ...(result.restore_deadline_at
          ? { restore_deadline_at: result.restore_deadline_at }
          : {}),
      });
    }
    return json({
      ok: true,
      restored: true,
      request_id: result.request_id,
    });
  }

  async function handleRunDueJobs(
    req: Request,
    body: Record<string, unknown>,
  ): Promise<Response> {
    const providedSecret = req.headers.get("x-cron-secret") ?? "";
    if (!cronSecret || !providedSecret || !timingSafeEqual(providedSecret, cronSecret)) {
      return json({ error: "Unauthorized" }, 401);
    }

    let runNow: Date;
    if (body.now !== undefined && body.now !== null && body.now !== "") {
      if (typeof body.now !== "string") {
        return json({ error: "now must be an ISO timestamp." }, 400);
      }
      runNow = new Date(body.now);
      if (Number.isNaN(runNow.getTime())) {
        return json({ error: "now must be an ISO timestamp." }, 400);
      }
    } else {
      runNow = now();
    }
    const nowIso = runNow.toISOString();
    const dryRun = body.dry_run === true;
    const targetUserId = typeof body.user_id === "string" && body.user_id.trim()
      ? body.user_id.trim()
      : null;
    if (body.user_id !== undefined && body.user_id !== null && !targetUserId) {
      return json({ error: "user_id must be a UUID string." }, 400);
    }
    if (targetUserId && !UUID_RE.test(targetUserId)) {
      return json({ error: "user_id must be a UUID string." }, 400);
    }
    const force = body.force === true && targetUserId !== null;

    const { data: dueData, error: dueErr } = await supabaseAdmin.rpc(
      "list_due_account_erasures",
      { p_now: nowIso },
    );
    if (dueErr) {
      console.error("[delete_account] list_due_account_erasures failed:", dueErr.message);
      return json({ error: "Could not list due account erasures." }, 500);
    }
    let rows: Array<Record<string, any>> = Array.isArray(dueData)
      ? (dueData as Array<Record<string, any>>)
      : dueData
        ? [dueData as Record<string, any>]
        : [];

    if (targetUserId) {
      rows = rows.filter((row) => row.user_id === targetUserId);
      if (rows.length === 0 && force) {
        const { data: pending, error: pendingErr } = await supabaseAdmin
          .from("account_deletion_requests")
          .select(
            "id, user_id, status, restore_deadline_at, erased_at, auth_cleanup_done, s3_cleanup_done, s3_purge_payload, last_error",
          )
          .eq("user_id", targetUserId)
          .eq("status", "pending")
          .order("requested_at", { ascending: false })
          .limit(1)
          .maybeSingle();
        if (pendingErr) {
          console.error("[delete_account] force pending lookup failed:", pendingErr.message);
          return json({ error: "Could not look up the pending deletion." }, 500);
        }
        if (pending) {
          rows = [{
            request_id: pending.id,
            user_id: pending.user_id,
            status: pending.status,
            restore_deadline_at: pending.restore_deadline_at,
            erased_at: pending.erased_at,
            auth_cleanup_done: pending.auth_cleanup_done,
            s3_cleanup_done: pending.s3_cleanup_done,
            s3_purge_payload: pending.s3_purge_payload,
            last_error: pending.last_error,
          }];
        }
      }
    }

    if (dryRun) {
      return json({
        ok: true,
        dry_run: true,
        now: nowIso,
        counts: {
          total: rows.length,
          would_erase: rows.filter((r) => r.status === "pending").length,
          would_cleanup: rows.filter((r) => r.status === "erased").length,
          failed: 0,
        },
        processed: rows.map((row) => ({
          request_id: row.request_id,
          user_id: row.user_id,
          status: row.status,
          action: row.status === "pending" ? "erase" : "cleanup",
          restore_deadline_at: row.restore_deadline_at ?? null,
          auth_cleanup_done: !!row.auth_cleanup_done,
          s3_cleanup_done: !!row.s3_cleanup_done,
          force_applied: force && row.status === "pending",
        })),
      });
    }

    const processed: Array<Record<string, any>> = [];
    let erasedCount = 0;
    let cleanedCount = 0;
    let failedCount = 0;

    for (const row of rows) {
      const requestId = row.request_id as string;
      const userId = row.user_id as string;
      let authDone = !!row.auth_cleanup_done;
      let s3Done = !!row.s3_cleanup_done;
      let payload: S3PurgePayload = (row.s3_purge_payload ?? {}) as S3PurgePayload;
      let erasedAt: string | null = row.erased_at ?? null;
      let legalRetainUntil: string | null = null;
      let wasErasedNow = false;

      if (row.status === "pending") {
        const { data: eraseData, error: eraseErr } = await supabaseAdmin.rpc(
          "erase_account",
          {
            p_request_id: requestId,
            p_now: nowIso,
            p_force: force && targetUserId === userId,
          },
        );
        if (eraseErr) {
          failedCount++;
          processed.push({
            request_id: requestId,
            user_id: userId,
            ok: false,
            stage: "erase_db",
            error: eraseErr.message,
          });
          continue;
        }
        const erased = (eraseData ?? {}) as Record<string, any>;
        if (erased.ok !== true) {
          failedCount++;
          processed.push({
            request_id: requestId,
            user_id: userId,
            ok: false,
            stage: "erase_db",
            code: erased.code ?? "ERASE_FAILED",
            error: erased.message ?? "Could not erase account.",
          });
          continue;
        }
        authDone = erased.auth_cleanup_done === true;
        s3Done = erased.s3_cleanup_done === true;
        payload = (erased.s3_purge_payload ?? {}) as S3PurgePayload;
        erasedAt = erased.erased_at ?? erasedAt;
        legalRetainUntil = erased.legal_retain_until ?? null;
        wasErasedNow = true;
        erasedCount++;
      } else if (row.status === "erased") {
        // Retry of external cleanup for an already-erased request.
      } else {
        continue;
      }

      const errors: string[] = [];

      if (!authDone) {
        try {
          const { error: authErr } = await supabaseAdmin.auth.deleteUser(userId, false);
          if (!authErr) {
            authDone = true;
          } else if (
            authErr.status === 404 ||
            /not\s*found|does\s*not\s*exist|user_not_found/i.test(authErr.message ?? "")
          ) {
            // Already gone: the external cleanup goal is met.
            authDone = true;
          } else {
            errors.push(`auth: ${authErr.message}`);
          }
        } catch (err) {
          errors.push(`auth: ${err instanceof Error ? err.message : String(err)}`);
        }
      }

      if (!s3Done) {
        if (isPayloadEmpty(payload)) {
          s3Done = true;
        } else if (!purgeS3) {
          errors.push("s3: purge is not configured");
        } else {
          try {
            const s3Result = await purgeS3(payload);
            if (s3Result.ok) {
              s3Done = true;
            } else {
              errors.push(`s3: ${s3Result.error ?? "purge failed"}`);
            }
          } catch (err) {
            errors.push(`s3: ${err instanceof Error ? err.message : String(err)}`);
          }
        }
      }

      const errorText = errors.length > 0 ? errors.join("; ").slice(0, 2000) : null;
      const { data: markData, error: markErr } = await supabaseAdmin.rpc(
        "mark_erasure_external_done",
        {
          p_request_id: requestId,
          p_auth_done: authDone,
          p_s3_done: s3Done,
          p_error: errorText,
        },
      );
      if (markErr) {
        failedCount++;
        processed.push({
          request_id: requestId,
          user_id: userId,
          ok: false,
          stage: "mark_external",
          error: markErr.message,
          auth_cleanup_done: authDone,
          s3_cleanup_done: s3Done,
        });
        continue;
      }
      const marked = (markData ?? {}) as Record<string, any>;
      if (marked.ok !== true) {
        failedCount++;
        processed.push({
          request_id: requestId,
          user_id: userId,
          ok: false,
          stage: "mark_external",
          code: marked.code ?? "MARK_FAILED",
          error: marked.message ?? "Could not record cleanup status.",
          auth_cleanup_done: authDone,
          s3_cleanup_done: s3Done,
        });
        continue;
      }

      const ok = errors.length === 0;
      if (ok) {
        cleanedCount++;
      } else {
        failedCount++;
      }
      processed.push({
        request_id: requestId,
        user_id: userId,
        ok,
        status: "erased",
        erased_now: wasErasedNow,
        erased_at: erasedAt,
        ...(legalRetainUntil ? { legal_retain_until: legalRetainUntil } : {}),
        auth_cleanup_done: authDone,
        s3_cleanup_done: s3Done,
        ...(errorText ? { error: errorText } : {}),
      });
    }

    return json({
      ok: true,
      dry_run: false,
      now: nowIso,
      counts: {
        total: rows.length,
        erased: erasedCount,
        cleaned: cleanedCount,
        failed: failedCount,
      },
      processed,
    });
  }

  return async (req: Request): Promise<Response> => {
    if (req.method === "OPTIONS") {
      return new Response("ok", { headers: corsHeaders });
    }
    if (req.method !== "POST") {
      return json({ error: "Method not allowed" }, 405);
    }

    let body: Record<string, unknown>;
    try {
      body = await req.json();
    } catch {
      return json({ error: "Invalid JSON body" }, 400);
    }
    const action = body?.action;
    if (typeof action !== "string") {
      return json({ error: "action is required" }, 400);
    }

    switch (action) {
      case "status":
        return handleStatus(req);
      case "preflight":
        return handlePreflight(req);
      case "verify_google":
        return handleVerifyGoogle(req);
      case "delete":
        return handleDelete(req, body);
      case "restore":
        return handleRestore(req);
      case "run_due_jobs":
        return handleRunDueJobs(req, body);
      default:
        return json({ error: "Unknown action" }, 400);
    }
  };
}
