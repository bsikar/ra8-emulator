# Display UI fixtures

- `ra8_ui.elf` — built at ra8-ui `92c693eb` ("Let panels paint their own background and bump firmware") with `zig build image` and debug-stripped for the public harness fixtures (`tests/session/harness/harness_test.zig`, `files_test.zig`).
- `ra8_ui_debug.elf` — built at ra8-ui `b4950837dc42f8adb2fc4178d2a6afd8912757ef` (firmware submodule `eee6fbcdca11e1b1630c47ba387bc77095a85f30`, `-Dwidget-names` enabled by default) and debug-stripped only so `.symtab` retains `ra8_widget_debug_tree` for `tests/session/harness/tap_part_test.zig`.
- `tap.input` — touch script fed by the harness (`x y delay_ms` per line).

The image's own source sits beside it:

- `app/` — UI application (`app/root.zig` module root; screens, chrome, data), importing `ra8_widget` and `canvas` from ra8-ui's pinned `ra8-firmware` dependency.
- `board/src/main.zig` — Cortex-M85 image entry handing the UI module to the board.

Rebuild either ELF from ra8-ui with Arm GNU 13.3.rel1 on `PATH` (substituting commit and output filename from above):

```sh
git checkout <commit>
zig build image
arm-none-eabi-strip --strip-debug -o <ra8_ui|ra8_ui_debug>.elf zig-out/image/ra8_ui.elf
```

If an image is rebuilt, update the commit hash in the corresponding harness
test header comment and re-check the expected frame sizes (1072x1448).
