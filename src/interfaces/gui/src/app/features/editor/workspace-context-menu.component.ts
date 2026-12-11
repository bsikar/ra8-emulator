import {
  ChangeDetectionStrategy,
  Component,
  ElementRef,
  computed,
  effect,
  input,
  output,
  viewChild,
} from '@angular/core';
import type { ExplorerDialogKind } from '../../core/stores/workspace-explorer.store';

export interface WorkspaceContextMenuTarget {
  path: string;
  kind: 'file' | 'directory' | 'root';
  x: number;
  y: number;
}

@Component({
  selector: 'app-workspace-context-menu',
  changeDetection: ChangeDetectionStrategy.OnPush,
  template: `
    @if (target(); as ctx) {
      <div
        class="ctx-backdrop"
        data-testid="explorer-context-backdrop"
        (click)="closed.emit()"
        (contextmenu)="onBackdropContext($event)"
      >
        <div
          #menuEl
          class="ctx-menu"
          role="menu"
          tabindex="-1"
          aria-label="Workspace file actions"
          data-testid="explorer-context-menu"
          [style.left.px]="clampedPos().x"
          [style.top.px]="clampedPos().y"
          (click)="$event.stopPropagation()"
          (keydown)="onMenuKeyDown($event)"
        >
          <button
            type="button"
            role="menuitem"
            class="ctx-item"
            data-testid="ctx-new-file"
            (click)="select('new-file')"
          >
            <span>New File...</span>
          </button>
          <button
            type="button"
            role="menuitem"
            class="ctx-item"
            data-testid="ctx-new-folder"
            (click)="select('new-folder')"
          >
            <span>New Folder...</span>
          </button>

          @if (ctx.kind !== 'root') {
            <div class="ctx-sep" role="separator"></div>
            <button
              type="button"
              role="menuitem"
              class="ctx-item"
              data-testid="ctx-rename"
              (click)="select('rename')"
            >
              <span>Rename...</span>
              <kbd class="es-kbd" data-allow-11px>F2</kbd>
            </button>
            <button
              type="button"
              role="menuitem"
              class="ctx-item"
              data-testid="ctx-move"
              (click)="select('move')"
            >
              <span>Move...</span>
            </button>
            <div class="ctx-sep" role="separator"></div>
            <button
              type="button"
              role="menuitem"
              class="ctx-item is-danger"
              data-testid="ctx-delete"
              (click)="select('delete')"
            >
              <span>Delete...</span>
              <kbd class="es-kbd" data-allow-11px>Del</kbd>
            </button>
          }
        </div>
      </div>
    }
  `,
  styles: [
    `
      .ctx-backdrop {
        position: fixed;
        inset: 0;
        z-index: 80;
        background: transparent;
      }
      .ctx-menu {
        position: fixed;
        min-width: 190px;
        background: var(--es-container);
        border: 1px solid var(--es-border);
        border-radius: var(--es-radius-md);
        padding: 4px 0;
        outline: none;
        z-index: 81;
      }
      .ctx-item {
        width: 100%;
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 12px;
        padding: 7px 12px;
        border: 0;
        background: transparent;
        color: var(--es-text-secondary);
        font-family: var(--font-sans);
        font-size: 12px;
        text-align: left;
        cursor: pointer;
      }
      .ctx-item:hover,
      .ctx-item:focus-visible {
        background: var(--es-interactive);
        color: var(--es-text-primary);
        outline: none;
      }
      .ctx-item.is-danger {
        color: var(--es-signal-fault);
      }
      .ctx-item.is-danger:hover,
      .ctx-item.is-danger:focus-visible {
        background: var(--es-interactive);
        color: var(--es-signal-fault);
      }
      .ctx-sep {
        height: 1px;
        margin: 4px 0;
        background: var(--es-divider);
      }
    `,
  ],
})
export class WorkspaceContextMenuComponent {
  public readonly target = input<WorkspaceContextMenuTarget | null>(null);
  public readonly actionSelected = output<ExplorerDialogKind>();
  public readonly closed = output<void>();

  private readonly menuEl = viewChild<ElementRef<HTMLDivElement>>('menuEl');

  protected readonly clampedPos = computed(() => {
    const ctx = this.target();
    if (!ctx) return { x: 0, y: 0 };
    const maxW = typeof window !== 'undefined' ? window.innerWidth : 1280;
    const maxH = typeof window !== 'undefined' ? window.innerHeight : 720;
    return {
      x: Math.max(8, Math.min(ctx.x, maxW - 210)),
      y: Math.max(8, Math.min(ctx.y, maxH - 210)),
    };
  });

  constructor() {
    effect(() => {
      if (this.target()) {
        queueMicrotask(() => {
          const first = this.menuEl()?.nativeElement.querySelector<HTMLButtonElement>('[role="menuitem"]');
          first?.focus();
        });
      }
    });
  }

  protected select(kind: ExplorerDialogKind): void {
    this.actionSelected.emit(kind);
  }

  protected onBackdropContext(event: MouseEvent): void {
    event.preventDefault();
    this.closed.emit();
  }

  protected onMenuKeyDown(event: KeyboardEvent): void {
    if (event.key === 'Escape') {
      event.preventDefault();
      event.stopPropagation();
      this.closed.emit();
      return;
    }
    const items = Array.from(
      this.menuEl()?.nativeElement.querySelectorAll<HTMLButtonElement>('[role="menuitem"]') ?? []
    );
    if (items.length === 0) return;
    const activeIdx = items.indexOf(document.activeElement as HTMLButtonElement);
    if (event.key === 'ArrowDown') {
      event.preventDefault();
      items[(activeIdx + 1) % items.length]?.focus();
    } else if (event.key === 'ArrowUp') {
      event.preventDefault();
      items[(activeIdx - 1 + items.length) % items.length]?.focus();
    }
  }
}
