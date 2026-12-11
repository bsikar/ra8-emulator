/**
 * Workspace directory lifecycle & registry RPC codecs (`0x0146..0x014b`)
 * matching `src/interfaces/rpc/workspace_wire.zig` and `src/host/workspace/store.zig`.
 */

import { decodeUtf8, encodeText, readSlice } from "../transport/envelope.js";
import { WORKSPACE_MAX_PATH } from "./workspace.js";

export const WORKSPACE_MAX_ID = 128;
export const WORKSPACE_MAX_NAME = 256;
export const WORKSPACE_MAX_PRESET = 64;

export interface WorkspaceCreateArgs {
  id?: string;
  name: string;
  root?: string;
  preset?: string;
  artifact?: string;
}

export interface WorkspaceOpenArgs {
  id?: string;
  root?: string;
}

export interface WorkspaceInfo {
  attached: boolean;
  id: string;
  name: string;
  root: string;
  preset: string;
  artifact: string;
  createdNs: bigint;
  updatedNs: bigint;
}

export interface WorkspaceRegistryRecord {
  id: string;
  name: string;
  root: string;
  preset: string;
  artifact: string;
  created_ns: number;
  updated_ns: number;
}

export interface WorkspaceRegistryPage {
  count: number;
  activeId: string;
  entriesJson: string;
  entries: WorkspaceRegistryRecord[];
}

function concatBytes(parts: readonly Uint8Array[]): Uint8Array {
  let total = 0;
  for (const part of parts) total += part.length;
  const out = new Uint8Array(total);
  let offset = 0;
  for (const part of parts) {
    out.set(part, offset);
    offset += part.length;
  }
  return out;
}

export function encodeWorkspaceCreate(args: WorkspaceCreateArgs): Uint8Array {
  return concatBytes([
    encodeText(args.id ?? "", WORKSPACE_MAX_ID, "Workspace id"),
    encodeText(args.name, WORKSPACE_MAX_NAME, "Workspace name"),
    encodeText(args.root ?? "", WORKSPACE_MAX_PATH, "Workspace root"),
    encodeText(args.preset ?? "", WORKSPACE_MAX_PRESET, "Workspace preset"),
    encodeText(args.artifact ?? "", WORKSPACE_MAX_PATH, "Workspace artifact"),
  ]);
}

export function encodeWorkspaceOpen(args: WorkspaceOpenArgs): Uint8Array {
  return concatBytes([
    encodeText(args.id ?? "", WORKSPACE_MAX_ID, "Workspace id"),
    encodeText(args.root ?? "", WORKSPACE_MAX_PATH, "Workspace root"),
  ]);
}

export function encodeWorkspaceId(id: string): Uint8Array {
  return encodeText(id, WORKSPACE_MAX_ID, "Workspace id");
}

export function decodeWorkspaceInfo(data: Uint8Array): WorkspaceInfo {
  if (data.length < 1) throw new Error("Truncated WorkspaceInfo header");
  const attached = (data[0] ?? 0) !== 0;
  const at = { val: 1 };
  const id = decodeUtf8(readSlice(data, at));
  const name = decodeUtf8(readSlice(data, at));
  const root = decodeUtf8(readSlice(data, at));
  const preset = decodeUtf8(readSlice(data, at));
  const artifact = decodeUtf8(readSlice(data, at));
  if (at.val + 16 > data.length) {
    throw new Error("Truncated WorkspaceInfo timestamps");
  }
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const createdNs = view.getBigInt64(at.val, true);
  const updatedNs = view.getBigInt64(at.val + 8, true);
  return { attached, id, name, root, preset, artifact, createdNs, updatedNs };
}

export function decodeWorkspaceRegistryPage(data: Uint8Array): WorkspaceRegistryPage {
  if (data.length < 2) throw new Error("Truncated WorkspaceRegistryPage header");
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const count = view.getUint16(0, true);
  const at = { val: 2 };
  const activeId = decodeUtf8(readSlice(data, at));
  const entriesJson = decodeUtf8(readSlice(data, at));
  const entries =
    entriesJson.length > 0 ? (JSON.parse(entriesJson) as WorkspaceRegistryRecord[]) : [];
  return { count, activeId, entriesJson, entries };
}
