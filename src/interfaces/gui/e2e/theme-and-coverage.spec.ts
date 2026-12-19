import { expect, test, type Page } from '@playwright/test';
import {
  CAP_SESSION_LIFECYCLE,
  Kind,
  Method,
  decodeRequest,
  encodeFrame,
  encodeHello,
  encodeMetricsReport,
  encodeResponse,
  encodeText,
  splitFrames,
} from '../client/dist/index.js';
import { auditEditorialSlateScreen } from './helpers/editorial-slate-audit';

const SAMPLE_COVERAGE_JSON = JSON.stringify({
  schema_version: 1,
  summary: {
    files: 1,
    functions_found: 2,
    functions_hit: 1,
    function_pct: 50.0,
    lines_found: 4,
    lines_hit: 3,
    line_pct: 75.0,
    branches_found: 2,
    branches_hit: 1,
    branch_pct: 50.0,
    mcdc_decisions_total: 1,
    mcdc_decisions_covered: 1,
    mcdc_conditions_total: 2,
    mcdc_conditions_covered: 2,
    mcdc_pct: 100.0,
    unmapped_blocks: 1,
    unmapped_branches: 0,
  },
  files: [
    {
      path: 'src/control/foc_loop.c',
      functions_found: 2,
      functions_hit: 1,
      lines_found: 4,
      lines_hit: 3,
      branches_found: 2,
      branches_hit: 1,
      functions: [
        { name: 'foc_current_step', start_line: 40, start_pc: 0x0200_1400, hits: 24 },
        { name: 'foc_overcurrent_trip', start_line: 88, start_pc: 0x0200_1600, hits: 0 },
      ],
      lines: [
        { line: 40, hits: 24 },
        { line: 44, hits: 24 },
        { line: 45, hits: 12 },
        { line: 89, hits: 0 },
      ],
      branches: [{ line: 44, pc: 0x0200_1418, block_id: 5, taken: 18, not_taken: 6 }],
    },
  ],
});

const EMPTY_COVERAGE_JSON = JSON.stringify({
  schema_version: 1,
  summary: {
    files: 1,
    functions_found: 2,
    functions_hit: 0,
    function_pct: 0.0,
    lines_found: 4,
    lines_hit: 0,
    line_pct: 0.0,
    branches_found: 2,
    branches_hit: 0,
    branch_pct: 0.0,
    mcdc_decisions_total: 1,
    mcdc_decisions_covered: 0,
    mcdc_conditions_total: 2,
    mcdc_conditions_covered: 0,
    mcdc_pct: 0.0,
    unmapped_blocks: 0,
    unmapped_branches: 0,
  },
  files: [
    {
      path: 'src/control/foc_loop.c',
      functions_found: 2,
      functions_hit: 0,
      lines_found: 4,
      lines_hit: 0,
      branches_found: 2,
      branches_hit: 0,
      functions: [{ name: 'foc_current_step', start_line: 40, start_pc: 0x0200_1400, hits: 0 }],
      lines: [{ line: 40, hits: 0 }],
      branches: [],
    },
  ],
});

function buildSessionStatusPayload(): Uint8Array {
  const machine = encodeText('ek_ra8d2');
  const out = new Uint8Array(1 + machine.length);
  out[0] = 1;
  out.set(machine, 1);
  return out;
}

function buildMetricsPayload(): Uint8Array {
  return encodeMetricsReport({
    hostCpuPercent: 22,
    hostRssMb: 118,
    hostThreads: 6,
    cpu0LoadPercent: 61,
    cpu0Pinned: 0,
    cpu0RamUsedBytes: 24_576,
    cpu0RamTotalBytes: 131_072,
    cpu1LoadPercent: 12,
    cpu1Pinned: 0,
    cpu1RamUsedBytes: 8_192,
    cpu1RamTotalBytes: 65_536,
    dmaTransfers: 640n,
    dmaStallCycles: 45n,
    busContentionCycles: 12n,
    irqCount: 256n,
    irqMaxLatencyCycles: 184n,
    irqLatencyBuckets: [12n, 48n, 92n, 64n, 28n, 10n, 2n, 0n],
    npuActiveCycles: 82_000n,
    npuStallCycles: 18_000n,
    cpu0MspLowestSp: 0x2000_1900,
    cpu0MspMaxUsedBytes: 1792,
    cpu0PspLowestSp: 0x2000_3400,
    cpu0PspMaxUsedBytes: 3072,
  });
}

function buildStackPayload(): Uint8Array {
  const buf = new Uint8Array(30);
  const v = new DataView(buf.buffer);
  v.setUint8(0, 0);
  v.setUint32(1, 0x2000_1d00, true);
  v.setUint32(5, 0x2000_3800, true);
  v.setUint32(9, 0x2000_1900, true);
  v.setUint32(13, 0x2000_3400, true);
  v.setUint8(17, 1);
  v.setUint32(18, 0x2000_0000, true);
  v.setUint32(22, 0x4000, true);
  v.setUint32(26, 0, true);
  return buf;
}

async function mountMockRpcSocket(page: Page): Promise<void> {
  let coverageResetDone = false;
  await page.routeWebSocket(/ws:\/\/127\.0\.0\.1:4599/, (ws) => {
    let rxBuf = new Uint8Array(0);
    ws.onMessage((msg) => {
      if (typeof msg === 'string') return;
      const chunk = new Uint8Array(msg.buffer, msg.byteOffset, msg.byteLength);
      const combined = new Uint8Array(rxBuf.length + chunk.length);
      combined.set(rxBuf);
      combined.set(chunk, rxBuf.length);
      const { frames, remainder } = splitFrames(combined);
      rxBuf = remainder;
      for (const frame of frames) {
        if (frame.kind === Kind.Hello) {
          ws.send(Buffer.from(encodeFrame(Kind.Hello, encodeHello(0x0000_7fff | CAP_SESSION_LIFECYCLE))));
          continue;
        }
        if (frame.kind !== Kind.Request) continue;
        const req = decodeRequest(frame.payload);
        const replyOk = (payload: Uint8Array) =>
          ws.send(Buffer.from(encodeFrame(Kind.Response, encodeResponse(req.id, true, payload))));

        if (req.method === Method.SessionStatus) replyOk(buildSessionStatusPayload());
        else if (req.method === Method.Metrics) replyOk(buildMetricsPayload());
        else if (req.method === Method.Stack) replyOk(buildStackPayload());
        else if (req.method === Method.Now) replyOk(new Uint8Array(8));
        else if (req.method === Method.Folded) replyOk(encodeText('Reset_Handler;main;foc_current_step 24\n'));
        else if (req.method === Method.CoverageSnapshot) {
          replyOk(encodeText(coverageResetDone ? EMPTY_COVERAGE_JSON : SAMPLE_COVERAGE_JSON));
        } else if (req.method === Method.CoverageReset) {
          coverageResetDone = true;
          replyOk(new Uint8Array([1]));
        } else if (req.method === Method.BoardParts) replyOk(new Uint8Array(24));
        else if (req.method === Method.ListParts || req.method === Method.HistoryBranches) replyOk(encodeText(''));
        else replyOk(new Uint8Array([1]));
      }
    });
  });
}

test.describe('Theme Switching & Coverage Explorer', () => {
  test('switches between Dark, Light, and System themes and persists across reload', async ({ page }) => {
    await page.setViewportSize({ width: 1440, height: 900 });
    await page.goto('/launch');
    await expect(page.locator('html')).toHaveAttribute('data-theme', 'dark');
    await auditEditorialSlateScreen(page, 'theme-default-dark');

    await page.getByTestId('settings-trigger').click();
    await page.getByTestId('settings-tab-appearance').click();
    await expect(page.getByTestId('settings-theme-selector')).toBeVisible();

    await page.getByTestId('settings-theme-light').click();
    await expect(page.locator('html')).toHaveAttribute('data-theme', 'light');
    const lightBg = await page.evaluate(() => getComputedStyle(document.body).backgroundColor);
    expect(lightBg).toBe('rgb(247, 249, 252)');

    await page.getByTestId('settings-save-btn').click();
    await page.reload();
    await expect(page.locator('html')).toHaveAttribute('data-theme', 'light');

    await page.getByTestId('settings-trigger').click();
    await page.getByTestId('settings-tab-appearance').click();
    await page.emulateMedia({ colorScheme: 'dark' });
    await page.getByTestId('settings-theme-system').click();
    await expect(page.locator('html')).toHaveAttribute('data-theme', 'dark');

    await page.emulateMedia({ colorScheme: 'light' });
    await expect(page.locator('html')).toHaveAttribute('data-theme', 'light');

    await page.getByTestId('settings-theme-dark').click();
    await page.getByTestId('settings-save-btn').click();
    await expect(page.locator('html')).toHaveAttribute('data-theme', 'dark');
  });

  test('renders 184B hardware telemetry cards and Coverage Explorer with expandable line/branch hits and Reset', async ({
    page,
  }) => {
    await mountMockRpcSocket(page);
    await page.setViewportSize({ width: 1440, height: 900 });
    await page.goto('/launch?ws=' + encodeURIComponent('ws://127.0.0.1:4599'));
    await expect(page.getByTestId('statusbar-connection-btn')).toContainText('127.0.0.1', { timeout: 10_000 });

    await page.getByTestId('activity-profile').click();
    await expect(page).toHaveURL(/\/profile$/);

    await expect(page.getByTestId('profile-dma-section')).toContainText('640', { timeout: 10_000 });
    await expect(page.getByTestId('profile-irq-section')).toContainText('max 184 cyc');
    await expect(page.getByTestId('profile-irq-histogram').locator('.irq-col')).toHaveCount(8);
    await expect(page.getByTestId('profile-npu-section')).toContainText('82.0% active');
    await expect(page.getByTestId('profile-hw-stack-hwm')).toContainText('0x20001900');

    await page.getByTestId('profile-tab-coverage').click();
    await expect(page.getByTestId('coverage-explorer')).toBeVisible();
    await expect(page.getByTestId('coverage-kpi-strip')).toContainText('75.0%', { timeout: 10_000 });
    await expect(page.getByTestId('coverage-kpi-strip')).toContainText('100.0%');

    const fileRow = page.getByTestId('coverage-file-row').first();
    await expect(fileRow).toContainText('src/control/foc_loop.c');
    await fileRow.click();

    const details = page.getByTestId('coverage-file-details');
    await expect(details).toBeVisible();
    await expect(details).toContainText('foc_current_step');
    await expect(details).toContainText('BR T:18 / NT:6');
    await expect(details.getByTestId('coverage-line-row')).toHaveCount(4);

    await auditEditorialSlateScreen(page, 'profile-coverage-explorer-dark');

    await page.getByTestId('coverage-reset-btn').click();
    await expect(page.getByTestId('coverage-kpi-strip')).toContainText('0.0%', { timeout: 10_000 });
  });
});
