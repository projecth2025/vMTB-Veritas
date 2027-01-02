// Deno tests for the delete_account S3 purger (issue #93).
//   deno test main/supabase/functions/delete_account/
// SigV4 signing and fetch run against an in-memory fake S3; no network.

import { createS3Purger } from "./s3.ts";
import type { S3PurgePayload } from "./handler.ts";

function assertEquals(actual: unknown, expected: unknown): void {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a !== e) throw new Error(`assertEquals failed:\n  actual:   ${a}\n  expected: ${e}`);
}

function assert(condition: unknown, message: string): void {
  if (!condition) throw new Error(`assert failed: ${message}`);
}

interface Call {
  url: URL;
  method: string;
  headers: Record<string, string>;
  pathname: string;
  key: string | null;
}

interface FakeOptions {
  pageSize?: number;
  failList?: (prefix: string) => boolean;
  failDelete?: (key: string) => boolean;
  notFoundDelete?: (key: string) => boolean;
}

function escapeXml(value: string): string {
  return value
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&apos;");
}

async function withFakeS3(
  bucket: string,
  objects: string[],
  options: FakeOptions,
  fn: (
    calls: Call[],
    deleted: string[],
  ) => Promise<void>,
): Promise<void> {
  const originalFetch = globalThis.fetch;
  const calls: Call[] = [];
  const deleted: string[] = [];
  const deletedSet = new Set<string>();
  const bucketPrefix = `/${bucket}/`;

  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = input instanceof URL ? input : new URL(String(input));
    const method = (init?.method ?? "GET").toUpperCase();
    const headers: Record<string, string> = {};
    for (const [key, value] of Object.entries((init?.headers ?? {}) as Record<string, string>)) {
      headers[key.toLowerCase()] = String(value);
    }
    const pathname = url.pathname;
    const key =
      pathname.startsWith(bucketPrefix)
        ? decodeURIComponent(pathname.slice(bucketPrefix.length))
        : null;
    calls.push({ url, method, headers, pathname, key });

    if (method === "GET") {
      const prefix = url.searchParams.get("prefix") ?? "";
      if (options.failList?.(prefix)) {
        return new Response("<Error><Code>AccessDenied</Code></Error>", { status: 403 });
      }
      const matching = objects.filter(
        (obj) => obj.startsWith(prefix) && !deletedSet.has(obj),
      );
      const pageSize = options.pageSize ?? Math.max(matching.length, 1);
      const token = url.searchParams.get("continuation-token");
      const start = token ? Number(token) : 0;
      const page = matching.slice(start, start + pageSize);
      const next = start + pageSize;
      const truncated = next < matching.length;
      const xml = [
        "<ListBucketResult>",
        ...page.map((obj) => `<Contents><Key>${escapeXml(obj)}</Key></Contents>`),
        `<IsTruncated>${truncated ? "true" : "false"}</IsTruncated>`,
        truncated ? `<NextContinuationToken>${next}</NextContinuationToken>` : "",
        "</ListBucketResult>",
      ].join("");
      return new Response(xml, { status: 200 });
    }

    if (method === "DELETE") {
      const target = key ?? "";
      if (options.notFoundDelete?.(target)) {
        return new Response("", { status: 404 });
      }
      if (options.failDelete?.(target)) {
        return new Response("<Error><Code>InternalError</Code></Error>", { status: 500 });
      }
      deleted.push(target);
      deletedSet.add(target);
      return new Response(null, { status: 204 });
    }

    return new Response("unexpected", { status: 405 });
  }) as typeof fetch;

  try {
    await fn(calls, deleted);
  } finally {
    globalThis.fetch = originalFetch;
  }
}

const BASE_CONFIG = {
  bucketName: "test-bucket",
  accessKeyId: "AKIAEXAMPLE",
  secretAccessKey: "secret-example",
  region: "ap-south-1",
};

Deno.test("s3: refuses to purge when credentials/bucket are missing", async () => {
  for (const config of [
    {},
    { bucketName: "b" },
    { bucketName: "b", accessKeyId: "a" },
    { accessKeyId: "a", secretAccessKey: "s" },
  ]) {
    const purger = createS3Purger(config);
    const result = await purger({ delete_prefixes: ["uploads/x/"] });
    assertEquals(result.ok, false);
    assert(/not configured/.test(result.error ?? ""), `error: ${result.error}`);
  }
});

Deno.test("s3: empty payload does no requests and succeeds", async () => {
  await withFakeS3("test-bucket", [], {}, async (calls) => {
    const purger = createS3Purger(BASE_CONFIG);
    const result = await purger({});
    assertEquals(result, { ok: true, deleted: 0, preserved: 0 });
    assertEquals(calls.length, 0);
  });
});

Deno.test("s3: signs path-style requests with SigV4 and expected query params", async () => {
  const objects = ["uploads/req1/data/raw.pdf"];
  await withFakeS3("test-bucket", objects, {}, async (calls) => {
    const purger = createS3Purger({
      ...BASE_CONFIG,
      bucketName: "test-bucket",
      region: "us-east-1",
      endpoint: "http://localhost:9000/s3",
    });
    const result = await purger({ kept_upload_prefixes: ["uploads/req1"] });
    assertEquals(result, { ok: true, deleted: 1, preserved: 0 });

    const list = calls.find((c) => c.method === "GET")!;
    assert(list, "list call happened");
    assertEquals(list.url.origin, "http://localhost:9000");
    assertEquals(list.pathname, "/s3/test-bucket");
    assertEquals(list.url.searchParams.get("list-type"), "2");
    assertEquals(list.url.searchParams.get("max-keys"), "1000");
    assertEquals(list.url.searchParams.get("prefix"), "uploads/req1/");
    assert(list.url.search.includes("list-type=2&max-keys=1000&prefix="), `sorted query: ${list.url.search}`);
    assert(/^AWS4-HMAC-SHA256 Credential=AKIAEXAMPLE\/\d{8}\/us-east-1\/s3\/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=[0-9a-f]{64}$/.test(list.headers.authorization), `authorization: ${list.headers.authorization}`);
    assert(/^\d{8}T\d{6}Z$/.test(list.headers["x-amz-date"]), `x-amz-date: ${list.headers["x-amz-date"]}`);
    assert(/^[0-9a-f]{64}$/.test(list.headers["x-amz-content-sha256"]), "payload sha header");

    const del = calls.find((c) => c.method === "DELETE")!;
    assertEquals(del.pathname, "/s3/test-bucket/uploads/req1/data/raw.pdf");
    assert(del.headers.authorization.includes("/us-east-1/s3/aws4_request"), "delete signed with region");
    assert(del.headers["x-amz-date"].length > 0, "delete has amz date");
  });
});

Deno.test("s3: kept uploads preserve finished PDFs and versions; everything else is deleted", async () => {
  const objects = [
    "uploads/req1/data/ANO_NNCMFAGSSS_22246_report.pdf",
    "uploads/req1/data/ANO_NNCMFAGSSS_22246_report.PDF",
    "uploads/req1/data/ANO_NNCMFAGSSS_22246_report.pdf.bak",
    "uploads/req1/data/sub/ANO_NNCMFAGSSS_22246_nested.pdf",
    "uploads/req1/data/raw.pdf",
    "uploads/req1/data/DELETE_NNCMFAGSSS_22246_raw.pdf",
    "uploads/req1/data/folder/page_1.png",
    "uploads/req1/originals/raw/page_1.png",
    "uploads/req1/results/foo.json",
    "uploads/req1/versions/req1/g1-abc.pdf",
    "uploads/req1/versions/foo",
    "uploads/req1/data/other.txt",
    "uploads/req2/a.pdf",
    "uploads/req2/data/ANO_NNCMFAGSSS_22246_ticked.pdf",
    "profile-pics/user-1/avatar.png",
    "profile-pics/user-1/sub/x.png",
    "recordings/user-1/rec1/original.webm",
    "recordings/other/keep.webm",
    "legacy/deleted.pdf",
    "legacy/file with space.pdf",
  ];
  const payload: S3PurgePayload = {
    kept_upload_prefixes: ["uploads/req1/"],
    delete_prefixes: ["uploads/req2/"],
    delete_keys: [
      "uploads/req1/data/raw.pdf", // deduped with listed key
      "uploads/req1/data/ANO_NNCMFAGSSS_22246_report.pdf", // preserved keys win
      "legacy/deleted.pdf",
      "legacy/file with space.pdf",
    ],
    avatar_prefixes: ["profile-pics/user-1"],
    recording_prefixes: ["recordings/user-1"],
  };

  await withFakeS3("test-bucket", objects, {}, async (calls, deleted) => {
    const purger = createS3Purger(BASE_CONFIG);
    const result = await purger(payload);
    assertEquals(result, { ok: true, deleted: 15, preserved: 4 });
    assertEquals(
      [...deleted].sort(),
      [
        "legacy/deleted.pdf",
        "legacy/file with space.pdf",
        "profile-pics/user-1/avatar.png",
        "profile-pics/user-1/sub/x.png",
        "recordings/user-1/rec1/original.webm",
        "uploads/req1/data/ANO_NNCMFAGSSS_22246_report.pdf.bak",
        "uploads/req1/data/DELETE_NNCMFAGSSS_22246_raw.pdf",
        "uploads/req1/data/folder/page_1.png",
        "uploads/req1/data/other.txt",
        "uploads/req1/data/raw.pdf",
        "uploads/req1/data/sub/ANO_NNCMFAGSSS_22246_nested.pdf",
        "uploads/req1/originals/raw/page_1.png",
        "uploads/req1/results/foo.json",
        "uploads/req2/a.pdf",
        "uploads/req2/data/ANO_NNCMFAGSSS_22246_ticked.pdf",
      ].sort(),
    );
    for (const keep of [
      "uploads/req1/data/ANO_NNCMFAGSSS_22246_report.pdf",
      "uploads/req1/data/ANO_NNCMFAGSSS_22246_report.PDF",
      "uploads/req1/versions/req1/g1-abc.pdf",
      "uploads/req1/versions/foo",
      "recordings/other/keep.webm",
    ]) {
      assert(!deleted.includes(keep), `preserved/untouched key must not be deleted: ${keep}`);
    }

    // Prefix listing: four listed prefixes, no GETs for explicit keys.
    const listPrefixes = calls
      .filter((c) => c.method === "GET")
      .map((c) => c.url.searchParams.get("prefix"))
      .sort();
    assertEquals(listPrefixes, [
      "profile-pics/user-1/",
      "recordings/user-1/",
      "uploads/req1/",
      "uploads/req2/",
    ]);
    // Every delete is an individual signed DELETE request; spaces are encoded.
    const deleteCalls = calls.filter((c) => c.method === "DELETE");
    assertEquals(deleteCalls.length, 15);
    const spaceDelete = deleteCalls.find((c) => c.key === "legacy/file with space.pdf")!;
    assert(spaceDelete, "space key deleted");
    assertEquals(spaceDelete.pathname, "/test-bucket/legacy/file%20with%20space.pdf");
    for (const c of deleteCalls) {
      assert(c.headers.authorization.startsWith("AWS4-HMAC-SHA256 Credential=AKIAEXAMPLE/"), "signed delete");
    }
  });
});

Deno.test("s3: paginates listing with continuation tokens", async () => {
  const objects = [
    "uploads/p/a.pdf",
    "uploads/p/b.pdf",
    "uploads/p/c.pdf",
  ];
  await withFakeS3("test-bucket", objects, { pageSize: 2 }, async (calls, deleted) => {
    const purger = createS3Purger(BASE_CONFIG);
    const result = await purger({ delete_prefixes: ["uploads/p"] });
    assertEquals(result, { ok: true, deleted: 3, preserved: 0 });
    assertEquals([...deleted].sort(), [...objects].sort());
    const gets = calls.filter((c) => c.method === "GET");
    assertEquals(gets.length, 2);
    assertEquals(gets[0].url.searchParams.get("continuation-token"), null);
    assertEquals(gets[1].url.searchParams.get("continuation-token"), "2");
  });
});

Deno.test("s3: decodes XML entities in listed keys", async () => {
  const objects = ["uploads/x/a&b <c>.pdf"];
  await withFakeS3("test-bucket", objects, {}, async (calls, deleted) => {
    const purger = createS3Purger(BASE_CONFIG);
    const result = await purger({ delete_prefixes: ["uploads/x/"] });
    assertEquals(result, { ok: true, deleted: 1, preserved: 0 });
    assertEquals(deleted, objects);
    const del = calls.find((c) => c.method === "DELETE")!;
    assert(del.pathname.includes("a%26b%20%3Cc%3E.pdf"), `encoded key: ${del.pathname}`);
  });
});

Deno.test("s3: maps recordings prefix to RECORDINGS_FOLDER", async () => {
  const objects = [
    "voice/user-1/rec1/original.webm",
    "recordings/user-1/rec1/original.webm",
  ];
  await withFakeS3("test-bucket", objects, {}, async (calls, deleted) => {
    const purger = createS3Purger({ ...BASE_CONFIG, recordingsFolder: "voice" });
    const result = await purger({ recording_prefixes: ["recordings/user-1/"] });
    assertEquals(result, { ok: true, deleted: 1, preserved: 0 });
    assertEquals(deleted, ["voice/user-1/rec1/original.webm"]);
    const list = calls.find((c) => c.method === "GET")!;
    assertEquals(list.url.searchParams.get("prefix"), "voice/user-1/");
    assert(!calls.some((c) => c.url.searchParams.get("prefix")?.startsWith("recordings/")), "old recordings prefix not listed");
  });
});

Deno.test("s3: 404/204/200 deletes count as success; 500 fails with key in error", async () => {
  // 404 delete is success.
  {
    await withFakeS3("test-bucket", ["uploads/a/x.pdf"], {
      notFoundDelete: (key) => key === "uploads/a/x.pdf",
    }, async (_calls, deleted) => {
      const purger = createS3Purger(BASE_CONFIG);
      const result = await purger({ delete_prefixes: ["uploads/a/"] });
      assertEquals(result, { ok: true, deleted: 1, preserved: 0 });
      assertEquals(deleted, []);
    });
  }

  // 500 delete fails; other deletes still attempted.
  {
    await withFakeS3("test-bucket", ["uploads/a/bad.pdf", "uploads/a/good.pdf"], {
      failDelete: (key) => key === "uploads/a/bad.pdf",
    }, async (_calls, deleted) => {
      const purger = createS3Purger(BASE_CONFIG);
      const result = await purger({ delete_prefixes: ["uploads/a/"] });
      assertEquals(result.ok, false);
      assertEquals(result.deleted, 1);
      assertEquals(result.preserved, 0);
      assert(/S3 delete failed for uploads\/a\/bad\.pdf: HTTP 500/.test(result.error ?? ""), `error: ${result.error}`);
      assertEquals(deleted, ["uploads/a/good.pdf"]);
    });
  }
});

Deno.test("s3: list failure returns error without deleting", async () => {
  await withFakeS3("test-bucket", ["uploads/a/x.pdf"], {
    failList: (prefix) => prefix === "uploads/a/",
  }, async (calls, deleted) => {
    const purger = createS3Purger(BASE_CONFIG);
    const result = await purger({
      delete_prefixes: ["uploads/a/"],
      delete_keys: ["legacy/never.pdf"],
    });
    assertEquals(result.ok, false);
    assert(/S3 list failed for prefix uploads\/a\/: HTTP 403/.test(result.error ?? ""), `error: ${result.error}`);
    assertEquals(deleted, []);
    assert(!calls.some((c) => c.method === "DELETE"), "no delete requests after list failure");
  });
});
