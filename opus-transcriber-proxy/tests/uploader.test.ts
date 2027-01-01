import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import type { Storage } from '@google-cloud/storage';
import { AudioUploader } from '../src/audioUploader.js';

const dirs: string[] = [];

afterEach(() => {
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

describe('AudioUploader startup recovery', () => {
  it('returns spooled meeting ids, uploads their pieces and removes local files', async () => {
    const spoolDir = mkdtempSync(path.join(tmpdir(), 'vmtb-uploader-'));
    dirs.push(spoolDir);
    const meetingDir = path.join(spoolDir, 'meeting-a', 'tag-1');
    mkdirSync(meetingDir, { recursive: true });
    const piece = path.join(meetingDir, '1000.wav');
    writeFileSync(piece, Buffer.from('wav'));

    const uploads: Array<{ localPath: string; destination?: string }> = [];
    const storage = {
      bucket: () => ({
        upload: async (localPath: string, options: { destination?: string }) => {
          uploads.push({ localPath, destination: options.destination });
        },
      }),
    } as unknown as Storage;

    const uploader = new AudioUploader('vmtb-meeting-audio', spoolDir, storage);
    const meetings = await uploader.start();
    expect(meetings).toEqual(['meeting-a']);
    expect(await uploader.waitForMeeting('meeting-a', 1000)).toBe(true);
    expect(uploads).toEqual([
      {
        localPath: piece,
        destination: 'meetings/meeting-a/tag-1/1000.wav',
      },
    ]);
    expect(existsSync(piece)).toBe(false);
  });

  it('ignores spool files that are not under a valid meeting directory', async () => {
    const spoolDir = mkdtempSync(path.join(tmpdir(), 'vmtb-uploader-'));
    dirs.push(spoolDir);
    mkdirSync(path.join(spoolDir, 'bad name'), { recursive: true });
    writeFileSync(path.join(spoolDir, 'bad name', '1000.wav'), Buffer.from('wav'));

    const uploads: unknown[] = [];
    const storage = {
      bucket: () => ({
        upload: async (...args: unknown[]) => {
          uploads.push(args);
        },
      }),
    } as unknown as Storage;

    const uploader = new AudioUploader('vmtb-meeting-audio', spoolDir, storage);
    expect(await uploader.start()).toEqual([]);
    expect(uploads).toEqual([]);
  });
});
