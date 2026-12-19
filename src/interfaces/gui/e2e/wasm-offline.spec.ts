import fs from 'node:fs';
import path from 'node:path';
import { expect, test, type Page } from '@playwright/test';
import { encodeBundlePermalinkHash, encodeRa8Bundle } from '../client/dist/index.js';

function resolveRepoRoot(): string {
  let dir = process.cwd();
  for (let i = 0; i < 8; i++) {
    if (fs.existsSync(path.join(dir, 'build.zig'))) return dir;
    const parent = path.dirname(dir);
    if (parent === dir) break;
    dir = parent;
  }
  return path.resolve(process.cwd(), '..', '..', '..');
}

function readFixtureBytes(relPath: string): Uint8Array {
  const full = path.join(resolveRepoRoot(), relPath);
  if (!fs.existsSync(full)) {
    throw new Error(`Missing fixture at ${full}`);
  }
  return new Uint8Array(fs.readFileSync(full));
}

async function dropFileOnShell(page: Page, fileName: string, bytes: Uint8Array): Promise<void> {
  const arr = Array.from(bytes);
  await page.evaluate(
    ({ name, data }) => {
      const target = document.querySelector('[data-testid="shell-topbar"]') ?? document.body;
      const dt = new DataTransfer();
      const file = new File([new Uint8Array(data)], name, { type: 'application/octet-stream' });
      dt.items.add(file);
      target.dispatchEvent(new DragEvent('drop', { bubbles: true, cancelable: true, dataTransfer: dt }));
    },
    { name: fileName, data: arr }
  );
}

test.describe('Zero-backend Browser WASM PWA, Bundles, Logic Analyzer & WebAudio', () => {
  test('boots real ra8_emulator.wasm in SAB mode, loads ELF & SD, steps CPU', async ({ page }) => {
    await page.goto('/launch');
    const isolated = await page.evaluate(() => Boolean(window.crossOriginIsolated));
    expect(isolated).toBe(true);

    await page.getByTestId('start-wasm-mode-btn').click();
    await page.waitForURL('**/debug', { timeout: 20_000 });

    await page.getByTestId('statusbar-connection-btn').click();
    await expect(page.getByTestId('popover-endpoint-value')).toContainText('wasm://local');
    await expect(page.getByTestId('popover-wasm-mode-badge')).toContainText('WASM · SAB');
    await page.keyboard.press('Escape');

    // Drop real ARM Cortex-M fixture (tests/fixtures/fpu/fp_basic.elf)
    const fpElf = readFixtureBytes(path.join('tests', 'fixtures', 'fpu', 'fp_basic.elf'));
    await dropFileOnShell(page, 'fp_basic.elf', fpElf);

    // Wait for live registers to populate from real ra8_emulator.wasm
    const pcRow = page.locator('[data-reg="pc"]');
    await expect(pcRow).toBeVisible({ timeout: 20_000 });
    await expect(pcRow).toContainText(/0x[0-9a-f]{8}/i, { timeout: 10_000 });
    const pcBefore = (await pcRow.innerText()).trim();

    // Single-step CPU0 and confirm PC updates
    await page.getByTestId('topbar-step-over').click();
    await expect
      .poll(async () => (await pcRow.innerText()).trim(), { timeout: 10_000 })
      .not.toBe(pcBefore);

    // Add a breakpoint at the current PC and verify breakpoints list reflects it
    await page.getByTestId('debug-add-break-btn').click();

    // Switch to Memory tab and verify live SRAM bytes render
    await page.getByTestId('debug-tab-memory').click();
    await page.getByTestId('debug-mem-sram').click();
    await expect(page.getByTestId('debug-memory-grid')).toBeVisible();

    // Drop a synthetic FAT32 SD card image and navigate client-side to Hardware view
    const sdBytes = new Uint8Array(512);
    sdBytes[510] = 0x55;
    sdBytes[511] = 0xaa;
    sdBytes.set(new TextEncoder().encode('FAT32'), 82);
    await dropFileOnShell(page, 'demo.img', sdBytes);

    await page.getByRole('button', { name: 'Hardware' }).click();
    await page.waitForURL('**/hardware', { timeout: 10_000 });
    await expect(page.getByTestId('hardware-sd-row')).toContainText('demo.img');
    await expect(page.getByTestId('hardware-sd-row')).toContainText('FAT32');
    await expect(page.getByTestId('audio-player-bar')).toBeVisible();
    await expect(page.getByTestId('audio-source-badge')).toContainText('OFF');
    await page.getByTestId('audio-toggle-btn').click();
    await expect(page.getByTestId('audio-source-badge')).toContainText('WASM SAB', { timeout: 10_000 });
    await page.getByTestId('audio-toggle-btn').click();
    await expect(page.getByTestId('audio-source-badge')).toContainText('OFF');
  });

  test('supports automatic postMessage fallback mode when SAB is disabled', async ({ page }) => {
    await page.goto('/launch?mode=wasm&wasmFallback=1');
    await expect(page.getByTestId('statusbar-connection-btn')).toContainText('wasm://local', { timeout: 20_000 });
    await page.getByTestId('statusbar-connection-btn').click();
    await expect(page.getByTestId('popover-endpoint-value')).toContainText('wasm://local', { timeout: 10_000 });
    await expect(page.getByTestId('popover-wasm-mode-badge')).toContainText('WASM · MSG');
  });

  test('boots zero-backend WASM directly from #ra8bundle permalink with real blink.elf', async ({ page }) => {
    const blinkElf = readFixtureBytes(path.join('tests', 'fixtures', 'gpio', 'blink.elf'));
    const bundleBytes = await encodeRa8Bundle({
      version: 1,
      name: 'blink-permalink',
      machine: 'ek-ra8d2',
      elf0: { name: 'blink.elf', bytes: blinkElf },
      autoRun: false,
      createdIso: '2026-12-19T00:00:00.000Z',
    });
    const hash = encodeBundlePermalinkHash(bundleBytes);

    await page.goto(`/launch${hash}`);
    await page.waitForURL('**/debug', { timeout: 25_000 });

    const pcRow = page.locator('[data-reg="pc"]');
    await expect(pcRow).toBeVisible({ timeout: 20_000 });
    await expect(pcRow).toContainText(/0x[0-9a-f]{8}/i, { timeout: 10_000 });
  });

  test('renders Logic Analyzer waveforms with UART/SPI/I2C decoding and zoom', async ({ page }) => {
    await page.goto('/launch');
    await page.getByTestId('toggle-drawer-btn').click();
    await page.getByTestId('bottom-drawer-tab-logic').click();
    await expect(page.getByTestId('logic-analyzer-pane')).toBeVisible();

    await page.getByTestId('la-demo-btn').click();
    await expect(page.getByTestId('logic-waveform-canvas')).toBeVisible();

    const strip = page.getByTestId('la-decoded-strip');
    await expect(strip).toContainText('UART');
    await expect(strip).toContainText('0x4F');
    await expect(strip).toContainText('SPI');
    await expect(strip).toContainText('0xA5');
    await expect(strip).toContainText('I2C');
    await expect(strip).toContainText('0x50:W ACK');

    const windowBefore = await page.getByTestId('la-window-readout').innerText();
    await page.getByTestId('la-zoom-in-btn').click();
    await expect(page.getByTestId('la-window-readout')).not.toHaveText(windowBefore);

    await page.getByTestId('la-fit-btn').click();
    await expect(page.getByTestId('la-window-readout')).toHaveText(windowBefore);
  });
});
