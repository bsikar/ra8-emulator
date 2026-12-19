import { type DisasmRow, type SourceLineResult } from 'ra8-rpc-client';
import { type SyntaxToken, decompileThumbRows } from '../../shared/utils/decompiler';
import { formatHex32, formatHexByte } from '../../shared/utils/hex';
import { detectLanguageLabel } from '../editor/workspace-file-routing';

export type DebugCodeMode = 'source' | 'disasm' | 'mixed' | 'decomp';

export interface DebugBufferLine {
  key: string;
  kind: 'source' | 'disasm' | 'header' | 'decomp';
  lineNumber: number;
  address: number | null;
  symbol: string;
  rawHex: string;
  text: string;
  tokens: SyntaxToken[];
  isActive: boolean;
  hasBreakpoint: boolean;
}

const C_KEYWORDS = new Set([
  'if', 'else', 'for', 'while', 'do', 'switch', 'case', 'default', 'break',
  'continue', 'return', 'goto', 'volatile', 'const', 'static', 'inline',
  'extern', 'struct', 'union', 'enum', 'typedef', 'sizeof', 'void', 'true',
  'false', 'NULL', '__asm__',
]);

const C_TYPES = new Set([
  'int8_t', 'uint8_t', 'int16_t', 'uint16_t', 'int32_t', 'uint32_t',
  'int64_t', 'uint64_t', 'size_t', 'ssize_t', 'uintptr_t', 'bool', 'int',
  'unsigned', 'signed', 'char', 'short', 'long', 'float', 'double',
]);

function pushCodePartTokens(codePart: string, tokens: SyntaxToken[]): void {
  const pattern = /(\/\*.*?\*\/|"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|\b0x[0-9a-fA-F]+[UuLl]*\b|\b\d+[UuLl]*\b|\b[A-Za-z_][A-Za-z0-9_]*\b|[^\w\s]+|\s+)/g;
  for (const match of codePart.matchAll(pattern)) {
    const text = match[0];
    if (text.startsWith('/*')) {
      tokens.push({ kind: 'cmt', text });
    } else if (/^(?:0x[0-9a-fA-F]+[UuLl]*|\d+[UuLl]*|".*"|'.*')$/.test(text)) {
      tokens.push({ kind: 'num', text });
    } else if (C_KEYWORDS.has(text)) {
      tokens.push({ kind: 'kw', text });
    } else if (C_TYPES.has(text) || /_t$/.test(text)) {
      tokens.push({ kind: 'type', text });
    } else if (/^[A-Za-z_][A-Za-z0-9_]*$/.test(text)) {
      const nextChar = codePart[match.index + text.length];
      tokens.push({ kind: nextChar === '(' ? 'fn' : 'id', text });
    } else if (/^\s+$/.test(text)) {
      tokens.push({ kind: 'id', text });
    } else {
      tokens.push({ kind: 'punct', text });
    }
  }
}

/** Tokenizes C, pseudo-C, or assembly text using Editorial Slate syntax categories. */
export function tokenizeDebugCodeLine(line: string): SyntaxToken[] {
  const cmtIdx = line.indexOf('//');
  const codePart = cmtIdx >= 0 ? line.slice(0, cmtIdx) : line;
  const cmtPart = cmtIdx >= 0 ? line.slice(cmtIdx) : '';
  const tokens: SyntaxToken[] = [];
  pushCodePartTokens(codePart, tokens);
  if (cmtPart) tokens.push({ kind: 'cmt', text: cmtPart });
  return tokens;
}

function formatRawBytes(raw: Uint8Array | undefined): string {
  if (!raw || raw.length === 0) return '';
  return Array.from(raw.slice(0, 4))
    .map((b) => formatHexByte(b))
    .join(' ');
}

function buildDisasmLines(
  rows: readonly DisasmRow[],
  pc: number,
  breakpoints: ReadonlyMap<number, number>,
  interleaveHeaders: boolean
): DebugBufferLine[] {
  const lines: DebugBufferLine[] = [];
  let lastSym = '';
  let lineNo = 1;
  for (const row of rows) {
    const addr = row.address >>> 0;
    const sym = row.symbol.trim();
    if (interleaveHeaders && sym && sym !== lastSym) {
      lastSym = sym;
      const hdr = `${sym}:`;
      lines.push({
        key: `hdr_${addr}_${lineNo}`,
        kind: 'header',
        lineNumber: lineNo++,
        address: addr,
        symbol: sym,
        rawHex: '',
        text: hdr,
        tokens: tokenizeDebugCodeLine(hdr),
        isActive: false,
        hasBreakpoint: false,
      });
    }
    const rawPseudo = row.pseudo?.trim() ?? '';
    const unwrapped = rawPseudo.startsWith('/*') && rawPseudo.endsWith('*/')
      ? rawPseudo.slice(2, -2).trim()
      : rawPseudo;
    const pseudo = unwrapped && unwrapped !== row.text.trim() ? unwrapped : '';
    const displayText = pseudo ? `${row.text}  // ${pseudo}` : row.text;
    lines.push({
      key: `asm_${addr}_${lineNo}`,
      kind: 'disasm',
      lineNumber: lineNo++,
      address: addr,
      symbol: sym,
      rawHex: formatRawBytes(row.raw),
      text: displayText,
      tokens: tokenizeDebugCodeLine(displayText),
      isActive: addr === (pc >>> 0),
      hasBreakpoint: breakpoints.has((addr & ~1) >>> 0),
    });
  }
  return lines;
}

function buildSourceLines(
  sourceLines: readonly string[],
  sourceLine: SourceLineResult | null,
  breakpoints: ReadonlyMap<number, number>
): DebugBufferLine[] {
  const activeLine = sourceLine?.found ? sourceLine.line : -1;
  const activePc = sourceLine?.found ? sourceLine.pc >>> 0 : null;
  return sourceLines.map((text, idx) => {
    const lineNumber = idx + 1;
    const isActive = lineNumber === activeLine;
    const bpSet = isActive && activePc !== null ? breakpoints.has((activePc & ~1) >>> 0) : false;
    return {
      key: `src_${lineNumber}`,
      kind: 'source',
      lineNumber,
      address: isActive ? activePc : null,
      symbol: '',
      rawHex: '',
      text,
      tokens: tokenizeDebugCodeLine(text),
      isActive,
      hasBreakpoint: bpSet,
    };
  });
}

function buildMixedLines(opts: {
  disasmRows: readonly DisasmRow[];
  sourceLines: readonly string[];
  sourceLine: SourceLineResult | null;
  pc: number;
  breakpoints: ReadonlyMap<number, number>;
}): DebugBufferLine[] {
  const { sourceLines, sourceLine, disasmRows, pc, breakpoints } = opts;
  if (!sourceLine?.found || sourceLines.length === 0) {
    return buildDisasmLines(disasmRows, pc, breakpoints, true);
  }
  const out: DebugBufferLine[] = [];
  const start = sourceLines.length <= 160 ? 0 : Math.max(0, sourceLine.line - 30);
  const end = sourceLines.length <= 160 ? sourceLines.length : Math.min(sourceLines.length, sourceLine.line + 30);
  const activePc = sourceLine.pc >>> 0;
  let insertedAsm = false;
  for (let i = start; i < end; i++) {
    const ln = i + 1;
    const text = sourceLines[i] ?? '';
    const isActive = ln === sourceLine.line;
    out.push({
      key: `mix_src_${ln}`,
      kind: 'header',
      lineNumber: ln,
      address: isActive ? activePc : null,
      symbol: '',
      rawHex: '',
      text,
      tokens: tokenizeDebugCodeLine(text),
      isActive,
      hasBreakpoint: isActive && breakpoints.has((activePc & ~1) >>> 0),
    });
    if (isActive && !insertedAsm) {
      insertedAsm = true;
      out.push(...buildDisasmLines(disasmRows, pc, breakpoints, false));
    }
  }
  if (!insertedAsm) out.push(...buildDisasmLines(disasmRows, pc, breakpoints, false));
  return out;
}

export interface MixedEditorModel {
  content: string;
  pcLine: number | null;
  breakpointLines: number[];
  addressesByLine: Array<number | null>;
}

/** Normalizes a workspace-relative source path by stripping a leading `./`. */
export function normalizeDebugSourcePath(raw: string): string {
  return raw.replace(/^\.\//, '').trim();
}

/** Builds a 1-based line-number to address lookup for a debug source file from DWARF line & backtrace frames. */
export function buildSourceLineAddressMap(
  targetPath: string,
  sourceLine: SourceLineResult | null,
  frames: ReadonlyArray<{ file?: string; line: number; pc: number }>
): Map<number, number> {
  const map = new Map<number, number>();
  const cleanTarget = normalizeDebugSourcePath(targetPath);
  if (sourceLine?.found && sourceLine.line > 0 && sourceLine.pc !== 0) {
    map.set(sourceLine.line, sourceLine.pc >>> 0);
  }
  for (const frame of frames) {
    if (!frame.file || frame.line <= 0) continue;
    if (!cleanTarget || normalizeDebugSourcePath(frame.file) === cleanTarget) {
      map.set(frame.line, frame.pc >>> 0);
    }
  }
  return map;
}

/** Converts mixed source + disassembly rows into a read-only CodeMirror model with breakpoint & PC mapping. */
export function buildMixedEditorModel(lines: readonly DebugBufferLine[]): MixedEditorModel {
  const textLines: string[] = [];
  const breakpointLines: number[] = [];
  const addressesByLine: Array<number | null> = [];
  let pcLine: number | null = null;

  lines.forEach((row, idx) => {
    const lineNo = idx + 1;
    if (row.kind === 'disasm') {
      const addrHex = row.address !== null ? formatHex32(row.address) : '';
      const bytes = row.rawHex ? `${row.rawHex.padEnd(12, ' ')} ` : '';
      const sym = row.symbol ? `<${row.symbol}> ` : '';
      textLines.push(`  ${addrHex}  ${bytes}${sym}${row.text}`);
    } else {
      textLines.push(row.text);
    }
    addressesByLine.push(row.address);
    if (row.hasBreakpoint) breakpointLines.push(lineNo);
    if (row.isActive && (row.kind === 'disasm' || pcLine === null)) {
      pcLine = lineNo;
    }
  });

  return {
    content: textLines.join('\n'),
    pcLine,
    breakpointLines,
    addressesByLine,
  };
}

export interface DebugEditorViewModel {
  hasContent: boolean;
  content: string;
  path: string;
  language: string;
  pcLine: number | null;
  breakpointLines: number[];
  addressesByLine: Map<number, number>;
}

/** Builds the unified CodeMirror view model for Debug Source and Mixed modes. */
export function buildDebugCodeEditorModel(opts: {
  mode: DebugCodeMode;
  sourceLines: readonly string[];
  codeLines: readonly DebugBufferLine[];
  sourceLine: SourceLineResult | null;
  frames: ReadonlyArray<{ file?: string; line: number; pc: number }>;
  breakpoints: ReadonlyMap<number, number>;
}): DebugEditorViewModel {
  const path = opts.sourceLine?.path ?? 'mixed.s';
  const language = opts.sourceLine?.path ? detectLanguageLabel(opts.sourceLine.path) : 'Assembly';
  if (opts.mode === 'mixed') {
    const mixed = buildMixedEditorModel(opts.codeLines);
    const addressesByLine = new Map<number, number>();
    mixed.addressesByLine.forEach((addr, idx) => {
      if (addr !== null) addressesByLine.set(idx + 1, addr);
    });
    return { hasContent: opts.codeLines.length > 0, content: mixed.content, path, language, pcLine: mixed.pcLine, breakpointLines: mixed.breakpointLines, addressesByLine };
  }
  const addressesByLine = buildSourceLineAddressMap(path, opts.sourceLine, opts.frames);
  const breakpointLines: number[] = [];
  for (const [line, addr] of addressesByLine.entries()) {
    if (opts.breakpoints.has((addr & ~1) >>> 0)) breakpointLines.push(line);
  }
  const pcLine = opts.sourceLine?.found && opts.sourceLine.line > 0 ? opts.sourceLine.line : null;
  return { hasContent: opts.sourceLines.length > 0, content: opts.sourceLines.join('\n'), path, language, pcLine, breakpointLines, addressesByLine };
}

/** Builds display rows for Source, Disasm, Mixed, or Decomp code buffer views. */
export function buildCodeBufferLines(opts: {
  mode: DebugCodeMode;
  disasmRows: readonly DisasmRow[];
  sourceLines: readonly string[];
  sourceLine: SourceLineResult | null;
  pc: number;
  breakpoints: ReadonlyMap<number, number>;
  fnName?: string;
}): DebugBufferLine[] {
  if (opts.mode === 'source') {
    return buildSourceLines(opts.sourceLines, opts.sourceLine, opts.breakpoints);
  }
  if (opts.mode === 'disasm') {
    return buildDisasmLines(opts.disasmRows, opts.pc, opts.breakpoints, false);
  }
  if (opts.mode === 'mixed') {
    return buildMixedLines(opts);
  }
  const lifted = decompileThumbRows(opts.disasmRows, opts.pc, opts.fnName);
  return lifted.lines.map((line) => {
    const comment = line.comment ? `  // ${line.comment}` : '';
    const fullText = `${line.code}${comment}`;
    return {
      key: `dec_${line.lineNumber}_${line.address}`,
      kind: 'decomp',
      lineNumber: line.lineNumber,
      address: line.address >>> 0,
      symbol: opts.disasmRows.find((row) => row.address === line.address)?.symbol ?? '',
      rawHex: formatHex32(line.address),
      text: fullText,
      tokens: tokenizeDebugCodeLine(fullText),
      isActive: lifted.activeLineNumber === line.lineNumber,
      hasBreakpoint: opts.breakpoints.has((line.address & ~1) >>> 0),
    };
  });
}
