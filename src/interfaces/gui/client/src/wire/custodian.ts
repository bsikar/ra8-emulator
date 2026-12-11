/**
 * Bench custodian lease & takeover codecs (`0x01C0..0x01C4`, topic `0x0186`)
 * matching `src/interfaces/rpc/custodian_wire.zig`.
 */

import { decodeTextSlice, decodeUtf8, encodeText, readSlice } from "../transport/envelope.js";

export interface CustodianTakeArgs {
  boardId: string;
  durationSeconds: number;
  why: string;
  haltPreservedHuman: boolean;
}

export interface CustodianExtendArgs {
  boardId: string;
  durationSeconds: number;
}

export interface CustodianCancelWaitArgs {
  boardId: string;
  waiterId: string;
  expectedVersion: bigint | number;
}

export interface CustodianLeaseView {
  board_id: string;
  lease_id: string;
  generation: number;
  expires_at: string;
  holder?: string;
  owner?: string;
}

export interface CustodianWaiterEntry {
  waiter_id?: string;
  id?: string;
  ID?: string;
  who?: string;
  owner?: string;
  Holder?: string;
  why?: string;
  position?: number;
}

export interface CustodianSnapshotLease {
  ID?: string;
  WaiterID?: string;
  Holder?: string;
  Generation?: number;
  ExpiresAt?: string;
}

export interface CustodianBoardEntry {
  board_id: string;
  BoardID?: string;
  state?: string;
  status?: string;
  Phase?: string;
  version?: number;
  Version?: number;
  holder?: string;
  owner?: string;
  lease_id?: string;
  generation?: number;
  expires_at?: string;
  lease?: CustodianLeaseView | null;
  Lease?: CustodianSnapshotLease | null;
  waiters?: CustodianWaiterEntry[];
  Queue?: CustodianWaiterEntry[] | null;
}

export interface CustodianOverviewResult {
  boards: CustodianBoardEntry[];
}

export interface CustodianExtendResponse {
  board_id?: string;
  lease_id?: string;
  generation?: number;
  expires_at?: string;
  snapshot?: CustodianBoardEntry;
}

export interface CustodianEvent {
  kind: number;
  boardId: string;
  json: string;
}

export function encodeCustodianOverview(boardId = ""): Uint8Array {
  return encodeText(boardId, 128, "Custodian board_id");
}

export function encodeCustodianRelease(boardId: string): Uint8Array {
  return encodeText(boardId, 128, "Custodian board_id");
}

export function encodeCustodianTake(args: CustodianTakeArgs): Uint8Array {
  const boardSlice = encodeText(args.boardId, 128, "Custodian board_id");
  const whySlice = encodeText(args.why, 256, "Custodian why");
  const buf = new Uint8Array(boardSlice.length + 4 + whySlice.length + 1);
  let pos = 0;
  buf.set(boardSlice, pos);
  pos += boardSlice.length;
  new DataView(buf.buffer).setInt32(pos, Math.trunc(args.durationSeconds), true);
  pos += 4;
  buf.set(whySlice, pos);
  pos += whySlice.length;
  buf[pos] = args.haltPreservedHuman ? 1 : 0;
  return buf;
}

export function encodeCustodianExtend(args: CustodianExtendArgs): Uint8Array {
  const boardSlice = encodeText(args.boardId, 128, "Custodian board_id");
  const buf = new Uint8Array(boardSlice.length + 4);
  buf.set(boardSlice, 0);
  new DataView(buf.buffer).setInt32(boardSlice.length, Math.trunc(args.durationSeconds), true);
  return buf;
}

export function encodeCustodianCancelWait(args: CustodianCancelWaitArgs): Uint8Array {
  const boardSlice = encodeText(args.boardId, 128, "Custodian board_id");
  const waiterSlice = encodeText(args.waiterId, 64, "Custodian waiter_id");
  const buf = new Uint8Array(boardSlice.length + waiterSlice.length + 8);
  let pos = 0;
  buf.set(boardSlice, pos);
  pos += boardSlice.length;
  buf.set(waiterSlice, pos);
  pos += waiterSlice.length;
  new DataView(buf.buffer).setBigUint64(pos, BigInt(args.expectedVersion), true);
  return buf;
}

export function decodeCustodianJsonText(data: Uint8Array): string {
  return decodeTextSlice(data);
}

export function decodeCustodianEvent(data: Uint8Array): CustodianEvent {
  if (data.length < 9) throw new Error("Truncated CustodianEvent frame");
  const offset = { val: 1 };
  const boardId = decodeUtf8(readSlice(data, offset));
  const json = decodeUtf8(readSlice(data, offset));
  return { kind: data[0] ?? 0, boardId, json };
}
