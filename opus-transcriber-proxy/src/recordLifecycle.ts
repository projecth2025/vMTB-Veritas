import logger from './logger.js';

export const RECORD_UPLOAD_WAIT_MS = 10 * 60_000;
export const RECORD_RECONNECT_SETTLE_MS = 60_000;

export interface RecordedMeetingTriggerOptions {
  meetingId: string;
  waitForUploads: (meetingId: string, timeoutMs: number) => Promise<boolean>;
  startTranscription: (meetingId: string) => Promise<unknown>;
  isSessionOpen: (meetingId: string) => boolean;
  uploadWaitMs?: number;
  reconnectSettleMs?: number;
  sleep?: (ms: number) => Promise<void>;
}

function delay(ms: number): Promise<void> {
  return new Promise((resolve) => {
    const timer = setTimeout(resolve, ms);
    timer.unref?.();
  });
}

/**
 * Wait for a recorded meeting's uploads to finish, then trigger the batch job.
 *
 * The settle window handles a JVB reconnect with the same meeting id: if a
 * session is open again by the end of it, the meeting is still going and the
 * job will be triggered by the later close instead.
 */
export async function triggerRecordedMeeting(
  options: RecordedMeetingTriggerOptions,
): Promise<boolean> {
  const uploadsDone = await options.waitForUploads(
    options.meetingId,
    options.uploadWaitMs ?? RECORD_UPLOAD_WAIT_MS,
  );
  if (!uploadsDone) {
    logger.warn(
      { meetingId: options.meetingId },
      'record: audio uploads did not finish before timeout; triggering job anyway',
    );
  }
  await (options.sleep ?? delay)(options.reconnectSettleMs ?? RECORD_RECONNECT_SETTLE_MS);
  if (options.isSessionOpen(options.meetingId)) {
    logger.info(
      { meetingId: options.meetingId },
      'record: session reconnected during settle window; skipping job trigger',
    );
    return false;
  }
  try {
    await options.startTranscription(options.meetingId);
    return true;
  } catch (err) {
    logger.error(
      { meetingId: options.meetingId, err: err instanceof Error ? err.message : String(err) },
      'record: failed to trigger transcription job',
    );
    return false;
  }
}
