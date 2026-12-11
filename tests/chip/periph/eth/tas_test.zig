//! TAS gate-list RAM, mode gating, COMA clock gating, and cycle register behavior.
const std = @import("std");
const ra8 = @import("ra8");
const Store = ra8.chip.core.cpu.memory.store.Store;
const eth = ra8.chip.periph.eth;
const regs = ra8.chip.periph.eth.regs;
const net = ra8.board.net;
const periph = ra8.chip.periph.registry;
const pdctr = ra8.chip.periph.pdctr;
const prcr = ra8.chip.periph.prcr;

const base = regs.cluster.etha0;

fn entry(unit: *eth.tas.Tas, address: u32, value: u32) void {
    unit.write(base + eth.tas.reg.learn_address, 4, address);
    unit.write(base + eth.tas.reg.learn_data, 4, value);
}

fn config(unit: *eth.tas.Tas, value: u32) void {
    unit.write(base + eth.tas.reg.config, 4, value);
}

fn monitor(unit: *eth.tas.Tas) u32 {
    return unit.read(base + eth.tas.reg.cycle_monitor, 4);
}

fn attachPoweredCluster(
    bus: *periph.Bus,
    cluster: *net.Rswitch,
    store: *Store,
    guard: *prcr.Prcr,
    domain: *pdctr.Pdctr,
) !void {
    guard.* = prcr.Prcr.init();
    guard.write(prcr.win_base, 2, prcr.unlockWord(pdctr.guard));
    domain.* = pdctr.Pdctr.init(guard, .eswm);
    domain.write(pdctr.Domain.eswm.base(), 1, 0);
    try cluster.attach(bus, .{ .store = store }, domain);
}

test "TAS gate entries learn and read back from their addressed RAM slots" {
    var unit = eth.tas.Tas.init(base);
    unit.enterMode(.config);
    const open = eth.tas.reg.gate_state | 0x0123_4567;
    const closed: u32 = 0x0765_4321;

    unit.write(base + eth.tas.reg.ram_init, 4, eth.tas.reg.ram_init_request);
    try std.testing.expectEqual(eth.tas.reg.ram_ready, unit.read(base + eth.tas.reg.ram_init, 4));
    entry(&unit, 7, open);
    entry(&unit, 8, closed | eth.tas.reg.busy);
    try std.testing.expectEqual(@as(u32, 0), unit.read(base + eth.tas.reg.learn_status, 4));

    unit.write(base + eth.tas.reg.read_address, 4, 7);
    try std.testing.expectEqual(open, unit.read(base + eth.tas.reg.read_result, 4));
    unit.write(base + eth.tas.reg.read_address, 4, 8);
    try std.testing.expectEqual(closed, unit.read(base + eth.tas.reg.read_result, 4));
    try std.testing.expectEqual(@as(u32, 2), unit.learns);
    try std.testing.expectEqual(@as(u32, 2), unit.reads);
}

test "TAS programming flows are rejected in DISABLE and RESET modes" {
    var unit = eth.tas.Tas.init(base);
    const open = eth.tas.reg.gate_state | 125_000;

    // Default reset mode is DISABLE: RAM reset, learn, read, and cycle writes do not land.
    unit.write(base + eth.tas.reg.ram_init, 4, eth.tas.reg.ram_init_request);
    try std.testing.expectEqual(@as(u32, 0), unit.read(base + eth.tas.reg.ram_init, 4));
    entry(&unit, 0, open);
    unit.write(base + eth.tas.reg.read_address, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), unit.read(base + eth.tas.reg.read_result, 4));
    unit.write(base + eth.tas.reg.cycle_time, 4, 250_000);
    try std.testing.expectEqual(@as(u32, 0), unit.read(base + eth.tas.reg.cycle_time, 4));
    try std.testing.expectEqual(@as(u32, 0), monitor(&unit));
    try std.testing.expectEqual(eth.tas.reg.all_gates_open, unit.read(base + eth.tas.reg.status, 4));
    try std.testing.expectEqual(@as(u32, 5), unit.refused_mode);

    // Program an entry in CONFIG, then verify RESET holds RAM while dropping writes.
    unit.enterMode(.config);
    unit.write(base + eth.tas.reg.ram_init, 4, eth.tas.reg.ram_init_request);
    entry(&unit, 0, open);
    unit.enterMode(.reset);
    try std.testing.expectEqual(@as(u32, 0), unit.read(base + eth.tas.reg.ram_init, 4));
    entry(&unit, 0, 999);
    try std.testing.expectEqual(open, unit.ram[0]);
    unit.enterMode(.config);
    unit.write(base + eth.tas.reg.read_address, 4, 0);
    try std.testing.expectEqual(open, unit.read(base + eth.tas.reg.read_result, 4));
}

test "TAS cycle time reads through configuration and active monitoring" {
    var unit = eth.tas.Tas.init(base);
    const cycle: u32 = 250_000;
    unit.enterMode(.operation);
    unit.write(base + eth.tas.reg.cycle_time, 4, cycle);
    config(&unit, eth.tas.reg.tas_enable | 0x6);

    try std.testing.expectEqual(eth.tas.reg.tas_enable, unit.read(base + eth.tas.reg.config, 4));
    try std.testing.expectEqual(cycle, unit.read(base + eth.tas.reg.cycle_time, 4));
    try std.testing.expectEqual(cycle, monitor(&unit));
    try std.testing.expectEqual(
        eth.tas.reg.all_gates_open | eth.tas.reg.tas_ongoing,
        unit.read(base + eth.tas.reg.status, 4),
    );
    config(&unit, 0);
    try std.testing.expectEqual(@as(u32, 0), monitor(&unit));
    try std.testing.expectEqual(eth.tas.reg.all_gates_open, unit.read(base + eth.tas.reg.status, 4));
}

test "TAS enabled in CONFIG mode runs nothing, so TASOCT stays 0 and TASCI asserts" {
    var unit = eth.tas.Tas.init(base);
    unit.enterMode(.config);
    unit.write(base + eth.tas.reg.entry_counts + 7 * 4, 4, 2);
    unit.write(base + eth.tas.reg.cycle_start_low, 4, 1_000);
    unit.write(base + eth.tas.reg.cycle_time, 4, 250_000);
    config(&unit, eth.tas.reg.tas_enable);
    try std.testing.expectEqual(@as(u32, 250_000), unit.read(base + eth.tas.reg.cycle_time, 4));
    try std.testing.expectEqual(@as(u32, 0), monitor(&unit));
    try std.testing.expectEqual(
        eth.tas.reg.tas_enable | eth.tas.reg.config_impossible,
        unit.read(base + eth.tas.reg.config, 4),
    );
    try std.testing.expectEqual(@as(u32, 0), unit.read(base + eth.tas.reg.oper_entry_counts + 7 * 4, 4));

    unit.enterMode(.operation);
    try std.testing.expectEqual(@as(u32, 250_000), monitor(&unit));
    try std.testing.expectEqual(eth.tas.reg.tas_enable, unit.read(base + eth.tas.reg.config, 4));
    try std.testing.expectEqual(@as(u32, 2), unit.read(base + eth.tas.reg.oper_entry_counts + 7 * 4, 4));
    try std.testing.expectEqual(@as(u32, 251_000), unit.read(base + eth.tas.reg.cycle_start_monitor_low, 4));
}

test "TASCC takes a new cycle into operation; a plain rewrite of TASE does not" {
    var unit = eth.tas.Tas.init(base);
    unit.enterMode(.operation);
    unit.write(base + eth.tas.reg.cycle_time, 4, 250_000);
    config(&unit, eth.tas.reg.tas_enable);
    unit.write(base + eth.tas.reg.cycle_time, 4, 500_000);
    config(&unit, eth.tas.reg.tas_enable);
    try std.testing.expectEqual(@as(u32, 250_000), monitor(&unit));
    config(&unit, eth.tas.reg.tas_enable | eth.tas.reg.config_change);
    try std.testing.expectEqual(@as(u32, 500_000), monitor(&unit));
}

test "RESET mode clears TASE and the ongoing cycle" {
    var unit = eth.tas.Tas.init(base);
    unit.enterMode(.operation);
    unit.write(base + eth.tas.reg.cycle_time, 4, 250_000);
    config(&unit, eth.tas.reg.tas_enable);
    unit.enterMode(.disable);
    try std.testing.expectEqual(@as(u32, 250_000), monitor(&unit));
    unit.enterMode(.reset);
    try std.testing.expectEqual(@as(u32, 0), unit.read(base + eth.tas.reg.config, 4));
    try std.testing.expectEqual(@as(u32, 0), monitor(&unit));
}

test "board bus without COMA agent clock drops ETHA writes matching silicon failure" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var cluster = net.Rswitch{};
    var store = try Store.init(null);
    defer store.deinit();
    var guard: prcr.Prcr = undefined;
    var domain: pdctr.Pdctr = undefined;
    try attachPoweredCluster(&bus, &cluster, &store, &guard, &domain);

    // Without COMA.RCEC.RCE + ACE0, EAMC=CONFIG and every TAS/CBS write is dropped,
    // while APB reads still return reset register values.
    bus.write(base + regs.etha.eamc, 4, 2);
    try std.testing.expectEqual(@as(u32, 1), bus.read(base + regs.etha.eams, 4));
    bus.write(base + eth.tas.reg.ram_init, 4, eth.tas.reg.ram_init_request);
    try std.testing.expectEqual(@as(u32, 0), bus.read(base + eth.tas.reg.ram_init, 4));

    const open = eth.tas.reg.gate_state | 125_000;
    bus.write(base + eth.tas.reg.learn_address, 4, 0);
    bus.write(base + eth.tas.reg.learn_data, 4, open);
    try std.testing.expectEqual(@as(u32, 0), bus.read(base + eth.tas.reg.learn_status, 4));
    bus.write(base + eth.tas.reg.read_address, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), bus.read(base + eth.tas.reg.read_result, 4));

    const cbs_bit: u32 = 1 << 2;
    bus.write(base + eth.cbs.off.admin_enable, 4, cbs_bit);
    bus.write(base + eth.cbs.off.config_change, 4, cbs_bit);
    try std.testing.expectEqual(@as(u32, 0), bus.read(base + eth.cbs.off.oper_enable, 4));
    try std.testing.expectEqual(eth.cbs.off.gate_state_reset, bus.read(base + eth.cbs.off.gate_state, 4));
    try std.testing.expectEqual(@as(u32, 0), bus.read(base + eth.tas.reg.cycle_monitor, 4));
    try std.testing.expect(cluster.ports[0].dropped_unclocked >= 7);
}

test "board bus with COMA agent clock and CONFIG mode runs legal TAS sequence" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var cluster = net.Rswitch{};
    var store = try Store.init(null);
    defer store.deinit();
    var guard: prcr.Prcr = undefined;
    var domain: pdctr.Pdctr = undefined;
    try attachPoweredCluster(&bus, &cluster, &store, &guard, &domain);

    bus.write(regs.cluster.coma + eth.coma.off.rcec, 4, eth.coma.bit.rce | (1 << 0));
    bus.write(base + regs.etha.eamc, 4, 2);
    try std.testing.expectEqual(@as(u32, 2), bus.read(base + regs.etha.eams, 4));

    const open = eth.tas.reg.gate_state | 125_000;
    const closed: u32 = 125_000;
    bus.write(base + eth.tas.reg.ram_init, 4, eth.tas.reg.ram_init_request);
    try std.testing.expectEqual(eth.tas.reg.ram_ready, bus.read(base + eth.tas.reg.ram_init, 4));
    bus.write(base + eth.tas.reg.learn_address, 4, 0);
    bus.write(base + eth.tas.reg.learn_data, 4, open);
    bus.write(base + eth.tas.reg.learn_address, 4, 1);
    bus.write(base + eth.tas.reg.learn_data, 4, closed);
    bus.write(base + eth.tas.reg.read_address, 4, 0);
    try std.testing.expectEqual(open, bus.read(base + eth.tas.reg.read_result, 4));
    bus.write(base + eth.tas.reg.read_address, 4, 1);
    try std.testing.expectEqual(closed, bus.read(base + eth.tas.reg.read_result, 4));
    try std.testing.expectEqual(@as(u32, 0), bus.read(base + eth.tas.reg.learn_status, 4));

    bus.write(base + eth.tas.reg.cycle_time, 4, 250_000);
    bus.write(base + eth.tas.reg.config, 4, eth.tas.reg.tas_enable);
    try std.testing.expectEqual(@as(u32, 0), bus.read(base + eth.tas.reg.cycle_monitor, 4));
    bus.write(base + regs.etha.eamc, 4, 3);
    try std.testing.expectEqual(@as(u32, 250_000), bus.read(base + eth.tas.reg.cycle_monitor, 4));
}
