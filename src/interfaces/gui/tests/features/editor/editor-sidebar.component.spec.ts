import { TestBed } from '@angular/core/testing';
import { provideRouter, Router } from '@angular/router';
import { CAP_WORKSPACE, WorkspaceCreateKind, WorkspaceEntryKind, type WorkspaceTreeNode } from 'ra8-rpc-client';
import { describe, expect, it } from 'vitest';
import { appRoutes } from '../../../src/app/app.routes';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { WorkspaceEditorStore } from '../../../src/app/core/stores/workspace-editor.store';
import { WorkspaceExplorerStore } from '../../../src/app/core/stores/workspace-explorer.store';
import { EditorSidebarComponent } from '../../../src/app/features/editor/editor-sidebar.component';
import { WorkbenchLayoutStore } from '../../../src/app/workbench/workbench-layout.store';

function createCrudClient() {
  const files = new Map<string, string>([
    ['src/main.c', 'int main(void) { return 0; }\n'],
    ['notes.md', '# Notes\n'],
    ['.ra8-builds/hash/result.json', '{}'],
  ]);
  const dirs = new Set<string>(['src', '.ra8-builds']);
  const deletedCalls: string[] = [];

  const buildTree = (): WorkspaceTreeNode[] => {
    const out: WorkspaceTreeNode[] = [];
    for (const d of Array.from(dirs).sort()) {
      out.push({ path: d, name: d.split('/').pop() ?? d, kind: 'directory', size: 0, modified_ns: 1 });
    }
    for (const [p, body] of Array.from(files.entries()).sort(([a], [b]) => a.localeCompare(b))) {
      out.push({ path: p, name: p.split('/').pop() ?? p, kind: 'file', size: body.length, modified_ns: 1 });
    }
    return out;
  };

  const client = {
    workspaceTree: async () => {
      const entries = buildTree();
      return { count: entries.length, truncated: false, entriesJson: '[]', entries };
    },
    workspaceMeta: async (p: string) => ({
      kind: dirs.has(p) ? WorkspaceEntryKind.Directory : WorkspaceEntryKind.File,
      binary: false,
      size: BigInt((files.get(p) ?? '').length),
      modifiedNs: 1n,
      identity: 1n,
    }),
    workspaceReadText: async (args: { path: string }) => {
      const text = files.get(args.path) ?? '';
      return {
        version: { kind: WorkspaceEntryKind.File, size: BigInt(text.length), modifiedNs: 1n, identity: 1n },
        versionBytes: new Uint8Array(25),
        eof: true,
        binary: false,
        bytes: new TextEncoder().encode(text),
      };
    },
    workspaceCreateEntry: async (args: { path: string; kind: WorkspaceCreateKind }) => {
      if (args.kind === WorkspaceCreateKind.Directory) dirs.add(args.path);
      else files.set(args.path, '');
      return { kind: WorkspaceEntryKind.File, size: 0n, modifiedNs: 2n, identity: 2n };
    },
    workspaceMoveEntry: async (args: { from: string; to: string }) => {
      const body = files.get(args.from);
      if (body !== undefined) {
        files.delete(args.from);
        files.set(args.to, body);
      }
      return { kind: WorkspaceEntryKind.File, size: BigInt((body ?? '').length), modifiedNs: 3n, identity: 3n };
    },
    workspaceDeleteEntry: async (args: { path: string }) => {
      deletedCalls.push(args.path);
      files.delete(args.path);
      dirs.delete(args.path);
      return true;
    },
  };

  return { files, dirs, deletedCalls, client };
}

async function flush(fixture: { whenStable(): Promise<unknown>; detectChanges(): void }): Promise<void> {
  for (let i = 0; i < 6; i++) await Promise.resolve();
  await fixture.whenStable();
  fixture.detectChanges();
}

describe('EditorSidebarComponent persistent explorer and context menu CRUD', () => {
  it('supports nested tree, breadcrumbs, context menu create/rename/move/delete with confirmation, and open-files list', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const rpc = TestBed.inject(RpcConnectionStore);
    const editor = TestBed.inject(WorkspaceEditorStore);
    const explorer = TestBed.inject(WorkspaceExplorerStore);
    const router = TestBed.inject(Router);
    const { files, dirs, deletedCalls, client } = createCrudClient();

    rpc.connectionState.set('connected');
    rpc.serverCaps.set(CAP_WORKSPACE);
    Object.defineProperty(rpc, 'activeClient', { get: () => client });
    await editor.refreshTree();

    const fixture = TestBed.createComponent(EditorSidebarComponent);
    fixture.autoDetectChanges(true);
    await flush(fixture);
    const el: HTMLElement = fixture.nativeElement;

    // Click src/main.c -> opens tab, updates breadcrumbs, navigates to /editor
    (el.querySelector('[data-testid="editor-tree-item-src/main.c"]') as HTMLButtonElement).click();
    await flush(fixture);
    expect(editor.activeTabPath()).toBe('src/main.c');
    expect(router.url).toBe('/editor');
    expect(el.querySelector('[data-testid="explorer-breadcrumbs"]')?.textContent).toContain('src');
    expect(el.querySelector('[data-testid="explorer-open-files"]')?.textContent).toContain('main.c');

    // Open accessible ... menu on src/main.c -> Rename to app.c
    (el.querySelector('[data-testid="explorer-row-menu-src/main.c"]') as HTMLButtonElement).click();
    await flush(fixture);
    expect(el.querySelector('[data-testid="explorer-context-menu"]')).toBeTruthy();

    (el.querySelector('[data-testid="ctx-rename"]') as HTMLButtonElement).click();
    await flush(fixture);
    const renameInput = el.querySelector('[data-testid="explorer-dialog-input"]') as HTMLInputElement;
    expect(renameInput.value).toBe('main.c');
    renameInput.value = 'app.c';
    renameInput.dispatchEvent(new Event('input'));
    (el.querySelector('[data-testid="explorer-dialog-confirm"]') as HTMLButtonElement).click();
    await flush(fixture);

    expect(files.has('src/app.c')).toBe(true);
    expect(files.has('src/main.c')).toBe(false);
    expect(editor.activeTabPath()).toBe('src/app.c');

    // New folder via header + Dir button
    explorer.focusedPath.set('src');
    (el.querySelector('[data-testid="editor-new-folder-toggle"]') as HTMLButtonElement).click();
    await flush(fixture);
    const dirInput = el.querySelector('[data-testid="explorer-dialog-input"]') as HTMLInputElement;
    dirInput.value = 'src/drivers';
    dirInput.dispatchEvent(new Event('input'));
    (el.querySelector('[data-testid="explorer-dialog-confirm"]') as HTMLButtonElement).click();
    await flush(fixture);
    expect(dirs.has('src/drivers')).toBe(true);

    // Delete via open-files menu: Cancel first must NOT delete, Confirm deletes & closes tab
    (el.querySelector('[data-testid="explorer-open-menu-src/app.c"]') as HTMLButtonElement).click();
    await flush(fixture);
    (el.querySelector('[data-testid="ctx-delete"]') as HTMLButtonElement).click();
    await flush(fixture);
    expect(el.querySelector('[data-testid="explorer-delete-warning"]')?.textContent).toContain('src/app.c');

    (el.querySelector('[data-testid="explorer-dialog-cancel"]') as HTMLButtonElement).click();
    await flush(fixture);
    expect(deletedCalls).toEqual([]);
    expect(editor.tabs().length).toBe(1);

    (el.querySelector('[data-testid="explorer-open-menu-src/app.c"]') as HTMLButtonElement).click();
    await flush(fixture);
    (el.querySelector('[data-testid="ctx-delete"]') as HTMLButtonElement).click();
    await flush(fixture);
    (el.querySelector('[data-testid="explorer-dialog-confirm"]') as HTMLButtonElement).click();
    await flush(fixture);
    expect(deletedCalls).toEqual(['src/app.c']);
    expect(editor.tabs().length).toBe(0);
  });

  it('hides internal tool directories and collapses both explorer and layout sidebar', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const rpc = TestBed.inject(RpcConnectionStore);
    const editor = TestBed.inject(WorkspaceEditorStore);
    const explorer = TestBed.inject(WorkspaceExplorerStore);
    const layout = TestBed.inject(WorkbenchLayoutStore);
    const { client } = createCrudClient();

    rpc.connectionState.set('connected');
    rpc.serverCaps.set(CAP_WORKSPACE);
    Object.defineProperty(rpc, 'activeClient', { get: () => client });
    await editor.refreshTree();

    const fixture = TestBed.createComponent(EditorSidebarComponent);
    layout.sidebarOpen.set(true);
    fixture.componentRef.setInput('inShell', true);
    fixture.autoDetectChanges(true);
    await flush(fixture);

    const el: HTMLElement = fixture.nativeElement;
    expect(el.querySelector('[data-testid="editor-tree-item-.ra8-builds"]')).toBeNull();
    (el.querySelector('[data-testid="explorer-collapse-btn"]') as HTMLButtonElement).click();
    expect(explorer.userPreference()).toBe('collapsed');
    expect(layout.sidebarOpen()).toBe(false);
  });
});
