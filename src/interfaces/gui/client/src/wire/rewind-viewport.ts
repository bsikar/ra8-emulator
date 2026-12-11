/**
 * Wire codecs for lightweight bookmarks (`0x01A8`) and batched rewind viewport
 * & warm-cache coverage queries (`0x01A9`) matching
 * `src/interfaces/rpc/session/{nav_wire,rewind_viewport_wire}.zig`.
 */

import { decodeUtf8, encodeText, readSlice } from "../transport/envelope.js";
import { DiffSide, HistoryGap, HistoryPhase } from "./diff.js";

export const REWIND_VIEWPORT_VERSION = 1;
export const REWIND_VIEWPORT_HEADER_BYTES = 148;
export const REWIND_VIEWPORT_MAX_BYTES = 65536;

export const VIEWPORT_FLAG_HAS_HISTORY = 1 << 0;
export const VIEWPORT_FLAG_HAS_WINDOW = 1 << 1;
export const VIEWPORT_FLAG_TRUNCATED = 1 << 2;

export const CHECKPOINT_FLAG_CACHED = 1 << 0;
export const CHECKPOINT_FLAG_PREFETCHED = 1 << 1;
export const CHECKPOINT_FLAG_HAS_PICTURE = 1 << 2;

export const WINDOW_BOUND_START = 1 << 0;
export const WINDOW_BOUND_END = 1 << 1;
export const WINDOW_BOUND_AT = 1 << 2;

export enum ReverseWindowState {
  Empty = 0,
  Rebuilding = 1,
  Ready = 2,
}

export enum WarmSpanKind {
  ScrubDelta = 0,
  FrameHot = 1,
  FrameDisk = 2,
  ReverseWindow = 3,
}

export enum ViewportTagKind {
  AutoTag = 0,
  Bookmark = 1,
  Marker = 2,
}

export interface BookmarkSetArgs {
  name: string;
  position?: DiffSide;
}

export interface RewindViewportQueryArgs {
  branch?: number;
  useActiveBranch?: boolean;
  startR?: bigint | number;
  endR?: bigint | number;
  maxTicks?: number;
}

export interface ReverseWindowStatus {
  state: ReverseWindowState;
  hasBounds: number;
  slots: bigint;
  cursor: bigint;
  usedBytes: bigint;
  budgetBytes: bigint;
  start: DiffSide | null;
  end: DiffSide | null;
  at: DiffSide | null;
}

export interface ViewportCheckpoint {
  id: number;
  r: bigint;
  flags: number;
  cached: boolean;
  prefetched: boolean;
  hasPicture: boolean;
}

export interface ViewportWarmSpan {
  kind: WarmSpanKind;
  flags: number;
  deltaCount: number;
  checkpointId: number;
  startR: bigint;
  endR: bigint;
}

export interface ViewportTag {
  kind: ViewportTagKind;
  name: string;
  position: DiffSide;
}

export interface ViewportIsrTick {
  r: bigint;
  count: number;
  exception: number;
  core: number;
  flags: number;
  hasFault: boolean;
}

export interface ViewportHilTick {
  r: bigint;
  count: number;
  what: number;
  source: number;
  flags: number;
}

export interface RewindViewportResult {
  version: number;
  flags: number;
  hasHistory: boolean;
  hasWindow: boolean;
  truncated: boolean;
  cursor: DiffSide;
  viewportBranch: number;
  viewportStartR: bigint;
  viewportEndR: bigint;
  totalEndR: bigint;
  window: ReverseWindowStatus;
  checkpoints: ViewportCheckpoint[];
  warmSpans: ViewportWarmSpan[];
  tags: ViewportTag[];
  isrTicks: ViewportIsrTick[];
  hilTicks: ViewportHilTick[];
}

export function encodeBookmarkSetArgs(args: BookmarkSetArgs): Uint8Array {
  const nameSlice = encodeText(args.name, 256, "BookmarkSet name");
  const buf = new Uint8Array(nameSlice.length + 19);
  buf.set(nameSlice, 0);
  const view = new DataView(buf.buffer, buf.byteOffset + nameSlice.length, 19);
  if (args.position) {
    view.setUint8(0, 1);
    view.setUint32(1, args.position.branch >>> 0, true);
    view.setBigUint64(5, BigInt(args.position.r), true);
    view.setUint8(13, args.position.phase);
    view.setUint32(14, args.position.o >>> 0, true);
    view.setUint8(18, args.position.gap);
  }
  return buf;
}

export function encodeRewindViewportQueryArgs(args: RewindViewportQueryArgs = {}): Uint8Array {
  const buf = new Uint8Array(23);
  const view = new DataView(buf.buffer);
  const useActive = args.useActiveBranch ?? args.branch === undefined;
  view.setUint32(0, (args.branch ?? 0) >>> 0, true);
  view.setUint8(4, useActive ? 1 : 0);
  view.setBigUint64(5, BigInt(args.startR ?? 0n), true);
  view.setBigUint64(13, BigInt(args.endR ?? 0n), true);
  view.setUint16(21, Math.min(Math.max(args.maxTicks ?? 256, 0), 0xffff), true);
  return buf;
}

function readPos(view: DataView, at: { val: number }): DiffSide {
  const branch = view.getUint32(at.val, true);
  const r = view.getBigUint64(at.val + 4, true);
  const phaseRaw = view.getUint8(at.val + 12);
  const o = view.getUint32(at.val + 13, true);
  const gapRaw = view.getUint8(at.val + 17);
  at.val += 18;
  if (phaseRaw > 2) throw new Error(`Invalid viewport position phase: ${phaseRaw}`);
  if (gapRaw > 1) throw new Error(`Invalid viewport position gap: ${gapRaw}`);
  return { branch, r, phase: phaseRaw as HistoryPhase, o, gap: gapRaw as HistoryGap };
}

function readWindowStatus(view: DataView, at: { val: number }): ReverseWindowStatus {
  const stateRaw = view.getUint8(at.val);
  const hasBounds = view.getUint8(at.val + 1);
  at.val += 2;
  if (stateRaw > 2) throw new Error(`Invalid ReverseWindowState: ${stateRaw}`);
  const slots = view.getBigUint64(at.val, true);
  const cursor = view.getBigUint64(at.val + 8, true);
  const usedBytes = view.getBigUint64(at.val + 16, true);
  const budgetBytes = view.getBigUint64(at.val + 24, true);
  at.val += 32;
  const startRaw = readPos(view, at);
  const endRaw = readPos(view, at);
  const atRaw = readPos(view, at);
  return {
    state: stateRaw as ReverseWindowState,
    hasBounds,
    slots,
    cursor,
    usedBytes,
    budgetBytes,
    start: (hasBounds & WINDOW_BOUND_START) !== 0 ? startRaw : null,
    end: (hasBounds & WINDOW_BOUND_END) !== 0 ? endRaw : null,
    at: (hasBounds & WINDOW_BOUND_AT) !== 0 ? atRaw : null,
  };
}

function decodeCheckpoints(
  bytes: Uint8Array,
  view: DataView,
  at: { val: number },
  count: number
): ViewportCheckpoint[] {
  if (at.val + count * 13 > bytes.length) throw new Error("Truncated viewport checkpoints");
  const out: ViewportCheckpoint[] = [];
  for (let i = 0; i < count; i++) {
    const id = view.getUint32(at.val, true);
    const r = view.getBigUint64(at.val + 4, true);
    const flags = bytes[at.val + 12] ?? 0;
    at.val += 13;
    out.push({
      id,
      r,
      flags,
      cached: (flags & CHECKPOINT_FLAG_CACHED) !== 0,
      prefetched: (flags & CHECKPOINT_FLAG_PREFETCHED) !== 0,
      hasPicture: (flags & CHECKPOINT_FLAG_HAS_PICTURE) !== 0,
    });
  }
  return out;
}

function decodeWarmSpans(
  bytes: Uint8Array,
  view: DataView,
  at: { val: number },
  count: number
): ViewportWarmSpan[] {
  if (at.val + count * 24 > bytes.length) throw new Error("Truncated viewport warm spans");
  const out: ViewportWarmSpan[] = [];
  for (let i = 0; i < count; i++) {
    const kindRaw = bytes[at.val] ?? 255;
    if (kindRaw > WarmSpanKind.ReverseWindow) throw new Error(`Invalid WarmSpanKind: ${kindRaw}`);
    const flags = bytes[at.val + 1] ?? 0;
    const deltaCount = view.getUint16(at.val + 2, true);
    const checkpointId = view.getUint32(at.val + 4, true);
    const startR = view.getBigUint64(at.val + 8, true);
    const endR = view.getBigUint64(at.val + 16, true);
    at.val += 24;
    out.push({ kind: kindRaw as WarmSpanKind, flags, deltaCount, checkpointId, startR, endR });
  }
  return out;
}

function decodeTags(bytes: Uint8Array, view: DataView, at: { val: number }, count: number): ViewportTag[] {
  const out: ViewportTag[] = [];
  for (let i = 0; i < count; i++) {
    if (at.val + 2 > bytes.length) throw new Error("Truncated viewport tag header");
    const kindRaw = bytes[at.val] ?? 255;
    if (kindRaw > ViewportTagKind.Marker) throw new Error(`Invalid ViewportTagKind: ${kindRaw}`);
    const nlen = bytes[at.val + 1] ?? 0;
    at.val += 2;
    if (at.val + nlen + 18 > bytes.length) throw new Error("Truncated viewport tag body");
    const name = decodeUtf8(bytes.subarray(at.val, at.val + nlen));
    at.val += nlen;
    const position = readPos(view, at);
    out.push({ kind: kindRaw as ViewportTagKind, name, position });
  }
  return out;
}

function decodeIsrTicks(
  bytes: Uint8Array,
  view: DataView,
  at: { val: number },
  count: number
): ViewportIsrTick[] {
  if (at.val + count * 16 > bytes.length) throw new Error("Truncated viewport ISR ticks");
  const out: ViewportIsrTick[] = [];
  for (let i = 0; i < count; i++) {
    const r = view.getBigUint64(at.val, true);
    const cnt = view.getUint32(at.val + 8, true);
    const exception = view.getUint16(at.val + 12, true);
    const core = bytes[at.val + 14] ?? 0;
    const flags = bytes[at.val + 15] ?? 0;
    at.val += 16;
    out.push({ r, count: cnt, exception, core, flags, hasFault: (flags & 1) !== 0 });
  }
  return out;
}

function decodeHilTicks(
  bytes: Uint8Array,
  view: DataView,
  at: { val: number },
  count: number
): ViewportHilTick[] {
  if (at.val + count * 16 > bytes.length) throw new Error("Truncated viewport HIL ticks");
  const out: ViewportHilTick[] = [];
  for (let i = 0; i < count; i++) {
    const r = view.getBigUint64(at.val, true);
    const cnt = view.getUint32(at.val + 8, true);
    const what = view.getUint16(at.val + 12, true);
    const source = bytes[at.val + 14] ?? 0;
    const flags = bytes[at.val + 15] ?? 0;
    at.val += 16;
    out.push({ r, count: cnt, what, source, flags });
  }
  return out;
}

/** Decode RewindViewportWire reply (`0x01A9`) matching `rewind_viewport_wire.zig`. */
export function decodeRewindViewportResult(data: Uint8Array): RewindViewportResult {
  const bytes = readSlice(data, { val: 0 });
  if (bytes.length < REWIND_VIEWPORT_HEADER_BYTES) {
    throw new Error(`Truncated RewindViewport header: requires ${REWIND_VIEWPORT_HEADER_BYTES} bytes`);
  }
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const version = view.getUint8(0);
  if (version !== REWIND_VIEWPORT_VERSION) throw new Error(`Unsupported RewindViewport version: ${version}`);
  const flags = view.getUint8(1);
  const at = { val: 2 };
  const cursor = readPos(view, at);
  const viewportBranch = view.getUint32(at.val, true);
  const viewportStartR = view.getBigUint64(at.val + 4, true);
  const viewportEndR = view.getBigUint64(at.val + 12, true);
  const totalEndR = view.getBigUint64(at.val + 20, true);
  at.val += 28;
  const window = readWindowStatus(view, at);
  const cpCount = view.getUint16(at.val, true);
  const spanCount = view.getUint16(at.val + 2, true);
  const tagCount = view.getUint16(at.val + 4, true);
  const isrCount = view.getUint16(at.val + 6, true);
  const hilCount = view.getUint16(at.val + 8, true);
  at.val += 12;

  return {
    version,
    flags,
    hasHistory: (flags & VIEWPORT_FLAG_HAS_HISTORY) !== 0,
    hasWindow: (flags & VIEWPORT_FLAG_HAS_WINDOW) !== 0,
    truncated: (flags & VIEWPORT_FLAG_TRUNCATED) !== 0,
    cursor,
    viewportBranch,
    viewportStartR,
    viewportEndR,
    totalEndR,
    window,
    checkpoints: decodeCheckpoints(bytes, view, at, cpCount),
    warmSpans: decodeWarmSpans(bytes, view, at, spanCount),
    tags: decodeTags(bytes, view, at, tagCount),
    isrTicks: decodeIsrTicks(bytes, view, at, isrCount),
    hilTicks: decodeHilTicks(bytes, view, at, hilCount),
  };
}
