# AGENTS.md

House conventions for ra8-emulator. They win over habit, including habits
carried over from the C tree on `dev` and from ra8-firmware. Read this before
writing code here.

## Layout

The module dependency table below sets the layout. The chip is a
standalone library, the board library uses the chip plus pluggable
components, and the CLI uses one embedding API. The browser GUI uses WebSocket RPC.
Each Zig library and the CLI application is a named build module.
Code in one module imports another by module name (`@import("ra8_chip")`),
never by a relative path that leaves its own directory. Zig refuses a file
import outside a module's root directory and a module name build.zig did not
give it, so the compiler enforces these edges. The table is what build.zig
declares:

```
ra8_host        src/host/               std only: sockets, console, camera backends, host files
ra8_snapshot    src/snapshot/           std only: the snapshot format
ra8_chip        src/chip/               ra8_snapshot
ra8_components  src/components/         ra8_chip, ra8_snapshot
ra8_board       src/board/              ra8_chip, ra8_components, ra8_snapshot
ra8_session     src/session/            ra8_board, ra8_chip, ra8_components
ra8_render      src/interfaces/render/  ra8_session (board composition and encoders)
ra8_rpc         src/interfaces/rpc/     ra8_session, ra8_components, ra8_host, ra8_rpc_wire
ra8_gdb         src/interfaces/gdb/     ra8_session, ra8_chip, ra8_host
ra8_dap         src/interfaces/dap/     ra8_session
ra8_usbip       src/interfaces/usbip/   ra8_board, ra8_chip, ra8_host
cli_app         src/interfaces/cli/     every library and ra8_rpc_wire
Angular PWA     src/interfaces/gui/     browser client of WebSocket RPC; no Zig module
tests/          one test file per source file, on the mirrored path
```

A module imports only modules below it, and only the adapters and the
applications import `ra8_host`. `ra8_rpc_wire` is ra8-firmware's wire library
(named `ra8_rpc` there). Every Zig module's root file is `root.zig` in its
own directory. The run policy (pacing, speed, soak) is `src/session/run/` and the
image loader is `src/board/image/`.

The CLI executable's entry file is `src/interfaces/cli/main.zig`
(ra8_emulator), which imports `cli_app` and `ra8_host`. The Angular PWA
workspace is `src/interfaces/gui/`, with the shared TypeScript SDK under
`client/`. The PWA reads and changes the machine through WebSocket RPC.
There is no native GUI executable, SDL module, or Zig GUI test suite.

Nothing below the applications opens host files or devices. A component that
needs host data declares an interface (a frame source, a byte source, a
socket), and the application fills it from `ra8_host`. `src/root.zig` is the
`ra8` umbrella for tests and embedders. It holds one re-export line per
library and nothing else: no file paths, no CLI, no GUI. Scaffolding (hello
windows, spikes) does not stay in the tree or the build.

Keep this module layout; new code belongs in the layer matching its dependencies.

Inside a module, relative imports down or sideways in the same subtree are
fine. A `../` that leaves the subtree goes through the module root instead.

On-chip blocks keep one directory per block, named for the block
(`periph/gpt/`, `periph/sci/`, `periph/glcdc/`). A genuine singleton stays one
file (`nvic`, `clocks`, `registry`, `crc`), and a block gets its own directory
when it grows a second file. An off-chip part never sits in a controller's
directory: the GT911 is a component, not part of `i3c/`.

A file's name does not repeat its directory's: `periph/canfd/tx_status.zig`,
not `periph/canfd/canfd_tx_status.zig`, and `host/sock/windows.zig`, not
`host/sock/sock_windows.zig`. The directory already says whose file it is. The one
file that carries the directory's name is the block's or the part's own
(`canfd/canfd.zig`). A name Zig keeps for itself gets a fuller one:
`canfd/error_flags.zig`, not `error.zig`.

`tests/` mirrors the source on the same paths, all the way down:
`src/chip/periph/gpt/channel.zig` is tested by
`tests/chip/periph/gpt/channel_test.zig`.

Vendor-neutral Arm machines (`cortex-m33`, `cortex-m55`, `cortex-m85`) live in
`src/chip/core/machine/generic.zig`. Vendor MCU definitions and board wiring
live under `src/chip/vendor/<vendor>/` and `src/board/vendor/<vendor>/`,
mirrored by `tests/chip/vendor/<vendor>/` and `tests/board/vendor/<vendor>/`.

There is no `@cImport` in the tree and no SDL or translate-c dependency.

## Documentation

The repository keeps only what code, tests, tools, or users read:
`README.md`, this file, fixture provenance READMEs under `tests/fixtures/`, and
test goldens such as `tools/*_expected.md` and
`tests/chip/core/cpu/conformance/coverage.md`. Design records and hardware
reference notes are maintained separately by the maintainer.

## One file, one purpose

A file holds one thing, the way a Kotlin class or a DTO gets its own file. A
peripheral block, the bus, the ELF reader, the command line: each is its own
file. Files and functions stay short; split before a file sprawls. Abstraction
is good, over-abstraction is bad: add a seam when a second caller needs it, not
in anticipation of one.

## Inline unit tests

Single-module unit tests live inline in `test "..."` blocks at the bottom of
their matching `src/` source file (with private visibility kept private) and
are discovered through each module's `root.zig` (`ra8_*_unit_tests`,
`ra8_cli_unit_tests`). `tools/gate.zig` treats the first column-0 `test` block (`test "..." {`,
`test {`, or `test ident {`) as the test-tail boundary: production code lives
above it, every `test` block and private test-only helper below it is excluded
from the 400-line production cap (while still enforcing the 80-line function
cap), and any top-level `pub ` declaration below the first `test` block fails
the gate. `tools/lint/line_width.zig` also skips the 120-column line-length
check from the first column-0 `test` block onward.

Cross-module integration, fixture, and `test_paths` tests remain under `tests/`
and are collected by `tests/all.zig` (`ra8_tests`) and `tests/all_host.zig`
(`ra8_host_tests`), reaching libraries through `ra8` and the CLI through
`cli_app`.

## Idiomatic Zig, not C habits

Slices and fat pointers, never null-terminated strings or a pointer plus a
length, unless a real host ABI boundary needs them. Constants are `pub const` grouped under a namespace struct, not
`K_`-prefixed macro constants and not an enum standing in for a bag of
unrelated numbers; enums are for real enumerations. Errors are error sets, not
sentinel returns.

## Build and test gate

The merge gate separates compilation and suite execution to fit the
per-command execution cap (~15-minute / 860-second sandbox cap).
Monolithic `zig build test -j1` is prohibited because the full suite has outgrown
single-command execution limits.

Rules per PR (each command gets its own window):

1. Fast validation: `zig fmt --check --exclude tests/consumer/zig-pkg build.zig build_tests.zig src tests tools`, `zig build gate -j1`, `zig run tools/memory_writer_guard.zig -- src`, `zig build -j1`. For TypeScript SDK changes, run its typecheck, build, and tests.
2. Targeted suites: run `zig build ra8_tests -j1 -Dtest-filter=chip.periph.crc_test` (or `ra8_host_tests` for host tests), replacing the filter with each changed file's qualified test name. Keep the suite roots so sibling fixtures remain in the module boundary. Use the corresponding `-exe` step plus `tools/test_batch.sh` to separate compilation from execution when needed (including ReleaseFast `session.boot_auth_test`, whose combined build and run exceeds 860 seconds).
3. Build each suite separately: `zig build ra8_host_tests-exe -j1` and `zig build ra8_tests-exe -j1`. Run each installed binary directly with `bash tools/test_batch.sh zig-out/bin/NAME /tmp/NAME.log`. Do not use `-Dtest-filter` for these builds. The runner uses `ulimit -v 3000000` and defaults to an 800-second timeout (`RA8_TEST_TIMEOUT_SECONDS`, up to 3600s; `tools/validation/suites.sh` sets `1800` for `ra8_host_tests`). Log attempts append. Rerun interrupted suites from their start; an absent terminal marker or `CUT` is incomplete, never green.
4. Run `zig build consumer-smoke -j1`, `bash tests/tools/test_batch_test.sh`, and `bash tests/tools/validation_scripts_test.sh` separately. Keep the corpus golden comparisons (`tools/dualcore_corpus.sh`, `tools/modules_corpus.sh`, `tools/fault_corpus.sh`, and `tools/plug_corpus.sh`) as separate commands.
5. Coverage net: a full batched sweep (steps 3+4) on the latest `main` at least once per 90-minute monitor window, run by the monitor or emu-core. A failed or incomplete sweep halts merges until triaged or completed.

`zig build gate` carries `zig fmt --check`, simple file and function length
checks (longest file 400 lines, longest function 80 lines), and a terminology check
(`tools/terms.zig`), and nothing else.

Run `zig build lint -j1` and `zig build lint-test -j1` separately for every PR.
These use pinned zlinter rules plus import-style, 120-column line-width,
and per-function complexity rules in `tools/lint/`.
Keep imports in named namespace declarations, followed by a blank line before
other declarations. Namespace reexports and test-root comptime registration
are supported. The lint scope excludes GUI/render code and fetched packages.
The checked-in baseline records existing findings; new findings fail CI.
Complexity is limited to branch score 15 and nesting depth 3; README.md
defines the metric. An increased score changes the diagnostic fingerprint
and fails even when the function already has an allowance.
After fixing an existing finding, use `zig build lint -- --prune-baseline`
to remove its allowance. `--update-baseline` accepts new debt and requires
explicit review of the baseline diff; never use it to make a PR pass silently.

## Terminology

The emulator uses ra8-firmware's inclusive vocabulary: bus initiator for
anything that drives the fabric, controller and peripheral for SPI and I2C
roles, CS (chip select) for the select line, and COPI and CIPO for the data
lines. `zig build gate` fails on the old words (tools/terms.zig lists them), so
a hardware manual's name is reworded rather than copied.

## Commits and pull requests

One commit per slice, with a concise descriptive subject, authored and committed as the
repository owner. Every slice gets its own branch and its own pull request,
rebase-merged the same session with the head branch deleted. A pull request is
indexable history, not a review queue, so nothing is left open. The pull
request body says what was run and what could not be.

## Local environment note (this Linux sandbox only; kept uncommitted)

Zig 0.17 test binaries linked with glibc panic `integer overflow` at startup
and then hang on this box. Zero repo code is involved: `zig test -lc` on an
empty file reproduces it, the same file without `-lc` passes, musl test
binaries run clean, and glibc main binaries run fine. It is a toolchain plus
sandbox interaction, not a bug in this tree.

To run tests here, build them against musl instead:
`zig build <suite>-exe -Dtarget=x86_64-linux-musl -j1`, then run via
`tools/test_batch.sh` as usual. Validated 2026-10-13: ra8_tests COMPLETE
(7673 passed, 8 skipped, 0 failed), consumer-smoke via
`cd tests/consumer && zig build run -Dtarget=x86_64-linux-musl -j1`,
test_batch self-test passed, and the host suite fully covered (1532/1539 OK
in the capped unfiltered run plus the last 7 in targeted filtered runs).
This box has 2 vCPUs, so the unfiltered host run needs a few seconds past
test_batch's 800s cap; a single unfiltered under-800s PASS belongs on a
faster machine.
