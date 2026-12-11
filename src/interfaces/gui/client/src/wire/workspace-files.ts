/**
 * Workspace file mutation, recursive tree, metadata, text read, and search RPC codecs
 * (`0x014c..0x0152`) matching `src/interfaces/rpc/workspace_wire.zig`.
 */

import { decodeUtf8, encodeText, readSlice } from "../transport/envelope.js";
import {
  WORKSPACE_MAX_FILE_BYTES,
  WorkspaceEntryKind,
  WorkspaceVersion,
  decodeWorkspaceVersion,
  encodeWorkspacePath,
} from "./workspace.js";

export const WORKSPACE_META_BYTES = 26;
export const WORKSPACE_MAX_QUERY_BYTES = 512;
export const WORKSPACE_TREE_FLAG_SKIP_IGNORED = 1 << 0;
export const WORKSPACE_SEARCH_FLAG_REGEX = 1 << 0;
export const WORKSPACE_SEARCH_FLAG_CASE_INSENSITIVE = 1 << 1;
export const WORKSPACE_SEARCH_FLAG_INCLUDE_IGNORED = 1 << 2;

export enum WorkspaceCreateKind {
  File = 0,
  Directory = 1,
}

export interface WorkspaceTreeArgs {
  path?: string;
  maxDepth?: number;
  maxEntries?: number;
  skipIgnored?: boolean;
}

export interface WorkspaceTreeNode {
  path: string;
  name: string;
  kind: "missing" | "file" | "directory" | "symlink" | "other";
  size: number;
  modified_ns: number;
}

export interface WorkspaceTreePage {
  count: number;
  truncated: boolean;
  entriesJson: string;
  entries: WorkspaceTreeNode[];
}

export interface WorkspaceCreateEntryArgs {
  path: string;
  kind: WorkspaceCreateKind;
  mkdirP?: boolean;
}

export interface WorkspaceMoveEntryArgs {
  from: string;
  to: string;
  overwrite?: boolean;
}

export interface WorkspaceDeleteEntryArgs {
  path: string;
  recursive?: boolean;
}

export interface WorkspaceMeta {
  kind: WorkspaceEntryKind;
  binary: boolean;
  size: bigint;
  modifiedNs: bigint;
  identity: bigint;
}

export interface WorkspaceReadTextArgs {
  path: string;
  offset?: bigint | number;
  length?: number;
  rejectBinary?: boolean;
}

export interface WorkspaceTextContents {
  version: WorkspaceVersion;
  versionBytes: Uint8Array;
  eof: boolean;
  binary: boolean;
  bytes: Uint8Array;
}

export interface WorkspaceSearchArgs {
  path?: string;
  query: string;
  regex?: boolean;
  caseInsensitive?: boolean;
  includeIgnored?: boolean;
  maxResults?: number;
  maxFiles?: number;
}

export interface WorkspaceSearchMatch {
  line: number;
  column: number;
  length: number;
  preview: string;
}

export interface WorkspaceSearchFileGroup {
  path: string;
  matches: WorkspaceSearchMatch[];
}

export interface WorkspaceSearchResult {
  fileCount: number;
  matchCount: number;
  searchedFiles: number;
  skippedBinary: number;
  truncated: boolean;
  resultsJson: string;
  results: WorkspaceSearchFileGroup[];
}

export function encodeWorkspaceTree(args: WorkspaceTreeArgs = {}): Uint8Array {
  const pathSlice = encodeWorkspacePath(args.path ?? "");
  const buf = new Uint8Array(pathSlice.length + 5);
  buf.set(pathSlice, 0);
  const view = new DataView(buf.buffer);
  view.setUint16(pathSlice.length, args.maxDepth ?? 0, true);
  view.setUint16(pathSlice.length + 2, args.maxEntries ?? 0, true);
  buf[pathSlice.length + 4] = args.skipIgnored ? WORKSPACE_TREE_FLAG_SKIP_IGNORED : 0;
  return buf;
}

export function decodeWorkspaceTreePage(data: Uint8Array): WorkspaceTreePage {
  if (data.length < 9) throw new Error("Truncated WorkspaceTreePage header");
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const count = view.getUint32(0, true);
  const truncated = view.getUint8(4) !== 0;
  const entriesJson = decodeUtf8(readSlice(data, { val: 5 }));
  const entries = entriesJson.length > 0 ? (JSON.parse(entriesJson) as WorkspaceTreeNode[]) : [];
  return { count, truncated, entriesJson, entries };
}

export function encodeWorkspaceCreateEntry(args: WorkspaceCreateEntryArgs): Uint8Array {
  const pathSlice = encodeWorkspacePath(args.path);
  const buf = new Uint8Array(pathSlice.length + 2);
  buf.set(pathSlice, 0);
  buf[pathSlice.length] = args.kind;
  buf[pathSlice.length + 1] = args.mkdirP ? 1 : 0;
  return buf;
}

export function encodeWorkspaceMoveEntry(args: WorkspaceMoveEntryArgs): Uint8Array {
  const fromSlice = encodeWorkspacePath(args.from);
  const toSlice = encodeWorkspacePath(args.to);
  const buf = new Uint8Array(fromSlice.length + toSlice.length + 1);
  buf.set(fromSlice, 0);
  buf.set(toSlice, fromSlice.length);
  buf[fromSlice.length + toSlice.length] = args.overwrite ? 1 : 0;
  return buf;
}

export function encodeWorkspaceDeleteEntry(args: WorkspaceDeleteEntryArgs): Uint8Array {
  const pathSlice = encodeWorkspacePath(args.path);
  const buf = new Uint8Array(pathSlice.length + 1);
  buf.set(pathSlice, 0);
  buf[pathSlice.length] = args.recursive ? 1 : 0;
  return buf;
}

export function decodeWorkspaceMeta(data: Uint8Array): WorkspaceMeta {
  if (data.length < WORKSPACE_META_BYTES) {
    throw new Error(`Truncated WorkspaceMeta: requires ${WORKSPACE_META_BYTES} bytes`);
  }
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  return {
    kind: view.getUint8(0) as WorkspaceEntryKind,
    binary: view.getUint8(1) !== 0,
    size: view.getBigUint64(2, true),
    modifiedNs: view.getBigInt64(10, true),
    identity: view.getBigUint64(18, true),
  };
}

export function encodeWorkspaceReadText(args: WorkspaceReadTextArgs): Uint8Array {
  const pathSlice = encodeWorkspacePath(args.path);
  const buf = new Uint8Array(pathSlice.length + 13);
  buf.set(pathSlice, 0);
  const view = new DataView(buf.buffer);
  view.setBigUint64(pathSlice.length, BigInt(args.offset ?? 0), true);
  view.setUint32(pathSlice.length + 8, (args.length ?? WORKSPACE_MAX_FILE_BYTES) >>> 0, true);
  buf[pathSlice.length + 12] = args.rejectBinary ? 1 : 0;
  return buf;
}

export function decodeWorkspaceTextContents(data: Uint8Array): WorkspaceTextContents {
  const at = { val: 0 };
  const versionBytes = readSlice(data, at);
  if (at.val + 2 > data.length) throw new Error("Truncated WorkspaceTextContents flags");
  const eof = (data[at.val] ?? 0) !== 0;
  const binary = (data[at.val + 1] ?? 0) !== 0;
  at.val += 2;
  const bytes = readSlice(data, at);
  return {
    version: decodeWorkspaceVersion(versionBytes),
    versionBytes,
    eof,
    binary,
    bytes,
  };
}

export function encodeWorkspaceSearch(args: WorkspaceSearchArgs): Uint8Array {
  const pathSlice = encodeWorkspacePath(args.path ?? "");
  const querySlice = encodeText(args.query, WORKSPACE_MAX_QUERY_BYTES, "Workspace search query");
  const buf = new Uint8Array(pathSlice.length + querySlice.length + 5);
  buf.set(pathSlice, 0);
  buf.set(querySlice, pathSlice.length);
  const tail = pathSlice.length + querySlice.length;
  let flags = 0;
  if (args.regex) flags |= WORKSPACE_SEARCH_FLAG_REGEX;
  if (args.caseInsensitive) flags |= WORKSPACE_SEARCH_FLAG_CASE_INSENSITIVE;
  if (args.includeIgnored) flags |= WORKSPACE_SEARCH_FLAG_INCLUDE_IGNORED;
  buf[tail] = flags;
  const view = new DataView(buf.buffer);
  view.setUint16(tail + 1, args.maxResults ?? 0, true);
  view.setUint16(tail + 3, args.maxFiles ?? 0, true);
  return buf;
}

export function decodeWorkspaceSearchResult(data: Uint8Array): WorkspaceSearchResult {
  if (data.length < 21) throw new Error("Truncated WorkspaceSearchResult header");
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const fileCount = view.getUint32(0, true);
  const matchCount = view.getUint32(4, true);
  const searchedFiles = view.getUint32(8, true);
  const skippedBinary = view.getUint32(12, true);
  const truncated = view.getUint8(16) !== 0;
  const resultsJson = decodeUtf8(readSlice(data, { val: 17 }));
  const results = resultsJson.length > 0 ? (JSON.parse(resultsJson) as WorkspaceSearchFileGroup[]) : [];
  return {
    fileCount,
    matchCount,
    searchedFiles,
    skippedBinary,
    truncated,
    resultsJson,
    results,
  };
}
