import {
  ChangeDetectionStrategy,
  Component,
  ElementRef,
  computed,
  effect,
  inject,
  input,
  output,
  signal,
  viewChild,
} from '@angular/core';
import { WorkspaceEditorStore } from '../../core/stores/workspace-editor.store';
import type { ExplorerDialogRequest } from '../../core/stores/workspace-explorer.store';
import { FocusTrapDirective } from '../../shared/ui/focus-trap.directive';
import { SectionKickerComponent } from '../../shared/ui/section-kicker.component';
import { TonalButtonComponent } from '../../shared/ui/tonal-button.component';
import { validateWorkspaceRelativePath } from './workspace-file-routing';
import { joinWorkspacePath, parentDirOf, pathMatchesOrDescends } from './workspace-tree-helpers';

const DIALOG_COPY: Readonly<
  Record<
    ExplorerDialogRequest['kind'],
    { kicker: string; field: string; placeholder: string; submit: string }
  >
> = {
  'new-file': { kicker: 'NEW WORKSPACE FILE', field: 'Relative file path', placeholder: 'src/driver.c', submit: 'Create File' },
  'new-folder': { kicker: 'NEW WORKSPACE FOLDER', field: 'Relative folder path', placeholder: 'src/drivers', submit: 'Create Folder' },
  rename: { kicker: 'RENAME ENTRY', field: 'New name', placeholder: 'renamed_file.c', submit: 'Rename' },
  move: { kicker: 'MOVE ENTRY', field: 'Destination relative path', placeholder: 'lib/moved_file.c', submit: 'Move' },
  delete: { kicker: 'CONFIRM DELETE', field: 'Path', placeholder: '', submit: 'Delete' },
};

function initialInputForRequest(req: ExplorerDialogRequest): string {
  if (req.kind === 'new-file' || req.kind === 'new-folder') {
    if (req.targetKind === 'directory' && req.targetPath) return `${req.targetPath}/`;
    if (req.targetKind === 'file' && req.targetPath) {
      const parent = parentDirOf(req.targetPath);
      return parent ? `${parent}/` : '';
    }
    return '';
  }
  if (req.kind === 'rename') return req.targetPath.split('/').pop() ?? req.targetPath;
  if (req.kind === 'move') return req.targetPath;
  return '';
}

@Component({
  selector: 'app-workspace-file-dialog',
  changeDetection: ChangeDetectionStrategy.OnPush,
  host: { '(window:keydown.escape)': 'onWindowEscape($event)' },
  imports: [FocusTrapDirective, SectionKickerComponent, TonalButtonComponent],
  templateUrl: './workspace-file-dialog.component.html',
  styleUrl: './workspace-file-dialog.component.css',
})
export class WorkspaceFileDialogComponent {
  private readonly editor = inject(WorkspaceEditorStore);

  public readonly request = input<ExplorerDialogRequest | null>(null);
  public readonly completed = output<{ kind: ExplorerDialogRequest['kind']; path: string }>();
  public readonly closed = output<void>();

  private readonly valueInputEl = viewChild<ElementRef<HTMLInputElement>>('valueInputEl');
  private readonly confirmBtnEl = viewChild<ElementRef<HTMLButtonElement>>('confirmBtnEl');

  protected readonly valueText = signal<string>('');
  protected readonly busy = signal<boolean>(false);
  protected readonly errorText = signal<string | null>(null);

  protected onWindowEscape(event: Event): void {
    if (!this.request() || this.busy()) return;
    event.preventDefault();
    this.closed.emit();
  }

  protected readonly dirtyAffectedPaths = computed<string[]>(() => {
    const req = this.request();
    if (!req || req.kind !== 'delete') return [];
    return this.editor
      .tabs()
      .filter((t) => t.dirty && pathMatchesOrDescends(t.path, req.targetPath))
      .map((t) => t.path);
  });

  protected readonly parentDir = computed<string>(() => {
    const req = this.request();
    return req ? parentDirOf(req.targetPath) : '';
  });
  protected readonly kickerLabel = computed<string>(() => {
    const kind = this.request()?.kind;
    return kind ? DIALOG_COPY[kind].kicker : 'WORKSPACE';
  });
  protected readonly fieldLabel = computed<string>(() => {
    const kind = this.request()?.kind;
    return kind ? DIALOG_COPY[kind].field : 'Path';
  });
  protected readonly inputPlaceholder = computed<string>(() => {
    const kind = this.request()?.kind;
    return kind ? DIALOG_COPY[kind].placeholder : '';
  });
  protected readonly submitLabel = computed<string>(() => {
    const kind = this.request()?.kind;
    return kind ? DIALOG_COPY[kind].submit : 'Confirm';
  });
  protected readonly dialogTitle = computed<string>(() => {
    const req = this.request();
    if (!req) return '';
    const base = req.targetPath.split('/').pop() ?? req.targetPath;
    if (req.kind === 'new-file') return 'Create New File';
    if (req.kind === 'new-folder') return 'Create New Folder';
    if (req.kind === 'rename') return `Rename ${base}`;
    if (req.kind === 'move') return `Move ${base}`;
    return `Delete ${req.targetKind === 'directory' ? 'Folder' : 'File'}`;
  });

  constructor() {
    effect(() => {
      const req = this.request();
      this.errorText.set(null);
      this.busy.set(false);
      this.valueText.set(req ? initialInputForRequest(req) : '');
      if (!req) return;
      queueMicrotask(() => {
        if (req.kind === 'delete') {
          this.confirmBtnEl()?.nativeElement.focus();
        } else {
          const el = this.valueInputEl()?.nativeElement;
          el?.focus();
          if (el && req.kind === 'rename') el.select();
        }
      });
    });
  }

  protected onValueInput(event: Event): void {
    if (event.target instanceof HTMLInputElement) {
      this.valueText.set(event.target.value);
      this.errorText.set(null);
    }
  }

  protected closeIfIdle(): void {
    if (!this.busy()) this.closed.emit();
  }

  protected async onFormSubmit(event: Event, req: ExplorerDialogRequest): Promise<void> {
    event.preventDefault();
    if (this.busy()) return;
    const raw = this.valueText().trim();
    if (!raw) return;
    if (req.kind === 'rename' && (raw.includes('/') || raw.includes('\\'))) {
      this.errorText.set('Use Move to change folders; Rename accepts a single name.');
      return;
    }
    const targetPath = req.kind === 'rename' ? joinWorkspacePath(parentDirOf(req.targetPath), raw) : raw;
    const valid = validateWorkspaceRelativePath(targetPath);
    if (!valid.ok) {
      this.errorText.set(valid.error);
      return;
    }
    this.busy.set(true);
    this.errorText.set(null);
    try {
      const done = await this.performMutation(req, valid.path);
      if (done) this.completed.emit({ kind: req.kind, path: done });
    } finally {
      this.busy.set(false);
    }
  }

  protected async submitDelete(req: ExplorerDialogRequest): Promise<void> {
    if (this.busy()) return;
    this.busy.set(true);
    this.errorText.set(null);
    try {
      const ok = await this.editor.deleteEntry(req.targetPath, true);
      if (!ok) {
        this.errorText.set(this.editor.fileError() ?? 'Unable to delete entry.');
        return;
      }
      this.completed.emit({ kind: 'delete', path: req.targetPath });
    } finally {
      this.busy.set(false);
    }
  }

  private async performMutation(req: ExplorerDialogRequest, cleanPath: string): Promise<string | null> {
    if (req.kind === 'new-file') {
      const created = await this.editor.createFile(cleanPath);
      if (!created) this.errorText.set(this.editor.fileError() ?? 'Unable to create file.');
      return created?.path ?? null;
    }
    if (req.kind === 'new-folder') {
      const created = await this.editor.createFolder(cleanPath);
      if (!created) this.errorText.set(this.editor.fileError() ?? 'Unable to create folder.');
      return created;
    }
    const moved = await this.editor.moveEntry(req.targetPath, cleanPath, false);
    if (!moved) this.errorText.set(this.editor.fileError() ?? 'Unable to move entry.');
    return moved;
  }
}
