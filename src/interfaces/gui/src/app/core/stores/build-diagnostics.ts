export type ProblemSeverity = 'error' | 'warning';

export interface BuildProblem {
  path: string;
  line: number;
  col: number;
  severity: ProblemSeverity;
  message: string;
}

const COMPILER_LINE_RE = /^(.+?):(\d+):(\d+):\s*(error|warning|fatal error):\s*(.+)$/i;

function normalizeSeverity(raw: string): ProblemSeverity {
  return raw.toLowerCase().includes('warn') ? 'warning' : 'error';
}

function normalizePath(raw: string): string {
  return raw.trim().replace(/\\/g, '/').replace(/^\.\//, '');
}

function parseJsonDiagnostic(trimmed: string): BuildProblem | null {
  if (!trimmed.startsWith('{') || !trimmed.endsWith('}')) return null;
  try {
    const parsed: unknown = JSON.parse(trimmed);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
    const rec = parsed as Record<string, unknown>;
    const rawPath = typeof rec['file'] === 'string' ? rec['file'] : typeof rec['path'] === 'string' ? rec['path'] : '';
    const lineNum = typeof rec['line'] === 'number' ? rec['line'] : Number(rec['line']);
    const colNum = typeof rec['col'] === 'number' ? rec['col'] : typeof rec['column'] === 'number' ? rec['column'] : 1;
    const sevRaw = typeof rec['severity'] === 'string' ? rec['severity'] : typeof rec['level'] === 'string' ? rec['level'] : 'error';
    const msg = typeof rec['message'] === 'string' ? rec['message'] : '';
    if (!rawPath || !Number.isFinite(lineNum) || lineNum < 1 || !msg) return null;
    return {
      path: normalizePath(rawPath),
      line: Math.floor(lineNum),
      col: Number.isFinite(colNum) && colNum >= 1 ? Math.floor(colNum) : 1,
      severity: normalizeSeverity(sevRaw),
      message: msg.trim(),
    };
  } catch (err) {
    void err;
    return null;
  }
}

/** Parse compiler stdout/stderr lines or JSON diagnostic lines into structured problems. */
export function parseDiagnosticLines(text: string): BuildProblem[] {
  const out: BuildProblem[] = [];
  for (const rawLine of text.split(/\r?\n/)) {
    const trimmed = rawLine.trim();
    if (!trimmed) continue;
    const fromJson = parseJsonDiagnostic(trimmed);
    if (fromJson) {
      out.push(fromJson);
      continue;
    }
    const match = COMPILER_LINE_RE.exec(trimmed);
    if (!match) continue;
    const path = normalizePath(match[1] ?? '');
    const line = Number.parseInt(match[2] ?? '', 10);
    const col = Number.parseInt(match[3] ?? '1', 10);
    const sev = normalizeSeverity(match[4] ?? 'error');
    const message = (match[5] ?? '').trim();
    if (path && Number.isFinite(line) && line >= 1 && message) {
      out.push({ path, line, col: Number.isFinite(col) && col >= 1 ? col : 1, severity: sev, message });
    }
  }
  return out;
}

/** Check whether a diagnostic problem belongs to the open editor path. */
export function matchesDiagnosticPath(problemPath: string, editorPath: string): boolean {
  const a = normalizePath(problemPath);
  const b = normalizePath(editorPath);
  return a === b || a.endsWith(`/${b}`) || b.endsWith(`/${a}`);
}
