import { type Extension, RangeSetBuilder, StateEffect, StateField } from '@codemirror/state';
import { Decoration, type DecorationSet, EditorView, GutterMarker, gutter } from '@codemirror/view';

export const setBreakpointsEffect = StateEffect.define<readonly number[]>();
export const setPcLineEffect = StateEffect.define<number | null>();

export const breakpointLinesField = StateField.define<ReadonlySet<number>>({
  create: () => new Set<number>(),
  update(value, tr) {
    for (const effect of tr.effects) {
      if (effect.is(setBreakpointsEffect)) {
        return new Set(effect.value);
      }
    }
    return value;
  },
});

export const pcLineField = StateField.define<number | null>({
  create: () => null,
  update(value, tr) {
    for (const effect of tr.effects) {
      if (effect.is(setPcLineEffect)) {
        return effect.value;
      }
    }
    return value;
  },
});

const pcLineDecoration = Decoration.line({ class: 'cm-pc-line' });

const pcLineHighlight = EditorView.decorations.compute([pcLineField], (state): DecorationSet => {
  const lineNo = state.field(pcLineField);
  if (lineNo === null || lineNo < 1 || lineNo > state.doc.lines) {
    return Decoration.none;
  }
  const builder = new RangeSetBuilder<Decoration>();
  builder.add(state.doc.line(lineNo).from, state.doc.line(lineNo).from, pcLineDecoration);
  return builder.finish();
});

class BreakpointGutterMarker extends GutterMarker {
  public constructor(
    private readonly active: boolean,
    private readonly lineNumber: number
  ) {
    super();
  }

  public override eq(other: GutterMarker): boolean {
    return (
      other instanceof BreakpointGutterMarker &&
      other.active === this.active &&
      other.lineNumber === this.lineNumber
    );
  }

  public override toDOM(): HTMLElement {
    const dot = document.createElement('span');
    dot.className = this.active ? 'cm-bp-marker is-set' : 'cm-bp-marker';
    dot.setAttribute('data-bp-line', String(this.lineNumber));
    if (this.active) dot.setAttribute('data-bp-active', 'true');
    return dot;
  }
}

const emptyBpSpacer = new BreakpointGutterMarker(false, 0);

/** Creates the clickable breakpoint gutter and live PC-line highlight extensions. */
export function createDebugGutterExtensions(onToggleLine: (lineNumber: number) => void): Extension {
  const bpGutter = gutter({
    class: 'cm-breakpoint-gutter',
    markers: (view) => {
      const bps = view.state.field(breakpointLinesField);
      const builder = new RangeSetBuilder<GutterMarker>();
      for (const lineNo of Array.from(bps).sort((a, b) => a - b)) {
        if (lineNo < 1 || lineNo > view.state.doc.lines) continue;
        const pos = view.state.doc.line(lineNo).from;
        builder.add(pos, pos, new BreakpointGutterMarker(true, lineNo));
      }
      return builder.finish();
    },
    lineMarker: (view, line) => {
      const lineNo = view.state.doc.lineAt(line.from).number;
      if (view.state.field(breakpointLinesField).has(lineNo)) return null;
      return new BreakpointGutterMarker(false, lineNo);
    },
    initialSpacer: () => emptyBpSpacer,
    domEventHandlers: {
      mousedown: (_view, _line, event) => {
        event.preventDefault();
        return false;
      },
      click: (view, line, event) => {
        const target = event.target instanceof HTMLElement ? event.target : null;
        const marker = target?.closest('[data-bp-line]') ?? target?.closest('.cm-gutterElement')?.querySelector('[data-bp-line]');
        const attrLine = marker ? Number(marker.getAttribute('data-bp-line')) : Number.NaN;
        const lineNo = Number.isInteger(attrLine) && attrLine > 0 ? attrLine : view.state.doc.lineAt(line.from).number;
        onToggleLine(lineNo);
        return true;
      },
    },
  });

  return [breakpointLinesField, pcLineField, pcLineHighlight, bpGutter];
}
