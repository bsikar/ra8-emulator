import { TestBed } from '@angular/core/testing';
import { CAP_BUILD, CAP_WORKSPACE } from 'ra8-rpc-client';
import { describe, expect, it, vi } from 'vitest';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { BuildStore } from '../../../src/app/core/stores/build.store';
import {
  matchesDiagnosticPath,
  parseBuildResultSummary,
  parseDiagnosticLines,
  stripSeverityPrefix,
} from '../../../src/app/core/stores/build-diagnostics';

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

  it('classifies Zig note/info diagnostics as note and strips duplicate severity prefixes', () => {
    const out = parseDiagnosticLines(
      [
        'src/main.zig:14:5: error: error: no field named foo',
        'src/dap.zig:1:1: note: struct declared here',
        '{"file":"src/dap.zig","line":2,"col":1,"severity":"info","message":"note: extra hint"}',
      ].join('\n')
    );
    expect(out).toEqual([
      { path: 'src/main.zig', line: 14, col: 5, severity: 'error', message: 'no field named foo' },
      { path: 'src/dap.zig', line: 1, col: 1, severity: 'note', message: 'struct declared here' },
      { path: 'src/dap.zig', line: 2, col: 1, severity: 'note', message: 'extra hint' },
    ]);
    expect(stripSeverityPrefix('error: bad')).toBe('bad');
  });

  it('formats daemon build_completed JSON result into a concise human-readable summary', () => {
    const raw = JSON.stringify({
      id: 2,
      state: 'succeeded',
      failure: '',
      exit_code: 0,
      step: 'install',
      compiler_version: '0.17.0',
      directory: '.ra8-builds/abc123',
      artifact: '',
    });
    const { parsed, summaryLine } = parseBuildResultSummary(raw);
    expect(parsed?.id).toBe(2);
    expect(parsed?.directory).toBe('.ra8-builds/abc123');
    expect(summaryLine).toBe('Build #2 succeeded (exit 0 · Zig 0.17.0 · step install)');
  });

  it('discovers built ELF, logs concise summary instead of raw JSON, and clears state on disconnect', async () => {
    TestBed.configureTestingModule({});
    const rpc = TestBed.inject(RpcConnectionStore);
    const build = TestBed.inject(BuildStore);
    const fakeClient = {
      workspaceTree: vi.fn().mockResolvedValue({
        count: 1,
        truncated: false,
        entriesJson: '[]',
        entries: [{ path: 'bin/app.elf', name: 'app.elf', kind: 'file', size: 1024, modified_ns: 1 }],
      }),
    };
    rpc.connectionState.set('connected');
    rpc.serverCaps.set(CAP_BUILD | CAP_WORKSPACE);
    Object.defineProperty(rpc, 'activeClient', { configurable: true, get: () => fakeClient });

    rpc.buildCompleted$.next({
      id: 2n,
      done: true,
      result: JSON.stringify({
        id: 2,
        state: 'succeeded',
        exit_code: 0,
        step: 'install',
        compiler_version: '0.17.0',
        directory: '.ra8-builds/abc123',
        artifact: '',
      }),
    });
    for (let i = 0; i < 6; i++) await Promise.resolve();

    expect(build.logs().some((l) => l.text === 'Build #2 succeeded (exit 0 · Zig 0.17.0 · step install)')).toBe(true);
    expect(build.logs().some((l) => l.text.includes('compiler_version'))).toBe(false);
    expect(build.builtArtifactPath()).toBe('.ra8-builds/abc123/out/bin/app.elf');

    rpc.disconnected$.next();
    expect(build.status()).toBe('succeeded');
    expect(build.logs().length).toBeGreaterThan(0);
    expect(build.builtArtifactPath()).toBe('.ra8-builds/abc123/out/bin/app.elf');
  });
});
