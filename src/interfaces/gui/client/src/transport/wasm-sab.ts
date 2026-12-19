/**
 * SharedArrayBuffer layouts for zero-copy RGBA8888 framebuffer and PCM audio ring
 * communication between the WASM emulator Web Worker, main thread, and AudioWorklet.
 */

export const FB_SAB_MAGIC = 0x52413846; // "RA8F"
export const AUDIO_SAB_MAGIC = 0x52413841; // "RA8A"
export const FB_HEADER_BYTES = 32;
export const FB_HEADER_WORDS = 8;
export const AUDIO_HEADER_BYTES = 32;
export const AUDIO_HEADER_WORDS = 8;
export const DEFAULT_FB_MAX_BYTES = 800 * 480 * 4;
export const DEFAULT_AUDIO_RING_SAMPLES = 16384;

export const enum FbHeaderWord {
  Magic = 0,
  Width = 1,
  Height = 2,
  StrideBytes = 3,
  Format = 4,
  Generation = 5,
  DirtyXY = 6,
  DirtyWH = 7,
}

export const enum AudioHeaderWord {
  Magic = 0,
  SampleRate = 1,
  Channels = 2,
  CapacitySamples = 3,
  WriteIdx = 4,
  ReadIdx = 5,
  DroppedSamples = 6,
  Format = 7,
}

export interface SharedFramebufferSnapshot {
  width: number;
  height: number;
  generation: number;
  dirtyX: number;
  dirtyY: number;
  dirtyW: number;
  dirtyH: number;
  rgba: Uint8ClampedArray;
}

/** Detect whether SharedArrayBuffer + cross-origin isolation is available in this runtime. */
export function canUseSharedArrayBuffer(): boolean {
  if (typeof SharedArrayBuffer === "undefined" || typeof Atomics === "undefined") {
    return false;
  }
  const g = globalThis as { crossOriginIsolated?: boolean; window?: unknown };
  if (typeof g.window !== "undefined") {
    return Boolean(g.crossOriginIsolated);
  }
  return true;
}

/** Allocate a SharedArrayBuffer holding a 32-byte RA8F header + RGBA8888 pixel storage. */
export function createSharedFramebuffer(maxPixelBytes = DEFAULT_FB_MAX_BYTES): SharedArrayBuffer {
  const sab = new SharedArrayBuffer(FB_HEADER_BYTES + Math.max(4, maxPixelBytes));
  const hdr = new Int32Array(sab, 0, FB_HEADER_WORDS);
  Atomics.store(hdr, FbHeaderWord.Magic, FB_SAB_MAGIC);
  Atomics.store(hdr, FbHeaderWord.Format, 1);
  Atomics.store(hdr, FbHeaderWord.Generation, 0);
  return sab;
}

/** Publish RGBA8888 pixels into the shared framebuffer and atomically bump generation. */
export function writeSharedFramebuffer(
  sab: SharedArrayBuffer,
  width: number,
  height: number,
  rgba: Uint8Array,
  generation: number,
  dirtyX = 0,
  dirtyY = 0,
  dirtyW = width,
  dirtyH = height
): boolean {
  const needed = width * height * 4;
  if (needed <= 0 || needed > rgba.byteLength || FB_HEADER_BYTES + needed > sab.byteLength) {
    return false;
  }
  const hdr = new Int32Array(sab, 0, FB_HEADER_WORDS);
  const dst = new Uint8Array(sab, FB_HEADER_BYTES, needed);
  dst.set(rgba.subarray(0, needed));
  Atomics.store(hdr, FbHeaderWord.Magic, FB_SAB_MAGIC);
  Atomics.store(hdr, FbHeaderWord.Width, width | 0);
  Atomics.store(hdr, FbHeaderWord.Height, height | 0);
  Atomics.store(hdr, FbHeaderWord.StrideBytes, (width * 4) | 0);
  Atomics.store(hdr, FbHeaderWord.Format, 1);
  Atomics.store(hdr, FbHeaderWord.DirtyXY, ((dirtyX & 0xffff) | ((dirtyY & 0xffff) << 16)) | 0);
  Atomics.store(hdr, FbHeaderWord.DirtyWH, ((dirtyW & 0xffff) | ((dirtyH & 0xffff) << 16)) | 0);
  Atomics.store(hdr, FbHeaderWord.Generation, generation | 0);
  return true;
}

/** Read the latest RGBA8888 frame from the shared framebuffer if generation changed. */
export function readSharedFramebuffer(
  sab: SharedArrayBuffer,
  lastGeneration = -1
): SharedFramebufferSnapshot | null {
  if (sab.byteLength < FB_HEADER_BYTES) return null;
  const hdr = new Int32Array(sab, 0, FB_HEADER_WORDS);
  if ((Atomics.load(hdr, FbHeaderWord.Magic) >>> 0) !== FB_SAB_MAGIC) return null;
  const generation = Atomics.load(hdr, FbHeaderWord.Generation) >>> 0;
  if (generation === 0 || generation === lastGeneration) return null;
  const width = Atomics.load(hdr, FbHeaderWord.Width) >>> 0;
  const height = Atomics.load(hdr, FbHeaderWord.Height) >>> 0;
  const byteLen = width * height * 4;
  if (byteLen <= 0 || FB_HEADER_BYTES + byteLen > sab.byteLength) return null;
  const dirtyXY = Atomics.load(hdr, FbHeaderWord.DirtyXY) >>> 0;
  const dirtyWH = Atomics.load(hdr, FbHeaderWord.DirtyWH) >>> 0;
  const rgba = new Uint8ClampedArray(byteLen);
  rgba.set(new Uint8Array(sab, FB_HEADER_BYTES, byteLen));
  return {
    width,
    height,
    generation,
    dirtyX: dirtyXY & 0xffff,
    dirtyY: (dirtyXY >>> 16) & 0xffff,
    dirtyW: dirtyWH & 0xffff,
    dirtyH: (dirtyWH >>> 16) & 0xffff,
    rgba,
  };
}

/** Allocate a SharedArrayBuffer holding a 32-byte RA8A header + power-of-two s16le ring. */
export function createSharedAudioRing(
  sampleRate = 48000,
  channels = 2,
  capacitySamples = DEFAULT_AUDIO_RING_SAMPLES
): SharedArrayBuffer {
  const cap =
    capacitySamples > 0 && (capacitySamples & (capacitySamples - 1)) === 0
      ? capacitySamples
      : DEFAULT_AUDIO_RING_SAMPLES;
  const sab = new SharedArrayBuffer(AUDIO_HEADER_BYTES + cap * 2);
  const hdr = new Int32Array(sab, 0, AUDIO_HEADER_WORDS);
  Atomics.store(hdr, AudioHeaderWord.Magic, AUDIO_SAB_MAGIC);
  Atomics.store(hdr, AudioHeaderWord.SampleRate, sampleRate | 0);
  Atomics.store(hdr, AudioHeaderWord.Channels, channels | 0);
  Atomics.store(hdr, AudioHeaderWord.CapacitySamples, cap | 0);
  Atomics.store(hdr, AudioHeaderWord.WriteIdx, 0);
  Atomics.store(hdr, AudioHeaderWord.ReadIdx, 0);
  Atomics.store(hdr, AudioHeaderWord.DroppedSamples, 0);
  Atomics.store(hdr, AudioHeaderWord.Format, 1);
  return sab;
}

/** Return number of unread s16 samples currently stored in the shared audio ring. */
export function sharedAudioAvailable(sab: SharedArrayBuffer): number {
  const hdr = new Int32Array(sab, 0, AUDIO_HEADER_WORDS);
  const writeIdx = Atomics.load(hdr, AudioHeaderWord.WriteIdx) >>> 0;
  const readIdx = Atomics.load(hdr, AudioHeaderWord.ReadIdx) >>> 0;
  const cap = Atomics.load(hdr, AudioHeaderWord.CapacitySamples) >>> 0;
  const used = (writeIdx - readIdx) >>> 0;
  return Math.min(used, cap);
}

/** Push interleaved Int16 samples into the lock-free shared audio ring. */
export function writeSharedAudioSamples(sab: SharedArrayBuffer, samples: Int16Array): number {
  const hdr = new Int32Array(sab, 0, AUDIO_HEADER_WORDS);
  const cap = Atomics.load(hdr, AudioHeaderWord.CapacitySamples) >>> 0;
  if (cap === 0 || samples.length === 0) return 0;
  const mask = cap - 1;
  const ring = new Int16Array(sab, AUDIO_HEADER_BYTES, cap);
  let writeIdx = Atomics.load(hdr, AudioHeaderWord.WriteIdx) >>> 0;
  const readIdx = Atomics.load(hdr, AudioHeaderWord.ReadIdx) >>> 0;
  const used = (writeIdx - readIdx) >>> 0;
  const free = used >= cap ? 0 : cap - used;
  const toWrite = Math.min(free, samples.length);
  const dropped = samples.length - toWrite;
  for (let i = 0; i < toWrite; i++) {
    ring[(writeIdx + i) & mask] = samples[i] ?? 0;
  }
  writeIdx = (writeIdx + toWrite) >>> 0;
  Atomics.store(hdr, AudioHeaderWord.WriteIdx, writeIdx | 0);
  if (dropped > 0) {
    Atomics.add(hdr, AudioHeaderWord.DroppedSamples, dropped | 0);
  }
  return toWrite;
}

/** Pop up to out.length interleaved Int16 samples from the shared audio ring. */
export function readSharedAudioSamples(sab: SharedArrayBuffer, out: Int16Array): number {
  const hdr = new Int32Array(sab, 0, AUDIO_HEADER_WORDS);
  const cap = Atomics.load(hdr, AudioHeaderWord.CapacitySamples) >>> 0;
  if (cap === 0 || out.length === 0) return 0;
  const mask = cap - 1;
  const ring = new Int16Array(sab, AUDIO_HEADER_BYTES, cap);
  const writeIdx = Atomics.load(hdr, AudioHeaderWord.WriteIdx) >>> 0;
  let readIdx = Atomics.load(hdr, AudioHeaderWord.ReadIdx) >>> 0;
  const avail = Math.min((writeIdx - readIdx) >>> 0, cap);
  const toRead = Math.min(avail, out.length);
  for (let i = 0; i < toRead; i++) {
    out[i] = ring[(readIdx + i) & mask] ?? 0;
  }
  readIdx = (readIdx + toRead) >>> 0;
  Atomics.store(hdr, AudioHeaderWord.ReadIdx, readIdx | 0);
  return toRead;
}
