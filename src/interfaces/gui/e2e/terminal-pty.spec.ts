import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { expect, test } from '@playwright/test';
import { attachPageErrorGuard, auditEditorialSlateScreen } from './helpers/editorial-slate-audit';
import { startServeFixture, type ServedEmulatorHandle } from './helpers/serve-fixture';

test.describe('Host PTY Terminal (ConPTY / POSIX)', () => {
  let server: ServedEmulatorHandle | null = null;
  let tempDir: string | null = null;

  test.afterEach(async () => {
    if (server) {
      await server.stop();
      server = null;
    }
    if (tempDir && fs.existsSync(tempDir)) {
      fs.rmSync(tempDir, { recursive: true, force: true });
      tempDir = null;
    }
  });

  test('launches real xterm.js PTY shell, echoes command output, manages multiple tabs, and adapts theme', async ({
    page,
  }) => {
    const guard = attachPageErrorGuard(page);
    tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'ra8-term-e2e-'));
    server = await startServeFixture(null, ['--allow-shell', '--workspace', tempDir]);

    await page.goto(`/open?ws=${encodeURIComponent(server.wsUrl)}`);
    await page.getByTestId('toggle-drawer-btn').click();
    await page.getByTestId('bottom-drawer-tab-terminal').click();
    await expect(page.getByTestId('terminal-empty-notice')).toBeVisible();

    await page.getByRole('button', { name: 'Launch Shell' }).click();
    const xtermHost = page.getByTestId('terminal-xterm-host');
    await expect(xtermHost.locator('.xterm')).toBeVisible({ timeout: 10_000 });
    await expect(page.getByTestId('terminal-fallback-output')).toBeHidden();

    // Type a command and confirm live shell output renders inside xterm rows
    await xtermHost.click();
    await page.keyboard.type('echo RA8_PTY_E2E_OK');
    await page.keyboard.press('Enter');
    await expect(xtermHost).toContainText('RA8_PTY_E2E_OK', { timeout: 10_000 });

    // Multi-tab create, switch, and close
    await page.getByTestId('terminal-new-tab-btn').click();
    const tabs = page.locator('[data-testid^="terminal-tab-"]:not([data-testid^="terminal-tab-close-"])');
    await expect(tabs).toHaveCount(2, { timeout: 10_000 });
    await tabs.first().locator('.tab-select').click();
    await expect(tabs.first()).toHaveClass(/is-active/);

    // Switch Light -> Dark theme and verify terminal remains mounted cleanly
    await page.getByTestId('settings-trigger').click();
    await page.getByTestId('settings-tab-appearance').click();
    await page.getByTestId('settings-theme-light').click();
    await page.getByTestId('settings-save-btn').click();
    await expect(xtermHost.locator('.xterm')).toBeVisible();
    await page.getByTestId('settings-trigger').click();
    await page.getByTestId('settings-tab-appearance').click();
    await page.getByTestId('settings-theme-dark').click();
    await page.getByTestId('settings-save-btn').click();
    await auditEditorialSlateScreen(page, 'terminal-pty-dark');

    await page.locator('[data-testid^="terminal-tab-close-"]').first().click();
    await expect(tabs).toHaveCount(1);
    await page.locator('[data-testid^="terminal-tab-close-"]').first().click();
    await expect(page.getByTestId('terminal-empty-notice')).toBeVisible();
    guard.assertNoPageErrors();
  });

  test('disables Terminal cleanly when daemon omits --allow-shell', async ({ page }) => {
    const guard = attachPageErrorGuard(page);
    tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'ra8-noshell-e2e-'));
    server = await startServeFixture(null, ['--workspace', tempDir]);

    await page.goto(`/open?ws=${encodeURIComponent(server.wsUrl)}`);
    await page.getByTestId('toggle-drawer-btn').click();
    await page.getByTestId('bottom-drawer-tab-terminal').click();
    await expect(page.getByTestId('terminal-unavailable-notice')).toBeVisible();
    await expect(page.getByTestId('terminal-new-tab-btn')).toBeDisabled();
    guard.assertNoPageErrors();
  });
});
