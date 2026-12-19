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
  writeSharedFramebuffer,
} from 'ra8-rpc-client';
import { beforeEach, describe, expect, it } from 'vitest';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { WasmSessionService } from '../../../src/app/core/wasm/wasm-session.service';
import { WASM_WORKER_FACTORY } from '../../../src/app/core/wasm/wasm-worker-factory';

function makeMockWorker(): WasmWorkerLike {
  let mode: 'sab' | 'postMessage' = 'postMessage';
  let fbSab: SharedArrayBuffer | null = null;
  const worker: WasmWorkerLike = {
    onmessage: null,
    onerror: null,
    postMessage(raw: unknown) {
      const msg = raw as Record<string, unknown>;
      if (msg['type'] === 'init') {
        mode = msg['mode'] === 'sab' ? 'sab' : 'postMessage';
        fbSab = (msg['fbSab'] as SharedArrayBuffer | undefined) ?? null;
        queueMicrotask(() => worker.onmessage?.({ data: { type: 'ready', abiVersion: 1, mode } }));
        return;
      }
      if (msg['type'] === 'rpc-frame') {
        const { frames } = splitFrames(new Uint8Array(msg['data'] as ArrayBuffer));
        for (const f of frames) {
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
      if (msg['type'] === 'refresh-fb') {
        const rgba = new Uint8Array(16).fill(0x7f);
        if (fbSab) {
          writeSharedFramebuffer(fbSab, 2, 2, rgba, 1);
          worker.onmessage?.({ data: { type: 'fb-sab-notify', generation: 1, width: 2, height: 2 } });
        } else {
          worker.onmessage?.({
            data: {
              type: 'fb-frame', width: 2, height: 2, generation: 1,
              dirtyX: 0, dirtyY: 0, dirtyW: 2, dirtyH: 2, rgba: rgba.buffer,
            },
          });
        }
      }
    },
    terminate() {
      return;
    },
  };
  return worker;
}

describe('WasmSessionService', () => {
  beforeEach(() => {
    TestBed.configureTestingModule({
      providers: [{ provide: WASM_WORKER_FACTORY, useValue: makeMockWorker }],
    });
  });

  it('connects in postMessage fallback mode and streams RGBA8888 frames', async () => {
    const rpc = TestBed.inject(RpcConnectionStore);
    const wasm = TestBed.inject(WasmSessionService);
    const frames: number[] = [];
    const sub = wasm.wasmFrame$.subscribe((f) => frames.push(f.generation));

    const ok = await wasm.connectWasm({ forceFallback: true });
    expect(ok).toBe(true);
    expect(rpc.isWasmMode()).toBe(true);
    expect(wasm.transportMode()).toBe('postMessage');
    expect(wasm.modeBadge()).toBe('WASM · MSG');

    wasm.refreshFramebuffer();
    expect(frames).toEqual([1]);
    sub.unsubscribe();
    rpc.disconnect(true);
    expect(wasm.active()).toBe(false);
  });

  it('connects in SharedArrayBuffer mode when crossOriginIsolated is true', async () => {
    const orig = Object.getOwnPropertyDescriptor(globalThis, 'crossOriginIsolated');
    Object.defineProperty(globalThis, 'crossOriginIsolated', { configurable: true, value: true });
    try {
      const rpc = TestBed.inject(RpcConnectionStore);
      const wasm = TestBed.inject(WasmSessionService);
      const frames: number[] = [];
      const sub = wasm.wasmFrame$.subscribe((f) => frames.push(f.generation));

      const ok = await wasm.connectWasm({ forceFallback: false });
      expect(ok).toBe(true);
      expect(wasm.transportMode()).toBe('sab');
      expect(wasm.modeBadge()).toBe('WASM · SAB');
      expect(wasm.activeTransport?.fbSab).toBeInstanceOf(SharedArrayBuffer);
      expect(wasm.activeTransport?.audioSab).toBeInstanceOf(SharedArrayBuffer);

      wasm.refreshFramebuffer();
      expect(frames).toEqual([1]);
      sub.unsubscribe();
      rpc.disconnect(true);
    } finally {
      if (orig) Object.defineProperty(globalThis, 'crossOriginIsolated', orig);
      else delete (globalThis as Record<string, unknown>)['crossOriginIsolated'];
    }
  });
});
