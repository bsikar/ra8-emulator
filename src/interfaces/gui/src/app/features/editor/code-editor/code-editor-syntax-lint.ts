import type { CodeDiagnosticMarker } from './code-editor-gutters';

type LintMode = 'zig' | 'c' | 'json' | 'none';

interface OpenDelim {
  ch: '(' | '[' | '{';
  line: number;
  col: number;
}

const MAX_MARKERS = 20;
const MATCH_CLOSE: Record<string, string> = { '(': ')', '[': ']', '{': '}' };
const OPEN_OF_CLOSE: Record<string, '(' | '[' | '{'> = { ')': '(', ']': '[', '}': '{' };

function detectLintMode(path: string, language: string): LintMode {
  const base = path.split(/[\\/]/).pop() ?? '';
  const dot = base.lastIndexOf('.');
  const ext = dot > 0 ? base.slice(dot + 1).toLowerCase() : '';
  const lang = language.trim().toLowerCase();
  if (ext === 'zig' || lang === 'zig') return 'zig';
  if (ext === 'json' || lang === 'json') return 'json';
  if (
    ext === 'c' || ext === 'h' || ext === 'cc' || ext === 'cpp' || ext === 'cxx' ||
    ext === 'hpp' || ext === 'hh' || ext === 'hxx' || ext === 'js' || ext === 'ts' ||
    lang === 'c' || lang === 'c header' || lang === 'c++' || lang === 'c++ header' ||
    lang === 'javascript' || lang === 'typescript'
  ) {
    return 'c';
  }
  return 'none';
}

/** Computes a token/range offset span within `lineText` for wavy diagnostic squiggles. */
export function computeDiagnosticSpan(lineText: string, col?: number): { startOff: number; endOff: number } {
  const len = lineText.length;
  if (len === 0 || lineText.search(/\S/) < 0) return { startOff: 0, endOff: 0 };
  if (col !== undefined && Number.isFinite(col) && col >= 1 && col <= len) {
    const start = Math.floor(col) - 1;
    const isWord = (c: string) => /[A-Za-z0-9_]/.test(c);
    if (isWord(lineText[start] ?? '')) {
      let s = start;
      let e = start + 1;
      while (s > 0 && isWord(lineText[s - 1] ?? '')) s -= 1;
      while (e < len && isWord(lineText[e] ?? '')) e += 1;
      return { startOff: s, endOff: e };
    }
    return { startOff: start, endOff: Math.min(len, start + 1) };
  }
  const first = lineText.search(/\S/);
  if (first < 0) return { startOff: 0, endOff: 0 };
  let last = len;
  while (last > first && /\s/.test(lineText[last - 1] ?? '')) last -= 1;
  return { startOff: first, endOff: last };
}

function offsetToLineCol(source: string, offset: number): { line: number; col: number } {
  const clamped = Math.max(0, Math.min(source.length, offset));
  let line = 1;
  let col = 1;
  for (let i = 0; i < clamped; i++) {
    if (source[i] === '\n') { line += 1; col = 1; } else { col += 1; }
  }
  return { line, col };
}

function lintJson(source: string): CodeDiagnosticMarker[] {
  if (!source.trim()) return [];
  try {
    JSON.parse(source);
    return [];
  } catch (err) {
    const message = err instanceof Error ? err.message : String(err);
    const lineColMatch = /line\s+(\d+)(?:\s+column\s+(\d+))?/i.exec(message);
    if (lineColMatch?.[1]) {
      const line = Math.max(1, Number.parseInt(lineColMatch[1], 10));
      const col = lineColMatch[2] ? Math.max(1, Number.parseInt(lineColMatch[2], 10)) : 1;
      return [{ line, col, severity: 'error', message }];
    }
    const posMatch = /at\s+position\s+(\d+)/i.exec(message);
    if (posMatch?.[1]) {
      const { line, col } = offsetToLineCol(source, Number.parseInt(posMatch[1], 10));
      return [{ line, col, severity: 'error', message }];
    }
    const emptyVal = /:\s*([}\],])/.exec(source);
    if (emptyVal) {
      const tokIdx = emptyVal.index + emptyVal[0].length - 1;
      const { line, col } = offsetToLineCol(source, tokIdx);
      return [{ line, col, severity: 'error', message }];
    }
    return [{ line: 1, col: 1, severity: 'error', message }];
  }
}

function scanQuotedLiteral(
  source: string,
  startIdx: number,
  startCol: number,
  quote: '"' | "'"
): { nextIdx: number; nextCol: number; closed: boolean } {
  let i = startIdx + 1;
  let col = startCol + 1;
  while (i < source.length && source[i] !== '\n') {
    if (source[i] === '\\' && i + 1 < source.length) {
      i += 2;
      col += 2;
      continue;
    }
    if (source[i] === quote) {
      return { nextIdx: i + 1, nextCol: col + 1, closed: true };
    }
    i += 1;
    col += 1;
  }
  return { nextIdx: i, nextCol: col, closed: false };
}

function scanCodeSyntax(source: string, mode: 'zig' | 'c'): CodeDiagnosticMarker[] {
  const markers: CodeDiagnosticMarker[] = [];
  const stack: OpenDelim[] = [];
  let line = 1;
  let col = 1;
  let inBlockComment: { line: number; col: number } | null = null;
  let i = 0;

  const push = (m: CodeDiagnosticMarker) => {
    if (markers.length < MAX_MARKERS) markers.push(m);
  };

  while (i < source.length) {
    const ch = source[i] ?? '';
    const next = source[i + 1] ?? '';
    if (inBlockComment) {
      if (ch === '*' && next === '/') { inBlockComment = null; i += 2; col += 2; continue; }
      if (ch === '\n') { line += 1; col = 1; } else { col += 1; }
      i += 1;
      continue;
    }
    if (ch === '/' && next === '/') {
      while (i < source.length && source[i] !== '\n') i += 1;
      continue;
    }
    if (mode === 'c' && ch === '/' && next === '*') {
      inBlockComment = { line, col };
      i += 2;
      col += 2;
      continue;
    }
    if (mode === 'zig' && ch === '\\' && next === '\\') {
      while (i < source.length && source[i] !== '\n') i += 1;
      continue;
    }
    if (ch === '"' || ch === "'") {
      const res = scanQuotedLiteral(source, i, col, ch);
      if (!res.closed) {
        const msg = ch === '"' ? 'Unterminated string literal' : 'Unterminated character literal';
        push({ line, col, severity: 'error', message: msg });
      }
      i = res.nextIdx;
      col = res.nextCol;
      continue;
    }
    if (ch === '(' || ch === '[' || ch === '{') {
      stack.push({ ch, line, col });
    } else if (ch === ')' || ch === ']' || ch === '}') {
      const open = stack.pop();
      if (!open) push({ line, col, severity: 'error', message: `Unexpected '${ch}'` });
      else if (open.ch !== OPEN_OF_CLOSE[ch]) {
        push({ line, col, severity: 'error', message: `Expected '${MATCH_CLOSE[open.ch]}', found '${ch}'` });
      }
    }
    if (ch === '\n') { line += 1; col = 1; } else { col += 1; }
    i += 1;
  }

  if (inBlockComment) {
    push({ line: inBlockComment.line, col: inBlockComment.col, severity: 'error', message: "Unclosed '/*' comment" });
  }
  while (stack.length > 0) {
    const open = stack.pop()!;
    push({ line: open.line, col: open.col, severity: 'error', message: `Unclosed '${open.ch}'` });
  }
  return markers;
}

/** Fast client-side syntax check for Zig, C/C++/JS/TS, and JSON while editing. */
export function lintSourceSyntax(source: string, path: string, language: string): CodeDiagnosticMarker[] {
  const mode = detectLintMode(path, language);
  if (mode === 'none') return [];
  if (mode === 'json') return lintJson(source);
  return scanCodeSyntax(source, mode);
}
