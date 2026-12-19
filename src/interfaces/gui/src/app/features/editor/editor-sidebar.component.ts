import { EnvironmentInjector, ChangeDetectionStrategy, Component, computed, effect, inject, input, output, signal } from '@angular/core';
import { Router } from '@angular/router';
import { OfflineElfBufferStore } from '../../workbench/start/offline-elf-buffer.store';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { WorkspaceEditorStore } from '../../core/stores/workspace-editor.store';
import {
  type ExplorerDialogKind,
  type ExplorerDialogRequest,
  WorkspaceExplorerStore,
} from '../../core/stores/workspace-explorer.store';
import { WorkspaceStore } from '../../core/stores/workspace.store';
import { WorkbenchLayoutStore } from '../../workbench/workbench-layout.store';
import { SectionKickerComponent } from '../../shared/ui/section-kicker.component';
import { EditorSidebarSearchComponent } from './editor-sidebar-search.component';
import {
  WorkspaceContextMenuComponent,
  type WorkspaceContextMenuTarget,
} from './workspace-context-menu.component';
import { WorkspaceFileDialogComponent } from './workspace-file-dialog.component';
import {
  type BreadcrumbSegment,
  type VisibleTreeRow,
  buildBreadcrumbSegments,
  buildVisibleTreeRows,
  parentDirOf,
} from './workspace-tree-helpers';

export type { VisibleTreeRow };

const HIDDEN_TOOL_DIRS = new Set(['.ra8-builds', '.ra8-history', '.zig-cache', '.git']);

@Component({
  selector: 'app-editor-sidebar',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SectionKickerComponent, EditorSidebarSearchComponent, WorkspaceContextMenuComponent, WorkspaceFileDialogComponent],
  templateUrl: './editor-sidebar.component.html',
  styleUrl: './editor-sidebar.component.css',
})
export class EditorSidebarComponent {
  private readonly router = inject(Router);
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly workspace = inject(WorkspaceStore);
  protected readonly editor = inject(WorkspaceEditorStore);
  protected readonly explorer = inject(WorkspaceExplorerStore);
  private readonly layout = inject(WorkbenchLayoutStore);
  private readonly offlineBuffer = inject(OfflineElfBufferStore);
  private readonly injector = inject(EnvironmentInjector);

  public readonly inShell = input<boolean>(false);
  public readonly openArtifactInspector = output<void>();

  protected readonly mode = signal<'files' | 'search'>('files');
  protected readonly quickOpenPath = signal<string>('');
  protected readonly contextMenuTarget = signal<WorkspaceContextMenuTarget | null>(null);
  protected readonly localDialog = signal<ExplorerDialogRequest | null>(null);

  protected readonly activeDialog = computed<ExplorerDialogRequest | null>(
    () => this.localDialog() ?? this.explorer.dialogRequest()
  );

  protected readonly workspaceLabel = computed<string>(() => {
    const active = this.workspace.activeWorkspace();
    if (active?.name) return active.name;
    if (this.editor.local.mode() !== 'none') return this.editor.local.name();
    if (this.workspace.hasWorkspaceCap()) return 'Workspace';
    return 'No Workspace';
  });

  protected readonly workspaceRoot = computed<string>(
    () => this.workspace.activeWorkspace()?.root || ''
  );

  protected readonly visibleRows = computed<VisibleTreeRow[]>(() => {
    const filtered = this.editor.treeEntries().filter((entry) => {
      const top = entry.path.split('/')[0] ?? entry.name;
      return !HIDDEN_TOOL_DIRS.has(top);
    });
    return buildVisibleTreeRows(filtered, this.editor.expandedDirs());
  });

  protected readonly breadcrumbPath = computed<string>(
    () => this.explorer.focusedPath() ?? this.editor.activeTabPath() ?? ''
  );

  protected readonly breadcrumbs = computed<BreadcrumbSegment[]>(() =>
    buildBreadcrumbSegments(this.breadcrumbPath())
  );

  constructor() {
    effect(() => {
      const active = this.editor.activeTabPath();
      if (active) this.explorer.focusedPath.set(active);
    });
    effect(() => {
      if (this.explorer.dialogRequest()) {
        this.mode.set('files');
      }
    });
  }

  protected async onElfPicked(event: Event): Promise<void> {
    const input = event.target as HTMLInputElement;
    const file = input.files?.[0];
    input.value = '';
    if (!file) return;
    const bytes = new Uint8Array(await file.arrayBuffer());
    if (/\.ra8bundle$/i.test(file.name)) {
      const { Ra8BundleService } = await import('../../core/bundles/ra8-bundle.service');
      await this.injector.get(Ra8BundleService).importBundleBytes(bytes, file.name);
      return;
    }
    await this.offlineBuffer.loadOrBufferElf({ fileName: file.name, bytes });
  }

  protected closeTabFromSidebar(path: string): void {
    this.editor.requestCloseTab(path);
    if (this.editor.pendingClosePath() === path && !this.router.url.startsWith('/editor')) {
      void this.router.navigateByUrl('/editor');
    }
  }

  protected activeTargetPath(): string {
    return this.explorer.focusedPath() ?? this.editor.activeTabPath() ?? '';
  }

  protected activeTargetKind(): 'file' | 'directory' | 'root' {
    const target = this.activeTargetPath();
    if (!target) return 'root';
    const match = this.editor.treeEntries().find((e) => e.path === target);
    return match?.kind === 'directory' ? 'directory' : 'file';
  }

  protected collapseExplorer(): void {
    this.explorer.collapse();
    this.layout.sidebarOpen.set(false);
  }

  protected isRowHighlighted(row: VisibleTreeRow): boolean {
    return (this.explorer.focusedPath() ?? this.editor.activeTabPath()) === row.node.path;
  }

  protected onQuickOpenInput(event: Event): void {
    if (event.target instanceof HTMLInputElement) this.quickOpenPath.set(event.target.value);
  }

  protected async submitQuickOpen(event: Event): Promise<void> {
    event.preventDefault();
    const path = this.quickOpenPath().trim();
    if (!path) return;
    const opened = await this.openFileAndNavigate(path);
    if (opened) this.quickOpenPath.set('');
  }

  protected onRowClick(row: VisibleTreeRow): void {
    this.explorer.focusedPath.set(row.node.path);
    if (row.node.kind === 'directory') {
      this.editor.toggleDir(row.node.path);
    } else {
      void this.openFileAndNavigate(row.node.path);
    }
  }

  protected async openFileAndNavigate(path: string, line?: number): Promise<boolean> {
    const opened = await this.editor.openFile(path, line);
    if (opened) {
      this.explorer.focusedPath.set(path);
      if (!this.router.url.startsWith('/editor')) {
        await this.router.navigateByUrl('/editor');
      }
    }
    return Boolean(opened);
  }

  protected selectRootBreadcrumb(): void {
    this.explorer.focusedPath.set(null);
  }

  protected selectBreadcrumb(path: string): void {
    const node = this.editor.treeEntries().find((e) => e.path === path);
    this.explorer.focusedPath.set(path);
    if (node?.kind === 'directory') {
      this.editor.expandDir(path);
    } else if (node?.kind === 'file') {
      void this.openFileAndNavigate(path);
    }
  }

  protected onRowContextMenu(event: MouseEvent, row: VisibleTreeRow): void {
    event.preventDefault();
    event.stopPropagation();
    this.explorer.focusedPath.set(row.node.path);
    this.contextMenuTarget.set({
      path: row.node.path,
      kind: row.node.kind === 'directory' ? 'directory' : 'file',
      x: event.clientX,
      y: event.clientY,
    });
  }

  protected onRowMenuButton(event: MouseEvent, row: VisibleTreeRow): void {
    event.stopPropagation();
    this.explorer.focusedPath.set(row.node.path);
    const rect = (event.currentTarget as HTMLElement).getBoundingClientRect();
    this.contextMenuTarget.set({
      path: row.node.path,
      kind: row.node.kind === 'directory' ? 'directory' : 'file',
      x: rect.right,
      y: rect.bottom + 2,
    });
  }

  protected onOpenTabContextMenu(event: MouseEvent, path: string): void {
    event.preventDefault();
    event.stopPropagation();
    this.explorer.focusedPath.set(path);
    this.contextMenuTarget.set({ path, kind: 'file', x: event.clientX, y: event.clientY });
  }

  protected onOpenTabMenuButton(event: MouseEvent, path: string): void {
    event.stopPropagation();
    this.explorer.focusedPath.set(path);
    const rect = (event.currentTarget as HTMLElement).getBoundingClientRect();
    this.contextMenuTarget.set({ path, kind: 'file', x: rect.right, y: rect.bottom + 2 });
  }

  protected onRootContextMenu(event: MouseEvent): void {
    if (!this.workspace.hasWorkspaceCap()) return;
    event.preventDefault();
    this.contextMenuTarget.set({ path: '', kind: 'root', x: event.clientX, y: event.clientY });
  }

  protected onContextAction(kind: ExplorerDialogKind): void {
    const target = this.contextMenuTarget();
    this.contextMenuTarget.set(null);
    if (!target) return;
    this.openDialog(kind, target.path, target.kind);
  }

  protected openDialog(
    kind: ExplorerDialogKind,
    targetPath: string,
    targetKind: 'file' | 'directory' | 'root'
  ): void {
    this.explorer.clearDialogRequest();
    this.localDialog.set({ kind, targetPath, targetKind });
  }

  protected closeDialog(): void {
    this.localDialog.set(null);
    this.explorer.clearDialogRequest();
  }

  protected onDialogCompleted(result: { kind: ExplorerDialogKind; path: string }): void {
    this.closeDialog();
    if (result.kind === 'delete') {
      if (this.explorer.focusedPath() === result.path) this.explorer.focusedPath.set(null);
      return;
    }
    this.explorer.focusedPath.set(result.path);
    if (result.kind === 'new-file' && !this.router.url.startsWith('/editor')) {
      void this.router.navigateByUrl('/editor');
    }
  }

  protected onTreeKeyDown(event: KeyboardEvent): void {
    const rows = this.visibleRows();
    if (rows.length === 0) return;
    const currentPath = this.explorer.focusedPath() ?? this.editor.activeTabPath() ?? rows[0]!.node.path;
    const idx = Math.max(0, rows.findIndex((r) => r.node.path === currentPath));
    const current = rows[idx];
    if (!current) return;

    if (event.key === 'ArrowDown') {
      event.preventDefault();
      this.explorer.focusedPath.set(rows[(idx + 1) % rows.length]!.node.path);
    } else if (event.key === 'ArrowUp') {
      event.preventDefault();
      this.explorer.focusedPath.set(rows[(idx - 1 + rows.length) % rows.length]!.node.path);
    } else if (event.key === 'ArrowRight') {
      event.preventDefault();
      if (current.node.kind === 'directory' && !current.expanded) this.editor.expandDir(current.node.path);
      else if (rows[idx + 1] && rows[idx + 1]!.depth > current.depth) {
        this.explorer.focusedPath.set(rows[idx + 1]!.node.path);
      }
    } else if (event.key === 'ArrowLeft') {
      event.preventDefault();
      if (current.node.kind === 'directory' && current.expanded) this.editor.collapseDir(current.node.path);
      else {
        const parent = parentDirOf(current.node.path);
        if (parent) this.explorer.focusedPath.set(parent);
      }
    } else if (event.key === 'Enter') {
      event.preventDefault();
      this.onRowClick(current);
    } else if (event.key === 'F2') {
      event.preventDefault();
      this.openDialog('rename', current.node.path, current.node.kind === 'directory' ? 'directory' : 'file');
    } else if (event.key === 'Delete') {
      event.preventDefault();
      this.openDialog('delete', current.node.path, current.node.kind === 'directory' ? 'directory' : 'file');
    } else if ((event.shiftKey && event.key === 'F10') || event.key === 'ContextMenu') {
      event.preventDefault();
      this.contextMenuTarget.set({
        path: current.node.path,
        kind: current.node.kind === 'directory' ? 'directory' : 'file',
        x: 160,
        y: 180,
      });
    }
  }
}
