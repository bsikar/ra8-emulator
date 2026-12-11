import { WorkspaceEntryKind, type WorkspaceTreeNode } from 'ra8-rpc-client';
import { describe, expect, it } from 'vitest';
import type { EditorTab } from '../../../src/app/features/editor/workspace-editor-io';
import {
  ancestorsOf,
  buildBreadcrumbSegments,
  buildVisibleTreeRows,
  joinWorkspacePath,
  parentDirOf,
  pruneExpandedDirsOnDelete,
  rewriteExpandedDirsOnMove,
  rewriteTabOnMove,
} from '../../../src/app/features/editor/workspace-tree-helpers';

function makeTab(path: string, language = 'C'): EditorTab {
  return {
    path,
    name: path.split('/').pop() ?? path,
    kind: 'text',
    language,
    content: 'int x = 1;',
    savedContent: 'int x = 1;',
    dirty: false,
    saving: false,
    sizeBytes: 10,
    version: { kind: WorkspaceEntryKind.File, size: 10n, modifiedNs: 1n, identity: 1n },
    saveError: null,
    lastSavedIso: null,
  };
}

describe('workspace-tree-helpers', () => {
  it('computes parent dirs, ancestors, joined paths, and breadcrumb segments', () => {
    expect(parentDirOf('src/drivers/uart.c')).toBe('src/drivers');
    expect(parentDirOf('notes.md')).toBe('');
    expect(ancestorsOf('src/drivers/uart.c')).toEqual(['src', 'src/drivers']);
    expect(joinWorkspacePath('src/drivers', 'spi.c')).toBe('src/drivers/spi.c');
    expect(joinWorkspacePath('', 'README.md')).toBe('README.md');

    expect(buildBreadcrumbSegments('src/drivers/uart.c')).toEqual([
      { label: 'src', path: 'src', isLast: false },
      { label: 'drivers', path: 'src/drivers', isLast: false },
      { label: 'uart.c', path: 'src/drivers/uart.c', isLast: true },
    ]);
  });

  it('flattens nested tree rows respecting expanded ancestor folders', () => {
    const entries: WorkspaceTreeNode[] = [
      { path: 'src', name: 'src', kind: 'directory', size: 0, modified_ns: 1 },
      { path: 'src/hal', name: 'hal', kind: 'directory', size: 0, modified_ns: 1 },
      { path: 'src/hal/uart.c', name: 'uart.c', kind: 'file', size: 12, modified_ns: 1 },
      { path: 'src/main.c', name: 'main.c', kind: 'file', size: 20, modified_ns: 1 },
      { path: 'README.md', name: 'README.md', kind: 'file', size: 10, modified_ns: 1 },
    ];

    const collapsed = buildVisibleTreeRows(entries, new Set());
    expect(collapsed.map((r) => r.node.path)).toEqual(['src', 'README.md']);

    const srcOnly = buildVisibleTreeRows(entries, new Set(['src']));
    expect(srcOnly.map((r) => ({ path: r.node.path, depth: r.depth, expanded: r.expanded }))).toEqual([
      { path: 'src', depth: 0, expanded: true },
      { path: 'src/hal', depth: 1, expanded: false },
      { path: 'src/main.c', depth: 1, expanded: false },
      { path: 'README.md', depth: 0, expanded: false },
    ]);

    const allOpen = buildVisibleTreeRows(entries, new Set(['src', 'src/hal']));
    expect(allOpen.map((r) => r.node.path)).toEqual(['src', 'src/hal', 'src/hal/uart.c', 'src/main.c', 'README.md']);
  });

  it('rewrites open editor tabs and expanded dirs on move/rename and prunes on delete', () => {
    const renamed = rewriteTabOnMove(makeTab('src/main.c', 'C'), 'src/main.c', 'src/app.zig');
    expect(renamed.path).toBe('src/app.zig');
    expect(renamed.name).toBe('app.zig');
    expect(renamed.language).toBe('Zig');

    const movedUnderDir = rewriteTabOnMove(makeTab('src/hal/uart.c'), 'src/hal', 'lib/drivers');
    expect(movedUnderDir.path).toBe('lib/drivers/uart.c');
    expect(movedUnderDir.name).toBe('uart.c');

    const untouched = rewriteTabOnMove(makeTab('notes.md', 'Markdown'), 'src/hal', 'lib/drivers');
    expect(untouched.path).toBe('notes.md');

    const nextDirs = rewriteExpandedDirsOnMove(new Set(['src', 'src/hal', 'src/hal/sub']), 'src/hal', 'lib/drivers');
    expect(nextDirs.has('lib')).toBe(true);
    expect(nextDirs.has('lib/drivers')).toBe(true);
    expect(nextDirs.has('lib/drivers/sub')).toBe(true);
    expect(nextDirs.has('src/hal')).toBe(false);

    const pruned = pruneExpandedDirsOnDelete(nextDirs, 'lib/drivers');
    expect(pruned.has('lib/drivers')).toBe(false);
    expect(pruned.has('lib/drivers/sub')).toBe(false);
    expect(pruned.has('lib')).toBe(true);
  });
});
