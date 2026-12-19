import { HighlightStyle, syntaxHighlighting } from '@codemirror/language';
import { type Extension } from '@codemirror/state';
import { EditorView } from '@codemirror/view';
import { tags } from '@lezer/highlight';

const EDITORIAL_SLATE_THEME_SPEC = {
  '&': {
    height: '100%',
    width: '100%',
    backgroundColor: 'var(--es-canvas)',
    color: 'var(--es-tok-id)',
    fontFamily: 'var(--font-mono)',
    fontSize: 'var(--es-code-font-size, 13px)',
    fontVariantNumeric: 'tabular-nums',
  },
  '&.cm-focused': {
    outline: 'none',
  },
  '.cm-scroller': {
    overflow: 'auto',
    fontFamily: 'var(--font-mono)',
    fontSize: 'var(--es-code-font-size, 13px)',
    lineHeight: '20px',
  },
  '.cm-content': {
    padding: '10px 0',
    caretColor: 'var(--es-signal-cursor)',
    minHeight: '100%',
  },
  '.cm-line': {
    padding: '0 16px 0 10px',
    borderLeft: '2px solid transparent',
  },
  '.cm-line.cm-pc-line': {
    backgroundColor: 'var(--es-code-active-bg)',
    borderLeftColor: 'var(--es-signal-cursor)',
  },
  '.cm-line.cm-diag-error': {
    backgroundColor: 'var(--es-diag-error-bg)',
    borderRight: '3px solid var(--es-signal-fault)',
  },
  '.cm-line.cm-diag-warning': {
    backgroundColor: 'var(--es-diag-warn-bg)',
    borderRight: '3px solid var(--es-signal-warn)',
  },
  '.cm-line.cm-diag-note': {
    borderRight: '3px solid var(--es-border-strong, var(--es-border))',
  },
  '.cm-diag-squiggle-error': {
    textDecorationLine: 'underline',
    textDecorationStyle: 'wavy',
    textDecorationColor: 'var(--es-signal-fault)',
    textUnderlineOffset: '2px',
  },
  '.cm-diag-squiggle-warning': {
    textDecorationLine: 'underline',
    textDecorationStyle: 'wavy',
    textDecorationColor: 'var(--es-signal-warn)',
    textUnderlineOffset: '2px',
  },
  '.cm-diag-lens': {
    fontStyle: 'italic',
    fontSize: '12px',
    marginLeft: '12px',
    pointerEvents: 'none',
    opacity: '0.88',
  },
  '.cm-diag-lens-error': {
    color: 'var(--es-signal-fault)',
  },
  '.cm-diag-lens-warning': {
    color: 'var(--es-signal-warn)',
  },
  '.cm-diag-lens-note': {
    color: 'var(--es-text-muted)',
  },
  '&.cm-focused .cm-cursor, .cm-cursor': {
    borderLeftColor: 'var(--es-signal-cursor)',
    borderLeftWidth: '2px',
  },
  '.cm-fat-cursor': {
    backgroundColor: 'var(--es-code-fat-cursor-bg)',
    color: 'var(--es-text-primary)',
  },
  '&:not(.cm-focused) .cm-fat-cursor': {
    outline: '1px solid var(--es-signal-cursor)',
    backgroundColor: 'transparent',
  },
  '&.cm-focused .cm-selectionBackground, .cm-selectionBackground, .cm-content ::selection': {
    backgroundColor: 'var(--es-code-selection-bg)',
  },
  '.cm-selectionMatch': {
    backgroundColor: 'var(--es-code-selection-match-bg)',
  },
  '.cm-gutters': {
    backgroundColor: 'var(--es-chrome-deep)',
    color: 'var(--es-code-gutter)',
    borderRight: '1px solid var(--es-divider)',
    userSelect: 'none',
  },
  '.cm-gutter.cm-lineNumbers .cm-gutterElement': {
    padding: '0 8px 0 4px',
    minWidth: '34px',
    textAlign: 'right',
  },
  '.cm-gutter.cm-breakpoint-gutter': {
    width: '20px',
    cursor: 'pointer',
  },
  '.cm-gutter.cm-breakpoint-gutter .cm-gutterElement': {
    display: 'flex',
    alignItems: 'center',
    justifyContent: 'center',
    padding: '0',
  },
  '.cm-bp-marker': {
    width: '7px',
    height: '7px',
    borderRadius: 'var(--es-radius-full)',
    backgroundColor: 'transparent',
    display: 'inline-block',
    transition: 'background-color 120ms ease',
  },
  '.cm-gutter.cm-breakpoint-gutter .cm-gutterElement:hover .cm-bp-marker': {
    backgroundColor: 'var(--es-bp-hover-bg)',
  },
  '.cm-bp-marker.is-set': {
    backgroundColor: 'var(--es-signal-fault)',
  },
  '.cm-activeLineGutter': {
    backgroundColor: 'var(--es-code-active-bg)',
    color: 'var(--es-text-secondary)',
  },
  '.cm-panels': {
    backgroundColor: 'var(--es-chrome)',
    color: 'var(--es-text-primary)',
    borderTop: '1px solid var(--es-border)',
    borderBottom: '1px solid var(--es-border)',
  },
  '.cm-panels.cm-panels-bottom': {
    borderTop: '1px solid var(--es-border)',
    borderBottom: '0',
  },
  '.cm-panel.cm-search': {
    padding: '6px 10px',
    display: 'flex',
    flexWrap: 'wrap',
    gap: '6px',
    alignItems: 'center',
    fontSize: '12px',
  },
  '.cm-textfield': {
    backgroundColor: 'var(--es-canvas)',
    color: 'var(--es-text-primary)',
    border: '1px solid var(--es-border-strong)',
    borderRadius: 'var(--es-radius-sm)',
    padding: '2px 6px',
    fontFamily: 'var(--font-mono)',
    fontSize: '12px',
  },
  '.cm-button': {
    backgroundImage: 'none',
    backgroundColor: 'var(--es-interactive)',
    color: 'var(--es-text-secondary)',
    border: '1px solid var(--es-border-strong)',
    borderRadius: 'var(--es-radius-sm)',
    padding: '2px 8px',
    fontSize: '12px',
    cursor: 'pointer',
  },
  '.cm-button:hover': {
    backgroundColor: 'var(--es-interactive-high)',
    color: 'var(--es-text-primary)',
  },
  '.cm-vim-panel': {
    padding: '4px 10px',
    display: 'flex',
    alignItems: 'center',
    gap: '8px',
    fontFamily: 'var(--font-mono)',
    fontSize: '12px',
    color: 'var(--es-text-primary)',
    backgroundColor: 'var(--es-chrome)',
  },
  '.cm-vim-panel input': {
    backgroundColor: 'transparent',
    color: 'var(--es-text-primary)',
    border: '0',
    borderBottom: '1px solid var(--es-signal-cursor)',
    outline: 'none',
    fontFamily: 'var(--font-mono)',
    fontSize: '12px',
    flex: '1',
  },
  '.cm-searchMatch': {
    backgroundColor: 'var(--es-code-search-match-bg)',
    outline: '1px solid var(--es-signal-cursor)',
  },
  '.cm-searchMatch.cm-searchMatch-selected': {
    backgroundColor: 'var(--es-code-search-match-selected-bg)',
  },
};

const editorialSlateDarkTheme = EditorView.theme(EDITORIAL_SLATE_THEME_SPEC, { dark: true });
const editorialSlateLightTheme = EditorView.theme(EDITORIAL_SLATE_THEME_SPEC, { dark: false });

const editorialSlateHighlightStyle = HighlightStyle.define([
  {
    tag: [
      tags.keyword,
      tags.controlKeyword,
      tags.operatorKeyword,
      tags.definitionKeyword,
      tags.modifier,
      tags.moduleKeyword,
    ],
    color: 'var(--es-tok-kw)',
  },
  {
    tag: [tags.typeName, tags.standard(tags.typeName), tags.macroName, tags.processingInstruction],
    color: 'var(--es-tok-type)',
  },
  {
    tag: [
      tags.function(tags.variableName),
      tags.function(tags.propertyName),
      tags.definition(tags.variableName),
      tags.standard(tags.variableName),
    ],
    color: 'var(--es-tok-fn)',
  },
  {
    tag: [tags.number, tags.integer, tags.float, tags.bool, tags.null, tags.atom, tags.string, tags.character],
    color: 'var(--es-tok-num)',
  },
  {
    tag: [tags.comment, tags.lineComment, tags.blockComment, tags.docComment],
    color: 'var(--es-tok-cmt)',
    fontStyle: 'italic',
  },
  {
    tag: [tags.punctuation, tags.bracket, tags.paren, tags.brace, tags.squareBracket, tags.operator],
    color: 'var(--es-text-muted)',
  },
  {
    tag: [tags.variableName, tags.propertyName, tags.name, tags.labelName],
    color: 'var(--es-tok-id)',
  },
]);

/** Build a synchronized Dark or Light Editorial Slate CodeMirror theme extension. */
export function createEditorialSlateTheme(dark: boolean): Extension {
  return [
    dark ? editorialSlateDarkTheme : editorialSlateLightTheme,
    syntaxHighlighting(editorialSlateHighlightStyle),
  ];
}

/** Default dark Editorial Slate CodeMirror theme and token highlighting. */
export const editorialSlateExtensions: Extension = createEditorialSlateTheme(true);
