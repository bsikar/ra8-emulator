/**
 * Local Web Worker WASM transport implementing RpcWebSocket so RA8RpcClient
 * reuses the exact same binary envelope.ts and wire/ codecs with zero backend.
 */

import type {
  MainToWasmWorkerMessage,
  WasmAudioChunk,
  WasmFramebufferUpdate,
  WasmTransportMode,
  WasmWorkerLike,
  WasmWorkerToMainMessage,
} from "./wasm-protocol.js";
import {
  DEFAULT_AUDIO_RING_SAMPLES,
  DEFAULT_FB_MAX_BYTES,
  canUseSharedArrayBuffer,
  createSharedAudioRing,
  createSharedFramebuffer,
  readSharedFramebuffer,
} from "./wasm-sab.js";
import type { RpcCloseEvent, RpcMessageEvent, RpcWebSocket } from "./ws-transport.js";

export const DEFAULT_WASM_URL = "wasm/ra8_emulator.wasm";
export const WASM_LOCAL_RPC_URL = "wasm://local";

export interface WasmWorkerTransportOptions {
  wasmUrl?: string;
  wasmBytes?: Uint8Array;
  forceFallback?: boolean;
  fbMaxBytes?: number;
  audioRingSamples?: number;
  createWorker: () => WasmWorkerLike;
  onFramebuffer?: (frame: WasmFramebufferUpdate) => void;
  onAudioChunk?: (chunk: WasmAudioChunk) => void;
}

/**
 * Browser Web Worker transport running `ra8_emulator.wasm` with SharedArrayBuffer
 * (when cross-origin isolated) and automatic postMessage fallback.
 */
export class WasmWorkerTransport implements RpcWebSocket {
  public readyState = 0;
  public binaryType: "blob" | "arraybuffer" = "arraybuffer";
  public onopen: ((ev: unknown) => void) | null = null;
  public onmessage: ((ev: RpcMessageEvent) => void) | null = null;
  public onclose: ((ev: RpcCloseEvent) => void) | null = null;
  public onerror: ((ev: unknown) => void) | null = null;

  public readonly mode: WasmTransportMode;
  public readonly fbSab: SharedArrayBuffer | null;
  public readonly audioSab: SharedArrayBuffer | null;

  private worker: WasmWorkerLike | null = null;
  private abiVersion = 0;
  private lastFbGeneration = 0;
  private latestFrame: WasmFramebufferUpdate | null = null;
  private readonly fbListeners = new Set<(frame: WasmFramebufferUpdate) => void>();
  private readonly audioListeners = new Set<(chunk: WasmAudioChunk) => void>();
  private readonly options: WasmWorkerTransportOptions;

  constructor(options: WasmWorkerTransportOptions) {
    this.options = options;
    if (options.onFramebuffer) this.fbListeners.add(options.onFramebuffer);
    if (options.onAudioChunk) this.audioListeners.add(options.onAudioChunk);

    const useSab = !options.forceFallback && canUseSharedArrayBuffer();
    this.mode = useSab ? "sab" : "postMessage";
    this.fbSab = useSab ? createSharedFramebuffer(options.fbMaxBytes ?? DEFAULT_FB_MAX_BYTES) : null;
    this.audioSab = useSab
      ? createSharedAudioRing(48000, 2, options.audioRingSamples ?? DEFAULT_AUDIO_RING_SAMPLES)
      : null;

    this.bootWorker();
  }

  public get wasmAbiVersion(): number {
    return this.abiVersion;
  }

  public get lastFramebuffer(): WasmFramebufferUpdate | null {
    return this.latestFrame;
  }

  public onFramebuffer(listener: (frame: WasmFramebufferUpdate) => void): () => void {
    this.fbListeners.add(listener);
    return () => this.fbListeners.delete(listener);
  }

  public onAudioChunk(listener: (chunk: WasmAudioChunk) => void): () => void {
    this.audioListeners.add(listener);
    return () => this.audioListeners.delete(listener);
  }

  /** Forward one encoded binary ra8_rpc frame to the WASM worker. */
  public send(data: Uint8Array): void {
    if (!this.worker || this.readyState !== 1) {
      throw new Error("WasmWorkerTransport is not open");
    }
    const copy = new Uint8Array(data.byteLength);
    copy.set(data);
    const msg: MainToWasmWorkerMessage = { type: "rpc-frame", data: copy.buffer };
    this.worker.postMessage(msg, [copy.buffer]);
  }

  /** Trigger a non-blocking CPU0 tick slice in the WASM worker. */
  public tick(budget = 50_000): void {
    if (!this.worker || this.readyState !== 1) return;
    const msg: MainToWasmWorkerMessage = { type: "tick", budget: budget >>> 0 };
    this.worker.postMessage(msg);
  }

  /** Drain queued asynchronous events from the WASM worker. */
  public pollEvents(): void {
    if (!this.worker || this.readyState !== 1) return;
    const msg: MainToWasmWorkerMessage = { type: "poll-events" };
    this.worker.postMessage(msg);
  }

  /** Request a fresh RGBA8888 framebuffer composite from the WASM worker. */
  public refreshFramebuffer(): void {
    if (!this.worker || this.readyState !== 1) return;
    const msg: MainToWasmWorkerMessage = { type: "refresh-fb" };
    this.worker.postMessage(msg);
  }

  /** Reset the WASM emulator runtime state. */
  public resetEmulator(): void {
    if (!this.worker || this.readyState !== 1) return;
    const msg: MainToWasmWorkerMessage = { type: "reset" };
    this.worker.postMessage(msg);
  }

  /** Pull the latest frame from the SharedArrayBuffer (in SAB mode) if updated. */
  public pullSharedFramebuffer(): WasmFramebufferUpdate | null {
    if (!this.fbSab) return null;
    const snap = readSharedFramebuffer(this.fbSab, this.lastFbGeneration);
    if (!snap) return null;
    this.lastFbGeneration = snap.generation;
    this.latestFrame = snap;
    return snap;
  }

  /** Terminate the worker and transition to closed state. */
  public close(code = 1000, reason = "WASM worker closed"): void {
    if (this.readyState === 3) return;
    this.readyState = 3;
    const w = this.worker;
    this.worker = null;
    if (w) {
      w.onmessage = null;
      w.onerror = null;
      try {
        w.terminate();
      } catch (err) {
        void err;
      }
    }
    this.onclose?.({ code, reason });
  }

  private bootWorker(): void {
    let worker: WasmWorkerLike;
    try {
      worker = this.options.createWorker();
    } catch (err) {
      this.failBoot(err instanceof Error ? err : new Error(String(err)));
      return;
    }
    this.worker = worker;
    worker.onmessage = (ev) => this.handleWorkerMessage(ev.data);
    worker.onerror = (ev) => {
      const msg = ev.message || (ev.error instanceof Error ? ev.error.message : "WASM worker error");
      this.failBoot(new Error(msg));
    };

    const transfer: Transferable[] = [];
    let wasmBytesBuf: ArrayBuffer | undefined;
    if (this.options.wasmBytes) {
      const copy = new Uint8Array(this.options.wasmBytes.byteLength);
      copy.set(this.options.wasmBytes);
      wasmBytesBuf = copy.buffer;
      transfer.push(copy.buffer);
    }
    const initMsg: MainToWasmWorkerMessage = {
      type: "init",
      wasmUrl: this.options.wasmUrl ?? DEFAULT_WASM_URL,
      wasmBytes: wasmBytesBuf,
      mode: this.mode,
      fbSab: this.fbSab ?? undefined,
      audioSab: this.audioSab ?? undefined,
    };
    worker.postMessage(initMsg, transfer);
  }

  private handleWorkerMessage(raw: unknown): void {
    if (!raw || typeof raw !== "object") return;
    const msg = raw as WasmWorkerToMainMessage;
    switch (msg.type) {
      case "ready":
        this.abiVersion = msg.abiVersion;
        if (this.readyState === 0) {
          this.readyState = 1;
          this.onopen?.(undefined);
        }
        break;
      case "rpc-bytes":
        if (this.readyState === 1) {
          this.onmessage?.({ data: msg.data });
        }
        break;
      case "fb-sab-notify": {
        const snap = this.pullSharedFramebuffer();
        if (snap) this.emitFramebuffer(snap);
        break;
      }
      case "fb-frame": {
        const frame: WasmFramebufferUpdate = {
          width: msg.width,
          height: msg.height,
          generation: msg.generation,
          dirtyX: msg.dirtyX,
          dirtyY: msg.dirtyY,
          dirtyW: msg.dirtyW,
          dirtyH: msg.dirtyH,
          rgba: new Uint8ClampedArray(msg.rgba),
        };
        this.lastFbGeneration = msg.generation;
        this.latestFrame = frame;
        this.emitFramebuffer(frame);
        break;
      }
      case "audio-chunk": {
        const chunk: WasmAudioChunk = {
          sampleRate: msg.sampleRate,
          channels: msg.channels,
          droppedSamples: msg.droppedSamples,
          samples: new Int16Array(msg.samples),
        };
        for (const fn of this.audioListeners) fn(chunk);
        break;
      }
      case "error":
        this.failBoot(new Error(msg.message));
        break;
      case "tick-result":
        break;
    }
  }

  private emitFramebuffer(frame: WasmFramebufferUpdate): void {
    for (const fn of this.fbListeners) fn(frame);
  }

  private failBoot(error: Error): void {
    this.onerror?.(error);
    if (this.readyState !== 3) {
      this.close(1011, error.message);
    }
  }
}
