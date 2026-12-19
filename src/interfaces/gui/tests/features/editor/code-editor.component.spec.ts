import { ChangeDetectionStrategy, Component, signal } from '@angular/core';
import { TestBed } from '@angular/core/testing';
import { By } from '@angular/platform-browser';
import { redo, undo } from '@codemirror/commands';
import { openSearchPanel } from '@codemirror/search';
import { getCM } from '@replit/codemirror-vim';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { VimStore } from '../../../src/app/core/vim/vim.store';
import { CodeEditorComponent } from '../../../src/app/features/editor/code-editor/code-editor.component';
import type { CodeDiagnosticMarker } from '../../../src/app/features/editor/code-editor/code-editor-gutters';
import { CommandModeStore } from '../../../src/app/shell/command-mode.store';

@Component({
  standalone: true,
  imports: [CodeEditorComponent],
  changeDetection: ChangeDetectionStrategy.OnPush,
  template: `
    <app-code-editor
      data-testid="editor-textarea"
      [content]="content()"
      [path]="path()"
      [language]="language()"
      [readOnly]="readOnly()"
      [breakpointLines]="breakpointLines()"
      [diagnostics]="diagnostics()"
      [pcLine]="pcLine()"
      [jumpToLine]="jumpToLine()"
      (contentChange)="onContent($event)"
      (toggleBreakpoint)="toggled.push($event)"
      (save)="saves = saves + 1"
      (cursorChange)="lastCursor = $event"
      (vimModeChange)="lastVimMode = $event"
      (jumpHandled)="jumpsHandled = jumpsHandled + 1; jumpToLine.set(null)"
    />
  `,
})
class CodeEditorHostComponent {
  public readonly content = signal('int main(void) {\n  int x = 1;\n  return x;\n}');
  public readonly path = signal('src/main.c');
  public readonly language = signal('C');
  public readonly readOnly = signal(false);
  public readonly breakpointLines = signal<number[]>([2]);
  public readonly diagnostics = signal<CodeDiagnosticMarker[]>([]);
  public readonly pcLine = signal<number | null>(null);
  public readonly jumpToLine = signal<number | null>(null);

  public readonly toggled: number[] = [];
  public saves = 0;
  public jumpsHandled = 0;
  public lastCursor = { line: 1, col: 1 };
  public lastVimMode = '';

  public onContent(next: string): void {
    this.content.set(next);
  }
}

describe('CodeEditorComponent', () => {
  beforeEach(() => {
    localStorage.clear();
    TestBed.configureTestingModule({});
  });

  function mountHost() {
    const fixture = TestBed.createComponent(CodeEditorHostComponent);
    fixture.detectChanges();
    const editor = fixture.debugElement.query(By.directive(CodeEditorComponent)).componentInstance as CodeEditorComponent;
    const el: HTMLElement = fixture.nativeElement;
    return { fixture, host: fixture.componentInstance, editor, el };
  }

  it('renders C, Zig, ARM assembly, and plain text with line numbers, breakpoints, PC highlight, and jumpToLine', () => {
    const { fixture, host, el } = mountHost();

    expect(el.querySelector('[data-testid="editor-code"]')?.getAttribute('contenteditable')).toBe('true');
    const cmContent = el.querySelector('[data-testid="editor-code"]') as HTMLElement;
    expect(cmContent.getAttribute('spellcheck')).toBe('false');
    expect(cmContent.getAttribute('data-gramm')).toBe('false');
    expect(cmContent.getAttribute('data-gramm_editor')).toBe('false');
    expect(cmContent.getAttribute('data-enable-grammarly')).toBe('false');
    expect(cmContent.getAttribute('data-lt-active')).toBe('false');
    expect(cmContent.getAttribute('data-ms-editor')).toBe('false');

    host.diagnostics.set([{ line: 2, col: 7, severity: 'error', message: 'unused local variable' }]);
    fixture.detectChanges();
    expect(el.querySelectorAll('.cm-line')[1]?.classList.contains('cm-diag-error')).toBe(true);
    expect(el.querySelector('.cm-diag-squiggle-error')).toBeTruthy();
    expect(el.querySelector('.cm-diag-lens-error')?.textContent).toContain('unused local variable');
    host.diagnostics.set([]);
    fixture.detectChanges();
    expect(el.querySelectorAll('.cm-lineNumbers .cm-gutterElement').length).toBeGreaterThanOrEqual(4);
    expect(el.querySelectorAll('[data-bp-line="2"]').length).toBe(1);
    expect(el.querySelector('.cm-bp-marker[data-bp-line="2"].is-set')).toBeTruthy();

    (el.querySelector('.cm-bp-marker[data-bp-line="3"]') as HTMLElement).click();
    expect(host.toggled).toEqual([3]);

    host.pcLine.set(2);
    fixture.detectChanges();
    expect(el.querySelectorAll('.cm-line')[1]?.classList.contains('cm-pc-line')).toBe(true);

    host.jumpToLine.set(3);
    fixture.detectChanges();
    expect(host.lastCursor.line).toBe(3);

    host.path.set('src/main.zig');
    host.language.set('Zig');
    host.content.set('const std = @import("std");\npub fn main() u32 { return 0; }');
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="editor-code"]')?.textContent).toContain('@import');

    host.path.set('boot/start.s');
    host.language.set('Assembly');
    host.content.set('.syntax unified\nReset_Handler:\n  movs r0, #1\n  bx lr');
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="editor-code"]')?.textContent).toContain('Reset_Handler');

    host.path.set('notes.txt');
    host.language.set('Plain Text');
    host.content.set('plain notes');
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="editor-code"]')?.textContent).toContain('plain notes');
  });

  it('supports editing, Tab inserting 2 spaces, undo/redo, search panel, and Cmd/Ctrl+S save', () => {
    const { fixture, host, editor, el } = mountHost();
    const view = editor.editorView!;
    const cmContent = el.querySelector('[data-testid="editor-code"]') as HTMLElement;

    cmContent.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', bubbles: true, cancelable: true }));
    fixture.detectChanges();
    expect(host.content().startsWith('  int main')).toBe(true);

    undo(view);
    fixture.detectChanges();
    expect(host.content().startsWith('int main')).toBe(true);

    redo(view);
    fixture.detectChanges();
    expect(host.content().startsWith('  int main')).toBe(true);

    openSearchPanel(view);
    fixture.detectChanges();
    expect(el.querySelector('.cm-panel.cm-search')).toBeTruthy();

    cmContent.dispatchEvent(new KeyboardEvent('keydown', { key: 's', ctrlKey: true, bubbles: true, cancelable: true }));
    cmContent.dispatchEvent(new KeyboardEvent('keydown', { key: 's', metaKey: true, bubbles: true, cancelable: true }));
    expect(host.saves).toBe(2);
  });

  it('toggles Vim reactively, routes :w/:wq/:q/:q!/:<line> to VimStore, and passes through shortcuts', async () => {
    const vim = TestBed.inject(VimStore);
    const cmdMode = TestBed.inject(CommandModeStore);
    const { fixture, host, editor, el } = mountHost();
    const view = editor.editorView!;
    const cmContent = el.querySelector('[data-testid="editor-code"]') as HTMLElement;

    expect(getCM(view)).toBeNull();
    vim.setEnabled(true);
    fixture.detectChanges();
    expect(getCM(view)).toBeTruthy();
    expect(host.lastVimMode).toBe('VIM: NORMAL');

    cmContent.dispatchEvent(new KeyboardEvent('keydown', { key: 'i', bubbles: true, cancelable: true }));
    fixture.detectChanges();
    expect(host.lastVimMode).toBe('VIM: INSERT');

    cmContent.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
    fixture.detectChanges();
    expect(host.lastVimMode).toBe('VIM: NORMAL');

    const spy = vi.spyOn(vim, 'executeExCommand');
    for (const cmd of ['w', 'wq', 'q', 'q!']) {
      cmContent.dispatchEvent(new KeyboardEvent('keydown', { key: ':', bubbles: true, cancelable: true }));
      fixture.detectChanges();
      const exInput = el.querySelector('.cm-vim-panel input') as HTMLInputElement;
      expect(exInput).toBeTruthy();
      exInput.value = cmd;
      exInput.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', keyCode: 13, bubbles: true, cancelable: true }));
    }
    expect(spy.mock.calls.map((c) => c[0])).toEqual(['w', 'wq', 'q', 'q!']);

    cmContent.dispatchEvent(new KeyboardEvent('keydown', { key: ':', bubbles: true, cancelable: true }));
    fixture.detectChanges();
    const lineInput = el.querySelector('.cm-vim-panel input') as HTMLInputElement;
    lineInput.value = '3';
    lineInput.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', keyCode: 13, bubbles: true, cancelable: true }));
    expect(spy).toHaveBeenCalledWith('3');

    const seen: KeyboardEvent[] = [];
    const onParent = (e: KeyboardEvent) => seen.push(e);
    el.addEventListener('keydown', onParent);
    for (const init of [
      { key: 'k', metaKey: true },
      { key: 'p', metaKey: true },
      { key: 'p', ctrlKey: true },
      { key: 'F5' },
      { key: 'F10' },
      { key: 'F11', shiftKey: true },
    ]) {
      cmContent.dispatchEvent(new KeyboardEvent('keydown', { ...init, bubbles: true, cancelable: true }));
    }
    expect(seen).toHaveLength(6);
    expect(seen.every((e) => !e.defaultPrevented)).toBe(true);
    el.removeEventListener('keydown', onParent);

    let stepped = false;
    cmdMode.registerActions([
      { id: 'exec-over', label: 'Step Over', category: 'execution', shortcut: { key: 'F10' }, run: () => { stepped = true; } },
    ]);
    cmContent.dispatchEvent(new KeyboardEvent('keydown', { key: 'F10', bubbles: true, cancelable: true }));
    expect(stepped).toBe(true);

    vim.setEnabled(false);
    fixture.detectChanges();
    expect(getCM(view)).toBeNull();
  });
});
