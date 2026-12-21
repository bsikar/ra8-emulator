import { ChangeDetectionStrategy, Component, DestroyRef, OnInit, effect, inject, untracked } from '@angular/core';
import { takeUntilDestroyed } from '@angular/core/rxjs-interop';
import { ActivatedRoute, Router } from '@angular/router';
import { RpcConnectionStore } from '../core/rpc/rpc-connection.store';
import { WorkspaceEditorStore } from '../core/stores/workspace-editor.store';
import { WorkspaceExplorerStore } from '../core/stores/workspace-explorer.store';
import { WorkspaceStore } from '../core/stores/workspace.store';
import { EditorSidebarComponent } from '../features/editor/editor-sidebar.component';
import { EditorSurfaceComponent } from '../features/editor/editor-surface.component';
import { SplitPaneComponent } from '../shared/ui/split-pane.component';

@Component({
  selector: 'app-editor-route',
  changeDetection: ChangeDetectionStrategy.OnPush,
  host: {
    '(window:keydown)': 'onWindowKeyDown($event)',
  },
  imports: [SplitPaneComponent, EditorSidebarComponent, EditorSurfaceComponent],
  template: `
    <div class="editor-shell" data-testid="editor-route">
      @if (explorer.shellMounted()) {
        <app-editor-surface
          (inspectElf)="openArtifactInspector($event)"
          (openArtifactInspector)="openArtifactInspector()"
        />
      } @else {
        <app-split-pane
          primarySize="260px"
          persistKey="editor-sidebar"
          [minPrimaryPx]="200"
          [minSecondaryPx]="420"
          handleLabel="Resize workspace explorer"
        >
          <app-editor-sidebar
            pane-primary
            (openArtifactInspector)="openArtifactInspector()"
          />
          <app-editor-surface
            pane-secondary
            (inspectElf)="openArtifactInspector($event)"
            (openArtifactInspector)="openArtifactInspector()"
          />
        </app-split-pane>
      }
    </div>
  `,
  styles: [
    `
      :host { display: block; height: 100%; min-height: 0; }
      .editor-shell { height: 100%; min-height: 0; min-width: 0; background: var(--es-canvas); }
    `,
  ],
})
export class EditorRouteComponent implements OnInit {
  private readonly router = inject(Router);
  private readonly route = inject(ActivatedRoute);
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly workspace = inject(WorkspaceStore);
  protected readonly editor = inject(WorkspaceEditorStore);
  protected readonly explorer = inject(WorkspaceExplorerStore);

  private readonly destroyRef = inject(DestroyRef);
  private pendingFileQuery: string | null = null;

  constructor() {
    effect(() => {
      const canBrowse = this.workspace.hasWorkspaceCap();
      const activeRoot = this.workspace.activeWorkspace()?.root ?? '';
      void activeRoot;
      if (!canBrowse) return;
      untracked(() => {
        void this.hydrateWorkspaceFiles();
      });
    });
  }

  public ngOnInit(): void {
    this.route.queryParamMap.pipe(takeUntilDestroyed(this.destroyRef)).subscribe((params) => {
      const fileParam = params.get('file')?.trim() ?? null;
      if (!fileParam) return;
      this.pendingFileQuery = fileParam;
      if (this.editor.hasAnyWorkspace()) void this.hydrateWorkspaceFiles();
    });
    void this.bootstrapConnection();
  }

  protected onWindowKeyDown(event: KeyboardEvent): void {
    if (event.defaultPrevented) return;
    if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 's') {
      const active = this.editor.activeTab();
      if (active?.kind === 'text') {
        event.preventDefault();
        if (active.dirty) void this.editor.saveTab(active.path);
      }
    }
  }

  protected openArtifactInspector(elfPath?: string): void {
    if (elfPath) {
      void this.router.navigate(['/open'], { queryParams: { file: elfPath } });
    } else {
      void this.router.navigateByUrl('/open');
    }
  }

  private async bootstrapConnection(): Promise<void> {
    const connectedUrl = await this.rpc.connectFromQuerySearch();
    if (connectedUrl && this.rpc.isConnected()) {
      this.workspace.addSavedHost(connectedUrl);
    }
    if (this.workspace.hasWorkspaceCap()) {
      await this.hydrateWorkspaceFiles();
    }
  }

  private async hydrateWorkspaceFiles(): Promise<void> {
    await this.editor.refreshTree();
    if (this.pendingFileQuery) {
      const target = this.pendingFileQuery;
      this.pendingFileQuery = null;
      await this.editor.openFile(target);
    }
  }
}
