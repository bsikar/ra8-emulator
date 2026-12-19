export type ProblemSeverity = 'error' | 'warning' | 'note';

export interface BuildProblem {
  path: string;
  line: number;
  col: number;
  severity: ProblemSeverity;
  message: string;
}

export interface ParsedBuildResult {
  id?: number;
  state?: string;
  failure?: string;
  exitCode?: number;
  step?: string;
  compilerVersion?: string;
  directory?: string;
  artifact?: string;
}

const COMPILER_LINE_RE = /^(.+?):(\d+):(\d+):\s*(fatal error|error|warning|note|info):\s*(.+)$/i;
const LEADING_SEV_PREFIX_RE = /^(?:fatal error|error|warning|note|info):\s*/i;

function normalizeSeverity(raw: string): ProblemSeverity {
  const lower = raw.toLowerCase();
  if (lower.includes('note') || lower.includes('info')) return 'note';
  if (lower.includes('warn')) return 'warning';
  return 'error';
}

export function stripSeverityPrefix(msg: string): string {
  return msg.trim().replace(LEADING_SEV_PREFIX_RE, '').trim();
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
    const msg = typeof rec['message'] === 'string' ? stripSeverityPrefix(rec['message']) : '';
    if (!rawPath || !Number.isFinite(lineNum) || lineNum < 1 || !msg) return null;
    return {
      path: normalizePath(rawPath),
      line: Math.floor(lineNum),
      col: Number.isFinite(colNum) && colNum >= 1 ? Math.floor(colNum) : 1,
      severity: normalizeSeverity(sevRaw),
      message: msg,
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
    const message = stripSeverityPrefix(match[5] ?? '');
    if (path && Number.isFinite(line) && line >= 1 && message) {
      out.push({ path, line, col: Number.isFinite(col) && col >= 1 ? col : 1, severity: sev, message });
    }
  }
  return out;
}

/** Parse a daemon build_completed JSON result string into structured metadata and a concise summary line. */
export function parseBuildResultSummary(raw: string): { parsed: ParsedBuildResult | null; summaryLine: string } {
  const trimmed = raw.trim();
  if (!trimmed) return { parsed: null, summaryLine: '' };
  if (trimmed.startsWith('{') && trimmed.endsWith('}')) {
    try {
      const obj: unknown = JSON.parse(trimmed);
      if (obj && typeof obj === 'object' && !Array.isArray(obj)) {
        const rec = obj as Record<string, unknown>;
        const isBuildRec = 'state' in rec || 'exit_code' in rec || 'compiler_version' in rec || 'directory' in rec;
        if (isBuildRec) {
          const parsed: ParsedBuildResult = {
            id: typeof rec['id'] === 'number' ? rec['id'] : undefined,
            state: typeof rec['state'] === 'string' ? rec['state'] : undefined,
            failure: typeof rec['failure'] === 'string' ? rec['failure'] : undefined,
            exitCode: typeof rec['exit_code'] === 'number' ? rec['exit_code'] : undefined,
            step: typeof rec['step'] === 'string' ? rec['step'] : undefined,
            compilerVersion: typeof rec['compiler_version'] === 'string' ? rec['compiler_version'] : undefined,
            directory: typeof rec['directory'] === 'string' ? rec['directory'] : undefined,
            artifact: typeof rec['artifact'] === 'string' ? rec['artifact'] : undefined,
          };
          const head = parsed.id !== undefined ? `Build #${parsed.id} ${parsed.state ?? 'done'}` : `Build ${parsed.state ?? 'done'}`;
          const meta: string[] = [];
          if (parsed.exitCode !== undefined) meta.push(`exit ${parsed.exitCode}`);
          if (parsed.compilerVersion) meta.push(`Zig ${parsed.compilerVersion}`);
          if (parsed.step) meta.push(`step ${parsed.step}`);
          if (parsed.failure) meta.push(parsed.failure);
          const summaryLine = meta.length > 0 ? `${head} (${meta.join(' · ')})` : head;
          return { parsed, summaryLine };
        }
      }
    } catch (err) {
      void err;
    }
  }
  return { parsed: null, summaryLine: trimmed };
}

/** Check whether a diagnostic problem belongs to the open editor path. */
export function matchesDiagnosticPath(problemPath: string, editorPath: string): boolean {
  const a = normalizePath(problemPath);
  const b = normalizePath(editorPath);
  return a === b || a.endsWith(`/${b}`) || b.endsWith(`/${a}`);
}
