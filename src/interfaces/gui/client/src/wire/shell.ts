/**
 * Opt-in PTY shell codecs (`0x01B0..0x01B3`, topics `0x0184..0x0185`)
 * matching `src/interfaces/rpc/shell_wire.zig`.
 */

import { decodeU32, encodeSlice, encodeText, readSlice } from "../transport/envelope.js";

export const SHELL_MAX_WRITE = 16_384;

export interface ShellOpenArgs {
  cols: number;
  rows: number;
  cwd?: string;
}

export interface ShellWriteArgs {
  id: number;
  bytes: Uint8Array;
}

export interface ShellResizeArgs {
  id: number;
  cols: number;
  rows: number;
}

export interface ShellDataEvent {
  id: number;
  bytes: Uint8Array;
}

export interface ShellExitEvent {
  id: number;
  exitCode: number;
}

export function encodeShellOpen(args: ShellOpenArgs): Uint8Array {
  const cwdSlice = encodeText(args.cwd ?? "", 512, "Shell cwd");
  const buf = new Uint8Array(4 + cwdSlice.length);
  const view = new DataView(buf.buffer);
  view.setUint16(0, Math.max(1, args.cols) & 0xffff, true);
  view.setUint16(2, Math.max(1, args.rows) & 0xffff, true);
  buf.set(cwdSlice, 4);
  return buf;
}

export function encodeShellId(id: number): Uint8Array {
  const buf = new Uint8Array(4);
  new DataView(buf.buffer).setUint32(0, id >>> 0, true);
  return buf;
}

export function decodeShellId(data: Uint8Array): number {
  return decodeU32(data);
}

export function encodeShellWrite(args: ShellWriteArgs): Uint8Array {
  if (args.bytes.length > SHELL_MAX_WRITE) {
    throw new Error(`Shell write exceeds ${SHELL_MAX_WRITE} bytes`);
  }
  const bytesSlice = encodeSlice(args.bytes);
  const buf = new Uint8Array(4 + bytesSlice.length);
  new DataView(buf.buffer).setUint32(0, args.id >>> 0, true);
  buf.set(bytesSlice, 4);
  return buf;
}

export function encodeShellResize(args: ShellResizeArgs): Uint8Array {
  const buf = new Uint8Array(8);
  const view = new DataView(buf.buffer);
  view.setUint32(0, args.id >>> 0, true);
  view.setUint16(4, Math.max(1, args.cols) & 0xffff, true);
  view.setUint16(6, Math.max(1, args.rows) & 0xffff, true);
  return buf;
}

export function decodeShellData(data: Uint8Array): ShellDataEvent {
  if (data.length < 8) throw new Error("Truncated ShellData event");
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  return {
    id: view.getUint32(0, true),
    bytes: readSlice(data, { val: 4 }),
  };
}

export function decodeShellExit(data: Uint8Array): ShellExitEvent {
  if (data.length < 8) throw new Error("Truncated ShellExit event");
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  return {
    id: view.getUint32(0, true),
    exitCode: view.getInt32(4, true),
  };
}
