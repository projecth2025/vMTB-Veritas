import { SelfHostedSTTProvider } from './selfHosted.js';
import { DummySTTProvider } from './dummy.js';
import { RecordingProvider } from './recorder.js';
import type { STTProvider } from './types.js';
import type { Config } from '../config.js';
import type { AudioUploader } from '../audioUploader.js';

export type ProviderName = Config['provider'];

export interface ProviderOptions {
  sttWsUrl: string;
  sttUseIdToken?: boolean;
  meetingId?: string;
  tag?: string;
  audioSpoolDir?: string;
  audioUploader?: AudioUploader;
}

export function createSTTProvider(name: ProviderName, options: ProviderOptions): STTProvider {
  switch (name) {
    case 'dummy':
      return new DummySTTProvider();
    case 'self-hosted':
      return new SelfHostedSTTProvider({
        url: options.sttWsUrl,
        useIdToken: options.sttUseIdToken,
      });
    case 'record':
      return new RecordingProvider({
        meetingId: options.meetingId ?? '',
        tag: options.tag ?? '',
        spoolDir: options.audioSpoolDir ?? '/var/lib/vmtb-relay/spool',
        uploader: options.audioUploader!,
      });
    default:
      throw new Error(`Unknown STT provider: ${name}`);
  }
}
