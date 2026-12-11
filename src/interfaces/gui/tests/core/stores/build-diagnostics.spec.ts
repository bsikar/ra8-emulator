import { describe, expect, it } from 'vitest';
import { matchesDiagnosticPath, parseDiagnosticLines } from '../../../src/app/core/stores/build-diagnostics';

describe('build-diagnostics', () => {
  it('parses compiler error and warning lines with normalized paths', () => {
    const out = parseDiagnosticLines(
      [
        './src\\main.c:42:9: error: undeclared identifier "foo"',
        'firmware/bsp.zig:18:3: warning: unused local variable',
        'non diagnostic log line',
      ].join('\n')
    );
    expect(out).toEqual([
      {
        path: 'src/main.c',
        line: 42,
        col: 9,
        severity: 'error',
        message: 'undeclared identifier "foo"',
      },
      {
        path: 'firmware/bsp.zig',
        line: 18,
        col: 3,
        severity: 'warning',
        message: 'unused local variable',
      },
    ]);
  });

  it('parses structured JSON diagnostics and matches workspace editor paths', () => {
    const out = parseDiagnosticLines(
      '{"file":"./firmware/call_tree.zig","line":12,"column":4,"severity":"warning","message":"shadowed symbol"}'
    );
    expect(out).toEqual([
      {
        path: 'firmware/call_tree.zig',
        line: 12,
        col: 4,
        severity: 'warning',
        message: 'shadowed symbol',
      },
    ]);
    expect(matchesDiagnosticPath('src/app/main.c', 'app/main.c')).toBe(true);
    expect(matchesDiagnosticPath('app/main.c', './src/app/main.c')).toBe(true);
    expect(matchesDiagnosticPath('src/other.c', 'src/main.c')).toBe(false);
  });
});
