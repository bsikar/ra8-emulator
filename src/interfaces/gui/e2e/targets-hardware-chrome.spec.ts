import path from 'node:path';
import { expect, test } from '@playwright/test';
import { attachPageErrorGuard, auditEditorialSlateScreen } from './helpers/editorial-slate-audit';
import { startServeFixture, type ServedEmulatorHandle } from './helpers/serve-fixture';

test.describe('Targets, Hardware Panel, Debug Idle/Delta & Responsive Chrome', () => {
  let server: ServedEmulatorHandle | null = null;

  test.afterEach(async () => {
    if (server) {
      await server.stop();
      server = null;
    }
  });

  test('verifies /targets empty state, /debug idle honesty, and /hardware zero-toast idle load', async ({ page }) => {
    const guard = attachPageErrorGuard(page);
    server = await startServeFixture(null);

    await page.goto(`/targets?ws=${encodeURIComponent(server.wsUrl)}`);
    await expect(page.getByTestId('target-card-local')).toBeVisible();
    await expect(page.getByTestId('targets-unavailable-notice')).toBeVisible();
    await expect(page.getByTestId('targets-refresh-btn')).toBeDisabled();
    await auditEditorialSlateScreen(page, 'targets-idle');

    // /debug idle session must NOT show fake 0x00000000 register values
    await page.goto('/debug');
    await expect(page.getByText('No firmware loaded — open or build an ELF to inspect registers.')).toBeVisible();
    await expect(page.locator('[data-reg="pc"]')).toHaveCount(0);

    // /hardware idle session must not emit error toasts
    await page.goto('/hardware');
    await page.waitForTimeout(300);
    await expect(page.locator('.toast-item.is-fault')).toHaveCount(0);
    await expect(page.getByTestId('toggle-right-aux-btn')).toBeDisabled();
    guard.assertNoPageErrors();
  });

  test('verifies /hardware interactive panel coordinates, audio controls, fault accordion, and /debug Δ Changed', async ({
    page,
  }) => {
    const guard = attachPageErrorGuard(page);
    server = await startServeFixture(path.join('tests', 'fixtures', 'gpio', 'blink.elf'));

    await page.goto(`/debug?ws=${encodeURIComponent(server.wsUrl)}`);
    await expect(page.locator('[data-reg="pc"]')).toContainText(/0x[0-9a-f]{8}/, { timeout: 10_000 });

    // TopBar Run Config & Connection Popover mutual exclusion
    await page.getByTestId('topbar-target-chip').click();
    await expect(page.getByTestId('topbar-run-config-popover')).toBeVisible();
    await page.getByTestId('statusbar-connection-btn').click();
    await expect(page.getByTestId('connection-popover')).toBeVisible();
    await expect(page.getByTestId('topbar-run-config-popover')).toBeHidden();
    await page.keyboard.press('Escape');

    // Invalid watchpoint symbol emits toast error instead of failing silently
    await page.getByTestId('debug-bp-add-toggle').click();
    await page.getByRole('button', { name: 'Watchpoint' }).click();
    await page.getByTestId('debug-bp-target-input').fill('no_such_symbol_xyz');
    await page.getByTestId('debug-bp-submit-btn').click();
    await expect(page.getByRole('region', { name: 'Status notifications' })).toContainText('Watchpoint requires');

    // Step once and filter registers via Δ Changed
    await page.getByTestId('debug-step-btn').click();
    await page.getByTestId('debug-reg-only-changed').click();
    await expect(page.getByTestId('debug-reg-only-changed')).toHaveClass(/is-active/);

    // /hardware interactive panel coordinate mapping & controls
    await page.goto('/hardware');
    const canvas = page.getByTestId('hardware-lcd-canvas');
    await expect(canvas).toBeVisible();
    const box = await canvas.boundingBox();
    expect(box).not.toBeNull();
    if (box) {
      await page.mouse.move(box.x + box.width * 0.85, box.y + box.height * 0.8);
      const readout = await page.getByTestId('hardware-crosshair-readout').innerText();
      const m = /x:\s*(\d+)\s+y:\s*(\d+)/.exec(readout);
      expect(m, `expected numeric crosshair readout, got "${readout}"`).not.toBeNull();
      expect(Number(m![1])).toBeGreaterThan(240);
      expect(Number(m![2])).toBeGreaterThan(136);
    }

    // Audio player bar controls & Fault Injector collapse/expand
    await expect(page.getByTestId('audio-player-bar')).toBeVisible();
    await page.getByTestId('audio-volume-slider').fill('0.5');
    await page.getByTestId('hardware-fault-toggle').click();
    await expect(page.getByTestId('hardware-fault-part')).toBeVisible();
    await page.getByTestId('hardware-fault-toggle').click();
    await expect(page.getByTestId('hardware-fault-part')).toBeHidden();
    guard.assertNoPageErrors();
  });

  test('verifies all 6 Bottom Drawer tabs, maximize/restore, resize keyboard, and mobile nav', async ({ page }) => {
    const guard = attachPageErrorGuard(page);
    await page.goto('/editor');
    await expect(page.getByTestId('toggle-right-aux-btn')).toBeEnabled();

    await page.getByTestId('toggle-drawer-btn').click();
    for (const tab of ['console', 'build', 'problems', 'terminal', 'rewind', 'logic']) {
      await page.getByTestId(`bottom-drawer-tab-${tab}`).click();
      await expect(page.getByTestId(`bottom-drawer-tab-${tab}`)).toHaveAttribute('aria-selected', 'true');
      if (tab === 'rewind') {
        await expect(page.getByTestId('drawer-rewind-notice')).toContainText('Rewind transport unavailable');
      }
    }

    await page.getByTestId('bottom-drawer-maximize').click();
    await expect(page.getByTestId('bottom-drawer')).toHaveClass(/is-maximized/);
    await page.getByTestId('bottom-drawer-maximize').click();
    await expect(page.getByTestId('bottom-drawer')).not.toHaveClass(/is-maximized/);

    const handle = page.getByTestId('bottom-drawer-resize-handle');
    await handle.focus();
    const before = Number(await handle.getAttribute('aria-valuenow'));
    await page.keyboard.press('ArrowUp');
    await expect
      .poll(async () => Number(await handle.getAttribute('aria-valuenow')))
      .toBeGreaterThan(before);

    // Mobile viewport navigation & More sheet
    await page.setViewportSize({ width: 390, height: 844 });
    await expect(page.getByTestId('mobile-bottom-nav')).toBeVisible();
    await page.getByTestId('mobile-nav-board').click();
    await expect(page).toHaveURL(/\/hardware$/);
    await page.getByTestId('mobile-nav-more').click();
    await expect(page.getByTestId('mobile-more-sheet')).toBeVisible();
    await page.getByRole('menuitem', { name: 'Settings' }).click();
    await expect(page.getByTestId('settings-modal')).toBeVisible();
    guard.assertNoPageErrors();
  });
});
