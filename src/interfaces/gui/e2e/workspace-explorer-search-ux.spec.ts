import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { expect, test, type Page } from '@playwright/test';
import { auditEditorialSlateScreen } from './helpers/editorial-slate-audit';
import { startServeFixture, type ServedEmulatorHandle } from './helpers/serve-fixture';

function trackRuntimeErrors(page: Page): { consoleErrors: string[]; pageErrors: string[] } {
  const consoleErrors: string[] = [];
  const pageErrors: string[] = [];
  page.on('console', (msg) => {
    if (msg.type() === 'error') consoleErrors.push(msg.text());
  });
  page.on('pageerror', (err) => pageErrors.push(err.message));
  return { consoleErrors, pageErrors };
}

test.describe('Persistent Explorer, Context Menu CRUD, Workspace Regex Search & Menu UX CUJ', () => {
  let served: ServedEmulatorHandle;
  let tempRoot = '';
  let tempWorkspace = '';
  let tempHome = '';

  test.beforeAll(async () => {
    tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'ra8-explorer-ux-'));
    tempWorkspace = path.join(tempRoot, 'workbench-ws');
    tempHome = path.join(tempRoot, 'home');
    fs.mkdirSync(path.join(tempWorkspace, 'src', 'drivers'), { recursive: true });
    fs.mkdirSync(tempHome, { recursive: true });

    fs.writeFileSync(path.join(tempWorkspace, 'README.md'), '# Firmware Notes\nTODO_BOARD_REV: EK-RA8D2\n');
    fs.writeFileSync(
      path.join(tempWorkspace, 'src', 'main.c'),
      '#include <stdint.h>\n// TODO_BOARD_REV boot entry\nint main(void) {\n  return 42;\n}\n'
    );
    fs.writeFileSync(
      path.join(tempWorkspace, 'src', 'drivers', 'uart.c'),
      'void uart_init(uint32_t baud) {\n  (void)baud;\n}\n'
    );
    fs.writeFileSync(
      path.join(tempWorkspace, 'blob.bin'),
      Buffer.from([0x00, 0x01, 0x7f, 0xff, 0x00, 0x42, 0x10, 0x20])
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

  test('persistent explorer stays visible across workbench views with nested folders, breadcrumbs, and toggle', async ({ page }) => {
    const { consoleErrors, pageErrors } = trackRuntimeErrors(page);
    await page.setViewportSize({ width: 1440, height: 900 });
    await page.goto(`/editor?ws=${encodeURIComponent(served.wsUrl)}`);

    const explorer = page.getByTestId('workspace-explorer-panel');
    await expect(explorer).toBeVisible({ timeout: 10_000 });
    await expect(page.getByTestId('editor-tree-item-src/main.c')).toBeVisible({ timeout: 10_000 });

    // Expand nested folder src/drivers and click uart.c
    await page.getByTestId('editor-tree-item-src/drivers').click();
    await expect(page.getByTestId('editor-tree-item-src/drivers/uart.c')).toBeVisible();
    await page.getByTestId('editor-tree-item-src/drivers/uart.c').click();
    await expect(page.getByTestId('editor-textarea')).toHaveValue(/uart_init/);
    await expect(page.getByTestId('explorer-breadcrumbs')).toContainText('drivers');
    await expect(page.getByTestId('explorer-breadcrumbs')).toContainText('uart.c');

    // Switch across workbench routes -> persistent explorer stays visible
    for (const nav of ['activity-debug', 'activity-hardware']) {
      await page.getByTestId(nav).click();
      await expect(explorer).toBeVisible();
      await expect(page.getByTestId('editor-tree-item-src/main.c')).toBeVisible();
    }
    await page.getByTestId('toggle-drawer-btn').click();
    await page.getByTestId('bottom-drawer-tab-console').click();
    await expect(page.getByTestId('bottom-drawer')).toBeVisible();
    await expect(explorer).toBeVisible();

    // Clicking a file opens it in /editor
    await page.getByTestId('editor-tree-item-src/main.c').click();
    await expect(page).toHaveURL(/\/editor$/);
    await expect(page.getByTestId('editor-textarea')).toHaveValue(/return 42;/);
    await auditEditorialSlateScreen(page, 'persistent-explorer-1440x900');

    await page.setViewportSize({ width: 1280, height: 720 });
    await auditEditorialSlateScreen(page, 'persistent-explorer-1280x720');
    await page.setViewportSize({ width: 1440, height: 900 });

    // Collapse & reopen via toggle button and Ctrl/Cmd+B
    await page.getByTestId('toggle-sidebar-btn').click();
    await expect(explorer).toBeHidden();
    await page.keyboard.press('ControlOrMeta+b');
    await expect(explorer).toBeVisible();

    expect(consoleErrors).toEqual([]);
    expect(pageErrors).toEqual([]);
  });

  test('context menu CRUD creates file & folder, renames, moves, and deletes with explicit confirmation on disk', async ({ page }) => {
    const { consoleErrors, pageErrors } = trackRuntimeErrors(page);
    await page.setViewportSize({ width: 1440, height: 900 });
    await page.goto(`/editor?ws=${encodeURIComponent(served.wsUrl)}`);
    await expect(page.getByTestId('editor-tree-item-src')).toBeVisible({ timeout: 10_000 });

    // Right-click src -> New File... -> src/helper.c
    await page.getByTestId('editor-tree-item-src').click({ button: 'right' });
    await expect(page.getByTestId('explorer-context-menu')).toBeVisible();
    await page.getByTestId('ctx-new-file').click();
    await expect(page.getByTestId('explorer-action-dialog')).toBeVisible();
    await page.getByTestId('explorer-dialog-input').fill('src/helper.c');
    await page.getByTestId('explorer-dialog-confirm').click();

    await expect(page.getByTestId('editor-tree-item-src/helper.c')).toBeVisible({ timeout: 10_000 });
    expect(fs.existsSync(path.join(tempWorkspace, 'src', 'helper.c'))).toBe(true);

    // Right-click src -> New Folder... -> src/hal
    await page.getByTestId('editor-tree-item-src').click({ button: 'right' });
    await page.getByTestId('ctx-new-folder').click();
    await page.getByTestId('explorer-dialog-input').fill('src/hal');
    await page.getByTestId('explorer-dialog-confirm').click();
    await expect(page.getByTestId('editor-tree-item-src/hal')).toBeVisible({ timeout: 10_000 });
    expect(fs.existsSync(path.join(tempWorkspace, 'src', 'hal'))).toBe(true);

    // Accessible ... button -> Rename src/helper.c -> utils.c
    await page.getByTestId('explorer-row-menu-src/helper.c').click();
    await page.getByTestId('ctx-rename').click();
    await page.getByTestId('explorer-dialog-input').fill('utils.c');
    await page.getByTestId('explorer-dialog-confirm').click();
    await expect(page.getByTestId('editor-tree-item-src/utils.c')).toBeVisible({ timeout: 10_000 });
    await expect(page.getByTestId('editor-tab-src/utils.c')).toBeVisible();
    expect(fs.existsSync(path.join(tempWorkspace, 'src', 'utils.c'))).toBe(true);
    expect(fs.existsSync(path.join(tempWorkspace, 'src', 'helper.c'))).toBe(false);

    // Right-click src/utils.c -> Move -> src/hal/utils.c
    await page.getByTestId('editor-tree-item-src/utils.c').click({ button: 'right' });
    await page.getByTestId('ctx-move').click();
    await page.getByTestId('explorer-dialog-input').fill('src/hal/utils.c');
    await page.getByTestId('explorer-dialog-confirm').click();
    await expect(page.getByTestId('editor-tree-item-src/hal/utils.c')).toBeVisible({ timeout: 10_000 });
    await expect(page.getByTestId('editor-tab-src/hal/utils.c')).toBeVisible();
    expect(fs.existsSync(path.join(tempWorkspace, 'src', 'hal', 'utils.c'))).toBe(true);

    // Open-files menu -> Delete -> Cancel keeps file, Confirm removes file and closes tab
    await page.getByTestId('explorer-open-menu-src/hal/utils.c').click();
    await page.getByTestId('ctx-delete').click();
    await expect(page.getByTestId('explorer-delete-warning')).toContainText('src/hal/utils.c');
    await page.getByTestId('explorer-dialog-cancel').click();
    expect(fs.existsSync(path.join(tempWorkspace, 'src', 'hal', 'utils.c'))).toBe(true);

    await page.getByTestId('explorer-open-menu-src/hal/utils.c').click();
    await page.getByTestId('ctx-delete').click();
    await page.getByTestId('explorer-dialog-confirm').click();
    await expect(page.getByTestId('editor-tree-item-src/hal/utils.c')).toHaveCount(0, { timeout: 10_000 });
    await expect(page.getByTestId('editor-tab-src/hal/utils.c')).toHaveCount(0);
    expect(fs.existsSync(path.join(tempWorkspace, 'src', 'hal', 'utils.c'))).toBe(false);

    expect(consoleErrors).toEqual([]);
    expect(pageErrors).toEqual([]);
  });

  test('Search Everywhere finds workspace filenames, tokens, comments, and regex matches grouped by file', async ({ page }) => {
    const { consoleErrors, pageErrors } = trackRuntimeErrors(page);
    await page.setViewportSize({ width: 1440, height: 900 });
    await page.goto(`/debug?ws=${encodeURIComponent(served.wsUrl)}`);
    await expect(page.getByTestId('workspace-explorer-panel')).toBeVisible({ timeout: 10_000 });

    // Shift+Shift opens Search Everywhere
    await page.keyboard.press('Shift');
    await page.keyboard.press('Shift');
    const dialog = page.getByTestId('search-everywhere-dialog');
    await expect(dialog).toBeVisible();

    // Filename search: main.c
    const input = page.getByTestId('search-everywhere-input');
    await input.fill('main.c');
    await expect(page.getByTestId('search-everywhere-row-ws-file:src/main.c')).toBeVisible({ timeout: 10_000 });

    // Comment/token search across workspace: TODO_BOARD_REV -> file-grouped + binary skipped
    await input.fill('TODO_BOARD_REV');
    await expect(page.getByTestId('search-everywhere-file-group-README.md')).toBeVisible({ timeout: 10_000 });
    await expect(page.getByTestId('search-everywhere-file-group-src/main.c')).toBeVisible({ timeout: 10_000 });
    await expect(page.getByTestId('search-everywhere-binary-skipped')).toContainText('binary skipped');
    await auditEditorialSlateScreen(page, 'search-everywhere-workspace-matches-1440x900');

    // Regex search on Text tab
    await page.getByTestId('search-everywhere-tab-text').click();
    await page.getByTestId('search-everywhere-regex-toggle').click();
    await input.fill('return\\s+4[0-9];');
    const matchBtn = page.getByTestId('search-everywhere-file-group-src/main.c').locator('button').first();
    await expect(matchBtn).toBeVisible({ timeout: 10_000 });
    await expect(matchBtn).toContainText(':4');

    // Click regex match -> navigates to /editor with src/main.c open
    await matchBtn.click();
    await expect(dialog).toBeHidden();
    await expect(page).toHaveURL(/\/editor$/);
    await expect(page.getByTestId('editor-textarea')).toHaveValue(/return 42;/);

    expect(consoleErrors).toEqual([]);
    expect(pageErrors).toEqual([]);
  });

  test('top menu bar organizes execution controls under Run and surfaces Extensions capabilities panel', async ({ page }) => {
    const { consoleErrors, pageErrors } = trackRuntimeErrors(page);
    await page.setViewportSize({ width: 1440, height: 900 });
    await page.goto(`/editor?ws=${encodeURIComponent(served.wsUrl)}`);
    await expect(page.getByTestId('shell-topbar')).toBeVisible({ timeout: 10_000 });

    // File menu has no execution controls
    await page.getByTestId('topbar-menu-btn').click();
    await page.getByTestId('menu-file').click();
    await expect(page.getByTestId('menuitem-nav-open')).toBeVisible();
    await expect(page.getByTestId('menuitem-exec-run')).toHaveCount(0);

    // Edit menu has Find in Workspace, no Step Over / Step Into
    await page.getByTestId('menu-edit').click();
    await expect(page.getByTestId('menuitem-find-in-workspace')).toBeVisible();
    await expect(page.getByTestId('menuitem-exec-over')).toHaveCount(0);
    await expect(page.getByTestId('menuitem-exec-into')).toHaveCount(0);

    // Run menu holds all execution controls
    await page.getByTestId('menu-run').click();
    await expect(page.getByTestId('menuitem-exec-run')).toBeVisible();
    await expect(page.getByTestId('menuitem-exec-over')).toBeVisible();
    await expect(page.getByTestId('menuitem-exec-into')).toBeVisible();
    await expect(page.getByTestId('menuitem-exec-out')).toBeVisible();
    await expect(page.getByTestId('menuitem-exec-reset')).toBeVisible();

    // View -> Extensions & Capabilities opens honest capabilities + board packs + worker extensions sheet
    await page.getByTestId('menu-view').click();
    await page.getByTestId('menuitem-open-extensions').click();
    await expect(page.getByTestId('extensions-sheet-dialog')).toBeVisible();
    await expect(page.getByTestId('ext-capabilities-status')).toContainText('RPC CAPABILITIES');
    await expect(page.getByTestId('ext-capabilities-status')).toContainText('BOARD PACKS');
    await auditEditorialSlateScreen(page, 'extensions-capabilities-1440x900');

    expect(consoleErrors).toEqual([]);
    expect(pageErrors).toEqual([]);
  });
});
