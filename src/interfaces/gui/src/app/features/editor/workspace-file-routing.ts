import { ErrorCode, RpcCallError, type WorkspaceMeta } from 'ra8-rpc-client';

export type WorkspaceFileViewKind = 'elf' | 'board' | 'binary' | 'text';

export type ValidatedRelativePath =
  | { ok: true; path: string }
  | { ok: false; error: string };

const ELF_EXT_RX = /\.(elf|axf|ra8app)$/i;
const BIN_EXT_RX = /\.bin$/i;
const BOARD_EXT_RX = /\.board$/i;

const LANGUAGE_BY_EXT: Readonly<Record<string, string>> = {
  c: 'C',
  h: 'C Header',
  cc: 'C++',
  cpp: 'C++',
  cxx: 'C++',
  hpp: 'C++ Header',
  zig: 'Zig',
  md: 'Markdown',
  markdown: 'Markdown',
  json: 'JSON',
  ts: 'TypeScript',
  tsx: 'TypeScript',
  js: 'JavaScript',
  mjs: 'JavaScript',
  cjs: 'JavaScript',
  html: 'HTML',
  css: 'CSS',
  py: 'Python',
  sh: 'Shell',
  bash: 'Shell',
  zsh: 'Shell',
  s: 'Assembly',
  asm: 'Assembly',
  ld: 'Linker Script',
  yaml: 'YAML',
  yml: 'YAML',
  toml: 'TOML',
  xml: 'XML',
  txt: 'Plain Text',
  ini: 'Config',
  cfg: 'Config',
  conf: 'Config',
  board: 'Board Profile',
  rs: 'Rust',
  go: 'Go',
  cmake: 'CMake',
  mk: 'Makefile',
};

export function validateWorkspaceRelativePath(raw: string): ValidatedRelativePath {
  const trimmed = raw.trim();
  if (!trimmed) {
    return { ok: false, error: 'Enter a relative file path inside the workspace.' };
  }
  if (trimmed.includes('\0')) {
    return { ok: false, error: 'Path contains an invalid null byte.' };
  }
  if (
    trimmed.startsWith('/') ||
    trimmed.startsWith('\\') ||
    trimmed.startsWith('~') ||
    /^[a-zA-Z]:/.test(trimmed)
  ) {
    return { ok: false, error: `Path "${trimmed}" must stay inside the workspace root.` };
  }
  const parts = trimmed.split(/[/\\]+/);
  const normalized: string[] = [];
  for (const part of parts) {
    if (!part || part === '.') continue;
    if (part === '..') {
      return { ok: false, error: `Path "${trimmed}" escapes the workspace root.` };
    }
    normalized.push(part);
  }
  if (normalized.length === 0) {
    return { ok: false, error: 'Enter a file path inside the workspace.' };
  }
  return { ok: true, path: normalized.join('/') };
}

export function hasPathTraversal(raw: string): boolean {
  return !validateWorkspaceRelativePath(raw).ok;
}

export function isElfExtension(path: string): boolean {
  return ELF_EXT_RX.test(path.trim());
}

export function isBinExtension(path: string): boolean {
  return BIN_EXT_RX.test(path.trim());
}

export function isBoardExtension(path: string): boolean {
  return BOARD_EXT_RX.test(path.trim());
}

export function hasElfMagic(bytes: Uint8Array | null | undefined): boolean {
  return (
    Boolean(bytes) &&
    bytes!.length >= 4 &&
    bytes![0] === 0x7f &&
    bytes![1] === 0x45 &&
    bytes![2] === 0x4c &&
    bytes![3] === 0x46
  );
}

export function detectLanguageLabel(path: string): string {
  const base = path.split('/').pop() ?? path;
  const lower = base.toLowerCase();
  if (lower === 'makefile' || lower === 'cmakelists.txt') return 'Build';
  if (lower === 'dockerfile') return 'Dockerfile';
  const dot = lower.lastIndexOf('.');
  if (dot <= 0 || dot === lower.length - 1) return 'Plain Text';
  const ext = lower.slice(dot + 1);
  return LANGUAGE_BY_EXT[ext] ?? 'Plain Text';
}

export function classifyWorkspaceFile(
  path: string,
  opts: {
    meta?: WorkspaceMeta | null;
    headBytes?: Uint8Array | null;
    treatBinAsFirmware?: boolean;
  } = {}
): WorkspaceFileViewKind {
  if (isBoardExtension(path)) return 'board';
  if (isElfExtension(path) || hasElfMagic(opts.headBytes)) return 'elf';
  if (opts.treatBinAsFirmware && isBinExtension(path)) return 'elf';
  if (opts.meta?.binary) return 'binary';
  return 'text';
}

export function formatWorkspaceRpcError(
  err: unknown,
  pathLabel: string,
  op: 'save' | 'create' | 'move' = 'save'
): string {
  if (err instanceof RpcCallError) {
    switch (err.code) {
      case ErrorCode.WorkspaceInvalidPath:
        return `Path "${pathLabel}" escapes the workspace root or is invalid.`;
      case ErrorCode.WorkspaceNotFound:
        return `File not found in workspace: ${pathLabel}`;
      case ErrorCode.WorkspaceConflict:
        return op === 'save'
          ? 'File changed on disk. Reload the file before saving.'
          : `An entry already exists at "${pathLabel}".`;
      case ErrorCode.WorkspaceTooLarge:
        return `File "${pathLabel}" exceeds the workspace transfer size limit.`;
      case ErrorCode.WorkspaceNotFile:
        return `"${pathLabel}" is a directory, not a regular file.`;
      case ErrorCode.WorkspaceBinaryFile:
        return `"${pathLabel}" is a binary file and cannot be edited as text.`;
      case ErrorCode.WorkspaceUnavailable:
        return 'No workspace directory is attached on the connected backend.';
      case ErrorCode.WorkspaceInvalidPattern:
        return 'Invalid regular expression pattern.';
      default:
        break;
    }
  }
  return err instanceof Error ? err.message : String(err);
}
