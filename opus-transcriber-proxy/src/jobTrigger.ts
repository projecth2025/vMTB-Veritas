import { GoogleAuth, type AuthClient } from 'google-auth-library';
import logger from './logger.js';

const MAX_ATTEMPTS = 5;

function delay(ms: number): Promise<void> {
  return new Promise((resolve) => {
    const t = setTimeout(resolve, ms);
    t.unref?.();
  });
}

export class JobTrigger {
  private auth: GoogleAuth;

  constructor(private readonly transcribeJob: string) {
    this.auth = new GoogleAuth({
      scopes: ['https://www.googleapis.com/auth/cloud-platform'],
    });
  }

  async startTranscription(meetingId: string): Promise<boolean> {
    const url = `https://run.googleapis.com/v2/${this.transcribeJob}:run`;
    const body = JSON.stringify({
      overrides: {
        containerOverrides: [{ env: [{ name: 'MEETING_ID', value: meetingId }] }],
      },
    });

    let lastError: unknown;
    for (let attempt = 1; attempt <= MAX_ATTEMPTS; attempt++) {
      try {
        const client: AuthClient = await this.auth.getClient();
        const token = await client.getAccessToken();
        if (!token.token) throw new Error('could not obtain access token');
        const response = await fetch(url, {
          method: 'POST',
          headers: {
            Authorization: `Bearer ${token.token}`,
            'Content-Type': 'application/json',
          },
          body,
        });
        if (response.ok) {
          logger.info({ meetingId, attempt }, 'job: transcription job triggered');
          return true;
        }
        const text = await response.text().catch(() => '');
        lastError = new Error(`HTTP ${response.status}: ${text.slice(0, 500)}`);
      } catch (err) {
        lastError = err;
      }
      logger.error(
        {
          meetingId,
          attempt,
          err: lastError instanceof Error ? lastError.message : String(lastError),
        },
        'job: failed to trigger transcription job',
      );
      if (attempt < MAX_ATTEMPTS) {
        await delay(Math.min(1000 * 2 ** (attempt - 1), 15_000));
      }
    }
    throw lastError instanceof Error ? lastError : new Error(String(lastError));
  }
}
