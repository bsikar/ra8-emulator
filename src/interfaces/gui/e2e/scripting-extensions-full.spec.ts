import path from 'node:path';
import { expect, test } from '@playwright/test';
import { attachPageErrorGuard, auditEditorialSlateScreen } from './helpers/editorial-slate-audit';
import { startServeFixture, type ServedEmulatorHandle } from './helpers/serve-fixture';

test.describe('Scripts & Extensions Full Flow', () => {
  let server: ServedEmulatorHandle | null = null;

  test.afterEach(async () => {
    if (server) {
      await server.stop();
      server = null;
    }
  });

  test('runs Quick Script against live emulator, saves as extension with output panel, edits, and triggers keybinding', async ({
    page,
  }) => {
    const guard = attachPageErrorGuard(page);
    server = await startServeFixture(path.join('tests', 'fixtures', 'gpio', 'blink.elf'));

    await page.goto(`/debug?ws=${encodeURIComponent(server.wsUrl)}`);
    await expect(page.locator('[data-reg="pc"]')).toContainText(/0x[0-9a-f]{8}/, { timeout: 10_000 });

    // Open via Activity Bar Scripts & Extensions button
    await page.getByTestId('extensions-trigger').click();
    const dialog = page.getByTestId('extensions-sheet-dialog');
    await expect(dialog).toBeVisible();

    // Switch to Quick Script tab & toggle API Reference
    await page.getByTestId('ext-tab-quick-script').click();
    await page.getByTestId('quick-script-api-toggle').click();
    await expect(page.getByTestId('quick-script-api-docs')).toBeVisible();
    await auditEditorialSlateScreen(page, 'quick-script-panel');

    // Run live script exercising getRegisters, step, and uart.send
    const scriptBody = [
      'const before = await ra8.debug.readRegisters(0);',
      'await ra8.debug.step(0);',
      'const after = await ra8.debug.readRegisters(0);',
      'const sent = await ra8.uart.send("PING\\n", 0);',
      'return { beforePc: before.pc, afterPc: after.pc, sent };',
    ].join('\n');
    await page.getByTestId('quick-script-name').fill('Live Step Probe');
    await page.getByTestId('quick-script-editor').fill(scriptBody);
    await page.getByTestId('quick-script-run-btn').click();

    const output = page.getByTestId('quick-script-output');
    await expect(output).toBeVisible({ timeout: 10_000 });
    await expect(output).toContainText('"beforePc"');
    await expect(output).toContainText('"afterPc"');

    // Save as extension -> automatically switches to Extensions tab -> Run -> panel displays result JSON
    await page.getByTestId('quick-script-save-btn').click();
    const savedRow = page.getByTestId('ext-row-user.live-step-probe');
    await expect(savedRow).toContainText('active', { timeout: 10_000 });
    await page.getByTestId('ext-run-user.live-step-probe.run').click();
    await expect(page.getByTestId('ext-panel-user.live-step-probe.run.out')).toContainText('"afterPc"', {
      timeout: 10_000,
    });

    // Click Edit to populate manifest & JS drawer
    await page.getByTestId('ext-edit-user.live-step-probe').click();
    await expect(page.getByTestId('ext-manifest-json')).toHaveValue(/live-step-probe/);
    await expect(page.getByTestId('ext-source-js')).toHaveValue(/beforePc/);

    // Install starter example (contributes Ctrl+Alt+S keybinding), close modal, fire keybinding
    await page.getByTestId('ext-load-template').click();
    await expect(page.getByTestId('ext-row-ra8.target-inspector')).toContainText('active', { timeout: 10_000 });
    await page.keyboard.press('Escape');
    await expect(dialog).toBeHidden();

    await page.keyboard.press('Control+Alt+s');
    await expect(page.getByRole('region', { name: 'Status notifications' })).toContainText(/\S+/, { timeout: 10_000 });
    guard.assertNoPageErrors();
  });
});
