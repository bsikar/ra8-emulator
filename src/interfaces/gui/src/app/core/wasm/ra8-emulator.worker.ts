/// <reference lib="webworker" />

import {
  type MainToWasmWorkerMessage,
  type WasmTransportMode,
  type WasmWorkerToMainMessage,
  writeSharedAudioSamples,
  writeSharedFramebuffer,
} from 'ra8-rpc-client';

interface Ra8WasmExports {
  memory: WebAssembly.Memory;
  ra8_wasm_abi_version(): number;
  ra8_wasm_init(): number;
  ra8_wasm_reset(): void;
  ra8_wasm_set_host_time_ns(nowNs: bigint): void;
  ra8_wasm_rpc_req_ptr(): number;
  ra8_wasm_rpc_req_cap(): number;
  ra8_wasm_rpc_res_ptr(): number;
  ra8_wasm_rpc_res_cap(): number;
  ra8_wasm_rpc_dispatch(reqLen: number): number;
  ra8_wasm_poll_events(): number;
  ra8_wasm_tick(budget: number): number;
  ra8_wasm_fb_header_ptr(): number;
  ra8_wasm_fb_pixels_ptr(): number;
  ra8_wasm_fb_pixels_len(): number;
  ra8_wasm_fb_refresh(): number;
  ra8_wasm_audio_header_ptr(): number;
  ra8_wasm_audio_samples_ptr(): number;
  ra8_wasm_audio_available(): number;
  ra8_wasm_audio_consume(count: number): number;
}

const FB_MAGIC = 0x52413846;
const AUDIO_MAGIC = 0x52413841;

let wasm: Ra8WasmExports | null = null;
let mode: WasmTransportMode = 'postMessage';
let fbSab: SharedArrayBuffer | null = null;
let audioSab: SharedArrayBuffer | null = null;
let lastFbGen = 0;

function post(msg: WasmWorkerToMainMessage, transfer: Transferable[] = []): void {
  self.postMessage(msg, transfer);
}

function updateHostClock(): void {
  if (!wasm) return;
  const nowNs = BigInt(Date.now()) * 1_000_000n;
  wasm.ra8_wasm_set_host_time_ns(nowNs);
}

function publishFramebuffer(forceRefresh: boolean): void {
  if (!wasm) return;
  if (forceRefresh) wasm.ra8_wasm_fb_refresh();
  const hdrPtr = wasm.ra8_wasm_fb_header_ptr() >>> 0;
  const pxPtr = wasm.ra8_wasm_fb_pixels_ptr() >>> 0;
  const pxLen = wasm.ra8_wasm_fb_pixels_len() >>> 0;
  if (hdrPtr === 0 || pxPtr === 0 || pxLen === 0) return;

  const mem = wasm.memory.buffer;
  if (hdrPtr + 32 > mem.byteLength || pxPtr + pxLen > mem.byteLength) return;
  const dv = new DataView(mem, hdrPtr, 32);
  if (dv.getUint32(0, true) !== FB_MAGIC) return;
  const width = dv.getUint32(4, true);
  const height = dv.getUint32(8, true);
  const generation = dv.getUint32(20, true);
  if (width === 0 || height === 0 || generation === 0 || generation === lastFbGen) return;

  const dirtyXY = dv.getUint32(24, true);
  const dirtyWH = dv.getUint32(28, true);
  const dirtyX = dirtyXY & 0xffff;
  const dirtyY = (dirtyXY >>> 16) & 0xffff;
  const dirtyW = dirtyWH & 0xffff;
  const dirtyH = (dirtyWH >>> 16) & 0xffff;
  const needed = width * height * 4;
  if (needed > pxLen) return;

  lastFbGen = generation;
  const pixels = new Uint8Array(mem, pxPtr, needed);
  const wroteSab =
    mode === 'sab' && fbSab !== null &&
    writeSharedFramebuffer(fbSab, width, height, pixels, generation, dirtyX, dirtyY, dirtyW, dirtyH);
  if (wroteSab) {
    post({ type: 'fb-sab-notify', generation, width, height });
    return;
  }
  const copy = new Uint8Array(needed);
  copy.set(pixels);
  post(
    { type: 'fb-frame', width, height, generation, dirtyX, dirtyY, dirtyW, dirtyH, rgba: copy.buffer },
    [copy.buffer]
  );
}

function drainAudioRing(): void {
  if (!wasm) return;
  const avail = wasm.ra8_wasm_audio_available() >>> 0;
  if (avail === 0) return;
  const hdrPtr = wasm.ra8_wasm_audio_header_ptr() >>> 0;
  const ringPtr = wasm.ra8_wasm_audio_samples_ptr() >>> 0;
  const mem = wasm.memory.buffer;
  if (hdrPtr === 0 || ringPtr === 0 || hdrPtr + 32 > mem.byteLength) return;

  const dv = new DataView(mem, hdrPtr, 32);
  if (dv.getUint32(0, true) !== AUDIO_MAGIC) return;
  const sampleRate = dv.getUint32(4, true) || 48000;
  const channels = dv.getUint32(8, true) || 2;
  const capacity = dv.getUint32(12, true);
  const readIdx = dv.getUint32(20, true);
  const droppedSamples = dv.getUint32(24, true);
  if (capacity === 0 || (capacity & (capacity - 1)) !== 0) return;

  const count = Math.min(avail, capacity);
  const mask = capacity - 1;
  const ring = new Int16Array(mem, ringPtr, capacity);
  const out = new Int16Array(count);
  for (let i = 0; i < count; i++) {
    out[i] = ring[(readIdx + i) & mask] ?? 0;
  }
  wasm.ra8_wasm_audio_consume(count);

  if (mode === 'sab' && audioSab) {
    writeSharedAudioSamples(audioSab, out);
  } else {
    post(
      { type: 'audio-chunk', sampleRate, channels, droppedSamples, samples: out.buffer },
      [out.buffer]
    );
  }
}

function emitResBytes(byteLen: number): void {
  if (!wasm || byteLen <= 0) return;
  const resPtr = wasm.ra8_wasm_rpc_res_ptr() >>> 0;
  const mem = wasm.memory.buffer;
  if (resPtr + byteLen > mem.byteLength) return;
  const copy = new Uint8Array(byteLen);
  copy.set(new Uint8Array(mem, resPtr, byteLen));
  post({ type: 'rpc-bytes', data: copy.buffer }, [copy.buffer]);
}

async function handleInit(msg: Extract<MainToWasmWorkerMessage, { type: 'init' }>): Promise<void> {
  mode = msg.mode;
  fbSab = msg.fbSab ?? null;
  audioSab = msg.audioSab ?? null;
  lastFbGen = 0;

  let bytes: ArrayBuffer;
  if (msg.wasmBytes) {
    bytes = msg.wasmBytes;
  } else {
    const url = msg.wasmUrl || 'wasm/ra8_emulator.wasm';
    const resp = await fetch(url);
    if (!resp.ok) {
      throw new Error(`Failed to fetch WASM binary at ${url} (HTTP ${resp.status})`);
    }
    bytes = await resp.arrayBuffer();
  }

  const instantiated = await WebAssembly.instantiate(bytes, {});
  const exports = instantiated.instance.exports as unknown as Ra8WasmExports;
  const initStatus = exports.ra8_wasm_init();
  if (initStatus !== 0) {
    throw new Error(`ra8_wasm_init() failed with status ${initStatus}`);
  }
  wasm = exports;
  updateHostClock();
  const abiVersion = exports.ra8_wasm_abi_version() >>> 0;
  post({ type: 'ready', abiVersion, mode });
}

function handleRpcFrame(data: ArrayBuffer): void {
  if (!wasm) return;
  const frame = new Uint8Array(data);
  const reqCap = wasm.ra8_wasm_rpc_req_cap() >>> 0;
  if (frame.byteLength === 0 || frame.byteLength > reqCap) {
    post({ type: 'error', message: `RPC frame length ${frame.byteLength} exceeds WASM cap ${reqCap}` });
    return;
  }
  updateHostClock();
  const reqPtr = wasm.ra8_wasm_rpc_req_ptr() >>> 0;
  new Uint8Array(wasm.memory.buffer, reqPtr, frame.byteLength).set(frame);
  const written = wasm.ra8_wasm_rpc_dispatch(frame.byteLength);
  if (written < 0) {
    post({ type: 'error', message: `ra8_wasm_rpc_dispatch failed (${written})` });
    return;
  }
  emitResBytes(written);
  publishFramebuffer(false);
  drainAudioRing();
}

self.onmessage = (ev: MessageEvent<MainToWasmWorkerMessage>) => {
  const msg = ev.data;
  if (!msg || typeof msg !== 'object') return;
  if (msg.type === 'init') {
    void handleInit(msg).catch((err: unknown) => {
      post({ type: 'error', message: err instanceof Error ? err.message : String(err) });
    });
    return;
  }
  if (!wasm) return;
  if (msg.type === 'rpc-frame') {
    handleRpcFrame(msg.data);
  } else if (msg.type === 'tick') {
    updateHostClock();
    const status = wasm.ra8_wasm_tick(msg.budget >>> 0);
    const evBytes = wasm.ra8_wasm_poll_events();
    if (evBytes > 0) emitResBytes(evBytes);
    publishFramebuffer(false);
    drainAudioRing();
    post({ type: 'tick-result', status });
  } else if (msg.type === 'poll-events') {
    updateHostClock();
    const evBytes = wasm.ra8_wasm_poll_events();
    if (evBytes > 0) emitResBytes(evBytes);
    publishFramebuffer(false);
    drainAudioRing();
  } else if (msg.type === 'refresh-fb') {
    updateHostClock();
    publishFramebuffer(true);
  } else if (msg.type === 'reset') {
    lastFbGen = 0;
    wasm.ra8_wasm_reset();
  }
};
