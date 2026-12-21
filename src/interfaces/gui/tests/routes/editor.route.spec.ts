import { TestBed } from '@angular/core/testing';
import { By } from '@angular/platform-browser';
import { provideRouter } from '@angular/router';
import { CAP_WORKSPACE, ErrorCode, Method, RpcCallError, WorkspaceEntryKind, type WorkspaceVersion } from 'ra8-rpc-client';
import { beforeEach, describe, expect, it } from 'vitest';
import { appRoutes } from '../../src/app/app.routes';
import { RpcConnectionStore } from '../../src/app/core/rpc/rpc-connection.store';
import { WorkspaceEditorStore } from '../../src/app/core/stores/workspace-editor.store';
import { VimStore } from '../../src/app/core/vim/vim.store';
import { CodeEditorComponent } from '../../src/app/features/editor/code-editor/code-editor.component';
import { EditorRouteComponent } from '../../src/app/routes/editor.route';

function makeVersion(size: number): WorkspaceVersion {
  return { kind: WorkspaceEntryKind.File, size: BigInt(size), modifiedNs: 1n, identity: 1n };
}

function makeFakeEditorRouteClient() {
  const state = { diskContent: 'int main(void) { return 0; }\n', conflictOnce: false };
  const client = {
    workspaceTree: async () => ({
      count: 3,
      truncated: false,
      entriesJson: '[]',
      entries: [
        { path: 'src', name: 'src', kind: 'directory' as const, size: 0, modified_ns: 1 },
        { path: 'src/main.c', name: 'main.c', kind: 'file' as const, size: state.diskContent.length, modified_ns: 1 },
        { path: 'logo.dat', name: 'logo.dat', kind: 'file' as const, size: 64, modified_ns: 1 },
      ],
    }),
    workspaceMeta: async (p: string) => ({
      kind: WorkspaceEntryKind.File,
      binary: p === 'logo.dat',
      size: BigInt(p === 'logo.dat' ? 64 : state.diskContent.length),
      modifiedNs: 1n,
      identity: 1n,
    }),
    workspaceRead: async () => ({
      version: makeVersion(64),
      versionBytes: new Uint8Array(25),
      eof: true,
      bytes: new Uint8Array([0x00, 0x01, 0x02, 0x03]),
    }),
    workspaceReadText: async () => ({
      version: makeVersion(state.diskContent.length),
      versionBytes: new Uint8Array(25),
      eof: true,
      binary: false,
      bytes: new TextEncoder().encode(state.diskContent),
    }),
    workspaceWrite: async (args: { bytes: Uint8Array }) => {
      if (state.conflictOnce) {
        state.conflictOnce = false;
        throw new RpcCallError(ErrorCode.WorkspaceConflict, Method.WorkspaceWrite, 1);
      }
      state.diskContent = new TextDecoder().decode(args.bytes);
      return makeVersion(args.bytes.length);
    },
  };
  return { state, client };
}

describe('EditorRouteComponent', () => {
  beforeEach(() => {
    localStorage.clear();
  });

  it('renders tree, edits text in CodeMirror with dirty badge, revert, Ctrl+S save, Vim status, and binary placeholder', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const rpc = TestBed.inject(RpcConnectionStore);
    const editor = TestBed.inject(WorkspaceEditorStore);
    const vim = TestBed.inject(VimStore);
    const { state, client } = makeFakeEditorRouteClient();

    rpc.connectionState.set('connected');
    rpc.serverCaps.set(CAP_WORKSPACE);
    Object.defineProperty(rpc, 'activeClient', { get: () => client });

    const fixture = TestBed.createComponent(EditorRouteComponent);
    fixture.autoDetectChanges(true);
    await Promise.resolve();
    await fixture.whenStable();
    fixture.detectChanges();

    const el: HTMLElement = fixture.nativeElement;
    const mainBtn = el.querySelector('[data-testid="editor-tree-item-src/main.c"]') as HTMLButtonElement;
    expect(mainBtn).toBeTruthy();
    mainBtn.click();
    await Promise.resolve();
    await fixture.whenStable();
    fixture.detectChanges();

    const editorHost = el.querySelector('[data-testid="editor-textarea"]') as HTMLElement;
    const cmContent = el.querySelector('[data-testid="editor-code"]') as HTMLElement;
    const codeEditor = fixture.debugElement.query(By.directive(CodeEditorComponent)).componentInstance as CodeEditorComponent;
    expect(editorHost).toBeTruthy();
    expect(cmContent.textContent).toContain('int main');
    expect(el.querySelector('[data-testid="editor-active-language"]')?.textContent).toBe('C');

    codeEditor.setText('int main(void) { return 42; }\n');
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="editor-tab-dirty"]')).toBeTruthy();

    const confirmSpy = vi.spyOn(window, 'confirm').mockReturnValue(true);
    (el.querySelector('[data-testid="editor-revert-btn"]') as HTMLButtonElement).click();
    fixture.detectChanges();
    expect(confirmSpy).toHaveBeenCalledOnce();
    confirmSpy.mockRestore();
    expect(codeEditor.getText()).toContain('return 0');
    expect(el.querySelector('[data-testid="editor-tab-dirty"]')).toBeNull();

    codeEditor.setText('int main(void) { return 42; }\n');
    fixture.detectChanges();
    cmContent.dispatchEvent(new KeyboardEvent('keydown', { key: 's', ctrlKey: true, bubbles: true, cancelable: true }));
    await Promise.resolve();
    await fixture.whenStable();
    fixture.detectChanges();
    expect(state.diskContent).toBe('int main(void) { return 42; }\n');
    expect(el.querySelector('[data-testid="editor-tab-dirty"]')).toBeNull();

    vim.setEnabled(true);
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="editor-vim-status"]')?.textContent).toContain('VIM: NORMAL');
    cmContent.dispatchEvent(new KeyboardEvent('keydown', { key: 'i', bubbles: true, cancelable: true }));
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="editor-vim-status"]')?.textContent).toContain('VIM: INSERT');

    state.conflictOnce = true;
    codeEditor.setText('int main(void) { return 99; }\n');
    fixture.detectChanges();
    await editor.saveTab('src/main.c');
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="editor-force-save-btn"]')).toBeTruthy();
    (el.querySelector('[data-testid="editor-force-save-btn"]') as HTMLButtonElement).click();
    await Promise.resolve();
    await fixture.whenStable();
    fixture.detectChanges();
    expect(state.diskContent).toContain('return 99');

    await editor.openFile('logo.dat');
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="editor-binary-notice"]')?.textContent).toContain('binary file');
    expect(el.textContent).not.toContain('REJECTED ARTIFACT');
  });
});
