import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { RecordingProvider } from '../src/stt/recorder.js';
import type { AudioUploader } from '../src/audioUploader.js';

const T0 = 1_700_000_000_000;

function makeProvider() {
  const spoolDir = mkdtempSync(path.join(tmpdir(), 'vmtb-recorder-'));
  const enqueue = vi.fn();
  const uploader = { enqueue } as unknown as AudioUploader;
  const provider = new RecordingProvider({
    meetingId: 'meeting-1',
    tag: 'speaker-a',
    spoolDir,
    uploader,
  });
  const files = () => {
    const dir = path.join(spoolDir, 'meeting-1', 'speaker-a');
    return existsSync(dir) ? readdirSync(dir).sort() : [];
  };
  return { provider, spoolDir, enqueue, files };
}

function wavData(file: string): Buffer {
  return readFileSync(file).subarray(44);
}

describe('RecordingProvider', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.setSystemTime(T0);
  });

  afterEach(() => {
    vi.useRealTimers();
  });

  it('starts a new piece after a 2 second gap and closes the piece on idle', () => {
    const { provider, spoolDir, files, enqueue } = makeProvider();
    void provider.connect();
    provider.sendAudio(new Uint8Array(3200));

    vi.advanceTimersByTime(1999);
    expect(files()).toEqual([]);
    vi.advanceTimersByTime(1);
    expect(files()).toEqual([`${T0}.wav`]);

    vi.setSystemTime(T0 + 5000);
    provider.sendAudio(new Uint8Array(3200));
    provider.sendEndOfStream();
    expect(files()).toEqual([`${T0}.wav`, `${T0 + 5000}.wav`]);
    expect(enqueue).toHaveBeenCalledTimes(2);
    rmSync(spoolDir, { recursive: true, force: true });
  });

  it('closes at 60 seconds and continues exactly from start_ms + 60000', () => {
    const { provider, spoolDir, files, enqueue } = makeProvider();
    void provider.connect();
    const sixtySeconds = new Uint8Array(16000 * 2 * 60);
    provider.sendAudio(sixtySeconds);
    expect(files()).toEqual([`${T0}.wav`]);

    provider.sendAudio(new Uint8Array(3200));
    provider.sendEndOfStream();
    expect(files()).toEqual([`${T0}.wav`, `${T0 + 60_000}.wav`]);
    expect(enqueue).toHaveBeenCalledTimes(2);
    expect(wavData(path.join(spoolDir, 'meeting-1', 'speaker-a', `${T0}.wav`)).length).toBe(
      sixtySeconds.byteLength,
    );
    rmSync(spoolDir, { recursive: true, force: true });
  });

  it('pads silence when audio falls more than 200 ms behind the clock', () => {
    const { provider, spoolDir, files } = makeProvider();
    void provider.connect();
    provider.sendAudio(new Uint8Array(1600)); // 50 ms
    vi.advanceTimersByTime(500);
    provider.sendAudio(new Uint8Array(1600)); // another 50 ms
    provider.sendEndOfStream();

    expect(files()).toEqual([`${T0}.wav`]);
    const data = wavData(path.join(spoolDir, 'meeting-1', 'speaker-a', `${T0}.wav`));
    // 50 ms audio + 450 ms pad + 50 ms audio = 550 ms = 17,600 bytes.
    expect(data.length).toBe(17_600);
    rmSync(spoolDir, { recursive: true, force: true });
  });

  it('end of stream closes the open piece and calls onEndOfStreamDone', () => {
    const { provider, spoolDir, files } = makeProvider();
    let done = 0;
    provider.onEndOfStreamDone = () => {
      done++;
    };
    void provider.connect();
    provider.sendAudio(new Uint8Array(3200));
    expect(files()).toEqual([]);
    provider.sendEndOfStream();
    expect(done).toBe(1);
    expect(files()).toEqual([`${T0}.wav`]);
    rmSync(spoolDir, { recursive: true, force: true });
  });
});
