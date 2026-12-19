import type { ParsedLogicSnapshot } from 'ra8-rpc-client';
import { get2dContext } from '../../shared/utils/hidpi-canvas';
import { type ChannelSignalTrack, type DecodedSpan, buildChannelTracks } from './protocol-decoders';

export interface LogicViewport {
  startNs: number;
  endNs: number;
  cursorNs: number;
}

export const LOGIC_LABEL_WIDTH_PX = 124;
export const LOGIC_RULER_HEIGHT_PX = 26;
export const LOGIC_ROW_HEIGHT_PX = 42;

const KIND_COLORS: Record<string, string> = {
  uart: '#6ec4ff',
  spi: '#7ce38b',
  i2c: '#f0b866',
  gpio: '#b8c4d9',
  pwm: '#d896ff',
  glcdc: '#ff9080',
};

/** Format nanosecond timestamps into human-readable ns / us / ms / s units. */
export function formatLogicTimeNs(ns: number): string {
  if (!Number.isFinite(ns)) return '0 ns';
  const abs = Math.abs(ns);
  if (abs >= 1_000_000_000) return `${(ns / 1_000_000_000).toFixed(3)} s`;
  if (abs >= 1_000_000) return `${(ns / 1_000_000).toFixed(2)} ms`;
  if (abs >= 1_000) return `${(ns / 1_000).toFixed(2)} us`;
  return `${Math.round(ns)} ns`;
}

/** Map a canvas CSS x coordinate to timestamp in nanoseconds. */
export function xToLogicTimeNs(xPx: number, canvasCssWidth: number, vp: LogicViewport): number {
  const plotW = Math.max(1, canvasCssWidth - LOGIC_LABEL_WIDTH_PX);
  const clamped = Math.max(0, Math.min(plotW, xPx - LOGIC_LABEL_WIDTH_PX));
  const span = Math.max(1, vp.endNs - vp.startNs);
  return vp.startNs + (clamped / plotW) * span;
}

function timeToX(tsNs: number, plotW: number, vp: LogicViewport): number {
  const span = Math.max(1, vp.endNs - vp.startNs);
  return LOGIC_LABEL_WIDTH_PX + ((tsNs - vp.startNs) / span) * plotW;
}

function drawRuler(ctx: CanvasRenderingContext2D, width: number, height: number, vp: LogicViewport): void {
  const plotW = Math.max(1, width - LOGIC_LABEL_WIDTH_PX);
  ctx.fillStyle = '#181c24';
  ctx.fillRect(0, 0, width, LOGIC_RULER_HEIGHT_PX);
  ctx.strokeStyle = '#2c3342';
  ctx.lineWidth = 1;
  ctx.beginPath();
  ctx.moveTo(0, LOGIC_RULER_HEIGHT_PX - 0.5);
  ctx.lineTo(width, LOGIC_RULER_HEIGHT_PX - 0.5);
  ctx.stroke();

  const ticks = Math.max(2, Math.min(10, Math.floor(plotW / 110)));
  const span = Math.max(1, vp.endNs - vp.startNs);
  ctx.font = '11px ui-monospace, SFMono-Regular, Menlo, monospace';
  ctx.fillStyle = '#9aa6bd';
  ctx.textBaseline = 'middle';

  for (let i = 0; i <= ticks; i++) {
    const t = vp.startNs + (span * i) / ticks;
    const x = Math.round(timeToX(t, plotW, vp)) + 0.5;
    ctx.strokeStyle = 'rgba(130, 148, 179, 0.14)';
    ctx.beginPath();
    ctx.moveTo(x, LOGIC_RULER_HEIGHT_PX);
    ctx.lineTo(x, height);
    ctx.stroke();
    ctx.fillText(formatLogicTimeNs(t), x + 4, LOGIC_RULER_HEIGHT_PX / 2);
  }
}

function drawSingleBitTrace(
  ctx: CanvasRenderingContext2D,
  track: ChannelSignalTrack,
  rowTop: number,
  plotW: number,
  vp: LogicViewport,
  color: string
): void {
  const yHigh = rowTop + 10;
  const yLow = rowTop + 26;
  let val = track.channel.initial & 1;
  let lastX = LOGIC_LABEL_WIDTH_PX;

  ctx.strokeStyle = color;
  ctx.lineWidth = 1.6;
  ctx.beginPath();
  for (const ev of track.events) {
    if (ev.tsNs <= vp.startNs) {
      val = ev.value & 1;
      continue;
    }
    const x = timeToX(ev.tsNs, plotW, vp);
    const yCur = val ? yHigh : yLow;
    if (lastX === LOGIC_LABEL_WIDTH_PX) ctx.moveTo(lastX, yCur);
    ctx.lineTo(Math.min(x, LOGIC_LABEL_WIDTH_PX + plotW), yCur);
    const nextVal = ev.value & 1;
    if (x <= LOGIC_LABEL_WIDTH_PX + plotW) {
      ctx.lineTo(x, nextVal ? yHigh : yLow);
    }
    val = nextVal;
    lastX = x;
    if (ev.tsNs > vp.endNs) break;
  }
  const endY = val ? yHigh : yLow;
  if (lastX === LOGIC_LABEL_WIDTH_PX) ctx.moveTo(lastX, endY);
  ctx.lineTo(LOGIC_LABEL_WIDTH_PX + plotW, endY);
  ctx.stroke();
}

function drawDecodedSpans(
  ctx: CanvasRenderingContext2D,
  spans: readonly DecodedSpan[],
  rowTop: number,
  plotW: number,
  vp: LogicViewport
): void {
  const pillY = rowTop + 28;
  const pillH = 12;
  ctx.font = '10px ui-monospace, SFMono-Regular, Menlo, monospace';
  ctx.textBaseline = 'middle';
  for (const sp of spans) {
    if (sp.endNs < vp.startNs || sp.startNs > vp.endNs) continue;
    const x0 = Math.max(LOGIC_LABEL_WIDTH_PX, timeToX(sp.startNs, plotW, vp));
    const x1 = Math.min(LOGIC_LABEL_WIDTH_PX + plotW, Math.max(x0 + 26, timeToX(sp.endNs, plotW, vp)));
    const w = x1 - x0;
    ctx.fillStyle = sp.ok ? 'rgba(94, 158, 224, 0.24)' : 'rgba(229, 98, 98, 0.28)';
    ctx.strokeStyle = sp.ok ? 'rgba(128, 186, 245, 0.65)' : 'rgba(240, 128, 128, 0.8)';
    ctx.lineWidth = 1;
    ctx.fillRect(x0, pillY, w, pillH);
    ctx.strokeRect(x0 + 0.5, pillY + 0.5, Math.max(1, w - 1), pillH - 1);
    if (w >= 28) {
      ctx.save();
      ctx.beginPath();
      ctx.rect(x0 + 2, pillY, w - 4, pillH);
      ctx.clip();
      ctx.fillStyle = '#dce3f0';
      ctx.fillText(sp.label, x0 + 4, pillY + pillH / 2 + 0.5);
      ctx.restore();
    }
  }
}

/** Paint all digital logic channels, decoded protocol bubbles, time grid, and scrub cursor. */
export function renderLogicWaveformCanvas(
  canvas: HTMLCanvasElement,
  snapshot: ParsedLogicSnapshot,
  decoded: readonly DecodedSpan[],
  vp: LogicViewport
): void {
  const ctx = get2dContext(canvas);
  if (!ctx) return;
  const dpr = typeof window !== 'undefined' ? Math.max(1, window.devicePixelRatio || 1) : 1;
  const cssW = Math.max(320, Math.round(canvas.clientWidth || 720));
  const cssH = Math.max(
    LOGIC_RULER_HEIGHT_PX + LOGIC_ROW_HEIGHT_PX,
    LOGIC_RULER_HEIGHT_PX + snapshot.channels.length * LOGIC_ROW_HEIGHT_PX + 8
  );
  if (canvas.width !== Math.round(cssW * dpr) || canvas.height !== Math.round(cssH * dpr)) {
    canvas.width = Math.round(cssW * dpr);
    canvas.height = Math.round(cssH * dpr);
  }
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.fillStyle = '#11151d';
  ctx.fillRect(0, 0, cssW, cssH);

  drawRuler(ctx, cssW, cssH, vp);
  const plotW = Math.max(1, cssW - LOGIC_LABEL_WIDTH_PX);
  const tracks = buildChannelTracks(snapshot);

  snapshot.channels.forEach((ch, idx) => {
    const rowTop = LOGIC_RULER_HEIGHT_PX + idx * LOGIC_ROW_HEIGHT_PX;
    ctx.fillStyle = idx % 2 === 0 ? '#141923' : '#11151d';
    ctx.fillRect(0, rowTop, cssW, LOGIC_ROW_HEIGHT_PX);
    ctx.strokeStyle = '#222836';
    ctx.beginPath();
    ctx.moveTo(0, rowTop + LOGIC_ROW_HEIGHT_PX - 0.5);
    ctx.lineTo(cssW, rowTop + LOGIC_ROW_HEIGHT_PX - 0.5);
    ctx.stroke();

    const color = KIND_COLORS[ch.kind] ?? '#b8c4d9';
    ctx.fillStyle = '#dce3f0';
    ctx.font = '11px ui-monospace, SFMono-Regular, Menlo, monospace';
    ctx.textBaseline = 'middle';
    ctx.fillText(ch.name.slice(0, 14), 8, rowTop + 15);
    ctx.fillStyle = color;
    ctx.font = '10px ui-monospace, SFMono-Regular, Menlo, monospace';
    ctx.fillText(ch.kind.toUpperCase(), 8, rowTop + 30);

    const track = tracks.get(ch.id);
    if (track) drawSingleBitTrace(ctx, track, rowTop, plotW, vp, color);
    const chSpans = decoded.filter((sp) => sp.channelId === ch.id);
    if (chSpans.length > 0) drawDecodedSpans(ctx, chSpans, rowTop, plotW, vp);
  });

  // Draw label column divider + time-travel scrub cursor
  ctx.strokeStyle = '#2c3342';
  ctx.beginPath();
  ctx.moveTo(LOGIC_LABEL_WIDTH_PX - 0.5, 0);
  ctx.lineTo(LOGIC_LABEL_WIDTH_PX - 0.5, cssH);
  ctx.stroke();

  if (vp.cursorNs >= vp.startNs && vp.cursorNs <= vp.endNs) {
    const cx = Math.round(timeToX(vp.cursorNs, plotW, vp)) + 0.5;
    ctx.strokeStyle = '#f0a64d';
    ctx.lineWidth = 1.5;
    ctx.beginPath();
    ctx.moveTo(cx, 0);
    ctx.lineTo(cx, cssH);
    ctx.stroke();
  }
}
