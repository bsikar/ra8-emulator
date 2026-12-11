import { ChangeDetectionStrategy, Component, computed, inject, output, signal } from '@angular/core';
import { type WorkspaceTreeNode } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { WorkspaceEditorStore } from '../../core/stores/workspace-editor.store';
import { WorkspaceStore } from '../../core/stores/workspace.store';
import { SectionKickerComponent } from '../../shared/ui/section-kicker.component';

export interface VisibleTreeRow {
  node: WorkspaceTreeNode;
  depth: number;
  expanded: boolean;
}

function buildVisibleRows(
  entries: readonly WorkspaceTreeNode[],
  expanded: ReadonlySet<string>
): VisibleTreeRow[] {
  const rows: VisibleTreeRow[] = [];
  for (const node of entries) {
    const parts = node.path.split('/');
    let hidden = false;
    for (let i = 1; i < parts.length; i++) {
      const ancestor = parts.slice(0, i).join('/');
      if (!expanded.has(ancestor)) {
        hidden = true;
        break;
      }
    }
    if (hidden) continue;
    rows.push({
      node,
      depth: Math.max(0, parts.length - 1),
      expanded: node.kind === 'directory' && expanded.has(node.path),
    });
  }
  return rows;
}

@Component({
  selector: 'app-editor-sidebar',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SectionKickerComponent],
  template: `
    <aside class="ed-sidebar" data-testid="editor-sidebar">
      <div class="sb-mode-bar" role="tablist" aria-label="Workspace sidebar views">
        <button
          type="button"
          role="tab"
          class="sb-mode-tab"
          [class.is-active]="mode() === 'files'"
          [attr.aria-selected]="mode() === 'files'"
          data-testid="editor-sidebar-tab-files"
          (click)="mode.set('files')"
        >
          Files
        </button>
        <button
          type="button"
          role="tab"
          class="sb-mode-tab"
          [class.is-active]="mode() === 'search'"
          [attr.aria-selected]="mode() === 'search'"
          data-testid="editor-sidebar-tab-search"
          (click)="mode.set('search')"
        >
          Search
        </button>
      </div>

      @if (mode() === 'files') {
        <div class="sb-head">
          <div class="sb-ws-info">
            <app-section-kicker label="WORKSPACE" />
            <span class="sb-ws-name mono" [title]="workspaceRoot()">{{ workspaceLabel() }}</span>
          </div>
          <div class="sb-head-actions">
            <button
              type="button"
              class="sb-icon-btn"
              data-testid="editor-new-file-toggle"
              [disabled]="!workspace.hasWorkspaceCap()"
              (click)="toggleCreateInput()"
            >
              + File
            </button>
            <button
              type="button"
              class="sb-icon-btn"
              data-testid="editor-refresh-tree-btn"
              [disabled]="!workspace.hasWorkspaceCap() || editor.treeLoading()"
              (click)="editor.refreshTree()"
            >
              Refresh
            </button>
          </div>
        </div>

        @if (createInputOpen()) {
          <form class="sb-inline-form" (submit)="submitNewFile($event)">
            <input
              type="text"
              class="sb-line-input mono"
              data-testid="editor-new-file-input"
              placeholder="src/new_file.c"
              aria-label="New file relative path"
              [value]="newFilePath()"
              (input)="onNewFileInput($event)"
            />
            <button type="submit" class="sb-icon-btn" data-testid="editor-new-file-submit">Create</button>
          </form>
        }

        <form class="sb-inline-form" (submit)="submitQuickOpen($event)">
          <input
            type="text"
            class="sb-line-input mono"
            data-testid="editor-open-path-input"
            placeholder="Open relative path..."
            aria-label="Open file by workspace path"
            [value]="quickOpenPath()"
            (input)="onQuickOpenInput($event)"
          />
          <button
            type="submit"
            class="sb-icon-btn"
            data-testid="editor-open-path-btn"
            [disabled]="!quickOpenPath().trim()"
          >
            Open
          </button>
        </form>

        <div class="sb-scroll" data-testid="editor-file-tree">
          @if (!workspace.hasWorkspaceCap()) {
            <div class="sb-empty" data-testid="editor-no-workspace">
              No workspace attached. Connect to a workspace-enabled backend or create a workspace.
            </div>
          } @else if (editor.treeLoading() && visibleRows().length === 0) {
            <div class="sb-empty">Loading files...</div>
          } @else if (visibleRows().length === 0) {
            <div class="sb-empty" data-testid="editor-empty-tree">Workspace directory is empty.</div>
          } @else {
            @for (row of visibleRows(); track row.node.path) {
              <button
                type="button"
                class="tree-row"
                [class.is-dir]="row.node.kind === 'directory'"
                [class.is-active]="editor.activeTabPath() === row.node.path"
                [style.paddingLeft.px]="12 + row.depth * 14"
                [attr.data-testid]="'editor-tree-item-' + row.node.path"
                (click)="onRowClick(row)"
              >
                <span class="tree-glyph mono" aria-hidden="true">
                  {{ row.node.kind === 'directory' ? (row.expanded ? '▾' : '▸') : '·' }}
                </span>
                <span class="tree-name mono">{{ row.node.name }}</span>
              </button>
            }
          }
        </div>
      } @else {
        <div class="sb-head">
          <app-section-kicker label="SEARCH WORKSPACE" />
        </div>
        <form class="sb-search-box" (submit)="submitSearch($event)">
          <input
            type="text"
            class="sb-line-input mono"
            data-testid="editor-search-input"
            placeholder="Find across files..."
            aria-label="Search workspace files"
            [value]="editor.searchQuery()"
            (input)="onSearchInput($event)"
          />
          <div class="sb-search-opts">
            <button
              type="button"
              class="sb-pill"
              [class.is-active]="editor.searchRegex()"
              data-testid="editor-search-regex"
              (click)="toggleRegex()"
            >
              Regex
            </button>
            <button
              type="button"
              class="sb-pill"
              [class.is-active]="!editor.searchCaseInsensitive()"
              data-testid="editor-search-case"
              (click)="toggleCase()"
            >
              Match Case
            </button>
            <button type="submit" class="sb-icon-btn" data-testid="editor-search-submit">Find</button>
          </div>
        </form>

        @if (editor.searchError(); as err) {
          <div class="sb-error" data-testid="editor-search-error">{{ err }}</div>
        }

        <div class="sb-scroll" data-testid="editor-search-results">
          @if (editor.searchLoading()) {
            <div class="sb-empty">Searching...</div>
          } @else {
            @if (editor.searchResult(); as res) {
              <div class="sb-search-meta es-meta">
                {{ res.matchCount }} matches in {{ res.fileCount }} files
              </div>
              @for (group of res.results; track group.path) {
                <div class="sr-file mono">{{ group.path }}</div>
                @for (m of group.matches; track m.line + ':' + m.column) {
                  <button
                    type="button"
                    class="sr-match"
                    (click)="editor.openFile(group.path, m.line)"
                  >
                    <span class="sr-loc mono">{{ m.line }}:{{ m.column }}</span>
                    <span class="sr-preview mono">{{ m.preview }}</span>
                  </button>
                }
              } @empty {
                <div class="sb-empty">No matches found.</div>
              }
            } @else {
              <div class="sb-empty">Enter text or a regular expression to search workspace files.</div>
            }
          }
        </div>
      }

      <div class="sb-footer">
        <button
          type="button"
          class="es-ghost-link sb-footer-btn"
          data-testid="editor-stage-elf-btn"
          (click)="openArtifactInspector.emit()"
        >
          Stage Firmware (.elf)...
        </button>
      </div>
    </aside>
  `,
  styleUrl: './editor-sidebar.component.css',
})
export class EditorSidebarComponent {
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly workspace = inject(WorkspaceStore);
  protected readonly editor = inject(WorkspaceEditorStore);

  public readonly openArtifactInspector = output<void>();

  protected readonly mode = signal<'files' | 'search'>('files');
  protected readonly createInputOpen = signal<boolean>(false);
  protected readonly newFilePath = signal<string>('');
  protected readonly quickOpenPath = signal<string>('');

  protected readonly workspaceLabel = computed<string>(() => {
    const active = this.workspace.activeWorkspace();
    if (active?.name) return active.name;
    if (this.workspace.hasWorkspaceCap()) return 'Attached Workspace';
    return 'No Workspace';
  });

  protected readonly workspaceRoot = computed<string>(
    () => this.workspace.activeWorkspace()?.root || ''
  );

  protected readonly visibleRows = computed<VisibleTreeRow[]>(() =>
    buildVisibleRows(this.editor.treeEntries(), this.editor.expandedDirs())
  );

  protected toggleCreateInput(): void {
    this.createInputOpen.update((v) => !v);
    this.newFilePath.set('');
  }

  protected onNewFileInput(event: Event): void {
    if (event.target instanceof HTMLInputElement) this.newFilePath.set(event.target.value);
  }

  protected onQuickOpenInput(event: Event): void {
    if (event.target instanceof HTMLInputElement) this.quickOpenPath.set(event.target.value);
  }

  protected onSearchInput(event: Event): void {
    if (event.target instanceof HTMLInputElement) this.editor.searchQuery.set(event.target.value);
  }

  protected async submitNewFile(event: Event): Promise<void> {
    event.preventDefault();
    const path = this.newFilePath().trim();
    if (!path) return;
    const created = await this.editor.createFile(path);
    if (created) {
      this.newFilePath.set('');
      this.createInputOpen.set(false);
    }
  }

  protected async submitQuickOpen(event: Event): Promise<void> {
    event.preventDefault();
    const path = this.quickOpenPath().trim();
    if (!path) return;
    const opened = await this.editor.openFile(path);
    if (opened) this.quickOpenPath.set('');
  }

  protected onRowClick(row: VisibleTreeRow): void {
    if (row.node.kind === 'directory') {
      this.editor.toggleDir(row.node.path);
    } else {
      void this.editor.openFile(row.node.path);
    }
  }

  protected submitSearch(event: Event): void {
    event.preventDefault();
    void this.editor.runSearch();
  }

  protected toggleRegex(): void {
    this.editor.searchRegex.update((v) => !v);
    if (this.editor.searchQuery().trim()) void this.editor.runSearch();
  }

  protected toggleCase(): void {
    this.editor.searchCaseInsensitive.update((v) => !v);
    if (this.editor.searchQuery().trim()) void this.editor.runSearch();
  }
}
