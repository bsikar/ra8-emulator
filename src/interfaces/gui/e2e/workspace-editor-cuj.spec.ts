import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { expect, test } from '@playwright/test';
import { auditEditorialSlateScreen } from './helpers/editorial-slate-audit';
import { startServeFixture, type ServedEmulatorHandle } from './helpers/serve-fixture';

test.describe('Plain Workspace Deep-Link, Auto Target Host & Text Editor CUJ', () => {
  let served: ServedEmulatorHandle;
  let tempRoot = '';
  let tempWorkspace = '';
  let tempHome = '';

  test.beforeAll(async () => {
    tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'ra8-editor-cuj-'));
    tempWorkspace = path.join(tempRoot, 'plain-workspace');
    tempHome = path.join(tempRoot, 'home');
    fs.mkdirSync(path.join(tempWorkspace, 'src'), { recursive: true });
    fs.mkdirSync(tempHome, { recursive: true });

    fs.writeFileSync(path.join(tempWorkspace, 'notes.md'), '# Board Notes\nInitial note line\n');
    fs.writeFileSync(
      path.join(tempWorkspace, 'src', 'main.c'),
      '#include <stdint.h>\nint main(void) {\n  return 0;\n}\n'
    );
    fs.writeFileSync(
      path.join(tempWorkspace, 'asset.dat'),
      Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x00, 0x01, 0x02, 0x03, 0xff, 0xfe])
    );

    served = await startServeFixture(
      null,
      ['--workspace', tempWorkspace],
      { HOME: tempHome, XDG_DATA_HOME: path.join(tempHome, '.local', 'share') }
    );
  });

  test.afterAll(async () => {
    await served?.stop();
    if (tempRoot && fs.existsSync(tempRoot)) {
      fs.rmSync(tempRoot, { recursive: true, force: true });
    }
  });

  test('/open?ws= deep-link connects cleanly, auto-populates Target Host, and opens notes.md in /editor', async ({ page }) => {
    await page.setViewportSize({ width: 1440, height: 900 });
    await page.goto(`/open?ws=${encodeURIComponent(served.wsUrl)}`);

    await expect(page.getByTestId('statusbar-connection-btn')).toContainText('127.0.0.1', { timeout: 10_000 });
    await expect(page.getByTestId('open-entry-notes.md')).toBeVisible({ timeout: 10_000 });
    await expect(page.getByTestId('open-ws-input')).toHaveValue(served.wsUrl);
    await expect(page.getByTestId('open-host-select')).toHaveValue(served.wsUrl);
    await auditEditorialSlateScreen(page, 'open-deeplink-1440x900');

    await page.getByTestId('open-entry-notes.md').click();
    await expect(page).toHaveURL(/\/editor$/, { timeout: 10_000 });
    await expect(page.locator('.cm-content')).toContainText(/Initial note line/);
    await expect(page.getByTestId('editor-active-language')).toHaveText('Markdown');
    await expect(page.getByText('REJECTED ARTIFACT')).toHaveCount(0);
    await auditEditorialSlateScreen(page, 'editor-notes-1440x900');

    await page.setViewportSize({ width: 1280, height: 720 });
    await auditEditorialSlateScreen(page, 'editor-notes-1280x720');
  });

  test('edits and saves notes.md and src/main.c, displays binary notice, and rejects path traversal', async ({ page }) => {
    await page.setViewportSize({ width: 1440, height: 900 });
    await page.goto(`/editor?ws=${encodeURIComponent(served.wsUrl)}`);
    await expect(page.getByTestId('editor-tree-item-notes.md')).toBeVisible({ timeout: 10_000 });

    await page.getByTestId('editor-tree-item-notes.md').click();
    const cmContent = page.locator('.cm-content');
    await expect(cmContent).toContainText(/Board Notes/);

    await cmContent.click();
    await page.keyboard.press('ControlOrMeta+a');
    await page.keyboard.insertText('# Board Notes\nSaved via shortcut\n');
    await expect(page.getByTestId('editor-tab-dirty')).toBeVisible();
    await page.keyboard.press('ControlOrMeta+s');
    await expect(page.getByTestId('editor-tab-dirty')).toHaveCount(0, { timeout: 10_000 });
    expect(fs.readFileSync(path.join(tempWorkspace, 'notes.md'), 'utf8')).toContain('Saved via shortcut');

    await page.getByTestId('editor-tree-item-src/main.c').click();
    await expect(page.getByTestId('editor-active-language')).toHaveText('C');
    await cmContent.click();
    await page.keyboard.press('ControlOrMeta+a');
    await page.keyboard.insertText('#include <stdint.h>\nint main(void) {\n  return 42;\n}\n');
    await page.getByTestId('editor-save-btn').click();
    await expect(page.getByTestId('editor-saved-status')).toBeVisible({ timeout: 10_000 });
    expect(fs.readFileSync(path.join(tempWorkspace, 'src', 'main.c'), 'utf8')).toContain('return 42;');

    await page.getByTestId('editor-tree-item-asset.dat').click();
    await expect(page.getByTestId('editor-binary-notice')).toBeVisible();
    await expect(page.getByText('REJECTED ARTIFACT')).toHaveCount(0);

    await page.getByTestId('editor-open-path-input').fill('../outside.txt');
    await page.getByTestId('editor-open-path-btn').click();
    await expect(page.getByTestId('editor-file-error')).toContainText('escapes the workspace root');
  });

  test('creating a plain workspace on a connected backend enters /editor without requiring an ELF', async ({ page }) => {
    const newWsDir = path.join(tempRoot, 'created-plain-ws');
    await page.setViewportSize({ width: 1440, height: 900 });
    await page.goto(`/launch?ws=${encodeURIComponent(served.wsUrl)}`);
    await expect(page.getByTestId('statusbar-connection-btn')).toContainText('127.0.0.1', { timeout: 10_000 });

    await page.getByTestId('launch-action-new').click();
    await expect(page.getByTestId('new-workspace-dialog')).toBeVisible();
    await expect(page.getByTestId('new-ws-url')).toHaveValue(served.wsUrl);
    await expect(page.getByTestId('new-ws-host-select')).toHaveValue(served.wsUrl);

    await page.getByTestId('new-ws-name').fill('Plain Lab');
    await page.getByTestId('new-ws-path').fill(newWsDir);
    await page.getByTestId('new-ws-create-btn').click();

    await expect(page).toHaveURL(/\/editor$/, { timeout: 10_000 });
    await expect(page.getByTestId('editor-sidebar')).toContainText('Plain Lab');
    await expect(page.getByTestId('editor-tree-item-src')).toBeVisible({ timeout: 10_000 });
  });
});
