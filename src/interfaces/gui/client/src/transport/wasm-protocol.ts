/**
 * Typed Worker <-> Main Thread message contracts for zero-backend WASM emulation.
 */

export type WasmTransportMode = "sab" | "postMessage";

export interface WasmAudioChunk {
  sampleRate: number;
  channels: number;
  samples: Int16Array;
  droppedSamples: number;
}

export interface WasmFramebufferUpdate {
  width: number;
  height: number;
  generation: number;
  dirtyX: number;
  dirtyY: number;
  dirtyW: number;
  dirtyH: number;
  rgba: Uint8ClampedArray;
}

export type WasmWorkerToMainMessage =
  | { type: "ready"; abiVersion: number; mode: WasmTransportMode }
  | { type: "rpc-bytes"; data: ArrayBuffer }
  | { type: "fb-sab-notify"; generation: number; width: number; height: number }
  | {
      type: "fb-frame";
      width: number;
      height: number;
      generation: number;
      dirtyX: number;
      dirtyY: number;
      dirtyW: number;
      dirtyH: number;
      rgba: ArrayBuffer;
    }
  | {
      type: "audio-chunk";
      sampleRate: number;
      channels: number;
      droppedSamples: number;
      samples: ArrayBuffer;
    }
  | { type: "tick-result"; status: number }
  | { type: "error"; message: string };

export type MainToWasmWorkerMessage =
  | {
      type: "init";
      wasmUrl?: string;
      wasmBytes?: ArrayBuffer;
      mode: WasmTransportMode;
      fbSab?: SharedArrayBuffer;
      audioSab?: SharedArrayBuffer;
    }
  | { type: "rpc-frame"; data: ArrayBuffer }
  | { type: "tick"; budget: number }
  | { type: "poll-events" }
  | { type: "refresh-fb" }
  | { type: "reset" };

export interface WasmWorkerMessageEvent {
  data: unknown;
}

export interface WasmWorkerErrorEvent {
  message?: string;
  error?: unknown;
}

/** Minimal Web Worker contract so WasmWorkerTransport works in browsers and unit tests. */
export interface WasmWorkerLike {
  onmessage: ((ev: WasmWorkerMessageEvent) => void) | null;
  onerror: ((ev: WasmWorkerErrorEvent) => void) | null;
  postMessage(message: unknown, transfer?: Transferable[]): void;
  terminate(): void;
}
