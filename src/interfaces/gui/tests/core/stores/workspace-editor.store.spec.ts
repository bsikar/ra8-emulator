import { TestBed } from '@angular/core/testing';
import {
  CAP_WORKSPACE,
  ErrorCode,
  RpcCallError,
  WorkspaceEntryKind,
  type WorkspaceMeta,
  type WorkspaceVersion,
} from 'ra8-rpc-client';
import { describe, expect, it } from 'vitest';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { WorkspaceEditorStore } from '../../../src/app/core/stores/workspace-editor.store';

function makeVersion(size: number, identity = 1n): WorkspaceVersion {
  return { kind: WorkspaceEntryKind.File, size: BigInt(size), modifiedNs: 10n, identity };
}

function createFakeEditorBackend() {
  const state = {
    savedText: '# Notes\ninitial\n',
    currentVersion: makeVersion(16, 1n),
    rejectNextSave: false,
  };
  const client = {
    workspaceTree: async () => ({
      count: 3,
      truncated: false,
      entriesJson: '[]',
      entries: [
        { path: 'notes.md', name: 'notes.md', kind: 'file' as const, size: 16, modified_ns: 1 },
        { path: 'src', name: 'src', kind: 'directory' as const, size: 0, modified_ns: 1 },
        { path: 'src/main.c', name: 'main.c', kind: 'file' as const, size: 22, modified_ns: 1 },
      ],
    }),
    workspaceMeta: async (p: string): Promise<WorkspaceMeta> => {
      if (p === 'assets/raw.dat') {
        return { kind: WorkspaceEntryKind.File, binary: true, size: 128n, modifiedNs: 1n, identity: 9n };
      }
      return {
        kind: WorkspaceEntryKind.File,
        binary: false,
        size: BigInt(state.savedText.length),
        modifiedNs: 10n,
        identity: state.currentVersion.identity,
      };
    },
    workspaceRead: async () => ({
      version: makeVersion(128, 9n),
      versionBytes: new Uint8Array(25),
      eof: true,
      bytes: new Uint8Array([0x89, 0x50, 0x4e, 0x47]),
    }),
    workspaceReadText: async () => ({
      version: state.currentVersion,
      versionBytes: new Uint8Array(25),
      eof: true,
      binary: false,
      bytes: new TextEncoder().encode(state.savedText),
    }),
    workspaceWrite: async (args: { bytes: Uint8Array }) => {
      if (state.rejectNextSave) throw new RpcCallError(ErrorCode.WorkspaceConflict, 0x0143, 7);
      state.savedText = new TextDecoder().decode(args.bytes);
      state.currentVersion = makeVersion(args.bytes.length, state.currentVersion.identity + 1n);
      return state.currentVersion;
    },
    workspaceSearch: async () => ({
      fileCount: 1,
      matchCount: 1,
      searchedFiles: 2,
      skippedBinary: 1,
      truncated: false,
      resultsJson: '[]',
      results: [{ path: 'notes.md', matches: [{ line: 2, column: 1, length: 7, preview: 'updated' }] }],
    }),
    workspaceCreateEntry: async () => makeVersion(0, 2n),
    workspaceMoveEntry: async () => makeVersion(16, 3n),
    workspaceDeleteEntry: async () => true,
  };
  return { state, client };
}

describe('WorkspaceEditorStore', () => {
  it('loads tree, opens text files, saves edits with version conflict handling, and handles binary + traversal', async () => {
    TestBed.configureTestingModule({});
    const rpc = TestBed.inject(RpcConnectionStore);
    const editor = TestBed.inject(WorkspaceEditorStore);
    const { state, client } = createFakeEditorBackend();

    rpc.serverCaps.set(CAP_WORKSPACE);
    Object.defineProperty(rpc, 'activeClient', { get: () => client });

    const tree = await editor.refreshTree();
    expect(tree.length).toBe(3);
    expect(editor.expandedDirs().has('src')).toBe(true);

    expect(await editor.openFile('../outside.txt')).toBeNull();
    expect(editor.fileError()).toContain('escapes the workspace root');

    const tab = await editor.openFile('notes.md');
    expect(tab?.kind).toBe('text');
    expect(tab?.language).toBe('Markdown');
    expect(tab?.dirty).toBe(false);

    editor.updateActiveContent('# Notes\nupdated\n');
    expect(editor.activeTab()?.dirty).toBe(true);
    expect(await editor.saveTab()).toBe(true);
    expect(editor.activeTab()?.dirty).toBe(false);
    expect(state.savedText).toBe('# Notes\nupdated\n');

    editor.updateActiveContent('# Notes\nconflict edit\n');
    state.rejectNextSave = true;
    expect(await editor.saveTab()).toBe(false);
    expect(editor.activeTab()?.saveError).toContain('changed on disk');
    editor.revertActiveTab();
    expect(editor.activeTab()?.dirty).toBe(false);

    const binTab = await editor.openFile('assets/raw.dat');
    expect(binTab?.kind).toBe('binary');
    expect(editor.fileError()).toBeNull();

    const search = await editor.runSearch('updated');
    expect(search?.matchCount).toBe(1);
    expect(search?.results[0]?.path).toBe('notes.md');

    expect(await editor.createFolder('src/hal')).toBe('src/hal');
    expect(editor.expandedDirs().has('src/hal')).toBe(true);

    expect(await editor.moveEntry('notes.md', 'docs/notes.md')).toBe('docs/notes.md');
    expect(editor.tabs().some((t) => t.path === 'docs/notes.md')).toBe(true);
    expect(editor.tabs().some((t) => t.path === 'notes.md')).toBe(false);

    expect(await editor.deleteEntry('docs/notes.md')).toBe(true);
    expect(editor.tabs().some((t) => t.path === 'docs/notes.md')).toBe(false);
  });
});
