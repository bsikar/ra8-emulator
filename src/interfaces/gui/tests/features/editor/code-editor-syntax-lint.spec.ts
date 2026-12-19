import { describe, expect, it } from 'vitest';
import {
  computeDiagnosticSpan,
  lintSourceSyntax,
} from '../../../src/app/features/editor/code-editor/code-editor-syntax-lint';

describe('code-editor-syntax-lint', () => {
  it('returns zero markers for clean Zig and C source including comments and strings', () => {
    const zig = [
      'const msg = "unclosed { in string";',
      '// comment with ( and ] ignored',
      '\\\\multiline string { ignored',
      'pub fn main() void {',
      '  const x: u32 = 1;',
      '  _ = x;',
      '}',
    ].join('\n');
    expect(lintSourceSyntax(zig, 'src/main.zig', 'Zig')).toEqual([]);

    const c = [
      '/* block comment { ( ignored */',
      'int main(void) { return 0; }',
    ].join('\n');
    expect(lintSourceSyntax(c, 'src/main.c', 'C')).toEqual([]);
  });

  it('flags mismatched, unexpected, and unclosed delimiters plus unterminated strings and comments', () => {
    const mismatched = 'fn foo() { const a = [1, 2); }';
    const res1 = lintSourceSyntax(mismatched, 'src/foo.zig', 'Zig');
    expect(res1.some((m) => m.message.includes("Expected ']', found ')'"))).toBe(true);

    const extra = 'fn foo() {} }';
    expect(lintSourceSyntax(extra, 'src/foo.zig', 'Zig')[0]?.message).toBe("Unexpected '}'");

    const unclosed = 'fn foo() {\n  return 0;\n';
    const res3 = lintSourceSyntax(unclosed, 'src/foo.zig', 'Zig');
    expect(res3).toEqual([{ line: 1, col: 10, severity: 'error', message: "Unclosed '{'" }]);

    const badStr = 'const s = "hello\n';
    expect(lintSourceSyntax(badStr, 'src/foo.zig', 'Zig')[0]?.message).toBe('Unterminated string literal');

    const badComment = '/* open comment\nint x = 1;';
    expect(lintSourceSyntax(badComment, 'src/foo.c', 'C')[0]?.message).toBe("Unclosed '/*' comment");

    const badChar = "const ch = 'a\n";
    expect(lintSourceSyntax(badChar, 'src/foo.zig', 'Zig')[0]?.message).toBe('Unterminated character literal');
  });

  it('validates JSON including multiline position mapping and skips plain text / markdown / assembly', () => {
    expect(lintSourceSyntax('{"ok": true}', 'config.json', 'JSON')).toEqual([]);
    const badJson = lintSourceSyntax('{\n  "ok": }\n', 'config.json', 'JSON');
    expect(badJson.length).toBe(1);
    expect(badJson[0]?.severity).toBe('error');
    expect(badJson[0]?.line).toBe(2);

    const missingComma = lintSourceSyntax('{\n  "ok": 1\n  "bad": 2\n}', 'config.json', 'JSON');
    expect(missingComma[0]?.line).toBe(3);

    expect(lintSourceSyntax('((({{{', 'notes.md', 'Markdown')).toEqual([]);
    expect(lintSourceSyntax('((({{{', 'boot.s', 'Assembly')).toEqual([]);
  });

  it('computes identifier-aligned squiggle spans from compiler column numbers', () => {
    expect(computeDiagnosticSpan('  return self.frontlight;', 15)).toEqual({ startOff: 14, endOff: 24 });
    expect(computeDiagnosticSpan('  return x;', undefined)).toEqual({ startOff: 2, endOff: 11 });
    expect(computeDiagnosticSpan('   ', 1)).toEqual({ startOff: 0, endOff: 0 });
  });
});
