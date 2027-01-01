import { describe, expect, it, vi } from 'vitest';
import {
  RECORD_RECONNECT_SETTLE_MS,
  RECORD_UPLOAD_WAIT_MS,
  triggerRecordedMeeting,
} from '../src/recordLifecycle.js';

describe('triggerRecordedMeeting', () => {
  it('waits for uploads and the settle window before starting the job', async () => {
    const waitForUploads = vi.fn(async () => true);
    const startTranscription = vi.fn(async () => true);
    const sleep = vi.fn(async () => {});

    const started = await triggerRecordedMeeting({
      meetingId: 'meeting-1',
      waitForUploads,
      startTranscription,
      isSessionOpen: () => false,
      sleep,
    });

    expect(started).toBe(true);
    expect(waitForUploads).toHaveBeenCalledWith('meeting-1', RECORD_UPLOAD_WAIT_MS);
    expect(sleep).toHaveBeenCalledWith(RECORD_RECONNECT_SETTLE_MS);
    expect(startTranscription).toHaveBeenCalledWith('meeting-1');
  });

  it('skips the job when a session with the same id reconnected', async () => {
    const startTranscription = vi.fn(async () => true);
    let open = false;
    const sleep = vi.fn(async () => {
      open = true;
    });

    const started = await triggerRecordedMeeting({
      meetingId: 'meeting-1',
      waitForUploads: async () => true,
      startTranscription,
      isSessionOpen: (id) => open && id === 'meeting-1',
      sleep,
    });

    expect(started).toBe(false);
    expect(startTranscription).not.toHaveBeenCalled();
  });

  it('still checks the session and triggers after an upload timeout', async () => {
    const startTranscription = vi.fn(async () => true);
    const sleep = vi.fn(async () => {});

    const started = await triggerRecordedMeeting({
      meetingId: 'meeting-1',
      waitForUploads: async () => false,
      startTranscription,
      isSessionOpen: () => false,
      uploadWaitMs: 5,
      reconnectSettleMs: 10,
      sleep,
    });

    expect(started).toBe(true);
    expect(sleep).toHaveBeenCalledWith(10);
    expect(startTranscription).toHaveBeenCalledWith('meeting-1');
  });

  it('returns false when starting the job fails', async () => {
    const started = await triggerRecordedMeeting({
      meetingId: 'meeting-1',
      waitForUploads: async () => true,
      startTranscription: async () => {
        throw new Error('boom');
      },
      isSessionOpen: () => false,
      sleep: async () => {},
    });

    expect(started).toBe(false);
  });
});
