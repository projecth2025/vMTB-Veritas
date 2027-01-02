// Deno tests for the meeting_participant_identity handler.
//   deno test main/supabase/functions/meeting_participant_identity/
// No permissions or network needed: the handler talks to an in-memory fake
// admin client and a controllable clock.

import {
  type AdminClient,
  createHandler,
  type QueryBuilder,
  type QueryResult,
  TICKET_TTL_MS,
} from "./handler.ts";

function assertEquals(actual: unknown, expected: unknown): void {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a !== e) throw new Error(`assertEquals failed:\n  actual:   ${a}\n  expected: ${e}`);
}

type Row = Record<string, any>;
type Db = Record<string, Row[]>;

/** Just enough of the supabase-js query builder for the actions under test. */
function createFakeAdmin(db: Db): AdminClient {
  return {
    from(table: string): QueryBuilder {
      let op: "select" | "update" | "insert" = "select";
      let patch: Row = {};
      let inserted: Row | Row[] = {};
      let hasSelect = false;
      let filters: ((row: Row) => boolean)[] = [];
      let orderBy: { column: string; ascending: boolean } | null = null;
      let limitCount: number | null = null;

      const tableRows = (): Row[] => (db[table] ??= []);

      const runRows = (): Row[] => {
        const rows = tableRows();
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

        if (op === "select") return matched;
        if (op === "update") {
          for (const row of matched) Object.assign(row, patch);
          return hasSelect ? matched : [];
        }

        const toInsert = Array.isArray(inserted) ? inserted : [inserted];
        const created = toInsert.map((row, index) => {
          const full = { id: `fake-${table}-${rows.length + index + 1}`, ...row };
          rows.push(full);
          return full;
        });
        return hasSelect ? created : [];
      };

      const builder: QueryBuilder = {
        select(_columns?: string) {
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
        eq(column, value) {
          filters.push((row) => row[column] === value);
          return builder;
        },
        is(column, value) {
          filters.push((row) => (row[column] ?? null) === value);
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
          const rows = runRows();
          const data = op === "select" || hasSelect ? rows : null;
          return Promise.resolve({ data, error: null }).then(onfulfilled, onrejected);
        },
      };
      return builder;
    },
  };
}

const TOKEN = "a".repeat(64);
const USER = "7c1f5b6a-9d24-4e11-8f77-2b0a5c9e1d31";
const BOARD = "c0e1d2a3-b4f5-4697-8899-aabbccddeeff";
const SESSION = "e2a3b4c5-d6f7-4890-8123-456789abcdef";
const PARTICIPANT_ID = "jitsi-p1";

function setup(start: Date) {
  const db: Db = {
    meeting_join_tickets: [{
      token: TOKEN,
      user_id: USER,
      mtb_id: BOARD,
      room_name: "issue92-room",
      expires_at: new Date(start.getTime() + TICKET_TTL_MS).toISOString(),
    }],
    meeting_sessions: [{
      id: SESSION,
      mtb_id: BOARD,
      room_name: "issue92-room",
      status: "active",
      max_participants: 2,
      started_at: start.toISOString(),
      last_heartbeat: start.toISOString(),
    }],
    meeting_participants: [{
      id: "participant-1",
      meeting_session_id: SESSION,
      participant_id: PARTICIPANT_ID,
      user_id: USER,
      joined_at: start.toISOString(),
      left_at: null,
      last_heartbeat: start.toISOString(),
      duration_seconds: null,
      left_reason: null,
    }],
    profiles: [{
      id: USER,
      full_name: "Dr Test",
      profession: "Oncologist",
      deleted_at: null,
      erased_at: null,
      role: "clinician",
      linked_clinician_id: null,
    }],
    mtbs: [{ id: BOARD, closed_at: null }],
    meeting_session_status: [],
  };

  let current = new Date(start.getTime());
  const handler = createHandler(createFakeAdmin(db), () => new Date(current.getTime()));

  async function post(body: Record<string, unknown>) {
    const response = await handler(
      new Request("http://localhost/meeting_participant_identity", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(body),
      }),
    );
    return { status: response.status, body: await response.json() };
  }

  return {
    db,
    post,
    setNow(date: Date) {
      current = new Date(date.getTime());
    },
  };
}

Deno.test("session_heartbeat rolls the join ticket expiry forward so long meetings keep working", async () => {
  const start = new Date("2026-12-21T10:00:00.000Z");
  const { db, post, setNow } = setup(start);

  // 1h55m into the meeting: the ticket has only 5 minutes left.
  const firstBeat = new Date(start.getTime() + (115 * 60 * 1000));
  setNow(firstBeat);
  const beat = await post({
    action: "session_heartbeat",
    ticket: TOKEN,
    meeting_session_id: SESSION,
    participant_id: PARTICIPANT_ID,
    participant_count: 2,
  });
  assertEquals(beat.status, 200);
  assertEquals(beat.body, { session_active: true });
  assertEquals(
    db.meeting_join_tickets[0].expires_at,
    new Date(firstBeat.getTime() + TICKET_TTL_MS).toISOString(),
  );

  // 2h30m in -- past the original 2-hour expiry. The refreshed ticket still
  // authorizes the heartbeat and participant_leave.
  const later = new Date(start.getTime() + (150 * 60 * 1000));
  setNow(later);
  const secondBeat = await post({
    action: "session_heartbeat",
    ticket: TOKEN,
    meeting_session_id: SESSION,
    participant_id: PARTICIPANT_ID,
  });
  assertEquals(secondBeat.status, 200);
  assertEquals(secondBeat.body, { session_active: true });
  assertEquals(
    db.meeting_join_tickets[0].expires_at,
    new Date(later.getTime() + TICKET_TTL_MS).toISOString(),
  );

  setNow(new Date(later.getTime() + 60_000));
  const leave = await post({
    action: "participant_leave",
    ticket: TOKEN,
    meeting_session_id: SESSION,
    participant_id: PARTICIPANT_ID,
  });
  assertEquals(leave.status, 200);
  assertEquals(leave.body, { ok: true });
  assertEquals(db.meeting_participants[0].left_at !== null, true);
});

Deno.test("session_heartbeat on an ended session does not extend ticket expiry", async () => {
  const start = new Date("2026-12-21T10:00:00.000Z");
  const { db, post, setNow } = setup(start);
  db.meeting_sessions[0].status = "ended";
  const originalExpiry = db.meeting_join_tickets[0].expires_at;

  setNow(new Date(start.getTime() + 30 * 60 * 1000));
  const beat = await post({
    action: "session_heartbeat",
    ticket: TOKEN,
    meeting_session_id: SESSION,
    participant_id: PARTICIPANT_ID,
  });
  assertEquals(beat.status, 200);
  assertEquals(beat.body, { session_active: false });
  assertEquals(db.meeting_join_tickets[0].expires_at, originalExpiry);
});

Deno.test("redeem and bind still work for an active account on an open board", async () => {
  const start = new Date("2026-12-21T10:00:00.000Z");
  const { db, post } = setup(start);

  const redeem = await post({ action: "redeem", ticket: TOKEN });
  assertEquals(redeem.status, 200);
  assertEquals(redeem.body, { display_name: "Dr Test", profession: "Oncologist" });

  const bind = await post({
    action: "bind",
    ticket: TOKEN,
    meeting_session_id: SESSION,
    participant_id: "p-new",
    display_name: "Spoofed Name",
  });
  assertEquals(bind.status, 200);
  assertEquals(bind.body, { ok: true });
  const row = db.meeting_participants.find((r) => r.participant_id === "p-new");
  assertEquals(row?.verified_name, "Dr Test");
  assertEquals(row?.verified_profession, "Oncologist");
});

Deno.test("closed boards reject meeting actions", async () => {
  const start = new Date("2026-12-21T10:00:00.000Z");
  const { db, post } = setup(start);
  db.mtbs[0].closed_at = start.toISOString();

  for (const body of [
    { action: "redeem", ticket: TOKEN },
    {
      action: "bind",
      ticket: TOKEN,
      meeting_session_id: SESSION,
      participant_id: PARTICIPANT_ID,
    },
    { action: "session_sync", ticket: TOKEN },
    {
      action: "session_heartbeat",
      ticket: TOKEN,
      meeting_session_id: SESSION,
      participant_id: PARTICIPANT_ID,
    },
    {
      action: "participant_leave",
      ticket: TOKEN,
      meeting_session_id: SESSION,
      participant_id: PARTICIPANT_ID,
    },
  ]) {
    const result = await post(body);
    assertEquals(result.status, 403);
    assertEquals(result.body, { error: "Board is closed" });
  }
});

Deno.test("pending, erased and frozen accounts cannot join or drive meetings", async () => {
  const start = new Date("2026-12-21T10:00:00.000Z");

  // Pending deletion.
  {
    const { db, post } = setup(start);
    db.profiles[0].deleted_at = start.toISOString();
    const result = await post({ action: "redeem", ticket: TOKEN });
    assertEquals(result.status, 403);
    assertEquals(result.body, { error: "Account is not active" });
  }

  // Erased.
  {
    const { db, post } = setup(start);
    db.profiles[0].erased_at = start.toISOString();
    const result = await post({
      action: "session_sync",
      ticket: TOKEN,
    });
    assertEquals(result.status, 403);
    assertEquals(result.body, { error: "Account is not active" });
  }

  // Frozen coordinator: linked clinician deleted.
  {
    const { db, post } = setup(start);
    db.profiles[0].role = "site_data_coordinator";
    db.profiles[0].linked_clinician_id = "clinician-1";
    db.profiles.push({
      id: "clinician-1",
      full_name: "Dr Clinician",
      profession: "Oncologist",
      deleted_at: start.toISOString(),
      erased_at: null,
      role: "clinician",
      linked_clinician_id: null,
    });
    const result = await post({
      action: "participant_leave",
      ticket: TOKEN,
      meeting_session_id: SESSION,
      participant_id: PARTICIPANT_ID,
    });
    assertEquals(result.status, 403);
    assertEquals(result.body, { error: "Account is not active" });
  }
});
