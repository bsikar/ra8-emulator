import { WorkspaceEntryKind, type WorkspaceSearchResult, type WorkspaceTreeNode } from 'ra8-rpc-client';
import { describe, expect, it } from 'vitest';
import { buildWorkspaceTextSearchItems } from '../../../src/app/core/search/search-everywhere-helpers';
import type { EditorTab } from '../../../src/app/features/editor/workspace-editor-io';
import {
  ancestorsOf,
  buildBreadcrumbSegments,
  buildVisibleTreeRows,
  filterWorkspaceSearchResult,
  isHiddenToolPath,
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

  it('filters hidden tool and VCS directories from paths and search results', () => {
    expect(isHiddenToolPath('.ra8-history/0001.bin')).toBe(true);
    expect(isHiddenToolPath('sub\\.ra8-builds\\out.elf')).toBe(true);
    expect(isHiddenToolPath('.zig-cache/o/abc')).toBe(true);
    expect(isHiddenToolPath('.git/HEAD')).toBe(true);
    expect(isHiddenToolPath('node_modules/pkg/index.js')).toBe(true);
    expect(isHiddenToolPath('src/main.zig')).toBe(false);

    const raw: WorkspaceSearchResult = {
      truncated: false,
      searchedFiles: 5,
      skippedBinary: 0,
      fileCount: 5,
      matchCount: 5,
      resultsJson: '[]',
      results: [
        { path: '.ra8-history/0001.log', matches: [{ line: 1, column: 1, length: 4, preview: 'main history' }] },
        { path: '.ra8-builds/log.txt', matches: [{ line: 1, column: 1, length: 4, preview: 'main build' }] },
        { path: '.zig-cache/cache.txt', matches: [{ line: 1, column: 1, length: 4, preview: 'main cache' }] },
        { path: '.git/config', matches: [{ line: 1, column: 1, length: 4, preview: 'main branch' }] },
        { path: 'src/main.zig', matches: [{ line: 3, column: 5, length: 4, preview: 'pub fn main() void' }] },
      ],
    };

    const filtered = filterWorkspaceSearchResult(raw);
    expect(filtered.fileCount).toBe(1);
    expect(filtered.matchCount).toBe(1);
    expect(filtered.results.map((r) => r.path)).toEqual(['src/main.zig']);

    const items = buildWorkspaceTextSearchItems(raw, 'main', { regex: false, caseSensitive: false }, () => {});
    expect(items.map((i) => i.path)).toEqual(['src/main.zig']);
  });
});
