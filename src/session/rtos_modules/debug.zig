//! Which paired module ELF each loaded ThreadX module is (RA8EMU-1141, part
//! of RA8EMU-1084).
//!
//! `--app FILE.fwapp=MODULE.elf` pairs an app with its ELF under the app
//! header's display name, the name ra8-firmware's loader hands the Module
//! Manager. When the session sees an instance load (txm_publish), the
//! instance's name picks the pair and its code_start places the ELF's code
//! (txm_symbols.Module); when it unloads, the placement goes. Lookups ask
//! every live module, so a debugger names a module PC and finds a module
//! function by name only while that module is loaded.
const std = @import("std");

const elf = @import("ra8_board").image.elf;
const symbols = @import("../symbols.zig");
const txm_symbols = @import("symbols.zig");

/// The most modules live at once; a later load past this is not placed.
pub const most = 16;

/// The core a break watches, the session's own.
pub const Core = @import("../event/stream.zig").Core;

/// The most characters a deferred break's name keeps.
pub const max_name = 128;
/// The most breaks waiting for their module to load.
const max_deferred = 16;
/// Pending ids start here, above the break table's own numbering.
pub const pending_base: u32 = 0x8000_0000;

/// A break named before its module loaded, waiting to arm (RA8EMU-1141).
const Deferred = struct {
    core: Core,
    name: [max_name]u8,
    name_len: usize,
    id: u32,
    /// The real breakpoint once the module loaded and the name resolved.
    armed_id: ?u32 = null,
    armed_address: u32 = 0,
};

/// Places and clears real breakpoints for pending names, so the table
/// never reaches into the session.
const Armer = struct {
    ctx: *anyopaque,
    arm: *const fn (*anyopaque, Core, u32) anyerror!u32,
    drop: *const fn (*anyopaque, Core, u32) anyerror!void,
};

/// A module ELF and the display name it is paired under.
pub const Pair = struct { label: []const u8, image: elf.Image };

/// A loaded instance and where its ELF's code runs.
pub const Live = struct { instance: u32, module: txm_symbols.Module };

pub const Table = struct {
    pairs: []const Pair,
    count: usize = 0,
    live: [most]Live = undefined,
    deferred: [max_deferred]Deferred = undefined,
    deferred_count: usize = 0,
    next_pending: u32 = pending_base,
    armer: ?Armer = null,

    /// Place the instance at `instance`, named `name`, whose code the
    /// manager put at `code_start`. False when no pair has that name, the
    /// ELF has no code to place, or the table is full. An instance address
    /// reused by a later load replaces the earlier placement.
    pub fn loaded(self: *Table, instance: u32, name: []const u8, code_start: u32) bool {
        self.unloaded(instance);
        const pair = self.pairOf(name) orelse return false;
        const module = txm_symbols.Module.at(pair.image, code_start) orelse return false;
        if (self.count == most) return false;
        self.live[self.count] = .{ .instance = instance, .module = module };
        self.count += 1;
        self.armPending();
        return true;
    }

    /// Forget the instance at `instance`, if it was placed.
    pub fn unloaded(self: *Table, instance: u32) void {
        for (self.live[0..self.count], 0..) |one, index| {
            if (one.instance != instance) continue;
            self.dropArmed(one.module);
            self.count -= 1;
            self.live[index] = self.live[self.count];
            return;
        }
    }

    /// Where a live module runs the code symbol `name`, or null.
    pub fn addressOf(self: *const Table, name: []const u8) ?u32 {
        for (self.live[0..self.count]) |one| {
            if (one.module.addressOf(name)) |address| return address;
        }
        return null;
    }

    /// The live module function `address` falls inside, or null.
    pub fn inside(self: *const Table, address: u32) ?symbols.Inside {
        for (self.live[0..self.count]) |one| {
            if (one.module.inside(address)) |found| return found;
        }
        return null;
    }

    /// Name a break that cannot be placed yet; it arms once its module
    /// loads and a name lookup resolves it. Ids count from pending_base.
    pub fn deferBreak(self: *Table, of: Core, name: []const u8) error{ NameTooLong, NoRoom }!u32 {
        if (name.len > max_name) return error.NameTooLong;
        if (self.deferred_count == max_deferred) return error.NoRoom;
        if (self.next_pending == std.math.maxInt(u32)) return error.NoRoom;
        const id = self.next_pending;
        self.next_pending += 1;
        self.deferred[self.deferred_count] = .{ .core = of, .name = undefined, .name_len = name.len, .id = id };
        @memcpy(self.deferred[self.deferred_count].name[0..name.len], name);
        self.deferred_count += 1;
        return id;
    }

    /// Forget the pending break `id`, dropping the real breakpoint when it
    /// armed. False when no pending break carries that id.
    pub fn remove(self: *Table, id: u32) bool {
        for (self.deferred[0..self.deferred_count], 0..) |one, index| {
            if (one.id != id) continue;
            self.dropDeferredArmed(one);
            self.deferred_count -= 1;
            self.deferred[index] = self.deferred[self.deferred_count];
            return true;
        }
        return false;
    }

    fn dropDeferredArmed(self: *Table, one: anytype) void {
        const armed = one.armed_id orelse return;
        const armer = self.armer orelse return;
        armer.drop(armer.ctx, one.core, armed) catch |err| {
            std.log.warn("txm: failed to drop armed breakpoint {}: {s}", .{ armed, @errorName(err) });
        };
    }

    /// Arm pending breaks the live table can now resolve.
    fn armPending(self: *Table) void {
        const armer = self.armer orelse return;
        for (self.deferred[0..self.deferred_count]) |*one| {
            if (one.armed_id != null) continue;
            const address = self.addressOf(one.name[0..one.name_len]) orelse continue;
            const armed_id = armer.arm(armer.ctx, one.core, address) catch continue;
            one.armed_id = armed_id;
            one.armed_address = address;
        }
    }

    /// Drop the real breakpoints the dropped module's code armed; the
    /// pending entries stay, so a reload arms them again.
    fn dropArmed(self: *Table, module: txm_symbols.Module) void {
        const armer = self.armer orelse return;
        for (self.deferred[0..self.deferred_count]) |*one| {
            const armed = one.armed_id orelse continue;
            if (module.inside(one.armed_address) == null) continue;
            armer.drop(armer.ctx, one.core, armed) catch |err| {
                std.log.warn("rtos_modules: failed to drop armed breakpoint {d}: {s}", .{ armed, @errorName(err) });
            };
            one.armed_id = null;
            one.armed_address = 0;
        }
    }

    fn pairOf(self: *const Table, name: []const u8) ?Pair {
        for (self.pairs) |pair| {
            if (std.mem.eql(u8, pair.label, name)) return pair;
        }
        return null;
    }
};

const test_elf_size = 512;

fn testModuleElf() [test_elf_size]u8 {
    var buf = @as([test_elf_size]u8, @splat(0));
    const eh_size = @sizeOf(elf.Header);
    const ph_size = @sizeOf(elf.ProgramHeader);
    const sh_size = @sizeOf(symbols.SectionHeader);
    const head: elf.Header = .{
        .magic = .{ 0x7f, 'E', 'L', 'F' },
        .class = 1,
        .data = 1,
        .version = 1,
        .osabi = 0,
        .abiversion = 0,
        .pad = @splat(0),
        .e_type = 2,
        .e_machine = elf.em_arm,
        .e_version = 1,
        .e_entry = 0x30041,
        .e_phoff = eh_size,
        .e_shoff = 256,
        .e_flags = 0,
        .e_ehsize = eh_size,
        .e_phentsize = ph_size,
        .e_phnum = 1,
        .e_shentsize = sh_size,
        .e_shnum = 3,
        .e_shstrndx = 0,
    };
    const ph: elf.ProgramHeader = .{
        .p_type = elf.pt_load,
        .p_offset = 0,
        .p_vaddr = 0x30000,
        .p_paddr = 0x30000,
        .p_filesz = 0x200,
        .p_memsz = 0x200,
        .p_flags = 5,
        .p_align = 4,
    };
    @memcpy(buf[0..eh_size], std.mem.asBytes(&head));
    @memcpy(buf[eh_size..][0..ph_size], std.mem.asBytes(&ph));
    testWriteElfSymtab(&buf);
    return buf;
}

fn testWriteElfSymtab(buf: *[test_elf_size]u8) void {
    const sym_off: u32 = 128;
    const str_off: u32 = 192;
    const str_bytes = "\x00mod_entry\x00";
    const sh_off: u32 = 256;
    const sh_size = @sizeOf(symbols.SectionHeader);
    const sym1: symbols.Symbol = .{
        .st_name = 1,
        .st_value = 0x30041,
        .st_size = 0x20,
        .st_info = symbols.symbol_type.func,
        .st_other = 0,
        .st_shndx = 1,
    };
    const sh_sym: symbols.SectionHeader = .{
        .sh_name = 0,
        .sh_type = symbols.section_type.symtab,
        .sh_flags = 0,
        .sh_addr = 0,
        .sh_offset = sym_off,
        .sh_size = @sizeOf(symbols.Symbol) * 2,
        .sh_link = 2,
        .sh_info = 0,
        .sh_addralign = 4,
        .sh_entsize = @sizeOf(symbols.Symbol),
    };
    const sh_str: symbols.SectionHeader = .{
        .sh_name = 0,
        .sh_type = 3,
        .sh_flags = 0,
        .sh_addr = 0,
        .sh_offset = str_off,
        .sh_size = str_bytes.len,
        .sh_link = 0,
        .sh_info = 0,
        .sh_addralign = 1,
        .sh_entsize = 0,
    };
    @memcpy(buf[sym_off + @sizeOf(symbols.Symbol) ..][0..@sizeOf(symbols.Symbol)], std.mem.asBytes(&sym1));
    @memcpy(buf[str_off..][0..str_bytes.len], str_bytes);
    @memcpy(buf[sh_off + sh_size ..][0..sh_size], std.mem.asBytes(&sh_sym));
    @memcpy(buf[sh_off + sh_size * 2 ..][0..sh_size], std.mem.asBytes(&sh_str));
}

const TestArmer = struct {
    arm_calls: u32 = 0,
    drop_calls: u32 = 0,
    last_arm_addr: u32 = 0,
    last_drop_id: u32 = 0,
    next_id: u32 = 10,
    fail_arm: bool = false,

    fn asArmer(self: *TestArmer) Armer {
        return .{ .ctx = self, .arm = armFn, .drop = dropFn };
    }

    fn armFn(ctx: *anyopaque, _: Core, addr: u32) anyerror!u32 {
        const self: *TestArmer = @ptrCast(@alignCast(ctx));
        self.arm_calls += 1;
        if (self.fail_arm) return error.ArmFailed;
        self.last_arm_addr = addr;
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    fn dropFn(ctx: *anyopaque, _: Core, id: u32) anyerror!void {
        const self: *TestArmer = @ptrCast(@alignCast(ctx));
        self.drop_calls += 1;
        self.last_drop_id = id;
    }
};

test "loaded places module symbols, relocates on reuse, and enforces capacity" {
    const raw = testModuleElf();
    const img = try elf.Image.init(&raw);
    const pairs = [_]Pair{.{ .label = "demo", .image = img }};
    var table: Table = .{ .pairs = &pairs };

    try std.testing.expect(!table.loaded(0x1000, "unknown", 0x2000_0000));
    try std.testing.expect(table.loaded(0x1000, "demo", 0x2000_0000));
    try std.testing.expectEqual(@as(?u32, 0x2000_0041), table.addressOf("mod_entry"));
    const hit = table.inside(0x2000_0048).?;
    try std.testing.expectEqualStrings("mod_entry", hit.name);

    // Reusing the same instance replaces its placement.
    try std.testing.expect(table.loaded(0x1000, "demo", 0x2001_0000));
    try std.testing.expectEqual(@as(?u32, 0x2001_0041), table.addressOf("mod_entry"));
    try std.testing.expectEqual(@as(?symbols.Inside, null), table.inside(0x2000_0048));

    table.unloaded(0x1000);
    try std.testing.expectEqual(@as(?u32, null), table.addressOf("mod_entry"));

    for (0..most) |i| {
        const inst: u32 = 0x2000 + @as(u32, @intCast(i));
        const base: u32 = 0x2000_0000 + @as(u32, @intCast(i)) * 0x1000;
        try std.testing.expect(table.loaded(inst, "demo", base));
    }
    try std.testing.expect(!table.loaded(0x9999, "demo", 0x2010_0000));
}

test "deferBreak enforces name length, table capacity, and pending id ceiling" {
    var table: Table = .{ .pairs = &.{} };
    const long_name: [max_name + 1]u8 = @splat('a');
    try std.testing.expectError(error.NameTooLong, table.deferBreak(.cpu0, &long_name));

    for (0..max_deferred) |i| {
        const id = try table.deferBreak(.cpu0, "mod_entry");
        try std.testing.expectEqual(pending_base + @as(u32, @intCast(i)), id);
    }
    try std.testing.expectError(error.NoRoom, table.deferBreak(.cpu0, "mod_entry"));

    var ceiling_table: Table = .{ .pairs = &.{}, .next_pending = std.math.maxInt(u32) };
    try std.testing.expectError(error.NoRoom, ceiling_table.deferBreak(.cpu0, "mod_entry"));
}

test "deferred breaks arm on load, clear state on arm error or unload, re-arm, and remove" {
    const raw = testModuleElf();
    const img = try elf.Image.init(&raw);
    const pairs = [_]Pair{.{ .label = "demo", .image = img }};
    var mock: TestArmer = .{ .fail_arm = true };
    var table: Table = .{ .pairs = &pairs, .armer = mock.asArmer() };

    const pending_id = try table.deferBreak(.cpu0, "mod_entry");
    try std.testing.expect(table.loaded(0x1000, "demo", 0x2000_0000));
    try std.testing.expectEqual(@as(u32, 1), mock.arm_calls);
    try std.testing.expectEqual(@as(?u32, null), table.deferred[0].armed_id);
    try std.testing.expectEqual(@as(u32, 0), table.deferred[0].armed_address);

    mock.fail_arm = false;
    try std.testing.expect(table.loaded(0x1000, "demo", 0x2000_0000));
    try std.testing.expectEqual(@as(?u32, 10), table.deferred[0].armed_id);
    try std.testing.expectEqual(@as(u32, 0x2000_0041), table.deferred[0].armed_address);
    try std.testing.expectEqual(@as(u32, 0x2000_0041), mock.last_arm_addr);

    table.unloaded(0x1000);
    try std.testing.expectEqual(@as(u32, 1), mock.drop_calls);
    try std.testing.expectEqual(@as(u32, 10), mock.last_drop_id);
    try std.testing.expectEqual(@as(?u32, null), table.deferred[0].armed_id);
    try std.testing.expectEqual(@as(u32, 0), table.deferred[0].armed_address);

    try std.testing.expect(table.loaded(0x1000, "demo", 0x2002_0000));
    try std.testing.expectEqual(@as(?u32, 11), table.deferred[0].armed_id);
    try std.testing.expectEqual(@as(u32, 0x2002_0041), mock.last_arm_addr);

    try std.testing.expect(table.remove(pending_id));
    try std.testing.expectEqual(@as(u32, 2), mock.drop_calls);
    try std.testing.expectEqual(@as(u32, 11), mock.last_drop_id);
    try std.testing.expect(!table.remove(pending_id));
}
