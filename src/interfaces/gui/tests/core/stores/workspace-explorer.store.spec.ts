import { TestBed } from '@angular/core/testing';
import { CAP_WORKSPACE } from 'ra8-rpc-client';
import { beforeEach, describe, expect, it } from 'vitest';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { WorkspaceExplorerStore } from '../../../src/app/core/stores/workspace-explorer.store';

describe('WorkspaceExplorerStore', () => {
  beforeEach(() => {
    localStorage.clear();
  });

  it('auto-shows on workbench routes when a workspace is attached and stays collapsed on launch/setup routes', () => {
    TestBed.configureTestingModule({});
    const rpc = TestBed.inject(RpcConnectionStore);
    const explorer = TestBed.inject(WorkspaceExplorerStore);

    explorer.setRoutePath('/launch');
    expect(explorer.visible()).toBe(false);

    explorer.setRoutePath('/debug');
    expect(explorer.visible()).toBe(false);

    explorer.setRoutePath('/editor');
    expect(explorer.visible()).toBe(true);

    rpc.serverCaps.set(CAP_WORKSPACE);
    for (const route of ['/debug', '/hardware', '/rewind', '/profile', '/console']) {
      explorer.setRoutePath(route);
      expect(explorer.visible()).toBe(true);
    }

    explorer.setRoutePath('/launch');
    expect(explorer.visible()).toBe(false);
    explorer.setRoutePath('/open?ws=ws://127.0.0.1:4567');
    expect(explorer.visible()).toBe(false);
  });

  it('respects manual toggle/collapse/open overrides, clamps persisted width, and opens on dialog requests', () => {
    TestBed.configureTestingModule({});
    const rpc = TestBed.inject(RpcConnectionStore);
    const explorer = TestBed.inject(WorkspaceExplorerStore);
    rpc.serverCaps.set(CAP_WORKSPACE);

    explorer.setRoutePath('/debug');
    expect(explorer.visible()).toBe(true);

    explorer.toggle();
    expect(explorer.visible()).toBe(false);
    explorer.setRoutePath('/hardware');
    expect(explorer.visible()).toBe(false);

    explorer.toggle();
    expect(explorer.visible()).toBe(true);
    explorer.setRoutePath('/launch');
    expect(explorer.visible()).toBe(true);

    explorer.collapse();
    expect(explorer.visible()).toBe(false);
    explorer.requestDialog({ kind: 'new-file', targetPath: 'src', targetKind: 'directory' });
    expect(explorer.visible()).toBe(true);
    expect(explorer.dialogRequest()?.kind).toBe('new-file');

    explorer.setPanelWidth(120);
    expect(explorer.panelWidthPx()).toBe(200);
    explorer.setPanelWidth(900);
    expect(explorer.panelWidthPx()).toBe(420);
    explorer.setPanelWidth(310);
    expect(explorer.panelWidthPx()).toBe(310);
  });
});
