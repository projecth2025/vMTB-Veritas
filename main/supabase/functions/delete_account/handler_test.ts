// Deno tests for the delete_account handler (issue #93).
//   deno test main/supabase/functions/delete_account/
// No permissions or network needed: the handler talks to an in-memory fake
// admin client, a controllable clock and a fake S3 purger.

import {
  type AdminClient,
  type AuthUser,
  createHandler,
  type EdgeError,
  type QueryBuilder,
  type QueryResult,
  type S3PurgePayload,
  type S3PurgeResult,
} from "./handler.ts";

function assertEquals(actual: unknown, expected: unknown): void {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a !== e) throw new Error(`assertEquals failed:\n  actual:   ${a}\n  expected: ${e}`);
}

function assert(condition: unknown, message: string): void {
  if (!condition) throw new Error(`assert failed: ${message}`);
}

type Row = Record<string, any>;
type Db = Record<string, Row[]>;

interface RpcCall {
  name: string;
  args: Record<string, unknown>;
}

interface AuthCalls {
  getUser: string[];
  signOut: Array<{ jwt: string; scope?: string }>;
  deleteUser: Array<{ id: string; shouldSoftDelete?: boolean }>;
}

interface FakeAdmin {
  admin: AdminClient;
  db: Db;
  rpcCalls: RpcCall[];
  rpcResults: Record<string, any>;
  rpcErrors: Record<string, EdgeError>;
  authCalls: AuthCalls;
  user: AuthUser;
  userError: EdgeError | null;
  signOutError: EdgeError | null;
  deleteUserError: EdgeError | null;
  setRpc(name: string, handler: (args: Record<string, unknown>) => any): void;
}

function makeAdmin(db: Db, user: AuthUser): FakeAdmin {
  const rpcCalls: RpcCall[] = [];
  const rpcResults: Record<string, any> = {};
  const rpcErrors: Record<string, EdgeError> = {};
  const rpcHandlers: Record<string, (args: Record<string, unknown>) => any> = {};
  const authCalls: AuthCalls = { getUser: [], signOut: [], deleteUser: [] };

  const fake: FakeAdmin = {
    admin: null as unknown as AdminClient,
    db,
    rpcCalls,
    rpcResults,
    rpcErrors,
    authCalls,
    user,
    userError: null,
    signOutError: null,
    deleteUserError: null,
    setRpc(name, handler) {
      rpcHandlers[name] = handler;
    },
  };

  const from = (table: string): QueryBuilder => {
    let op: "select" | "insert" | "update" | "delete" = "select";
    let patch: Row = {};
    let inserted: Row | Row[] = [];
    let hasSelect = false;
    const filters: Array<(row: Row) => boolean> = [];
    let orderBy: { column: string; ascending: boolean } | null = null;
    let limitCount: number | null = null;
    const tableRows = (): Row[] => (db[table] ??= []);

    const runRows = (): Row[] => {
      const rows = tableRows();
      if (op === "insert") {
        const toInsert = Array.isArray(inserted) ? inserted : [inserted];
        const created = toInsert.map((row, index) => {
          const full = {
            id: `fake-${table}-${rows.length + index + 1}`,
            ...row,
          };
          rows.push(full);
          return full;
        });
        return created;
      }

      let matched = rows.filter((row) => filters.every((filter) => filter(row)));
      if (orderBy) {
        const { column, ascending } = orderBy;
        matched = [...matched].sort((a, b) => {
          const av = a[column];
          const bv = b[column];
          if (av === bv) return 0;
          return (av < bv ? -1 : 1) * (ascending ? 1 : -1);
        });
      }
      if (limitCount !== null) matched = matched.slice(0, limitCount);

      if (op === "update") {
        for (const row of matched) Object.assign(row, patch);
        return matched;
      }
      if (op === "delete") {
        for (const row of matched) {
          const idx = rows.indexOf(row);
          if (idx >= 0) rows.splice(idx, 1);
        }
        return matched;
      }
      return matched;
    };

    const builder: QueryBuilder = {
      select(_columns?: string, _options?: unknown) {
        hasSelect = true;
        return builder;
      },
      insert(values) {
        op = "insert";
        inserted = values;
        return builder;
      },
      update(values) {
        op = "update";
        patch = values;
        return builder;
      },
      delete() {
        op = "delete";
        return builder;
      },
      eq(column, value) {
        filters.push((row) => row[column] === value);
        return builder;
      },
      in(column, values) {
        const set = new Set(values);
        filters.push((row) => set.has(row[column]));
        return builder;
      },
      lt(column, value) {
        filters.push((row) => row[column] != null && row[column] < (value as any));
        return builder;
      },
      order(column, options) {
        orderBy = { column, ascending: options?.ascending !== false };
        return builder;
      },
      limit(count) {
        limitCount = count;
        return builder;
      },
      async maybeSingle(): Promise<QueryResult> {
        return { data: runRows()[0] ?? null, error: null };
      },
      async single(): Promise<QueryResult> {
        return { data: runRows()[0] ?? null, error: null };
      },
      then(onfulfilled, onrejected) {
        // Always run the operation (insert/update/delete side effects), even
        // when the builder was awaited without .select().
        const rows = runRows();
        const data = op === "select" || hasSelect ? rows : null;
        return Promise.resolve({ data, error: null }).then(onfulfilled, onrejected);
      },
    };
    return builder;
  };

  const admin: AdminClient = {
    from,
    rpc(name, args = {}) {
      rpcCalls.push({ name, args });
      const handler = rpcHandlers[name];
      if (handler) {
        try {
          return Promise.resolve({ data: handler(args), error: null });
        } catch (err) {
          return Promise.resolve({
            data: null,
            error: { message: err instanceof Error ? err.message : String(err) },
          });
        }
      }
      return Promise.resolve({
        data: rpcResults[name] ?? null,
        error: rpcErrors[name] ?? null,
      });
    },
    auth: {
      async getUser(token) {
        authCalls.getUser.push(token);
        if (fake.userError) return { data: { user: null }, error: fake.userError };
        return { data: { user: fake.user }, error: null };
      },
      async signOut(jwt, scope) {
        authCalls.signOut.push({ jwt, scope });
        return { error: fake.signOutError };
      },
      async deleteUser(id, shouldSoftDelete) {
        authCalls.deleteUser.push({ id, shouldSoftDelete });
        return { error: fake.deleteUserError };
      },
    },
  };
  fake.admin = admin;
  return fake;
}

const USER = "0e7a6f4c-1111-4a11-8111-111111111111";
const CO1 = "0e7a6f4c-2222-4a11-8111-111111111111";
const CO2 = "0e7a6f4c-3333-4a11-8111-111111111111";
const PEND = "0e7a6f4c-4444-4a11-8111-111111111111";
const ERASED = "0e7a6f4c-5555-4a11-8111-111111111111";
const LINKED = "0e7a6f4c-6666-4a11-8111-111111111111";
const LINKED_DEL = "0e7a6f4c-7777-4a11-8111-111111111111";
const COORD_ACTIVE = "0e7a6f4c-8888-4a11-8111-111111111111";
const COORD_FROZEN = "0e7a6f4c-9999-4a11-8111-111111111111";
const EXPERT = "0e7a6f4c-aaaa-4a11-8111-111111111111";
const CLIN = "0e7a6f4c-bbbb-4a11-8111-111111111111";
const MISSING = "0e7a6f4c-cccc-4a11-8111-111111111111";
const OTHER = "0e7a6f4c-dddd-4a11-8111-111111111111";

const BOARD_AUTO = "b0000000-0000-4000-8000-000000000001";
const BOARD_CHOOSE_CO = "b0000000-0000-4000-8000-000000000002";
const BOARD_CHOOSE_MEMBER = "b0000000-0000-4000-8000-000000000003";
const BOARD_EXPERT_ONLY = "b0000000-0000-4000-8000-000000000004";
const BOARD_INACTIVE_ONLY = "b0000000-0000-4000-8000-000000000005";
const CASE_ACTIVE_1 = "c0000000-0000-4000-8000-000000000001";
const CASE_ACTIVE_2 = "c0000000-0000-4000-8000-000000000002";
const CASE_ARCHIVED = "c0000000-0000-4000-8000-000000000003";
const CASE_HIDDEN = "c0000000-0000-4000-8000-000000000004";
const CASE_OTHER = "c0000000-0000-4000-8000-000000000005";

const NOW = new Date("2027-01-15T12:00:00.000Z");
const NOW_SEC = Math.floor(NOW.getTime() / 1000);

function activeUser(overrides: Partial<AuthUser> = {}): AuthUser {
  return {
    id: USER,
    email: "owner@example.com",
    app_metadata: { provider: "email", providers: ["email"] },
    identities: [{ provider: "email" }],
    last_sign_in_at: NOW.toISOString(),
    ...overrides,
  };
}

function baseDb(): Db {
  return {
    profiles: [
      {
        id: USER,
        full_name: "Dr Owner",
        profession: "Oncologist",
        role: "clinician",
        deleted_at: null,
        erased_at: null,
        linked_clinician_id: null,
        whatsapp_number: "919900000001",
        whatsapp_verified: true,
      },
      { id: CO1, full_name: "Dr Co One", profession: "Oncologist", role: "clinician", deleted_at: null, erased_at: null, linked_clinician_id: null },
      { id: CO2, full_name: "Dr Co Two", profession: "Surgeon", role: "clinician", deleted_at: null, erased_at: null, linked_clinician_id: null },
      { id: PEND, full_name: "Deleted user", profession: null, role: "clinician", deleted_at: "2027-01-10T00:00:00.000Z", erased_at: null, linked_clinician_id: null },
      { id: ERASED, full_name: "Deleted user", profession: null, role: "clinician", deleted_at: "2026-12-01T00:00:00.000Z", erased_at: "2026-12-31T00:00:00.000Z", linked_clinician_id: null },
      { id: LINKED, full_name: "Dr Linked", profession: "Oncologist", role: "clinician", deleted_at: null, erased_at: null, linked_clinician_id: null },
      { id: LINKED_DEL, full_name: "Deleted user", profession: null, role: "clinician", deleted_at: "2027-01-01T00:00:00.000Z", erased_at: null, linked_clinician_id: null },
      { id: COORD_ACTIVE, full_name: "Coord Active", profession: null, role: "site_data_coordinator", deleted_at: null, erased_at: null, linked_clinician_id: LINKED },
      { id: COORD_FROZEN, full_name: "Coord Frozen", profession: null, role: "site_data_coordinator", deleted_at: null, erased_at: null, linked_clinician_id: LINKED_DEL },
      { id: EXPERT, full_name: "Dr Expert", profession: "Pathologist", role: "mtb_expert", deleted_at: null, erased_at: null, linked_clinician_id: null },
      { id: CLIN, full_name: "Dr Clinician", profession: "Oncologist", role: "clinician", deleted_at: null, erased_at: null, linked_clinician_id: null },
      { id: OTHER, full_name: "Dr Other", profession: "Oncologist", role: "clinician", deleted_at: null, erased_at: null, linked_clinician_id: null },
    ],
    cases: [
      { id: CASE_ACTIVE_1, owner_id: USER, case_name: "Alpha", archived_at: null, created_at: "2026-01-01T00:00:00.000Z", deleted_with_account_at: null },
      { id: CASE_ACTIVE_2, owner_id: USER, case_name: "Beta", archived_at: null, created_at: "2026-01-02T00:00:00.000Z", deleted_with_account_at: null },
      { id: CASE_ARCHIVED, owner_id: USER, case_name: "Gamma", archived_at: "2026-02-01T00:00:00.000Z", created_at: "2026-01-03T00:00:00.000Z", deleted_with_account_at: null },
      { id: CASE_HIDDEN, owner_id: USER, case_name: "Hidden", archived_at: null, created_at: "2026-01-04T00:00:00.000Z", deleted_with_account_at: "2027-01-10T00:00:00.000Z" },
      { id: CASE_OTHER, owner_id: OTHER, case_name: "Other", archived_at: null, created_at: "2026-01-05T00:00:00.000Z", deleted_with_account_at: null },
    ],
    mtbs: [
      { id: BOARD_AUTO, name: "Auto Board", owner_id: USER, created_at: "2026-01-01T00:00:00.000Z", closed_at: null },
      { id: BOARD_CHOOSE_CO, name: "Choose Co Board", owner_id: USER, created_at: "2026-01-02T00:00:00.000Z", closed_at: null },
      { id: BOARD_CHOOSE_MEMBER, name: "Choose Member Board", owner_id: USER, created_at: "2026-01-03T00:00:00.000Z", closed_at: null },
      { id: BOARD_EXPERT_ONLY, name: "Expert Only Board", owner_id: USER, created_at: "2026-01-04T00:00:00.000Z", closed_at: null },
      { id: BOARD_INACTIVE_ONLY, name: "Inactive Only Board", owner_id: USER, created_at: "2026-01-05T00:00:00.000Z", closed_at: null },
      { id: "b0000000-0000-4000-8000-000000000099", name: "Someone Else", owner_id: OTHER, created_at: "2026-01-06T00:00:00.000Z", closed_at: null },
    ],
    mtb_members: [
      // Single active co-owner CO1; pending/erased co-owners, frozen coord, missing profile.
      { mtb_id: BOARD_AUTO, user_id: PEND, is_co_owner: true, joined_at: "2025-12-01T00:00:00.000Z" },
      { mtb_id: BOARD_AUTO, user_id: ERASED, is_co_owner: true, joined_at: "2025-12-02T00:00:00.000Z" },
      { mtb_id: BOARD_AUTO, user_id: CO1, is_co_owner: true, joined_at: "2026-01-01T00:00:00.000Z" },
      { mtb_id: BOARD_AUTO, user_id: COORD_FROZEN, is_co_owner: false, joined_at: "2026-01-02T00:00:00.000Z" },
      { mtb_id: BOARD_AUTO, user_id: MISSING, is_co_owner: false, joined_at: "2026-01-03T00:00:00.000Z" },
      // Two active co-owners; CO1 earlier than CO2.
      { mtb_id: BOARD_CHOOSE_CO, user_id: CO2, is_co_owner: true, joined_at: "2026-01-05T00:00:00.000Z" },
      { mtb_id: BOARD_CHOOSE_CO, user_id: CO1, is_co_owner: true, joined_at: "2026-01-01T00:00:00.000Z" },
      // No co-owner: coordinator (linked loaded extra), expert, clinician, frozen coord.
      { mtb_id: BOARD_CHOOSE_MEMBER, user_id: COORD_ACTIVE, is_co_owner: false, joined_at: "2026-01-01T00:00:00.000Z" },
      { mtb_id: BOARD_CHOOSE_MEMBER, user_id: COORD_FROZEN, is_co_owner: false, joined_at: "2026-01-01T06:00:00.000Z" },
      { mtb_id: BOARD_CHOOSE_MEMBER, user_id: EXPERT, is_co_owner: false, joined_at: "2026-01-02T00:00:00.000Z" },
      { mtb_id: BOARD_CHOOSE_MEMBER, user_id: CLIN, is_co_owner: false, joined_at: "2026-01-04T00:00:00.000Z" },
      { mtb_id: BOARD_CHOOSE_MEMBER, user_id: MISSING, is_co_owner: false, joined_at: "2026-01-03T00:00:00.000Z" },
      // No co-owner, only an active expert -> choose_member with no default (will close).
      { mtb_id: BOARD_EXPERT_ONLY, user_id: EXPERT, is_co_owner: false, joined_at: "2026-01-01T00:00:00.000Z" },
      // No active members at all -> close.
      { mtb_id: BOARD_INACTIVE_ONLY, user_id: PEND, is_co_owner: false, joined_at: "2026-01-01T00:00:00.000Z" },
      { mtb_id: BOARD_INACTIVE_ONLY, user_id: ERASED, is_co_owner: false, joined_at: "2026-01-02T00:00:00.000Z" },
      { mtb_id: BOARD_INACTIVE_ONLY, user_id: COORD_FROZEN, is_co_owner: false, joined_at: "2026-01-03T00:00:00.000Z" },
      { mtb_id: BOARD_INACTIVE_ONLY, user_id: MISSING, is_co_owner: false, joined_at: "2026-01-04T00:00:00.000Z" },
    ],
    account_deletion_requests: [],
    account_deletion_verifications: [],
  };
}

function b64url(value: unknown): string {
  const json = JSON.stringify(value);
  const bytes = new TextEncoder().encode(json);
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function makeJwt(payload: Record<string, unknown>): string {
  return `${b64url({ alg: "HS256", typ: "JWT" })}.${b64url(payload)}.signature`;
}

function freshGoogleJwt(overrides: Record<string, unknown> = {}): string {
  return makeJwt({
    sub: USER,
    iat: NOW_SEC - 60,
    amr: [{ method: "oauth", timestamp: NOW_SEC - 60 }],
    ...overrides,
  });
}

async function sha256Hex(input: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(input));
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

interface Harness {
  fake: FakeAdmin;
  post(body: unknown, opts?: { token?: string | null; headers?: Record<string, string> }): Promise<Response>;
  postJson(body: unknown, opts?: { token?: string | null; headers?: Record<string, string> }): Promise<{ status: number; body: any }>;
  purgeCalls: S3PurgePayload[];
}

function setup(opts: {
  db?: Db;
  user?: AuthUser;
  cronSecret?: string;
  purgeS3?: (payload: S3PurgePayload) => Promise<S3PurgeResult>;
} = {}): Harness {
  const db = opts.db ?? baseDb();
  const fake = makeAdmin(db, opts.user ?? activeUser());
  const purgeCalls: S3PurgePayload[] = [];
  const defaultPurge = async (payload: S3PurgePayload): Promise<S3PurgeResult> => {
    purgeCalls.push(payload);
    return { ok: true, deleted: 1, preserved: 1 };
  };
  const handler = createHandler(fake.admin, {
    now: () => NOW,
    cronSecret: opts.cronSecret ?? "cron-test-secret",
    purgeS3: opts.purgeS3 ?? defaultPurge,
  });
  const post = (body: unknown, postOpts: { token?: string | null; headers?: Record<string, string> } = {}) => {
    const headers: Record<string, string> = {
      "Content-Type": "application/json",
      ...(postOpts.headers ?? {}),
    };
    if (postOpts.token !== null) {
      headers.Authorization = `Bearer ${postOpts.token ?? "caller-token"}`;
    }
    return handler(
      new Request("http://localhost/functions/v1/delete_account", {
        method: "POST",
        headers,
        body: typeof body === "string" ? body : JSON.stringify(body),
      }),
    );
  };
  const postJson = async (
    body: unknown,
    postOpts: { token?: string | null; headers?: Record<string, string> } = {},
  ) => {
    const res = await post(body, postOpts);
    return { status: res.status, body: await res.json() };
  };
  return { fake, post, postJson, purgeCalls };
}

// ---------------------------------------------------------------------------
// HTTP basics
// ---------------------------------------------------------------------------
Deno.test("HTTP: OPTIONS, non-POST, invalid JSON, missing/unknown action", async () => {
  const { fake } = setup();
  const handler = createHandler(fake.admin, { now: () => NOW, cronSecret: "x" });

  const options = await handler(
    new Request("http://localhost", { method: "OPTIONS" }),
  );
  assertEquals(options.status, 200);

  const get = await handler(new Request("http://localhost", { method: "GET" }));
  assertEquals(get.status, 405);

  const badJson = await handler(
    new Request("http://localhost", { method: "POST", body: "{" }),
  );
  assertEquals(badJson.status, 400);

  const noAction = await handler(
    new Request("http://localhost", { method: "POST", body: "{}" }),
  );
  assertEquals(noAction.status, 400);

  const unknown = await handler(
    new Request("http://localhost", {
      method: "POST",
      body: JSON.stringify({ action: "nope" }),
    }),
  );
  assertEquals(unknown.status, 400);
  assertEquals((await unknown.json()).error, "Unknown action");
});

Deno.test("status: requires authentication and reports each lifecycle state", async () => {
  // Unauthenticated.
  {
    const { postJson, fake } = setup();
    const res = await postJson({ action: "status" }, { token: null });
    assertEquals(res.status, 401);
    assertEquals(fake.authCalls.getUser.length, 0);
  }

  // Active account with verified WhatsApp.
  {
    const { postJson } = setup();
    const res = await postJson({ action: "status" });
    assertEquals(res.status, 200);
    assertEquals(res.body.status, "active");
    assertEquals(res.body.frozen, false);
    assertEquals(res.body.has_verified_whatsapp, true);
    assertEquals(res.body.full_name, "Dr Owner");
    assertEquals(res.body.restore_deadline_at, null);
  }

  // Pending deletion includes request dates and ignores WhatsApp flag changes.
  {
    const db = baseDb();
    db.profiles[0].deleted_at = "2027-01-10T00:00:00.000Z";
    db.profiles[0].full_name = "Deleted user";
    db.profiles[0].whatsapp_verified = false;
    db.profiles[0].whatsapp_number = null;
    db.account_deletion_requests.push({
      id: "req-pending",
      user_id: USER,
      status: "pending",
      requested_at: "2027-01-10T00:00:00.000Z",
      restore_deadline_at: "2027-02-09T00:00:00.000Z",
    });
    const { postJson } = setup({ db });
    const res = await postJson({ action: "status" });
    assertEquals(res.status, 200);
    assertEquals(res.body.status, "pending_deletion");
    assertEquals(res.body.requested_at, "2027-01-10T00:00:00.000Z");
    assertEquals(res.body.restore_deadline_at, "2027-02-09T00:00:00.000Z");
    assertEquals(res.body.has_verified_whatsapp, false);
  }

  // Erased account.
  {
    const db = baseDb();
    db.profiles[0].deleted_at = "2027-01-10T00:00:00.000Z";
    db.profiles[0].erased_at = "2027-02-09T00:00:00.000Z";
    const { postJson } = setup({ db });
    const res = await postJson({ action: "status" });
    assertEquals(res.status, 200);
    assertEquals(res.body.status, "erased");
    assertEquals(res.body.frozen, false);
    assertEquals(res.body.has_verified_whatsapp, false);
  }

  // Frozen coordinator whose linked clinician is missing/deleted.
  {
    const db = baseDb();
    db.profiles[0].role = "site_data_coordinator";
    db.profiles[0].linked_clinician_id = LINKED_DEL;
    const { postJson } = setup({ db });
    const res = await postJson({ action: "status" });
    assertEquals(res.status, 200);
    assertEquals(res.body.status, "frozen");
    assertEquals(res.body.frozen, true);
  }

  // Frozen coordinator whose linked clinician row is missing entirely.
  {
    const db = baseDb();
    db.profiles[0].role = "site_data_coordinator";
    db.profiles[0].linked_clinician_id = MISSING;
    const { postJson } = setup({ db });
    const res = await postJson({ action: "status" });
    assertEquals(res.status, 200);
    assertEquals(res.body.status, "frozen");
  }

  // Missing profile row falls back to active with no verified WhatsApp.
  {
    const db = baseDb();
    db.profiles = db.profiles.filter((p) => p.id !== USER);
    const { postJson } = setup({ db });
    const res = await postJson({ action: "status" });
    assertEquals(res.status, 200);
    assertEquals(res.body.status, "active");
    assertEquals(res.body.has_verified_whatsapp, false);
  }

  // Invalid token.
  {
    const { postJson, fake } = setup();
    fake.userError = { message: "invalid JWT" };
    const res = await postJson({ action: "status" });
    assertEquals(res.status, 401);
  }
});

// ---------------------------------------------------------------------------
// preflight
// ---------------------------------------------------------------------------
Deno.test("preflight: SQL blockers pass through with their messages", async () => {
  for (const block of [
    { code: "CASE_PROCESSING", message: "Alpha is still processing. Try again in a few minutes.", case_name: "Alpha" },
    { code: "LIVE_MEETING", message: "You are in a live meeting. Try again in a few minutes." },
    { code: "LIVE_BOARD_MEETING", message: "A board you own is in a live meeting. Try again in a few minutes." },
    { code: "ALREADY_PENDING", message: "This account is already scheduled for deletion." },
    { code: "ACCOUNT_ERASED", message: "This account has been permanently deleted." },
  ]) {
    const { postJson, fake } = setup();
    fake.rpcResults.account_deletion_preflight = { ok: false, ...block };
    const res = await postJson({ action: "preflight" });
    assertEquals(res.status, 200);
    assertEquals(res.body.ok, false);
    assertEquals(res.body.code, block.code);
    assertEquals(res.body.message, block.message);
    if (block.case_name) assertEquals(res.body.case_name, block.case_name);
    assert(!("cases" in res.body), "blocked preflight returns no cases list");
  }
});

Deno.test("preflight: cases, board handover modes, options/defaults and verification methods", async () => {
  const { postJson, fake } = setup({
    user: activeUser({
      app_metadata: { provider: "google", providers: ["google"] },
      identities: [{ provider: "google" }],
    }),
  });
  fake.rpcResults.account_deletion_preflight = { ok: true };
  const res = await postJson({ action: "preflight" });
  assertEquals(res.status, 200);
  assertEquals(res.body.ok, true);

  // Cases: active sorted by created_at, archived after active, hidden excluded.
  assertEquals(res.body.case_count, 3);
  assertEquals(res.body.active_case_count, 2);
  assertEquals(res.body.archived_case_count, 1);
  assertEquals(res.body.cases.map((c: any) => [c.case_name, c.archived]), [
    ["Alpha", false],
    ["Beta", false],
    ["Gamma", true],
  ]);
  assertEquals(res.body.cases[2].archived_at, "2026-02-01T00:00:00.000Z");

  assertEquals(res.body.owned_board_count, 5);
  const boards = new Map<string, any>(res.body.boards.map((b: any) => [b.id, b]));

  // Single eligible co-owner.
  const auto = boards.get(BOARD_AUTO);
  assertEquals(auto.mode, "auto_co_owner");
  assertEquals(auto.default_successor_user_id, CO1);
  assertEquals(auto.will_close_without_choice, false);
  assertEquals(auto.options.map((o: any) => o.user_id), [CO1]);
  assertEquals(auto.options[0].is_co_owner, true);
  assertEquals(auto.options[0].full_name, "Dr Co One");

  // Multiple co-owners: sorted by joined_at, default earliest.
  const chooseCo = boards.get(BOARD_CHOOSE_CO);
  assertEquals(chooseCo.mode, "choose_co_owner");
  assertEquals(chooseCo.default_successor_user_id, CO1);
  assertEquals(chooseCo.options.map((o: any) => o.user_id), [CO1, CO2]);
  assertEquals(chooseCo.will_close_without_choice, false);

  // No co-owner: any active member, default earliest clinician (not coordinator/expert).
  const chooseMember = boards.get(BOARD_CHOOSE_MEMBER);
  assertEquals(chooseMember.mode, "choose_member");
  assertEquals(chooseMember.options.map((o: any) => o.user_id), [COORD_ACTIVE, EXPERT, CLIN]);
  assertEquals(chooseMember.default_successor_user_id, CLIN);
  assertEquals(chooseMember.will_close_without_choice, false);
  assertEquals(chooseMember.options[0].role, "site_data_coordinator");

  // No co-owner and no clinician: offer the active expert, but choosing nobody closes.
  const expertOnly = boards.get(BOARD_EXPERT_ONLY);
  assertEquals(expertOnly.mode, "choose_member");
  assertEquals(expertOnly.options.map((o: any) => o.user_id), [EXPERT]);
  assertEquals(expertOnly.default_successor_user_id, null);
  assertEquals(expertOnly.will_close_without_choice, true);

  // Only inactive/erased/frozen/missing members -> close mode.
  const inactiveOnly = boards.get(BOARD_INACTIVE_ONLY);
  assertEquals(inactiveOnly.mode, "close");
  assertEquals(inactiveOnly.options, []);
  assertEquals(inactiveOnly.default_successor_user_id, null);
  assertEquals(inactiveOnly.will_close_without_choice, true);

  assertEquals(res.body.has_verified_whatsapp, true);
  assertEquals(res.body.has_google, true);
});

Deno.test("preflight: has_verified_whatsapp/has_google reflect profile and auth user", async () => {
  // Unverified WhatsApp number and email-only user.
  {
    const db = baseDb();
    db.profiles[0].whatsapp_verified = false;
    const { postJson, fake } = setup({ db });
    fake.rpcResults.account_deletion_preflight = { ok: true };
    const res = await postJson({ action: "preflight" });
    assertEquals(res.status, 200);
    assertEquals(res.body.has_verified_whatsapp, false);
    assertEquals(res.body.has_google, false);
  }

  // Verified flag but empty number.
  {
    const db = baseDb();
    db.profiles[0].whatsapp_number = "";
    const { postJson, fake } = setup({ db });
    fake.rpcResults.account_deletion_preflight = { ok: true };
    const res = await postJson({ action: "preflight" });
    assertEquals(res.body.has_verified_whatsapp, false);
  }

  // Provider google in app_metadata only.
  {
    const { postJson, fake } = setup({
      user: activeUser({
        app_metadata: { provider: "google" },
        identities: [],
      }),
    });
    fake.rpcResults.account_deletion_preflight = { ok: true };
    const res = await postJson({ action: "preflight" });
    assertEquals(res.body.has_google, true);
  }

  // identities google only.
  {
    const { postJson, fake } = setup({
      user: activeUser({
        app_metadata: { provider: "email" },
        identities: [{ provider: "google" }],
      }),
    });
    fake.rpcResults.account_deletion_preflight = { ok: true };
    const res = await postJson({ action: "preflight" });
    assertEquals(res.body.has_google, true);
  }
});

Deno.test("preflight: RPC failure returns 500", async () => {
  const { postJson, fake } = setup();
  fake.rpcErrors.account_deletion_preflight = { message: "db down" };
  const res = await postJson({ action: "preflight" });
  assertEquals(res.status, 500);
  assertEquals(res.body.error, "Could not check whether the account can be deleted.");
});

// ---------------------------------------------------------------------------
// verify_google
// ---------------------------------------------------------------------------
Deno.test("verify_google: fresh Google OAuth session mints a hashed single-use proof", async () => {
  const db = baseDb();
  // Expired proof cleanup row for the same user should be removed.
  db.account_deletion_verifications.push({
    id: "expired-row",
    user_id: USER,
    method: "whatsapp_otp",
    proof_hash: "old-hash",
    expires_at: "2027-01-15T11:00:00.000Z",
  });
  const { postJson, fake } = setup({
    db,
    user: activeUser({
      app_metadata: { provider: "google", providers: ["google"] },
      identities: [{ provider: "google" }],
      last_sign_in_at: NOW.toISOString(),
    }),
  });
  const token = freshGoogleJwt();
  const res = await postJson({ action: "verify_google" }, { token });
  assertEquals(res.status, 200);
  assertEquals(res.body.success, true);
  assertEquals(res.body.expires_at, "2027-01-15T12:10:00.000Z");
  assert(typeof res.body.proof === "string" && res.body.proof.length === 64, "proof is 32 random bytes hex");
  const rows = db.account_deletion_verifications.filter((r) => r.user_id === USER);
  assertEquals(rows.length, 1);
  assertEquals(rows[0].method, "google");
  assertEquals(rows[0].proof_hash, await sha256Hex(res.body.proof));
  assertEquals(rows[0].expires_at, "2027-01-15T12:10:00.000Z");
  assert(rows[0].proof_hash !== res.body.proof, "only the hash is stored");
  assertEquals(fake.authCalls.getUser, [token]);
});

Deno.test("verify_google: rejects stale, non-Google, mismatched and inactive sessions", async () => {
  const googleUser = activeUser({
    app_metadata: { provider: "google", providers: ["google"] },
    identities: [{ provider: "google" }],
  });

  // Stale JWT iat.
  {
    const { postJson } = setup({ user: googleUser });
    const res = await postJson(
      { action: "verify_google" },
      { token: freshGoogleJwt({ iat: NOW_SEC - 11 * 60 }) },
    );
    assertEquals(res.status, 403);
    assertEquals(res.body.code, "google_sign_in_required");
  }

  // Stale oauth amr timestamp.
  {
    const { postJson } = setup({ user: googleUser });
    const res = await postJson(
      { action: "verify_google" },
      { token: freshGoogleJwt({ amr: [{ method: "oauth", timestamp: NOW_SEC - 11 * 60 }] }) },
    );
    assertEquals(res.status, 403);
  }

  // Password amr only.
  {
    const { postJson } = setup({ user: googleUser });
    const res = await postJson(
      { action: "verify_google" },
      { token: freshGoogleJwt({ amr: [{ method: "password", timestamp: NOW_SEC - 10 }] }) },
    );
    assertEquals(res.status, 403);
  }

  // Missing amr timestamp.
  {
    const { postJson } = setup({ user: googleUser });
    const res = await postJson(
      { action: "verify_google" },
      { token: freshGoogleJwt({ amr: [{ method: "oauth" }] }) },
    );
    assertEquals(res.status, 403);
  }

  // Non-Google provider on the auth user.
  {
    const { postJson } = setup();
    const res = await postJson(
      { action: "verify_google" },
      { token: freshGoogleJwt() },
    );
    assertEquals(res.status, 403);
  }

  // sub mismatch.
  {
    const { postJson } = setup({ user: googleUser });
    const res = await postJson(
      { action: "verify_google" },
      { token: freshGoogleJwt({ sub: OTHER }) },
    );
    assertEquals(res.status, 403);
  }

  // Malformed token (not three parts).
  {
    const { postJson } = setup({ user: googleUser });
    const res = await postJson({ action: "verify_google" }, { token: "not-a-jwt" });
    assertEquals(res.status, 403);
  }

  // Stale auth user last_sign_in_at.
  {
    const { postJson } = setup({
      user: activeUser({
        app_metadata: { provider: "google" },
        identities: [{ provider: "google" }],
        last_sign_in_at: "2027-01-15T11:00:00.000Z",
      }),
    });
    const res = await postJson(
      { action: "verify_google" },
      { token: freshGoogleJwt() },
    );
    assertEquals(res.status, 403);
  }

  // Pending deletion profile.
  {
    const db = baseDb();
    db.profiles[0].deleted_at = "2027-01-10T00:00:00.000Z";
    const { postJson } = setup({ db, user: googleUser });
    const res = await postJson({ action: "verify_google" }, { token: freshGoogleJwt() });
    assertEquals(res.status, 409);
    assertEquals(res.body.error, "This account is already scheduled for deletion.");
  }

  // Erased profile.
  {
    const db = baseDb();
    db.profiles[0].erased_at = "2027-01-10T00:00:00.000Z";
    const { postJson } = setup({ db, user: googleUser });
    const res = await postJson({ action: "verify_google" }, { token: freshGoogleJwt() });
    assertEquals(res.status, 403);
    assertEquals(res.body.error, "This account has already been permanently deleted.");
  }

  // Missing profile.
  {
    const db = baseDb();
    db.profiles = db.profiles.filter((p) => p.id !== USER);
    const { postJson } = setup({ db, user: googleUser });
    const res = await postJson({ action: "verify_google" }, { token: freshGoogleJwt() });
    assertEquals(res.status, 404);
  }

  // A fresh harness (no rejected call) has no verification rows.
  const fresh = setup({ user: googleUser });
  assertEquals(fresh.fake.db.account_deletion_verifications.length, 0);
});

// ---------------------------------------------------------------------------
// delete
// ---------------------------------------------------------------------------
Deno.test("delete: hashes the proof, passes successors/choice and signs out globally", async () => {
  const { postJson, fake } = setup();
  fake.rpcResults.begin_account_deletion = {
    ok: true,
    request_id: "req-new",
    restore_deadline_at: "2027-02-14T12:00:00.000Z",
  };
  const res = await postJson({
    action: "delete",
    proof: "raw-proof-123",
    delete_owned_cases: true,
    board_successors: {
      [BOARD_AUTO]: CO1,
      [BOARD_CHOOSE_CO]: CO2,
      [BOARD_EXPERT_ONLY]: null,
      [BOARD_INACTIVE_ONLY]: "",
    },
  });
  assertEquals(res.status, 200);
  assertEquals(res.body, {
    ok: true,
    request_id: "req-new",
    restore_deadline_at: "2027-02-14T12:00:00.000Z",
    signed_out: true,
  });
  assertEquals(fake.rpcCalls.length, 1);
  assertEquals(fake.rpcCalls[0].name, "begin_account_deletion");
  assertEquals(fake.rpcCalls[0].args, {
    p_user_id: USER,
    p_proof_hash: await sha256Hex("raw-proof-123"),
    p_delete_owned_cases: true,
    p_board_successors: { [BOARD_AUTO]: CO1, [BOARD_CHOOSE_CO]: CO2 },
  });
  assertEquals(fake.authCalls.signOut, [{ jwt: "caller-token", scope: "global" }]);
});

Deno.test("delete: defaults delete_owned_cases to false and best-effort sign-out", async () => {
  const { postJson, fake } = setup();
  fake.rpcResults.begin_account_deletion = {
    ok: true,
    request_id: "req-new",
    restore_deadline_at: "2027-02-14T12:00:00.000Z",
  };
  fake.signOutError = { message: "auth unavailable" };
  const res = await postJson({ action: "delete", proof: "p" });
  assertEquals(res.status, 200);
  assertEquals(res.body.ok, true);
  assertEquals(res.body.signed_out, false);
  assertEquals(fake.rpcCalls[0].args.p_delete_owned_cases, false);
  assertEquals(fake.rpcCalls[0].args.p_board_successors, {});
});

Deno.test("delete: validation rejects missing proof, bad flags, bad successors and bad JSON", async () => {
  const cases: Array<[unknown, number, string]> = [
    [{ action: "delete" }, 400, "Verify it is you before deleting your account."],
    [{ action: "delete", proof: "   " }, 400, "Verify it is you before deleting your account."],
    [{ action: "delete", proof: "p", delete_owned_cases: "yes" }, 400, "delete_owned_cases must be a boolean."],
    [{ action: "delete", proof: "p", board_successors: [] }, 400, "board_successors must be an object."],
    [{ action: "delete", proof: "p", board_successors: null }, 400, "board_successors must be an object."],
    [{ action: "delete", proof: "p", board_successors: { [BOARD_AUTO]: 123 } }, 400, "Invalid board successor."],
    [{ action: "delete", proof: "p", board_successors: { "not-a-uuid": CO1 } }, 400, "Invalid board successor."],
    [{ action: "delete", proof: "p", board_successors: { [BOARD_AUTO]: "not-a-uuid" } }, 400, "Invalid board successor."],
  ];
  for (const [body, status, error] of cases) {
    const { postJson, fake } = setup();
    const res = await postJson(body);
    assertEquals(res.status, status);
    assertEquals(res.body.error, error);
    assertEquals(fake.rpcCalls.length, 0);
  }

  const { postJson } = setup();
  const bad = await postJson("{ not json", { token: "caller-token" });
  assertEquals(bad.status, 400);
});

Deno.test("delete: business refusals and RPC errors never sign out", async () => {
  for (const refusal of [
    { code: "CASE_PROCESSING", message: "Alpha is still processing. Try again in a few minutes.", case_name: "Alpha" },
    { code: "LIVE_MEETING", message: "You are in a live meeting. Try again in a few minutes." },
    { code: "ALREADY_PENDING", message: "This account is already scheduled for deletion." },
    { code: "INVALID_VERIFICATION", message: "Verify it is you before deleting your account." },
  ]) {
    const { postJson, fake } = setup();
    fake.rpcResults.begin_account_deletion = { ok: false, ...refusal };
    const res = await postJson({ action: "delete", proof: "p" });
    assertEquals(res.status, 200);
    assertEquals(res.body.ok, false);
    assertEquals(res.body.code, refusal.code);
    assertEquals(res.body.message, refusal.message);
    if (refusal.case_name) assertEquals(res.body.case_name, refusal.case_name);
    assertEquals(fake.authCalls.signOut.length, 0);
  }

  {
    const { postJson, fake } = setup();
    fake.rpcErrors.begin_account_deletion = { message: "db down" };
    const res = await postJson({ action: "delete", proof: "p" });
    assertEquals(res.status, 500);
    assertEquals(fake.authCalls.signOut.length, 0);
  }
});

// ---------------------------------------------------------------------------
// restore
// ---------------------------------------------------------------------------
Deno.test("restore: calls restore_account and reports refusals", async () => {
  {
    const { postJson, fake } = setup();
    fake.rpcResults.restore_account = { ok: true, restored: true, request_id: "req-1" };
    const res = await postJson({ action: "restore" });
    assertEquals(res.status, 200);
    assertEquals(res.body, { ok: true, restored: true, request_id: "req-1" });
    assertEquals(fake.rpcCalls[0], { name: "restore_account", args: { p_user_id: USER } });
  }
  {
    const { postJson, fake } = setup();
    fake.rpcResults.restore_account = {
      ok: false,
      code: "RESTORE_EXPIRED",
      message: "The 30-day period to keep this account has ended.",
      restore_deadline_at: "2027-01-01T00:00:00.000Z",
    };
    const res = await postJson({ action: "restore" });
    assertEquals(res.status, 200);
    assertEquals(res.body.ok, false);
    assertEquals(res.body.code, "RESTORE_EXPIRED");
    assertEquals(res.body.restore_deadline_at, "2027-01-01T00:00:00.000Z");
  }
  {
    const { postJson, fake } = setup();
    fake.rpcErrors.restore_account = { message: "db down" };
    const res = await postJson({ action: "restore" });
    assertEquals(res.status, 500);
  }
});

// ---------------------------------------------------------------------------
// run_due_jobs
// ---------------------------------------------------------------------------
const PENDING_ROW = {
  request_id: "req-due-1",
  user_id: USER,
  status: "pending",
  restore_deadline_at: "2027-01-10T00:00:00.000Z",
  erased_at: null,
  auth_cleanup_done: false,
  s3_cleanup_done: false,
  s3_purge_payload: {
    user_id: USER,
    delete_prefixes: ["uploads/req-1/"],
    kept_upload_prefixes: [],
    delete_keys: [],
    avatar_prefixes: [`profile-pics/${USER}/`],
    recording_prefixes: [`recordings/${USER}/`],
  },
  last_error: null,
};

const ERASED_ROW = {
  request_id: "req-cleanup-2",
  user_id: CO2,
  status: "erased",
  restore_deadline_at: "2026-12-01T00:00:00.000Z",
  erased_at: "2026-12-31T00:00:00.000Z",
  auth_cleanup_done: false,
  s3_cleanup_done: true,
  s3_purge_payload: {},
  last_error: null,
};

function cronHeaders(secret = "cron-test-secret") {
  return { "x-cron-secret": secret };
}

Deno.test("run_due_jobs: rejects missing/wrong secret and malformed body", async () => {
  {
    const { postJson } = setup();
    const res = await postJson({ action: "run_due_jobs" }, { headers: {} });
    assertEquals(res.status, 401);
  }
  {
    const { postJson } = setup();
    const res = await postJson(
      { action: "run_due_jobs" },
      { headers: cronHeaders("wrong-secret") },
    );
    assertEquals(res.status, 401);
  }
  {
    // No secret configured -> always unauthorized.
    const { postJson } = setup({ cronSecret: "" });
    const res = await postJson(
      { action: "run_due_jobs" },
      { headers: cronHeaders("") },
    );
    assertEquals(res.status, 401);
  }
  {
    const { postJson } = setup();
    const res = await postJson(
      "not json",
      { headers: cronHeaders() },
    );
    assertEquals(res.status, 400);
    assertEquals(res.body.error, "Invalid JSON body");
  }
  for (const bad of [
    { action: "run_due_jobs", now: "not-a-date" },
    { action: "run_due_jobs", now: 123 },
    { action: "run_due_jobs", user_id: "not-a-uuid" },
    { action: "run_due_jobs", user_id: 123 },
  ]) {
    const { postJson } = setup();
    const res = await postJson(bad, { headers: cronHeaders() });
    assertEquals(res.status, 400);
  }
});

Deno.test("run_due_jobs: dry_run reports without changing anything", async () => {
  const { postJson, fake, purgeCalls } = setup();
  fake.rpcResults.list_due_account_erasures = [PENDING_ROW, ERASED_ROW];
  const res = await postJson(
    { action: "run_due_jobs", dry_run: true },
    { headers: cronHeaders() },
  );
  assertEquals(res.status, 200);
  assertEquals(res.body.ok, true);
  assertEquals(res.body.dry_run, true);
  assertEquals(res.body.now, NOW.toISOString());
  assertEquals(res.body.counts, { total: 2, would_erase: 1, would_cleanup: 1, failed: 0 });
  assertEquals(res.body.processed, [
    {
      request_id: "req-due-1",
      user_id: USER,
      status: "pending",
      action: "erase",
      restore_deadline_at: "2027-01-10T00:00:00.000Z",
      auth_cleanup_done: false,
      s3_cleanup_done: false,
      force_applied: false,
    },
    {
      request_id: "req-cleanup-2",
      user_id: CO2,
      status: "erased",
      action: "cleanup",
      restore_deadline_at: "2026-12-01T00:00:00.000Z",
      auth_cleanup_done: false,
      s3_cleanup_done: true,
      force_applied: false,
    },
  ]);
  assertEquals(fake.rpcCalls.length, 1);
  assertEquals(fake.rpcCalls[0].name, "list_due_account_erasures");
  assertEquals(fake.rpcCalls[0].args, { p_now: NOW.toISOString() });
  assertEquals(purgeCalls.length, 0);
  assertEquals(fake.authCalls.deleteUser.length, 0);
});

Deno.test("run_due_jobs: erases pending accounts and retries incomplete erased cleanup", async () => {
  const { postJson, fake, purgeCalls } = setup();
  fake.rpcResults.list_due_account_erasures = [PENDING_ROW, ERASED_ROW];
  fake.setRpc("erase_account", () => ({
    ok: true,
    request_id: PENDING_ROW.request_id,
    user_id: USER,
    status: "erased",
    erased_at: "2027-01-15T12:00:00.000Z",
    legal_retain_until: "2032-01-15T12:00:00.000Z",
    already_erased: false,
    s3_purge_payload: PENDING_ROW.s3_purge_payload,
    auth_cleanup_done: false,
    s3_cleanup_done: false,
  }));
  fake.rpcResults.mark_erasure_external_done = {
    ok: true,
    request_id: PENDING_ROW.request_id,
    auth_cleanup_done: true,
    s3_cleanup_done: true,
  };
  const res = await postJson(
    { action: "run_due_jobs" },
    { headers: cronHeaders() },
  );
  assertEquals(res.status, 200);
  assertEquals(res.body.ok, true);
  assertEquals(res.body.dry_run, false);
  assertEquals(res.body.counts, { total: 2, erased: 1, cleaned: 2, failed: 0 });

  // RPC args for erase_account.
  const eraseCall = fake.rpcCalls.find((c) => c.name === "erase_account");
  assert(eraseCall, "erase_account called");
  assertEquals(eraseCall!.args, {
    p_request_id: PENDING_ROW.request_id,
    p_now: NOW.toISOString(),
    p_force: false,
  });
  // Auth and S3 cleanup.
  assertEquals(fake.authCalls.deleteUser, [
    { id: USER, shouldSoftDelete: false },
    { id: CO2, shouldSoftDelete: false },
  ]);
  assertEquals(purgeCalls, [PENDING_ROW.s3_purge_payload]);
  const markCalls = fake.rpcCalls.filter((c) => c.name === "mark_erasure_external_done");
  assertEquals(markCalls.length, 2);
  assertEquals(markCalls[0].args, {
    p_request_id: PENDING_ROW.request_id,
    p_auth_done: true,
    p_s3_done: true,
    p_error: null,
  });
  assertEquals(markCalls[1].args, {
    p_request_id: ERASED_ROW.request_id,
    p_auth_done: true,
    p_s3_done: true,
    p_error: null,
  });
  const first = res.body.processed[0];
  assertEquals(first.ok, true);
  assertEquals(first.erased_now, true);
  assertEquals(first.legal_retain_until, "2032-01-15T12:00:00.000Z");
  assertEquals(first.auth_cleanup_done, true);
  assertEquals(first.s3_cleanup_done, true);
  const second = res.body.processed[1];
  assertEquals(second.ok, true);
  assertEquals(second.erased_now, false);
  assertEquals(second.auth_cleanup_done, true);
});

Deno.test("run_due_jobs: records partial failures and retries error text", async () => {
  // S3 fails and auth deleteUser returns a 404 (auth already deleted counts as done).
  {
    const { postJson, fake } = setup({
      purgeS3: async () => ({ ok: false, error: "AccessDenied" }),
    });
    fake.rpcResults.list_due_account_erasures = [PENDING_ROW];
    fake.rpcResults.mark_erasure_external_done = { ok: true };
    fake.setRpc("erase_account", () => ({
      ok: true,
      request_id: PENDING_ROW.request_id,
      user_id: USER,
      status: "erased",
      erased_at: "2027-01-15T12:00:00.000Z",
      legal_retain_until: "2032-01-15T12:00:00.000Z",
      already_erased: false,
      s3_purge_payload: PENDING_ROW.s3_purge_payload,
      auth_cleanup_done: false,
      s3_cleanup_done: false,
    }));
    fake.deleteUserError = { message: "User not found", status: 404 };
    const res = await postJson({ action: "run_due_jobs" }, { headers: cronHeaders() });
    assertEquals(res.status, 200);
    assertEquals(res.body.counts, { total: 1, erased: 1, cleaned: 0, failed: 1 });
    assertEquals(res.body.processed[0].ok, false);
    assertEquals(res.body.processed[0].auth_cleanup_done, true);
    assertEquals(res.body.processed[0].s3_cleanup_done, false);
    assertEquals(res.body.processed[0].error, "s3: AccessDenied");
    const mark = fake.rpcCalls.find((c) => c.name === "mark_erasure_external_done")!;
    assertEquals(mark.args, {
      p_request_id: PENDING_ROW.request_id,
      p_auth_done: true,
      p_s3_done: false,
      p_error: "s3: AccessDenied",
    });
  }

  // Both auth and S3 fail (thrown errors).
  {
    const { postJson, fake } = setup({
      purgeS3: async () => {
        throw new Error("network down");
      },
    });
    fake.rpcResults.list_due_account_erasures = [PENDING_ROW];
    fake.rpcResults.mark_erasure_external_done = { ok: true };
    fake.setRpc("erase_account", () => ({
      ok: true,
      request_id: PENDING_ROW.request_id,
      user_id: USER,
      status: "erased",
      erased_at: "2027-01-15T12:00:00.000Z",
      legal_retain_until: "2032-01-15T12:00:00.000Z",
      already_erased: false,
      s3_purge_payload: PENDING_ROW.s3_purge_payload,
      auth_cleanup_done: false,
      s3_cleanup_done: false,
    }));
    fake.deleteUserError = { message: "auth 500", status: 500 };
    const res = await postJson({ action: "run_due_jobs" }, { headers: cronHeaders() });
    assertEquals(res.body.counts.failed, 1);
    assertEquals(res.body.processed[0].error, "auth: auth 500; s3: network down");
    const mark = fake.rpcCalls.find((c) => c.name === "mark_erasure_external_done")!;
    assertEquals(mark.args.p_auth_done, false);
    assertEquals(mark.args.p_s3_done, false);
    assertEquals(mark.args.p_error, "auth: auth 500; s3: network down");
  }

  // Empty payload with no S3 purger configured -> S3 treated as done.
  {
    const db = baseDb();
    const fake = makeAdmin(db, activeUser());
    fake.rpcResults.list_due_account_erasures = [
      { ...PENDING_ROW, s3_purge_payload: {} },
    ];
    fake.rpcResults.mark_erasure_external_done = { ok: true };
    fake.setRpc("erase_account", () => ({
      ok: true,
      request_id: PENDING_ROW.request_id,
      user_id: USER,
      status: "erased",
      erased_at: "2027-01-15T12:00:00.000Z",
      legal_retain_until: "2032-01-15T12:00:00.000Z",
      already_erased: false,
      s3_purge_payload: {},
      auth_cleanup_done: false,
      s3_cleanup_done: false,
    }));
    const handler = createHandler(fake.admin, { now: () => NOW, cronSecret: "cron-test-secret" });
    const res = await handler(
      new Request("http://localhost", {
        method: "POST",
        headers: { "Content-Type": "application/json", ...cronHeaders() },
        body: JSON.stringify({ action: "run_due_jobs" }),
      }),
    );
    const json = await res.json();
    assertEquals(json.counts, { total: 1, erased: 1, cleaned: 1, failed: 0 });
    const mark = fake.rpcCalls.find((c) => c.name === "mark_erasure_external_done")!;
    assertEquals(mark.args.p_s3_done, true);
  }

  // Erase failure skips external cleanup and marks stage erase_db.
  {
    const { postJson, fake, purgeCalls } = setup();
    fake.rpcResults.list_due_account_erasures = [PENDING_ROW];
    fake.setRpc("erase_account", () => {
      throw new Error("erase crashed");
    });
    const res = await postJson({ action: "run_due_jobs" }, { headers: cronHeaders() });
    assertEquals(res.body.counts, { total: 1, erased: 0, cleaned: 0, failed: 1 });
    assertEquals(res.body.processed[0].ok, false);
    assertEquals(res.body.processed[0].stage, "erase_db");
    assertEquals(fake.authCalls.deleteUser.length, 0);
    assertEquals(purgeCalls.length, 0);
    assert(!fake.rpcCalls.some((c) => c.name === "mark_erasure_external_done"), "no mark on erase failure");
  }

  // mark_erasure_external_done returning ok:false or error marks failure.
  {
    const { postJson, fake } = setup();
    fake.rpcResults.list_due_account_erasures = [PENDING_ROW];
    fake.rpcResults.mark_erasure_external_done = { ok: false, code: "X", message: "mark failed" };
    fake.setRpc("erase_account", () => ({
      ok: true,
      request_id: PENDING_ROW.request_id,
      user_id: USER,
      status: "erased",
      erased_at: "2027-01-15T12:00:00.000Z",
      legal_retain_until: "2032-01-15T12:00:00.000Z",
      already_erased: false,
      s3_purge_payload: {},
      auth_cleanup_done: false,
      s3_cleanup_done: false,
    }));
    const res = await postJson({ action: "run_due_jobs" }, { headers: cronHeaders() });
    assertEquals(res.body.counts.failed, 1);
    assertEquals(res.body.processed[0].stage, "mark_external");
    assertEquals(res.body.processed[0].error, "mark failed");
  }
});

Deno.test("run_due_jobs: force works only with a target user_id and finds a not-yet-due pending request", async () => {
  // Without force, target filtering finds nothing.
  {
    const { postJson, fake } = setup();
    fake.rpcResults.list_due_account_erasures = [ERASED_ROW];
    const res = await postJson(
      { action: "run_due_jobs", user_id: USER },
      { headers: cronHeaders() },
    );
    assertEquals(res.body.counts.total, 0);
    assertEquals(fake.rpcCalls.filter((c) => c.name === "erase_account").length, 0);
  }

  // force + user_id loads the pending request when list_due doesn't include it.
  {
    const db = baseDb();
    db.account_deletion_requests.push({
      id: "req-force-9",
      user_id: USER,
      status: "pending",
      requested_at: "2027-01-14T00:00:00.000Z",
      restore_deadline_at: "2027-02-13T00:00:00.000Z",
      erased_at: null,
      auth_cleanup_done: false,
      s3_cleanup_done: false,
      s3_purge_payload: {},
      last_error: null,
    });
    const { postJson, fake } = setup({ db });
    fake.rpcResults.list_due_account_erasures = [];
    fake.rpcResults.mark_erasure_external_done = { ok: true };
    fake.setRpc("erase_account", () => ({
      ok: true,
      request_id: "req-force-9",
      user_id: USER,
      status: "erased",
      erased_at: NOW.toISOString(),
      legal_retain_until: "2032-01-15T12:00:00.000Z",
      already_erased: false,
      s3_purge_payload: {},
      auth_cleanup_done: false,
      s3_cleanup_done: false,
    }));
    const res = await postJson(
      { action: "run_due_jobs", user_id: USER, force: true },
      { headers: cronHeaders() },
    );
    assertEquals(res.status, 200);
    assertEquals(res.body.counts, { total: 1, erased: 1, cleaned: 1, failed: 0 });
    const erase = fake.rpcCalls.find((c) => c.name === "erase_account")!;
    assertEquals(erase.args, {
      p_request_id: "req-force-9",
      p_now: NOW.toISOString(),
      p_force: true,
    });
  }

  // dry_run with force + user_id reports force_applied for the looked-up row.
  {
    const db = baseDb();
    db.account_deletion_requests.push({
      id: "req-force-9",
      user_id: USER,
      status: "pending",
      requested_at: "2027-01-14T00:00:00.000Z",
      restore_deadline_at: "2027-02-13T00:00:00.000Z",
      erased_at: null,
      auth_cleanup_done: false,
      s3_cleanup_done: false,
      s3_purge_payload: {},
      last_error: null,
    });
    const { postJson, fake } = setup({ db });
    fake.rpcResults.list_due_account_erasures = [];
    const res = await postJson(
      { action: "run_due_jobs", user_id: USER, force: true, dry_run: true },
      { headers: cronHeaders() },
    );
    assertEquals(res.body.counts, { total: 1, would_erase: 1, would_cleanup: 0, failed: 0 });
    assertEquals(res.body.processed[0].force_applied, true);
    assertEquals(res.body.processed[0].restore_deadline_at, "2027-02-13T00:00:00.000Z");
  }

  // force without user_id is ignored.
  {
    const { postJson, fake } = setup();
    fake.rpcResults.list_due_account_erasures = [];
    const res = await postJson(
      { action: "run_due_jobs", force: true },
      { headers: cronHeaders() },
    );
    assertEquals(res.status, 200);
    assertEquals(res.body.counts.total, 0);
  }
});

Deno.test("run_due_jobs: list_due failure returns 500", async () => {
  const { postJson, fake } = setup();
  fake.rpcErrors.list_due_account_erasures = { message: "db down" };
  const res = await postJson({ action: "run_due_jobs" }, { headers: cronHeaders() });
  assertEquals(res.status, 500);
  assertEquals(res.body.error, "Could not list due account erasures.");
});
