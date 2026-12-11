import { clampCursor, computeVisualSelection } from '../../core/vim/vim-motions';
import type { VimBufferState, VimCursor } from '../../core/vim/vim-types';
import type { VimStore } from '../../core/vim/vim.store';

export function offsetToVimCursor(text: string, offset: number): VimCursor {
  const clamped = Math.max(0, Math.min(text.length, offset));
  let line = 0;
  let col = 0;
  for (let i = 0; i < clamped; i++) {
    if (text.charCodeAt(i) === 10) {
      line += 1;
      col = 0;
    } else {
      col += 1;
    }
  }
  return { line, col };
}

export function vimCursorToOffset(lines: readonly string[], cursor: VimCursor): number {
  const safeLine = Math.max(0, Math.min(lines.length - 1, cursor.line));
  let offset = 0;
  for (let i = 0; i < safeLine; i++) offset += (lines[i]?.length ?? 0) + 1;
  const lineLen = lines[safeLine]?.length ?? 0;
  return offset + Math.max(0, Math.min(lineLen, cursor.col));
}

export function syncTextareaCaretToVim(area: HTMLTextAreaElement, vim: VimStore): void {
  const lines = area.value.split('\n');
  const rawCursor = offsetToVimCursor(area.value, area.selectionStart);
  vim.bufferState.update((prev) => ({
    ...prev,
    lines: lines.length > 0 ? lines : [''],
    readOnly: false,
    cursor: clampCursor(lines.length > 0 ? lines : [''], rawCursor, prev.mode === 'insert'),
  }));
}

export function applyVimSelectionToTextarea(area: HTMLTextAreaElement, state: VimBufferState): void {
  const sel = computeVisualSelection(state.mode, state.visualAnchor, state.cursor, state.lines);
  if (sel) {
    const start = vimCursorToOffset(state.lines, sel.start);
    const endBase = vimCursorToOffset(state.lines, sel.end);
    const endLineLen = state.lines[sel.end.line]?.length ?? 0;
    const end = state.mode === 'visual-line'
      ? vimCursorToOffset(state.lines, { line: sel.end.line, col: endLineLen })
      : Math.min(area.value.length, endBase + (endLineLen > 0 ? 1 : 0));
    area.setSelectionRange(start, end);
  } else {
    const pos = vimCursorToOffset(state.lines, state.cursor);
    const lineLen = state.lines[state.cursor.line]?.length ?? 0;
    const end = state.mode === 'normal' && lineLen > 0 && state.cursor.col < lineLen ? pos + 1 : pos;
    area.setSelectionRange(pos, end);
  }
  const targetTop = Math.max(0, state.cursor.line * 20 - area.clientHeight / 2);
  if (Math.abs(area.scrollTop - targetTop) > Math.max(80, area.clientHeight * 0.45)) {
    area.scrollTop = targetTop;
  }
}

export function handleEditorVimKeyDown(
  event: KeyboardEvent,
  area: HTMLTextAreaElement,
  vim: VimStore,
  onContentChange: (next: string) => void
): boolean {
  if (!vim.enabled()) return false;
  if (event.metaKey || event.altKey) return false;
  if (/^F([1-9]|1[0-2])$/i.test(event.key)) return false;

  const isEsc = event.key === 'Escape' || (event.ctrlKey && event.key === '[');
  if (vim.mode() === 'insert') {
    if (!isEsc) return false;
    syncTextareaCaretToVim(area, vim);
    const res = vim.handleKeyDown({ key: 'Escape' });
    event.preventDefault();
    event.stopPropagation();
    applyVimSelectionToTextarea(area, res.state);
    return true;
  }

  if (vim.mode() === 'command') return false;
  if (event.ctrlKey && !['u', 'd', '['].includes(event.key.toLowerCase())) return false;

  const res = vim.handleKeyDown({
    key: event.key,
    ctrlKey: event.ctrlKey,
    shiftKey: event.shiftKey,
    altKey: event.altKey,
    metaKey: event.metaKey,
  });

  if (res.handled) {
    event.preventDefault();
    event.stopPropagation();
    const changed = res.actions.some((a) => a.type === 'buffer-changed');
    if (changed) {
      const joined = res.state.lines.join('\n');
      area.value = joined;
      onContentChange(joined);
    }
    if (res.state.mode !== 'command') {
      applyVimSelectionToTextarea(area, res.state);
      if (changed) queueMicrotask(() => applyVimSelectionToTextarea(area, res.state));
    }
    return true;
  }

  // Prevent stray printable characters from mutating the buffer in Normal/Visual mode
  if (!event.ctrlKey && (event.key.length === 1 || event.key === 'Backspace' || event.key === 'Delete' || event.key === 'Enter')) {
    event.preventDefault();
    event.stopPropagation();
    return true;
  }
  return false;
}
