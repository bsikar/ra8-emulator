`dfu_bootloader.elf` is a pinned golden signed A/B boot fixture built from
ra8-firmware (`a8fcd8a49`, canonical pure-Zig source in `bsikar/ra8-firmware`
at `examples/ek_ra8d2/dfu_bootloader/`, built with `zig build arm`) with a
throwaway root public key in place of the
provisioned one, then stripped of debug sections. It is the signed A/B boot fixture:
the real bootloader has to pick between staged slots the way
`src/session/boot_slots.zig` says it will.

`signed_a.bin` and `signed_b.bin` are the same 32-byte payload, each followed by
a 116-byte ROT1 trailer signed with the throwaway key: sequence 1 for Slot A and
sequence 2 for Slot B. The payload writes `0x9710C0DE` to `0x22010000` and
spins, so a run that reaches it proves the bootloader verified, copied and
started the slot. The test writes each body at its slot base and builds the
32-byte slot header (magic, sequence, length 32, CRC32 of the payload, entry
`0x22020000`) in the slot's last page.

The private key is not committed; it was generated for this fixture and only
ever signs these two images. The public key's SHA-256 is
`980a0103...166a` (full value on the ticket).

See [current/README.md](current/README.md) for the current signed A/B boot fixture and [dfu_bootloader/README.md](dfu_bootloader/README.md) for the bootloader design.
