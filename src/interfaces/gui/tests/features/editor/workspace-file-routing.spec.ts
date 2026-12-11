import { describe, expect, it } from 'vitest';
import { ErrorCode, RpcCallError, WorkspaceEntryKind } from 'ra8-rpc-client';
import {
  classifyWorkspaceFile,
  detectLanguageLabel,
  formatWorkspaceRpcError,
  hasElfMagic,
  validateWorkspaceRelativePath,
} from '../../../src/app/features/editor/workspace-file-routing';

describe('workspace-file-routing', () => {
  it('validates confined relative paths and rejects traversal and absolute paths', () => {
    expect(validateWorkspaceRelativePath('notes.md')).toEqual({ ok: true, path: 'notes.md' });
    expect(validateWorkspaceRelativePath('./src/main.c')).toEqual({ ok: true, path: 'src/main.c' });
    expect(validateWorkspaceRelativePath('src\\nested\\app.h')).toEqual({
      ok: true,
      path: 'src/nested/app.h',
    });

    expect(validateWorkspaceRelativePath('../outside.txt').ok).toBe(false);
    expect(validateWorkspaceRelativePath('src/../../etc/passwd').ok).toBe(false);
    expect(validateWorkspaceRelativePath('/etc/passwd').ok).toBe(false);
    expect(validateWorkspaceRelativePath('~/secret.txt').ok).toBe(false);
    expect(validateWorkspaceRelativePath('C:\\Windows\\win.ini').ok).toBe(false);
    expect(validateWorkspaceRelativePath('bad\0name.c').ok).toBe(false);
    expect(validateWorkspaceRelativePath('   ').ok).toBe(false);
  });

  it('routes text, ELF, board, and non-ELF binary files accurately', () => {
    const textMeta = {
      kind: WorkspaceEntryKind.File,
      binary: false,
      size: 24n,
      modifiedNs: 0n,
      identity: 1n,
    };
    const binMeta = { ...textMeta, binary: true };
    const elfHead = new Uint8Array([0x7f, 0x45, 0x4c, 0x46]);
    const pngHead = new Uint8Array([0x89, 0x50, 0x4e, 0x47]);

    expect(hasElfMagic(elfHead)).toBe(true);
    expect(hasElfMagic(pngHead)).toBe(false);

    expect(classifyWorkspaceFile('notes.md', { meta: textMeta })).toBe('text');
    expect(classifyWorkspaceFile('src/main.c', { meta: textMeta })).toBe('text');
    expect(classifyWorkspaceFile('build/blink.elf', { meta: binMeta, headBytes: elfHead })).toBe('elf');
    expect(classifyWorkspaceFile('firmware_no_ext', { meta: binMeta, headBytes: elfHead })).toBe('elf');
    expect(classifyWorkspaceFile('ek_ra8d2.board', { meta: textMeta })).toBe('board');
    expect(classifyWorkspaceFile('assets/logo.png', { meta: binMeta, headBytes: pngHead })).toBe('binary');
    expect(classifyWorkspaceFile('blob.dat', { meta: binMeta, headBytes: pngHead })).toBe('binary');
    expect(classifyWorkspaceFile('bad.bin', { meta: textMeta, treatBinAsFirmware: true })).toBe('elf');
  });

  it('detects language labels and formats workspace RPC error codes clearly', () => {
    expect(detectLanguageLabel('notes.md')).toBe('Markdown');
    expect(detectLanguageLabel('src/main.c')).toBe('C');
    expect(detectLanguageLabel('src/app.zig')).toBe('Zig');
    expect(detectLanguageLabel('Makefile')).toBe('Build');
    expect(detectLanguageLabel('README')).toBe('Plain Text');

    expect(
      formatWorkspaceRpcError(new RpcCallError(ErrorCode.WorkspaceInvalidPath, 0x0150, 1), '../x')
    ).toContain('escapes the workspace root');
    expect(
      formatWorkspaceRpcError(new RpcCallError(ErrorCode.WorkspaceConflict, 0x0143, 2), 'notes.md')
    ).toContain('changed on disk');
    expect(
      formatWorkspaceRpcError(new RpcCallError(ErrorCode.WorkspaceNotFound, 0x0150, 3), 'missing.c')
    ).toContain('not found');
  });
});
