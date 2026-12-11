import {
  EMPTY_WORKSPACE_VERSION,
  type RA8RpcClient,
  type WorkspaceMeta,
  type WorkspaceVersion,
  inspectElf,
  parseElfSymbols,
} from 'ra8-rpc-client';
import { formatHex32 } from '../../shared/utils/hex';
import { classifyWorkspaceFile, detectLanguageLabel } from './workspace-file-routing';

export interface EditorElfSummary {
  entryHex: string;
  symbolCount: number;
  hasDebugInfo: boolean;
}

export interface EditorTab {
  path: string;
  name: string;
  kind: 'text' | 'binary' | 'elf';
  language: string;
  content: string;
  savedContent: string;
  dirty: boolean;
  saving: boolean;
  sizeBytes: number;
  version: WorkspaceVersion;
  saveError: string | null;
  lastSavedIso: string | null;
  elfSummary?: EditorElfSummary;
}

const READ_CHUNK_SIZE = 131_072;

function mergeChunks(chunks: readonly Uint8Array[], total: number): Uint8Array {
  const out = new Uint8Array(total);
  let pos = 0;
  for (const chunk of chunks) {
    out.set(chunk, pos);
    pos += chunk.length;
  }
  return out;
}

export function makeBinaryEditorTab(cleanPath: string, name: string, meta: WorkspaceMeta): EditorTab {
  return {
    path: cleanPath,
    name,
    kind: 'binary',
    language: 'Binary',
    content: '',
    savedContent: '',
    dirty: false,
    saving: false,
    sizeBytes: Number(meta.size),
    version: { kind: meta.kind, size: meta.size, modifiedNs: meta.modifiedNs, identity: meta.identity },
    saveError: null,
    lastSavedIso: null,
  };
}

export async function readFullWorkspaceText(
  client: RA8RpcClient,
  cleanPath: string
): Promise<{ text: string; version: WorkspaceVersion; binary: boolean; byteLength: number }> {
  const chunks: Uint8Array[] = [];
  let offset = 0n;
  let total = 0;
  let version = EMPTY_WORKSPACE_VERSION;
  while (true) {
    const part = await client.workspaceReadText({
      path: cleanPath,
      offset,
      length: READ_CHUNK_SIZE,
      rejectBinary: false,
    });
    version = part.version;
    if (part.binary) return { text: '', version, binary: true, byteLength: Number(part.version.size) };
    if (part.bytes.length > 0) {
      chunks.push(part.bytes);
      total += part.bytes.length;
      offset += BigInt(part.bytes.length);
    }
    if (part.eof || part.bytes.length === 0) break;
  }
  const merged = mergeChunks(chunks, total);
  return { text: new TextDecoder().decode(merged), version, binary: false, byteLength: total };
}

export async function readFullWorkspaceBytes(
  client: RA8RpcClient,
  cleanPath: string
): Promise<Uint8Array> {
  const chunks: Uint8Array[] = [];
  let offset = 0n;
  let total = 0;
  while (true) {
    const part = await client.workspaceRead({ path: cleanPath, offset, length: READ_CHUNK_SIZE });
    if (part.bytes.length > 0) {
      chunks.push(part.bytes);
      total += part.bytes.length;
      offset += BigInt(part.bytes.length);
    }
    if (part.eof || part.bytes.length === 0) break;
  }
  return mergeChunks(chunks, total);
}

/** Load and classify a workspace file into an editable text tab, binary notice, or ELF summary tab. */
export async function loadEditorTabFromClient(
  client: RA8RpcClient,
  cleanPath: string,
  meta: WorkspaceMeta
): Promise<EditorTab> {
  const name = cleanPath.split('/').pop() ?? cleanPath;
  const headBytes = meta.binary
    ? (await client.workspaceRead({ path: cleanPath, offset: 0n, length: 64 })).bytes
    : null;
  const viewKind = classifyWorkspaceFile(cleanPath, { meta, headBytes });

  if (viewKind === 'elf') {
    const raw = await readFullWorkspaceBytes(client, cleanPath);
    const header = inspectElf(raw);
    if (header.valid) {
      const syms = parseElfSymbols(raw);
      return {
        path: cleanPath,
        name,
        kind: 'elf',
        language: 'ARM32 ELF',
        content: '',
        savedContent: '',
        dirty: false,
        saving: false,
        sizeBytes: raw.length,
        version: { kind: meta.kind, size: meta.size, modifiedNs: meta.modifiedNs, identity: meta.identity },
        saveError: null,
        lastSavedIso: null,
        elfSummary: {
          entryHex: formatHex32(header.entry >>> 0),
          symbolCount: syms.length,
          hasDebugInfo: header.hasDebugInfo,
        },
      };
    }
    return makeBinaryEditorTab(cleanPath, name, meta);
  }

  if (viewKind === 'binary') {
    return makeBinaryEditorTab(cleanPath, name, meta);
  }

  const textData = await readFullWorkspaceText(client, cleanPath);
  if (textData.binary) return makeBinaryEditorTab(cleanPath, name, meta);
  return {
    path: cleanPath,
    name,
    kind: 'text',
    language: detectLanguageLabel(cleanPath),
    content: textData.text,
    savedContent: textData.text,
    dirty: false,
    saving: false,
    sizeBytes: textData.byteLength,
    version: textData.version,
    saveError: null,
    lastSavedIso: null,
  };
}
