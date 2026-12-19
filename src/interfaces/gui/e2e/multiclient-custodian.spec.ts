import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { expect, test } from '@playwright/test';
import { auditEditorialSlateScreen } from './helpers/editorial-slate-audit';
import { startServeFixture, type ServedEmulatorHandle } from './helpers/serve-fixture';

interface MockCustodianHandle {
  url: string;
  helperPath: string;
  close: () => Promise<void>;
}

interface MockCustodianState {
  boardId: string;
  version: number;
  generation: number;
  phase: string;
  activeLease: { ID: string; WaiterID: string; Holder: string; Generation: number; ExpiresAt: string } | null;
}

function makeSnapshot(st: MockCustodianState) {
  return {
    BoardID: st.boardId,
    Phase: st.phase,
    Generation: st.generation,
    AgentHighWater: 0,
    Version: st.version,
    Lease: st.activeLease,
    Queue: [],
  };
}

function routeCustodianMock(st: MockCustodianState, req: http.IncomingMessage, res: http.ServerResponse, raw: string): void {
  const body = raw ? (JSON.parse(raw) as Record<string, unknown>) : {};
  const urlPath = req.url ?? '/';
  res.setHeader('Content-Type', 'application/json');
  if (urlPath === '/health/live') { res.end('{"ok":true}'); return; }
  if (req.method === 'GET' && urlPath === `/v1/boards/${st.boardId}`) { res.end(JSON.stringify(makeSnapshot(st))); return; }
  if (req.method === 'POST' && urlPath === `/v1/boards/${st.boardId}/take`) {
    st.generation += 1;
    st.version += 1;
    st.phase = 'active';
    const dur = Number(body['duration_seconds'] ?? 1200);
    st.activeLease = {
      ID: String(body['lease_id'] ?? '01945000-0000-7000-8000-000000000010'),
      WaiterID: String(body['request_id'] ?? '01945000-0000-7000-8000-000000000011'),
      Holder: 'pwa-user',
      Generation: st.generation,
      ExpiresAt: new Date(Date.now() + dur * 1000).toISOString(),
    };
    res.end(JSON.stringify({ snapshot: makeSnapshot(st) }));
    return;
  }
  if (req.method === 'POST' && urlPath.endsWith('/extend') && st.activeLease) {
    st.version += 1;
    const dur = Number(body['duration_seconds'] ?? 900);
    st.activeLease = { ...st.activeLease, ExpiresAt: new Date(Date.now() + dur * 1000).toISOString() };
    res.end(JSON.stringify({ snapshot: makeSnapshot(st) }));
    return;
  }
  if (req.method === 'POST' && urlPath === `/v1/boards/${st.boardId}/neutral-challenge` && st.activeLease) {
    res.statusCode = 201;
    res.end(JSON.stringify({
      id: '01945000-0000-7000-8000-000000000099', nonce: 'n-1234', board_id: st.boardId,
      purpose: 'release', lease_id: st.activeLease.ID, generation: st.activeLease.Generation,
      snapshot_version: st.version, agent_high_water: 0, fixture_revision: 'rev-1',
      profile_sha256: '0000000000000000', restore_policy: 'neutral', issued_at: new Date().toISOString(),
    }));
    return;
  }
  if (req.method === 'POST' && urlPath.endsWith('/free')) {
    st.version += 1; st.phase = 'ready'; st.activeLease = null;
    res.end(JSON.stringify({ snapshot: makeSnapshot(st) }));
    return;
  }
  res.statusCode = 404;
  res.end('{"code":"not_found"}');
}

async function startMockCustodian(boardId: string): Promise<MockCustodianHandle> {
  const st: MockCustodianState = { boardId, version: 1, generation: 0, phase: 'ready', activeLease: null };
  const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'ra8-mock-custodian-'));
  const isWin = process.platform === 'win32';
  const helperPath = path.join(tempDir, isWin ? 'neutral.cmd' : 'neutral.sh');
  const helperBody = isWin ? '@echo off\r\necho {"ok":true}\r\n' : '#!/bin/sh\nprintf \'{"ok":true}\'\n';
  fs.writeFileSync(helperPath, helperBody, { mode: 0o755 });

  const server = http.createServer((req, res) => {
    const chunks: Buffer[] = [];
    req.on('data', (chunk: Buffer) => chunks.push(chunk));
    req.on('end', () => routeCustodianMock(st, req, res, Buffer.concat(chunks).toString('utf8')));
  });

  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', () => resolve()));
  const addr = server.address();
  const port = typeof addr === 'object' && addr ? addr.port : 0;
  return {
    url: `http://127.0.0.1:${port}`,
    helperPath,
    close: async () => {
      await new Promise<void>((resolve) => server.close(() => resolve()));
      fs.rmSync(tempDir, { recursive: true, force: true });
    },
  };
}

test.describe('Multi-Client Observer & Bench Custodian Takeover', () => {
  let serve: ServedEmulatorHandle | null = null;
  let custodianMock: MockCustodianHandle | null = null;

  test.afterEach(async () => {
    if (serve) {
      await serve.stop();
      serve = null;
    }
    if (custodianMock) {
      await custodianMock.close();
      custodianMock = null;
    }
  });

  test('assigns second concurrent WebSocket client as server-enforced read-only Observer', async ({ browser }) => {
    serve = await startServeFixture('tests/fixtures/gpio/blink.elf');

    const ctrlCtx = await browser.newContext({ viewport: { width: 1440, height: 900 } });
    const obsCtx = await browser.newContext({ viewport: { width: 1440, height: 900 } });
    const ctrlPage = await ctrlCtx.newPage();
    const obsPage = await obsCtx.newPage();
    try {
      await ctrlPage.goto(`/debug?ws=${encodeURIComponent(serve.wsUrl)}`);
      await expect(ctrlPage.getByTestId('statusbar-connection-btn')).toContainText('127.0.0.1', { timeout: 10_000 });
      await expect(ctrlPage.getByTestId('statusbar-observe-pill')).toHaveCount(0);
      await expect(ctrlPage.getByTestId('topbar-lab-btn')).toHaveCount(0);
      await expect(ctrlPage.getByTestId('topbar-run-toggle')).toBeEnabled();

      await obsPage.goto(`/debug?ws=${encodeURIComponent(serve.wsUrl)}`);
      await expect(obsPage.getByTestId('statusbar-connection-btn')).toContainText('127.0.0.1', { timeout: 10_000 });
      await expect(obsPage.getByTestId('statusbar-observe-pill')).toHaveText('OBSERVE', { timeout: 10_000 });
      await expect(obsPage.getByTestId('topbar-run-toggle')).toBeDisabled();

      await obsPage.getByTestId('statusbar-connection-btn').click();
      await expect(obsPage.getByTestId('popover-observe-toggle')).toContainText('Observer (Server-Enforced)');
      await auditEditorialSlateScreen(obsPage, 'server-enforced-observer-1440x900');
    } finally {
      await obsCtx.close();
      await ctrlCtx.close();
    }
  });

  test('exposes Lab Drawer, Yield Takeover modal, Lease HUD Pill, Extend, and Release when CAP_CUSTODIAN is present', async ({ page }) => {
    const boardId = 'ra8p1-bench-0';
    custodianMock = await startMockCustodian(boardId);
    serve = await startServeFixture(
      'tests/fixtures/gpio/blink.elf',
      ['--custodian-url', custodianMock.url, '--custodian-neutral-helper', custodianMock.helperPath],
      { RA8_CUSTODIAN_BOARDS: boardId }
    );

    await page.setViewportSize({ width: 1440, height: 900 });
    await page.goto(`/debug?ws=${encodeURIComponent(serve.wsUrl)}`);
    await expect(page.getByTestId('topbar-lab-btn')).toBeVisible({ timeout: 10_000 });

    await page.getByTestId('topbar-lab-btn').click();
    await expect(page.getByTestId('lab-bench-drawer')).toBeVisible();
    await expect(page.getByTestId(`lab-board-${boardId}`)).toContainText(boardId);
    await auditEditorialSlateScreen(page, 'custodian-lab-drawer-1440x900');

    await page.getByTestId('lab-takeover-btn').click();
    await expect(page.getByTestId('yield-takeover-modal')).toBeVisible();
    await auditEditorialSlateScreen(page, 'custodian-takeover-modal-1440x900');

    await page.getByTestId('takeover-why-input').fill('e2e interactive bench session');
    await page.getByTestId('takeover-confirm-btn').click();
    await expect(page.getByTestId('yield-takeover-modal')).toBeHidden({ timeout: 10_000 });
    await expect(page.getByTestId('topbar-lease-pill')).toBeVisible({ timeout: 10_000 });
    await expect(page.getByTestId('topbar-lease-pill')).toContainText(boardId);

    await page.getByTestId('lab-close-btn').click();
    await page.getByTestId('lease-extend-btn').click();
    await expect(page.getByTestId('topbar-lease-pill')).toContainText(boardId);

    await page.getByTestId('lease-release-btn').click();
    await expect(page.getByTestId('topbar-lease-pill')).toHaveCount(0, { timeout: 10_000 });
  });
});
