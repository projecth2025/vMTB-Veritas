import { promises as fs } from 'node:fs';
import path from 'node:path';
import { Storage } from '@google-cloud/storage';
import logger from './logger.js';
import { RECORD_NAME_PATTERN } from './stt/recorder.js';

const RETRY_DELAYS_MS = [5_000, 30_000, 2 * 60_000];
const REPEAT_DELAY_MS = 5 * 60_000;

interface PendingUpload {
  localPath: string;
  meetingId: string;
  objectName: string;
  attempts: number;
  timer?: NodeJS.Timeout;
}

/**
 * Uploads spooled per-speaker WAV pieces to the private meeting-audio bucket.
 * Files stay on local disk until a successful (or already-existing) upload, so
 * a relay restart or VM crash resumes from the spool on startup.
 */
export class AudioUploader {
  private readonly storage: Storage;
  private readonly bucketName: string;
  private readonly spoolDir: string;
  private readonly pending = new Map<string, PendingUpload>();
  private readonly pendingByMeeting = new Map<string, Set<string>>();
  private readonly waiters = new Map<string, Array<() => void>>();
  private stopped = false;

  constructor(bucketName: string, spoolDir: string, storage?: Storage) {
    this.bucketName = bucketName;
    this.spoolDir = spoolDir;
    this.storage = storage ?? new Storage();
  }

  /**
   * Upload anything left in the spool from a previous run. Returns the unique
   * meeting ids found so the caller can trigger their jobs once uploads finish.
   */
  async start(): Promise<string[]> {
    await fs.mkdir(this.spoolDir, { recursive: true });
    const files = await this.walkSpool(this.spoolDir);
    const meetings = new Set<string>();
    for (const localPath of files) {
      if (!localPath.endsWith('.wav')) continue;
      const relative = path.relative(this.spoolDir, localPath).split(path.sep).join('/');
      const meetingId = relative.split('/')[0] ?? '';
      if (!RECORD_NAME_PATTERN.test(meetingId)) {
        logger.warn({ localPath }, 'audio uploader: ignoring spool file outside a valid meeting directory');
        continue;
      }
      meetings.add(meetingId);
      this.enqueue(localPath, meetingId, `meetings/${relative}`);
    }
    return [...meetings].sort();
  }

  /** Hand a closed local WAV file to the uploader. */
  enqueue(localPath: string, meetingId: string, objectName: string): void {
    if (this.pending.has(localPath)) return;
    const task: PendingUpload = {
      localPath,
      meetingId,
      objectName,
      attempts: 0,
    };
    this.pending.set(localPath, task);
    let set = this.pendingByMeeting.get(meetingId);
    if (!set) {
      set = new Set();
      this.pendingByMeeting.set(meetingId, set);
    }
    set.add(localPath);
    void this.attempt(task);
  }

  private async attempt(task: PendingUpload): Promise<void> {
    if (this.stopped) return;
    try {
      await this.storage
        .bucket(this.bucketName)
        .upload(task.localPath, {
          destination: task.objectName,
          preconditionOpts: { ifGenerationMatch: 0 },
          resumable: false,
        });
      await this.finish(task);
    } catch (err) {
      const code = (err as { code?: number; statusCode?: number }).code ??
        (err as { statusCode?: number }).statusCode;
      if (code === 412) {
        // A previous attempt uploaded it but the response was lost. It is
        // already in the bucket; treat as success and remove the spool copy.
        await this.finish(task);
        return;
      }
      task.attempts++;
      const delayMs =
        task.attempts <= RETRY_DELAYS_MS.length
          ? RETRY_DELAYS_MS[task.attempts - 1]!
          : REPEAT_DELAY_MS;
      logger.warn(
        {
          meetingId: task.meetingId,
          objectName: task.objectName,
          attempts: task.attempts,
          retryInMs: delayMs,
          err: err instanceof Error ? err.message : String(err),
        },
        'audio upload failed; will retry',
      );
      task.timer = setTimeout(() => void this.attempt(task), delayMs);
      task.timer.unref?.();
    }
  }

  private async finish(task: PendingUpload): Promise<void> {
    if (task.timer) clearTimeout(task.timer);
    try {
      await fs.unlink(task.localPath);
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code !== 'ENOENT') {
        logger.warn(
          { localPath: task.localPath, err: err instanceof Error ? err.message : String(err) },
          'could not delete uploaded spool file',
        );
      }
    }
    this.pending.delete(task.localPath);
    const set = this.pendingByMeeting.get(task.meetingId);
    set?.delete(task.localPath);
    if (set && set.size === 0) {
      this.pendingByMeeting.delete(task.meetingId);
      const list = this.waiters.get(task.meetingId) ?? [];
      this.waiters.delete(task.meetingId);
      for (const resolve of list) resolve();
    }
  }

  private hasPending(meetingId: string): boolean {
    return (this.pendingByMeeting.get(meetingId)?.size ?? 0) > 0;
  }

  /** Resolve once no spool files remain for this meeting, or on timeout. */
  async waitForMeeting(meetingId: string, timeoutMs: number): Promise<boolean> {
    if (!this.hasPending(meetingId)) return true;
    return new Promise<boolean>((resolve) => {
      let settled = false;
      const done = (ok: boolean) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        resolve(ok);
      };
      const timer = setTimeout(() => done(false), timeoutMs);
      timer.unref?.();
      const list = this.waiters.get(meetingId) ?? [];
      list.push(() => done(true));
      this.waiters.set(meetingId, list);
    });
  }

  /** Resolve when every pending upload has finished, or on timeout. */
  async waitForAll(timeoutMs: number): Promise<boolean> {
    const deadline = Date.now() + timeoutMs;
    while (this.pending.size > 0) {
      if (Date.now() >= deadline) return false;
      await new Promise((resolve) => setTimeout(resolve, Math.min(100, Math.max(1, deadline - Date.now()))));
    }
    return true;
  }

  private async walkSpool(dir: string): Promise<string[]> {
    const out: string[] = [];
    let entries;
    try {
      entries = await fs.readdir(dir, { withFileTypes: true });
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code === 'ENOENT') return out;
      throw err;
    }
    for (const entry of entries) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) out.push(...(await this.walkSpool(full)));
      else if (entry.isFile()) out.push(full);
    }
    return out;
  }
}
