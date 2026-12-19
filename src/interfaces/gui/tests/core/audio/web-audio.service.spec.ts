import { TestBed } from '@angular/core/testing';
import {
  DEFAULT_CLIENT_CAPS,
  Kind,
  Method,
  type WasmWorkerLike,
  decodeRequest,
  encodeFrame,
  encodeHello,
  encodeResponse,
  splitFrames,
} from 'ra8-rpc-client';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import {
  AUDIO_CONTEXT_FACTORY,
  type AudioContextLike,
  WebAudioService,
} from '../../../src/app/core/audio/web-audio.service';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { WasmSessionService } from '../../../src/app/core/wasm/wasm-session.service';
import { WASM_WORKER_FACTORY } from '../../../src/app/core/wasm/wasm-worker-factory';

function makeMockAudioContext(posted: unknown[]): AudioContextLike {
  let portHandler: ((ev: { data: unknown }) => void) | null = null;
  return {
    sampleRate: 48000,
    state: 'running',
    destination: {},
    audioWorklet: { addModule: vi.fn(async () => undefined) },
    resume: vi.fn(async () => undefined),
    close: vi.fn(async () => undefined),
    createWorkletNode: () => ({
      port: {
        get onmessage() { return portHandler; },
        set onmessage(fn) { portHandler = fn; },
        postMessage(msg: unknown) {
          posted.push(msg);
          if ((msg as Record<string, unknown>)['type'] === 'gain') {
            portHandler?.({ data: { type: 'stats', bufferedSamples: 512, underruns: 0 } });
          }
        },
      },
      connect: vi.fn(),
      disconnect: vi.fn(),
    }),
  };
}

function makeMockWorker(): WasmWorkerLike {
  const worker: WasmWorkerLike = {
    onmessage: null,
    onerror: null,
    postMessage(raw: unknown) {
      const msg = raw as Record<string, unknown>;
      if (msg['type'] === 'init') {
        queueMicrotask(() => worker.onmessage?.({ data: { type: 'ready', abiVersion: 1, mode: msg['mode'] } }));
      } else if (msg['type'] === 'rpc-frame') {
        for (const f of splitFrames(new Uint8Array(msg['data'] as ArrayBuffer)).frames) {
          if (f.kind === Kind.Hello) {
            const out = encodeFrame(Kind.Hello, encodeHello(DEFAULT_CLIENT_CAPS));
            queueMicrotask(() => worker.onmessage?.({ data: { type: 'rpc-bytes', data: out.buffer } }));
          } else if (f.kind === Kind.Request) {
            const req = decodeRequest(f.payload);
            const payload = req.method === Method.SessionStatus
              ? new Uint8Array([0, 0, 0, 0, 0])
              : new Uint8Array([1]);
            const out = encodeFrame(Kind.Response, encodeResponse(req.id, true, payload));
            queueMicrotask(() => worker.onmessage?.({ data: { type: 'rpc-bytes', data: out.buffer } }));
          }
        }
      }
    },
    terminate() {
      return;
    },
  };
  return worker;
}

describe('WebAudioService', () => {
  let posted: unknown[];

  beforeEach(() => {
    posted = [];
    TestBed.configureTestingModule({
      providers: [
        { provide: AUDIO_CONTEXT_FACTORY, useValue: () => makeMockAudioContext(posted) },
        { provide: WASM_WORKER_FACTORY, useValue: makeMockWorker },
      ],
    });
  });

  it('attaches SharedArrayBuffer audio ring directly to AudioWorklet in WASM SAB mode', async () => {
    const orig = Object.getOwnPropertyDescriptor(globalThis, 'crossOriginIsolated');
    Object.defineProperty(globalThis, 'crossOriginIsolated', { configurable: true, value: true });
    try {
      const wasm = TestBed.inject(WasmSessionService);
      const audio = TestBed.inject(WebAudioService);
      await wasm.connectWasm({ forceFallback: false });

      const started = await audio.start();
      expect(started).toBe(true);
      expect(audio.sourceMode()).toBe('wasm-sab');
      expect(audio.sourceBadge()).toBe('WASM SAB');
      expect(posted.some((m) => (m as Record<string, unknown>)['type'] === 'init-sab')).toBe(true);
      expect(audio.bufferedSamples()).toBe(512);

      audio.setVolume(0.5);
      audio.setMuted(true);
      expect(audio.volume()).toBe(0.5);
      expect(audio.muted()).toBe(true);
      await audio.stop();
      expect(audio.enabled()).toBe(false);
    } finally {
      if (orig) Object.defineProperty(globalThis, 'crossOriginIsolated', orig);
      else delete (globalThis as Record<string, unknown>)['crossOriginIsolated'];
    }
  });

  it('forwards PCM chunks in WASM postMessage fallback mode', async () => {
    const wasm = TestBed.inject(WasmSessionService);
    const audio = TestBed.inject(WebAudioService);
    await wasm.connectWasm({ forceFallback: true });

    expect(await audio.start()).toBe(true);
    expect(audio.sourceMode()).toBe('wasm-msg');

    wasm.wasmAudio$.next({
      sampleRate: 48000,
      channels: 2,
      droppedSamples: 3,
      samples: new Int16Array([1200, -1200]),
    });
    expect(audio.droppedSamples()).toBe(3);
    expect(posted.some((m) => (m as Record<string, unknown>)['type'] === 'pcm')).toBe(true);
    await audio.stop();
  });

  it('polls lab_audio_poll (0x01AE) when connected to a WebSocket RPC backend', async () => {
    const rpc = TestBed.inject(RpcConnectionStore);
    const audio = TestBed.inject(WebAudioService);

    const pollMock = vi.fn(async () => ({
      sampleRate: 48000,
      channels: 2,
      bitsPerSample: 16,
      nextSeq: 8n,
      droppedSamples: 1n,
      pcmLe16: new Uint8Array([0x10, 0x00, 0xf0, 0xff]),
    }));
    vi.spyOn(rpc, 'activeClient', 'get').mockReturnValue({ labAudioPoll: pollMock } as never);
    rpc.connectionState.set('connected');

    expect(await audio.start()).toBe(true);
    expect(audio.sourceMode()).toBe('rpc-poll');
    await Promise.resolve();
    await Promise.resolve();
    expect(pollMock).toHaveBeenCalledWith({ sinceSeq: 0n, maxSamples: 4096 });
    expect(posted.some((m) => (m as Record<string, unknown>)['type'] === 'pcm')).toBe(true);
    await audio.stop();
  });
});
