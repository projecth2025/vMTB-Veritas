// Minimal S3 cleanup helper for the delete_account Edge Function (issue #93).
//
// No AWS SDK: list/delete are signed with SigV4 using Web Crypto and issued
// with fetch. Path-style URLs are used everywhere (`/{bucket}/{key}`), which
// works both against AWS S3 and against custom S3 endpoints (S3_ENDPOINT).

import type { S3PurgePayload, S3PurgeResult } from "./handler.ts";

// Must match main/Cloud Functions/AWS/_shared/s3_keys.py.
const ANONYMIZED_PREFIX = "ANO_NNCMFAGSSS_22246_";

export interface S3Config {
  bucketName?: string | null;
  accessKeyId?: string | null;
  secretAccessKey?: string | null;
  region?: string | null;
  endpoint?: string | null;
  recordingsFolder?: string | null;
}

function toHex(bytes: Uint8Array): string {
  return Array.from(bytes)
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

async function sha256Hex(input: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(input));
  return toHex(new Uint8Array(digest));
}

async function hmacSha256(key: Uint8Array | string, data: string): Promise<Uint8Array> {
  const encoder = new TextEncoder();
  const rawKey = typeof key === "string" ? encoder.encode(key) : key;
  const cryptoKey = await crypto.subtle.importKey(
    "raw",
    rawKey,
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign("HMAC", cryptoKey, encoder.encode(data));
  return new Uint8Array(signature);
}

async function signingKey(
  secret: string,
  date: string,
  region: string,
  service: string,
): Promise<Uint8Array> {
  let key = await hmacSha256(`AWS4${secret}`, date);
  key = await hmacSha256(key, region);
  key = await hmacSha256(key, service);
  key = await hmacSha256(key, "aws4_request");
  return key;
}

// RFC 3986 percent-encoding (what SigV4 canonicalisation requires).
function encodeRfc3986(value: string): string {
  return encodeURIComponent(value).replace(
    /[!'()*]/g,
    (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`,
  );
}

function encodeKeyPath(key: string): string {
  return key.split("/").map(encodeRfc3986).join("/");
}

function decodeXml(value: string): string {
  return value
    .replace(/&#x([0-9a-fA-F]+);/g, (_, hex) => String.fromCodePoint(parseInt(hex, 16)))
    .replace(/&#(\d+);/g, (_, dec) => String.fromCodePoint(parseInt(dec, 10)))
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&amp;/g, "&");
}

function canonicalQuery(params: Record<string, string>): string {
  return Object.keys(params)
    .sort()
    .map((key) => `${encodeRfc3986(key)}=${encodeRfc3986(params[key])}`)
    .join("&");
}

function asStringArray(value: unknown): string[] {
  if (!Array.isArray(value)) return [];
  return value
    .filter((item): item is string => typeof item === "string")
    .map((item) => item.trim())
    .filter((item) => item.length > 0);
}

function normalisePrefix(prefix: string): string {
  return prefix.endsWith("/") ? prefix : `${prefix}/`;
}

// Kept cases keep their finished anonymised PDFs (data/ANO_*.pdf) and version
// history (versions/...); unredacted uploads, page images, soft-deleted
// originals, results/ and originals/ are removed.
function isPreservedKeptUploadKey(prefix: string, key: string): boolean {
  if (!key.startsWith(prefix)) return false;
  const relative = key.slice(prefix.length);
  if (relative.startsWith("versions/")) return true;
  if (relative.startsWith("data/")) {
    const name = relative.slice("data/".length);
    if (!name.includes("/") && name.startsWith(ANONYMIZED_PREFIX) && /\.pdf$/i.test(name)) {
      return true;
    }
  }
  return false;
}

async function runPool<T>(
  items: T[],
  concurrency: number,
  worker: (item: T) => Promise<void>,
): Promise<Error[]> {
  const errors: Error[] = [];
  let index = 0;
  const workers = Array.from(
    { length: Math.min(concurrency, Math.max(1, items.length)) },
    async () => {
      while (true) {
        const current = index++;
        if (current >= items.length) return;
        try {
          await worker(items[current]);
        } catch (err) {
          errors.push(err instanceof Error ? err : new Error(String(err)));
        }
      }
    },
  );
  await Promise.all(workers);
  return errors;
}

export function createS3Purger(
  config: S3Config,
): (payload: S3PurgePayload) => Promise<S3PurgeResult> {
  const bucket = (config.bucketName ?? "").trim();
  const accessKeyId = (config.accessKeyId ?? "").trim();
  const secretAccessKey = (config.secretAccessKey ?? "").trim();
  const region = (config.region ?? "").trim() || "ap-south-1";
  const endpointRaw = (config.endpoint ?? "").trim();
  const recordingsFolder =
    (config.recordingsFolder ?? "").trim().replace(/^\/+|\/+$/g, "") || "recordings";

  if (!bucket || !accessKeyId || !secretAccessKey) {
    return async () => ({
      ok: false,
      error: "S3 purge is not configured (BUCKET_NAME, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY).",
    });
  }

  const endpointUrl = new URL(endpointRaw || `https://s3.${region}.amazonaws.com`);
  const host = endpointUrl.host;
  const basePath = endpointUrl.pathname.replace(/\/+$/, "");

  async function signedFetch(
    method: "GET" | "DELETE",
    key: string | null,
    queryParams: Record<string, string>,
  ): Promise<Response> {
    const bucketPath = `${basePath}/${encodeRfc3986(bucket)}`;
    const canonicalUri = key === null ? bucketPath : `${bucketPath}/${encodeKeyPath(key)}`;
    const query = canonicalQuery(queryParams);
    const url = `${endpointUrl.origin}${canonicalUri}${query ? `?${query}` : ""}`;

    const payloadHash = await sha256Hex("");
    const amzDate = new Date()
      .toISOString()
      .replace(/\.\d{3}Z$/, "Z")
      .replace(/[:-]/g, "");
    const date = amzDate.slice(0, 8);

    const canonicalHeaders =
      `host:${host}\n` +
      `x-amz-content-sha256:${payloadHash}\n` +
      `x-amz-date:${amzDate}\n`;
    const signedHeaders = "host;x-amz-content-sha256;x-amz-date";
    const canonicalRequest = [
      method,
      canonicalUri,
      query,
      canonicalHeaders,
      signedHeaders,
      payloadHash,
    ].join("\n");
    const scope = `${date}/${region}/s3/aws4_request`;
    const stringToSign = [
      "AWS4-HMAC-SHA256",
      amzDate,
      scope,
      await sha256Hex(canonicalRequest),
    ].join("\n");

    const keyBytes = await signingKey(secretAccessKey, date, region, "s3");
    const signature = toHex(await hmacSha256(keyBytes, stringToSign));
    const authorization =
      `AWS4-HMAC-SHA256 Credential=${accessKeyId}/${scope}, ` +
      `SignedHeaders=${signedHeaders}, Signature=${signature}`;

    return fetch(url, {
      method,
      headers: {
        Authorization: authorization,
        "x-amz-content-sha256": payloadHash,
        "x-amz-date": amzDate,
      },
    });
  }

  async function listKeys(prefix: string): Promise<string[]> {
    const keys: string[] = [];
    let continuationToken: string | undefined;

    while (true) {
      const params: Record<string, string> = {
        "list-type": "2",
        "max-keys": "1000",
        prefix,
      };
      if (continuationToken) params["continuation-token"] = continuationToken;

      const response = await signedFetch("GET", null, params);
      if (!response.ok) {
        const body = await response.text().catch(() => "");
        throw new Error(
          `S3 list failed for prefix ${prefix}: HTTP ${response.status} ${body.slice(0, 200)}`,
        );
      }
      const xml = await response.text();
      for (const match of xml.matchAll(/<Key>([\s\S]*?)<\/Key>/g)) {
        keys.push(decodeXml(match[1]));
      }
      const truncated = /<IsTruncated>\s*true\s*<\/IsTruncated>/i.test(xml);
      if (!truncated) break;
      const tokenMatch = xml.match(/<NextContinuationToken>([\s\S]*?)<\/NextContinuationToken>/);
      if (!tokenMatch) break;
      continuationToken = decodeXml(tokenMatch[1]);
    }

    return keys;
  }

  async function deleteKey(key: string): Promise<void> {
    const response = await signedFetch("DELETE", key, {});
    const bodyText = await response.text().catch(() => "");
    if (response.status === 200 || response.status === 204 || response.status === 404) {
      return;
    }
    throw new Error(
      `S3 delete failed for ${key}: HTTP ${response.status} ${bodyText.slice(0, 200)}`,
    );
  }

  function mapRecordingPrefix(prefix: string): string {
    const cleaned = prefix.replace(/^\/+/, "");
    if (recordingsFolder === "recordings") return cleaned;
    if (cleaned.startsWith("recordings/")) {
      return `${recordingsFolder}/${cleaned.slice("recordings/".length)}`;
    }
    return cleaned;
  }

  return async (payload: S3PurgePayload): Promise<S3PurgeResult> => {
    try {
      const keptPrefixes = [...new Set(
        asStringArray(payload.kept_upload_prefixes).map(normalisePrefix),
      )];
      const deletePrefixes = [...new Set(
        asStringArray(payload.delete_prefixes).map(normalisePrefix),
      )];
      const avatarPrefixes = [...new Set(
        asStringArray(payload.avatar_prefixes).map(normalisePrefix),
      )];
      const recordingPrefixes = [...new Set(
        asStringArray(payload.recording_prefixes)
          .map(mapRecordingPrefix)
          .map(normalisePrefix),
      )];
      const explicitKeys = asStringArray(payload.delete_keys);

      const preserved = new Set<string>();
      const toDelete = new Set<string>();

      for (const prefix of deletePrefixes) {
        for (const key of await listKeys(prefix)) toDelete.add(key);
      }
      for (const prefix of keptPrefixes) {
        for (const key of await listKeys(prefix)) {
          if (isPreservedKeptUploadKey(prefix, key)) preserved.add(key);
          else toDelete.add(key);
        }
      }
      for (const key of explicitKeys) {
        if (preserved.has(key)) continue;
        if (keptPrefixes.some((prefix) => isPreservedKeptUploadKey(prefix, key))) continue;
        toDelete.add(key);
      }
      for (const prefix of [...avatarPrefixes, ...recordingPrefixes]) {
        for (const key of await listKeys(prefix)) toDelete.add(key);
      }

      const keyList = [...toDelete];
      const errors = await runPool(keyList, 12, async (key) => {
        await deleteKey(key);
      });
      if (errors.length > 0) {
        return {
          ok: false,
          deleted: keyList.length - errors.length,
          preserved: preserved.size,
          error: errors[0].message,
        };
      }
      return {
        ok: true,
        deleted: keyList.length,
        preserved: preserved.size,
      };
    } catch (err) {
      return {
        ok: false,
        error: err instanceof Error ? err.message : String(err),
      };
    }
  };
}
