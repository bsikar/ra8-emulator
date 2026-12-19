import {
  ChangeDetectionStrategy,
  Component,
  ElementRef,
  OnDestroy,
  OnInit,
  effect,
  inject,
  input,
  output,
  untracked,
  viewChild,
} from '@angular/core';
import { defaultKeymap, history, historyKeymap, indentLess } from '@codemirror/commands';
import { bracketMatching, indentUnit } from '@codemirror/language';
import { highlightSelectionMatches, search, searchKeymap } from '@codemirror/search';
import { Annotation, Compartment, EditorSelection, EditorState, Prec } from '@codemirror/state';
import {
  EditorView,
  type KeyBinding,
  drawSelection,
  highlightActiveLineGutter,
  keymap,
  lineNumbers,
} from '@codemirror/view';
import { getCM, vim } from '@replit/codemirror-vim';
import { ThemeService } from '../../../core/services/theme.service';
import { VimStore } from '../../../core/vim/vim.store';
import { CommandModeStore } from '../../../shell/command-mode.store';
import {
  type CodeDiagnosticMarker,
  buildCodeContentAttributes,
  createDebugGutterExtensions,
  createDiagnosticsExtension,
  setBreakpointsEffect,
  setDiagnosticsEffect,
  setPcLineEffect,
} from './code-editor-gutters';
import { resolveLanguageExtension } from './code-editor-languages';
import { createEditorialSlateTheme } from './code-editor-theme';
import { attachCodeMirrorVimBridge } from './code-editor-vim';

const ExternalContentSync = Annotation.define<boolean>();
const PASSTHROUGH_KEYS = new Set(['ctrl-p', 'ctrl-k', 'mod-p', 'mod-k', 'f5', 'f10', 'f11', 'shift-f11']);
const FILTERED_DEFAULT_KEYMAP: readonly KeyBinding[] = defaultKeymap.filter(
  (binding) => !binding.key || !PASSTHROUGH_KEYS.has(binding.key.toLowerCase())
);

@Component({
  selector: 'app-code-editor',
  changeDetection: ChangeDetectionStrategy.OnPush,
  host: { '(keydown)': 'onHostKeyDown($event)' },
  template: `<div #cmHost class="cm-editor-host"></div>`,
  styles: [
    `
      :host { display: block; height: 100%; width: 100%; min-height: 0; min-width: 0; }
      .cm-editor-host { height: 100%; width: 100%; min-height: 0; min-width: 0; }
    `,
  ],
})
export class CodeEditorComponent implements OnInit, OnDestroy {
  private readonly themeService = inject(ThemeService);
  private readonly vimStore = inject(VimStore);
  private readonly cmdMode = inject(CommandModeStore, { optional: true });
  private readonly cmHost = viewChild.required<ElementRef<HTMLDivElement>>('cmHost');

  public readonly content = input<string>('');
  public readonly path = input<string>('');
  public readonly language = input<string>('');
  public readonly readOnly = input<boolean>(false);
  public readonly breakpointLines = input<readonly number[]>([]);
  public readonly diagnostics = input<readonly CodeDiagnosticMarker[]>([]);
  public readonly pcLine = input<number | null>(null);
  public readonly followPc = input<boolean>(true);
  public readonly jumpToLine = input<number | null>(null);
  public readonly codeTestId = input<string>('editor-code');
  public readonly ariaLabel = input<string>('Code editor');

  public readonly contentChange = output<string>();
  public readonly toggleBreakpoint = output<number>();
  public readonly save = output<void>();
  public readonly cursorChange = output<{ line: number; col: number }>();
  public readonly vimModeChange = output<string>();
  public readonly jumpHandled = output<void>();

  private readonly languageCompartment = new Compartment();
  private readonly readOnlyCompartment = new Compartment();
  private readonly vimCompartment = new Compartment();
  private readonly historyCompartment = new Compartment();
  private readonly contentAttrCompartment = new Compartment();
  private readonly themeCompartment = new Compartment();

  private view: EditorView | null = null;
  private detachVimBridge: (() => void) | null = null;
  private lastPath = '';
  private lastCursor = { line: 1, col: 1 };
  private lastPcLine: number | null = null;

  constructor() {
    this.setupSyncEffects();
    this.setupOverlayEffects();
  }

  public get editorView(): EditorView | null {
    return this.view;
  }

  public getText(): string {
    return this.view?.state.doc.toString() ?? this.content();
  }

  public setText(next: string): void {
    const view = this.view;
    if (!view) return;
    if (view.state.doc.toString() === next) return;
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: next } });
  }

  public ngOnInit(): void {
    const host = this.cmHost().nativeElement;
    const initialPath = this.path();
    const initialLang = this.language();
    const initialContent = this.content();
    const initialReadOnly = this.readOnly();
    const vimOn = this.vimStore.enabled();
    this.lastPath = initialPath;

    const state = EditorState.create({
      doc: initialContent,
      extensions: this.buildExtensions(initialPath, initialLang, initialReadOnly, vimOn),
    });

    this.view = new EditorView({ state, parent: host });
    this.applyBreakpoints(this.breakpointLines());
    this.view.dispatch({ effects: setDiagnosticsEffect.of(this.diagnostics()) });
    this.lastPcLine = this.pcLine();
    this.applyPcLine(this.lastPcLine, this.followPc() && this.lastPcLine !== null);
    if (vimOn) this.bindVimBridge();
    this.emitCursor(this.view.state);
    this.applyJumpToLine(this.jumpToLine());
  }

  public ngOnDestroy(): void {
    this.detachVimBridge?.();
    this.detachVimBridge = null;
    this.view?.destroy();
    this.view = null;
  }

  protected onHostKeyDown(event: KeyboardEvent): void {
    if (event.defaultPrevented) return;
    if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 's') {
      event.preventDefault();
      event.stopPropagation();
      this.save.emit();
      return;
    }
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    const keyLower = event.key.toLowerCase();
    if (keyLower !== 'f5' && keyLower !== 'f10' && !(keyLower === 'f11' && event.shiftKey)) return;
    const match = this.cmdMode?.resolvedCommands().find((cmd) => {
      const s = cmd.action.shortcut;
      return Boolean(s && !s.mod && Boolean(s.shift) === event.shiftKey && s.key.toLowerCase() === keyLower);
    });
    if (match && match.enabled && this.cmdMode) {
      event.preventDefault();
      event.stopPropagation();
      this.cmdMode.execute(match);
    }
  }

  private setupSyncEffects(): void {
    effect(() => {
      const nextContent = this.content();
      const nextPath = this.path();
      const nextLang = this.language();
      const view = this.view;
      if (!view) return;
      untracked(() => {
        const pathChanged = nextPath !== this.lastPath;
        this.lastPath = nextPath;
        if (pathChanged) {
          this.lastPcLine = null;
          this.lastCursor = { line: 0, col: 0 };
          view.dispatch({
            effects: [
              this.languageCompartment.reconfigure(resolveLanguageExtension(nextPath, nextLang)),
              this.historyCompartment.reconfigure([]),
            ],
          });
          view.dispatch({ effects: this.historyCompartment.reconfigure(history()) });
        } else {
          view.dispatch({
            effects: this.languageCompartment.reconfigure(resolveLanguageExtension(nextPath, nextLang)),
          });
        }
        if (view.state.doc.toString() !== nextContent) {
          view.dispatch({
            changes: { from: 0, to: view.state.doc.length, insert: nextContent },
            annotations: ExternalContentSync.of(true),
          });
        }
      });
    });
  }

  private setupOverlayEffects(): void {
    effect(() => {
      const ro = this.readOnly();
      const view = this.view;
      if (view) view.dispatch({ effects: this.readOnlyCompartment.reconfigure(EditorState.readOnly.of(ro)) });
    });
    effect(() => {
      const enabled = this.vimStore.enabled();
      const view = this.view;
      if (!view) return;
      untracked(() => {
        this.detachVimBridge?.();
        this.detachVimBridge = null;
        view.dispatch({ effects: this.vimCompartment.reconfigure(enabled ? vim({ status: false }) : []) });
        if (enabled) this.bindVimBridge();
        else this.vimModeChange.emit('VIM: OFF');
      });
    });
    effect(() => this.applyBreakpoints(this.breakpointLines()));
    effect(() => this.view?.dispatch({ effects: setDiagnosticsEffect.of(this.diagnostics()) }));
    effect(() => {
      const line = this.pcLine();
      const shouldScroll = this.followPc() && line !== this.lastPcLine;
      this.lastPcLine = line;
      this.applyPcLine(line, shouldScroll);
    });
    effect(() => this.applyJumpToLine(this.jumpToLine()));
    effect(() => this.view?.dispatch({ effects: this.themeCompartment.reconfigure(createEditorialSlateTheme(this.themeService.isDark())) }));
    effect(() => {
      const testId = this.codeTestId();
      const label = this.ariaLabel();
      const view = this.view;
      if (!view) return;
      view.dispatch({
        effects: this.contentAttrCompartment.reconfigure(
          EditorView.contentAttributes.of(buildCodeContentAttributes(testId, label))
        ),
      });
    });
  }

  private buildExtensions(path: string, language: string, readOnly: boolean, vimOn: boolean) {
    return [
      lineNumbers(),
      highlightActiveLineGutter(),
      drawSelection(),
      bracketMatching(),
      highlightSelectionMatches(),
      indentUnit.of('  '),
      search({ top: true }),
      this.historyCompartment.of(history()),
      this.languageCompartment.of(resolveLanguageExtension(path, language)),
      this.readOnlyCompartment.of(EditorState.readOnly.of(readOnly)),
      this.vimCompartment.of(vimOn ? vim({ status: false }) : []),
      this.contentAttrCompartment.of(
        EditorView.contentAttributes.of(buildCodeContentAttributes(this.codeTestId(), this.ariaLabel()))
      ),
      createDebugGutterExtensions((line) => this.toggleBreakpoint.emit(line)),
      createDiagnosticsExtension(),
      this.themeCompartment.of(createEditorialSlateTheme(this.themeService.isDark())),
      Prec.highest(
        keymap.of([
          { key: 'Mod-s', run: () => { this.save.emit(); return true; } },
          { key: 'Ctrl-s', run: () => { this.save.emit(); return true; } },
        ])
      ),
      keymap.of([
        {
          key: 'Tab',
          run: (view) => {
            if (view.state.readOnly) return false;
            const cm = getCM(view);
            if (cm?.state?.vim && !cm.state.vim.insertMode) return false;
            view.dispatch(view.state.replaceSelection('  '));
            return true;
          },
        },
        { key: 'Shift-Tab', run: indentLess },
        ...searchKeymap,
        ...historyKeymap,
        ...FILTERED_DEFAULT_KEYMAP,
      ]),
      EditorView.updateListener.of((update) => {
        if (update.docChanged) {
          const isExternal = update.transactions.some((tr) => tr.annotation(ExternalContentSync));
          if (!isExternal) this.contentChange.emit(update.state.doc.toString());
        }
        if (update.selectionSet || update.docChanged) this.emitCursor(update.state);
      }),
    ];
  }

  private bindVimBridge(): void {
    if (!this.view) return;
    this.detachVimBridge = attachCodeMirrorVimBridge(this.view, {
      onExCommand: (raw) => void this.vimStore.executeExCommand(raw),
      onModeChange: (label) => this.vimModeChange.emit(label),
    });
  }

  private emitCursor(state: EditorState): void {
    const head = state.selection.main.head;
    const line = state.doc.lineAt(head);
    const next = { line: line.number, col: head - line.from + 1 };
    if (next.line === this.lastCursor.line && next.col === this.lastCursor.col) return;
    this.lastCursor = next;
    this.cursorChange.emit(next);
  }

  private applyBreakpoints(lines: readonly number[]): void {
    this.view?.dispatch({ effects: setBreakpointsEffect.of(lines) });
  }

  private applyPcLine(line: number | null, scrollIntoView: boolean): void {
    const view = this.view;
    if (!view) return;
    const validLine = line !== null && line >= 1 && line <= view.state.doc.lines ? line : null;
    if (validLine !== null && scrollIntoView) {
      const pos = view.state.doc.line(validLine).from;
      view.dispatch({
        effects: [setPcLineEffect.of(validLine), EditorView.scrollIntoView(pos, { y: 'center' })],
      });
    } else {
      view.dispatch({ effects: setPcLineEffect.of(validLine) });
    }
  }

  private applyJumpToLine(line: number | null): void {
    const view = this.view;
    if (!view || line === null || line < 1) return;
    const clamped = Math.max(1, Math.min(view.state.doc.lines, line));
    const pos = view.state.doc.line(clamped).from;
    view.dispatch({
      selection: EditorSelection.cursor(pos),
      effects: EditorView.scrollIntoView(pos, { y: 'center' }),
    });
    view.focus();
    queueMicrotask(() => this.jumpHandled.emit());
  }
}
