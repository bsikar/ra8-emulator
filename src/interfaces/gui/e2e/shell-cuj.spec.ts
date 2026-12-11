import { expect, test } from '@playwright/test';
import { auditEditorialSlateScreen } from './helpers/editorial-slate-audit';

test.describe('Editorial Slate Shell CUJ', () => {
  test('renders anonymous Editorial Slate chrome with zero overlaps across lazy routes', async ({ page }) => {
    await page.goto('/launch');
    await expect(page.getByRole('heading', { name: 'RA8 Emulator' })).toBeVisible();
    await auditEditorialSlateScreen(page, 'launch');

    await page.getByTestId('activity-debug').click();
    await expect(page).toHaveURL(/\/debug$/);
    await expect(page.getByText('CORE REGISTERS')).toBeVisible();
    await auditEditorialSlateScreen(page, '/debug');

    await page.getByTestId('activity-hardware').click();
    await expect(page).toHaveURL(/\/hardware$/);
    await expect(page.getByText('FITTED PARTS')).toBeVisible();
    await auditEditorialSlateScreen(page, '/hardware');

    await page.goto('/rewind');
    await expect(page).toHaveURL(/\/rewind$/);
    await expect(page.getByText('EXECUTION BRANCHES')).toBeVisible();
    await auditEditorialSlateScreen(page, '/rewind');

    await page.goto('/profile');
    await expect(page).toHaveURL(/\/profile$/);
    await expect(page.getByText('METRICS & STACKS')).toBeVisible();
    await auditEditorialSlateScreen(page, '/profile');

    await page.getByTestId('toggle-drawer-btn').click();
    await page.getByTestId('bottom-drawer-tab-console').click();
    await expect(page.getByText('UART SERIAL STREAM')).toBeVisible();
    await auditEditorialSlateScreen(page, 'drawer-console');
  });

  test('supports Cmd/Ctrl+K Command Mode keyboard CUJ and input-safe shortcuts', async ({ page }) => {
    await page.goto('/launch');
    const wsInput = page.getByTestId('launch-ws-input');
    await wsInput.click();
    await wsInput.fill('ws://127.0.0.1:4567');

    // F10 inside an input must not trigger execution shortcut or swallow keystrokes
    await page.keyboard.press('F10');
    await expect(wsInput).toHaveValue('ws://127.0.0.1:4567');

    // Open Command Mode with ControlOrMeta+k even from inside input
    await page.keyboard.press('ControlOrMeta+k');
    const palette = page.getByTestId('command-palette');
    await expect(palette).toBeVisible();
    await auditEditorialSlateScreen(page, 'command-palette');

    const paletteInput = page.getByTestId('command-palette-input');
    await paletteInput.fill('debug');
    await page.keyboard.press('Enter');

    await expect(palette).toBeHidden();
    await expect(page).toHaveURL(/\/debug$/);
    await auditEditorialSlateScreen(page, 'post-command-debug');
  });

  test('opens settings sheet cleanly from statusbar gear', async ({ page }) => {
    await page.goto('/launch');
    await page.getByTestId('settings-trigger').click();
    await expect(page.getByRole('dialog', { name: 'Session settings' })).toBeVisible();
    await auditEditorialSlateScreen(page, 'settings-sheet');
    await page.keyboard.press('Escape');
    await expect(page.getByRole('dialog', { name: 'Session settings' })).toBeHidden();
  });
});
