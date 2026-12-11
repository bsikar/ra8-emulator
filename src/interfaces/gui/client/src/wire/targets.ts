/**
 * Physical / remote target lease and flash RPC codecs (`0x0190..0x0197`, topic `0x0183`)
 * matching `src/interfaces/rpc/targets_wire.zig` and `src/host/targets.zig`.
 */

import { decodeTextSlice, decodeUtf8, encodeSlice, encodeText, readSlice } from "../transport/envelope.js";

export const TARGET_FLASH_MAX_CHUNK = 65_536;
export const TARGET_FLASH_MAX_ELF = 4 * 1024 * 1024;

export enum TargetAction {
  Registers = 0,
  Halt = 1,
  Step = 2,
  Resume = 3,
  Flash = 4,
  Reset = 5,
}

export interface TargetSelection {
  hostId: string;
  probeId: string;
  boardId: string;
  generation: bigint;
  disambiguation: string;
}

export interface TargetPerformArgs extends TargetSelection {
  action: TargetAction;
}

export interface TargetCapabilities {
  build: boolean;
  flash: boolean;
  hardware_debug: boolean;
  emulation: boolean;
  npu: boolean;
}

export interface TargetDescriptor {
  host_id: string;
  probe_id: string;
  board_id: string;
  probe_serial: string;
  board_serial: string;
  vendor: string;
  model: string;
  cores: string;
  transport: string;
  connection: "configured" | "connected" | "disconnected";
  disambiguation: string;
  identity_verified: boolean;
  managed: boolean;
  operations: string[];
  capabilities: TargetCapabilities;
}

export interface TargetEntry {
  target: TargetDescriptor;
  generation: number;
  reserved: boolean;
}

export interface TargetFlashBeginArgs {
  totalLen: bigint | number;
  checksum: number;
}

export interface TargetFlashChunkArgs {
  offset: bigint | number;
  bytes: Uint8Array;
}

export interface TargetFlashCommitArgs extends TargetSelection {
  reset?: boolean;
  uart?: boolean;
}

export interface TargetFlashReceiptArgs extends TargetSelection {
  receipt: string;
  reset?: boolean;
  uart?: boolean;
}

export interface TargetProgressEvent {
  sequence: bigint;
  stage: string;
  json: string;
}

export function encodeTargetSelection(selection: TargetSelection): Uint8Array {
  const host = encodeText(selection.hostId, 128, "Target hostId");
  const probe = encodeText(selection.probeId, 128, "Target probeId");
  const board = encodeText(selection.boardId, 128, "Target boardId");
  const disamb = encodeText(selection.disambiguation, 128, "Target disambiguation");
  const buf = new Uint8Array(host.length + probe.length + board.length + 8 + disamb.length);
  let at = 0;
  buf.set(host, at);
  at += host.length;
  buf.set(probe, at);
  at += probe.length;
  buf.set(board, at);
  at += board.length;
  new DataView(buf.buffer).setBigUint64(at, selection.generation, true);
  at += 8;
  buf.set(disamb, at);
  return buf;
}

export function encodeTargetPerform(args: TargetPerformArgs): Uint8Array {
  const base = encodeTargetSelection(args);
  const buf = new Uint8Array(base.length + 1);
  buf.set(base, 0);
  buf[base.length] = args.action;
  return buf;
}

export function decodeTargetText(data: Uint8Array): string {
  return decodeTextSlice(data);
}

export function decodeTargetsList(data: Uint8Array): { json: string; targets: TargetEntry[] } {
  const json = decodeTextSlice(data);
  const targets = json.length > 0 ? (JSON.parse(json) as TargetEntry[]) : [];
  return { json, targets };
}

export function encodeTargetFlashBegin(args: TargetFlashBeginArgs): Uint8Array {
  const buf = new Uint8Array(12);
  const view = new DataView(buf.buffer);
  view.setBigUint64(0, BigInt(args.totalLen), true);
  view.setUint32(8, args.checksum >>> 0, true);
  return buf;
}

export function encodeTargetFlashChunk(args: TargetFlashChunkArgs): Uint8Array {
  if (args.bytes.length > TARGET_FLASH_MAX_CHUNK) {
    throw new Error(`Target flash chunk exceeds ${TARGET_FLASH_MAX_CHUNK} bytes`);
  }
  const dataSlice = encodeSlice(args.bytes);
  const buf = new Uint8Array(8 + dataSlice.length);
  new DataView(buf.buffer).setBigUint64(0, BigInt(args.offset), true);
  buf.set(dataSlice, 8);
  return buf;
}

export function encodeTargetFlashCommit(args: TargetFlashCommitArgs): Uint8Array {
  const base = encodeTargetSelection(args);
  const buf = new Uint8Array(base.length + 2);
  buf.set(base, 0);
  buf[base.length] = args.reset ? 1 : 0;
  buf[base.length + 1] = args.uart ? 1 : 0;
  return buf;
}

export function encodeTargetFlashReceipt(args: TargetFlashReceiptArgs): Uint8Array {
  const base = encodeTargetSelection(args);
  const receiptSlice = encodeText(args.receipt, 512, "Target flash receipt");
  const buf = new Uint8Array(base.length + receiptSlice.length + 2);
  buf.set(base, 0);
  buf.set(receiptSlice, base.length);
  buf[base.length + receiptSlice.length] = args.reset ? 1 : 0;
  buf[base.length + receiptSlice.length + 1] = args.uart ? 1 : 0;
  return buf;
}

export function decodeTargetProgress(data: Uint8Array): TargetProgressEvent {
  if (data.length < 16) throw new Error("Truncated TargetProgress");
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const at = { val: 8 };
  const stage = decodeUtf8(readSlice(data, at));
  const json = decodeUtf8(readSlice(data, at));
  return {
    sequence: view.getBigUint64(0, true),
    stage,
    json,
  };
}
