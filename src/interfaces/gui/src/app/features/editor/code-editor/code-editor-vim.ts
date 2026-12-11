import { Vim, getCM } from '@replit/codemirror-vim';
import type { EditorView } from '@codemirror/view';

type ExDispatchFn = (raw: string) => void;

const exDispatchers = new WeakMap<object, ExDispatchFn>();
const hookedDialogInputs = new WeakSet<HTMLInputElement>();
let globalExRegistered = false;

function ensureGlobalVimExCommands(): void {
  if (globalExRegistered) return;
  globalExRegistered = true;

  const unmapGlobal = Vim.unmap as unknown as (lhs: string, ctx?: string) => void;
  unmapGlobal('<C-p>');
  unmapGlobal('<C-k>');

  const bindEx = (name: string, prefix: string): void => {
    Vim.defineEx(name, prefix, (cm, params) => {
      const fn = exDispatchers.get(cm);
      if (!fn) return;
      const raw = (params.input ?? prefix).trim();
      if (raw) fn(raw);
    });
  };

  bindEx('write', 'w');
  bindEx('wq', 'wq');
  bindEx('quit', 'q');
  bindEx('xit', 'x');
  bindEx('edit', 'e');
  bindEx('ext', 'ext');
  bindEx('help', 'h');
  bindEx('connect', 'connect');
}

/** Formats `@replit/codemirror-vim` mode and sub-mode into the Editorial Slate status label. */
export function formatVimModeStatus(mode?: string, subMode?: string): string {
  const m = (mode ?? 'normal').toLowerCase();
  if (m === 'insert') return 'VIM: INSERT';
  if (m === 'replace') return 'VIM: REPLACE';
  if (m === 'visual') {
    if (subMode === 'linewise') return 'VIM: V-LINE';
    if (subMode === 'blockwise') return 'VIM: V-BLOCK';
    return 'VIM: VISUAL';
  }
  return 'VIM: NORMAL';
}

function attachLineJumpDialogHook(cm: ReturnType<typeof getCM>, onEx: ExDispatchFn): void {
  const dialog = cm?.state?.dialog;
  if (!(dialog instanceof HTMLElement)) return;
  if (!dialog.textContent?.trimStart().startsWith(':')) return;
  const input = dialog.querySelector('input');
  if (!(input instanceof HTMLInputElement) || hookedDialogInputs.has(input)) return;
  hookedDialogInputs.add(input);
  input.addEventListener(
    'keydown',
    (event: KeyboardEvent) => {
      if (event.key !== 'Enter') return;
      const raw = input.value.trim();
      if (/^:?\s*\d+\s*$/.test(raw)) {
        onEx(raw);
      }
    },
    true
  );
}

/** Binds Ex command routing and mode-change listeners to an EditorView running `@replit/codemirror-vim`. */
export function attachCodeMirrorVimBridge(
  view: EditorView,
  callbacks: {
    onExCommand: ExDispatchFn;
    onModeChange: (label: string) => void;
  }
): () => void {
  ensureGlobalVimExCommands();
  const cm = getCM(view);
  if (!cm) return () => undefined;

  exDispatchers.set(cm, callbacks.onExCommand);

  const onMode = (evt: { mode?: string; subMode?: string }): void => {
    callbacks.onModeChange(formatVimModeStatus(evt.mode, evt.subMode));
  };
  const onDialog = (): void => {
    attachLineJumpDialogHook(cm, callbacks.onExCommand);
  };

  cm.on('vim-mode-change', onMode);
  cm.on('dialog', onDialog);
  callbacks.onModeChange(formatVimModeStatus(cm.state.vim?.mode));

  return () => {
    cm.off('vim-mode-change', onMode);
    cm.off('dialog', onDialog);
    exDispatchers.delete(cm);
  };
}
