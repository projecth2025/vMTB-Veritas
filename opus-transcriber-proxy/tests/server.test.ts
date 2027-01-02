import http from 'node:http';
import type { AddressInfo } from 'node:net';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createServer } from '../src/server.js';
import type { Config } from '../src/config.js';

function baseConfig(overrides: Partial<Config> = {}): Config {
  return {
    host: '127.0.0.1',
    port: 0,
    logLevel: 'silent',
    provider: 'dummy',
    sttWsUrl: '',
    sttSampleRate: 16000,
    sttChunkMs: 60,
    sttUseIdToken: false,
    sttDrainTimeoutMs: 1000,
    sttWarmIntervalMs: 0,
    audioBucket: '',
    audioSpoolDir: '',
    transcribeJob: '',
    persistence: 'none',
    supabaseUrl: '',
    supabaseServiceRoleKey: '',
    gcpProjectId: null,
    pubsubTopic: null,
    pubsubEmulatorHost: null,
    maxSessionIdLength: 128,
    jvbAuthSecret: '',
    ...overrides,
  };
}

function upgradeStatus(port: number, path: string): Promise<number> {
  return new Promise((resolve, reject) => {
    const req = http.request({
      host: '127.0.0.1',
      port,
      path,
      headers: {
        Connection: 'Upgrade',
        Upgrade: 'websocket',
        'Sec-WebSocket-Version': '13',
        'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
      },
    });
    req.on('response', (res) => {
      res.resume();
      resolve(res.statusCode ?? 0);
    });
    req.on('upgrade', (_res, socket) => {
      socket.destroy();
      resolve(101);
    });
    req.on('error', reject);
    req.end();
  });
}

describe('createServer record provider guard', () => {
  let closeServer: (() => Promise<void>) | null = null;

  afterEach(async () => {
    await closeServer?.();
    closeServer = null;
  });

  it('rejects provider=record when the relay is not running in record mode', async () => {
    const { server, close } = createServer(baseConfig(), { onSessionClosed: vi.fn() });
    closeServer = close;
    await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
    const { port } = server.address() as AddressInfo;

    const status = await upgradeStatus(port, '/transcribe?sessionId=meeting-1&provider=record');

    expect(status).toBe(400);
  });

  it('rejects a record session id that is not path safe', async () => {
    const { server, close } = createServer(baseConfig({ provider: 'record' }), {
      onSessionClosed: vi.fn(),
    });
    closeServer = close;
    await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
    const { port } = server.address() as AddressInfo;

    const status = await upgradeStatus(port, '/transcribe?sessionId=has.dot');

    expect(status).toBe(400);
  });
});
