import { mkdirSync, renameSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import logger from '../logger.js';
import type { AudioUploader } from '../audioUploader.js';
import type { STTProvider, SttResult } from './types.js';

export const RECORD_NAME_PATTERN = /^[A-Za-z0-9_-]{1,128}$/;

const SAMPLE_RATE = 16000;
const BYTES_PER_SECOND = SAMPLE_RATE * 2;
const PIECE_MAX_MS = 60_000;
const GAP_MS = 2_000;
const LAG_PAD_MS = 200;

export interface RecordingOptions {
  meetingId: string;
  tag: string;
  spoolDir: string;
  uploader: AudioUploader;
}

interface OpenPiece {
  startMs: number;
  chunks: Buffer[];
  writtenBytes: number;
}

function wavHeader(dataBytes: number, sampleRate = SAMPLE_RATE): Buffer {
  const header = Buffer.alloc(44);
  header.write('RIFF', 0, 'ascii');
  header.writeUInt32LE(36 + dataBytes, 4);
  header.write('WAVE', 8, 'ascii');
  header.write('fmt ', 12, 'ascii');
  header.writeUInt32LE(16, 16); // PCM fmt chunk size
  header.writeUInt16LE(1, 20); // PCM
  header.writeUInt16LE(1, 22); // mono
  header.writeUInt32LE(sampleRate, 24);
  header.writeUInt32LE(sampleRate * 2, 28); // byte rate
  header.writeUInt16LE(2, 32); // block align
  header.writeUInt16LE(16, 34); // bits per sample
  header.write('data', 36, 'ascii');
  header.writeUInt32LE(dataBytes, 40);
  return header;
}

/**
 * Records one speaker's PCM16 audio into <=60 s WAV pieces on local disk and
 * hands each piece to the uploader. No STT socket is opened in record mode.
 */
export class RecordingProvider implements STTProvider {
  onResult?: (result: SttResult) => void;
  onError?: (err: Error) => void;
  onOpen?: () => void;
  onEndOfStreamDone?: () => void;

  private readonly valid: boolean;
  private current: OpenPiece | null = null;
  private lastAudioAt: number | null = null;
  private closeTimer: NodeJS.Timeout | null = null;
  private nextStartMs: number | null = null;
  private closed = false;

  constructor(private readonly options: RecordingOptions) {
    this.valid =
      RECORD_NAME_PATTERN.test(options.meetingId) && RECORD_NAME_PATTERN.test(options.tag);
    if (!this.valid) {
      const msg = `invalid record-mode meeting id or speaker tag: ${options.meetingId}/${options.tag}`;
      logger.error({ meetingId: options.meetingId, tag: options.tag }, msg);
      this.onError?.(new Error(msg));
    }
  }

  connect(): Promise<void> {
    this.onOpen?.();
    return Promise.resolve();
  }

  sendAudio(pcm16: Uint8Array): void {
    if (!this.valid || this.closed || pcm16.byteLength === 0) return;
    const now = Date.now();
    const audio = Buffer.from(pcm16);

    if (this.current && this.lastAudioAt !== null && now - this.lastAudioAt >= GAP_MS) {
      this.closeCurrentPiece(null);
    }
    if (!this.current) {
      const continuation = this.nextStartMs;
      this.nextStartMs = null;
      const startMs =
        continuation !== null && now - continuation <= GAP_MS ? continuation : now;
      this.current = { startMs, chunks: [], writtenBytes: 0 };
    }

    const piece = this.current;
    const writtenMs = (piece.writtenBytes * 1000) / BYTES_PER_SECOND;
    const behindMs = now - (piece.startMs + writtenMs);
    if (behindMs > LAG_PAD_MS) {
      // Keep timestamps true if a chunk arrived late or after a short stall.
      const padSamples = Math.floor((behindMs * SAMPLE_RATE) / 1000);
      const padBytes = padSamples * 2;
      if (padBytes > 0) {
        piece.chunks.push(Buffer.alloc(padBytes));
        piece.writtenBytes += padBytes;
      }
    }

    piece.chunks.push(audio);
    piece.writtenBytes += audio.byteLength;
    this.lastAudioAt = now;
    this.armCloseTimer();

    if ((piece.writtenBytes * 1000) / BYTES_PER_SECOND >= PIECE_MAX_MS) {
      this.nextStartMs = piece.startMs + PIECE_MAX_MS;
      this.closeCurrentPiece(this.nextStartMs);
    }
  }

  sendEndOfStream(): void {
    this.clearTimer();
    this.nextStartMs = null;
    this.closeCurrentPiece(null);
    this.onEndOfStreamDone?.();
  }

  close(): Promise<void> {
    if (this.closed) return Promise.resolve();
    this.closed = true;
    this.clearTimer();
    this.nextStartMs = null;
    this.closeCurrentPiece(null);
    return Promise.resolve();
  }

  private armCloseTimer(): void {
    this.clearTimer();
    this.closeTimer = setTimeout(() => {
      this.closeTimer = null;
      this.nextStartMs = null;
      this.closeCurrentPiece(null);
    }, GAP_MS);
    this.closeTimer.unref?.();
  }

  private clearTimer(): void {
    if (this.closeTimer) {
      clearTimeout(this.closeTimer);
      this.closeTimer = null;
    }
  }

  private closeCurrentPiece(nextStartMs: number | null): void {
    const piece = this.current;
    this.current = null;
    if (!piece) return;
    this.clearTimer();

    const data = Buffer.concat(piece.chunks);
    const dir = path.join(this.options.spoolDir, this.options.meetingId, this.options.tag);
    const finalPath = path.join(dir, `${piece.startMs}.wav`);
    const tmpPath = `${finalPath}.tmp`;
    try {
      mkdirSync(dir, { recursive: true });
      writeFileSync(tmpPath, Buffer.concat([wavHeader(data.byteLength), data]));
      renameSync(tmpPath, finalPath);
    } catch (err) {
      logger.error(
        {
          meetingId: this.options.meetingId,
          tag: this.options.tag,
          startMs: piece.startMs,
          err: err instanceof Error ? err.message : String(err),
        },
        'recorder: could not write audio piece',
      );
      return;
    }
    const relative = path
      .relative(this.options.spoolDir, finalPath)
      .split(path.sep)
      .join('/');
    this.options.uploader.enqueue(finalPath, this.options.meetingId, `meetings/${relative}`);
    if (nextStartMs !== null) this.nextStartMs = nextStartMs;
  }
}
