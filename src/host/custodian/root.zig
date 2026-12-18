//! Bench custodian client for exclusive managed-target reservations.
pub const client = @import("client.zig");
pub const config = @import("config.zig");
pub const lease_ops = @import("lease_ops.zig");
pub const protocol = @import("protocol.zig");
pub const transport = @import("transport.zig");

pub const Client = client.Client;
pub const Config = config.Config;
pub const LeaseView = client.LeaseView;
pub const NeutralProducer = client.NeutralProducer;

test {
    _ = client;
    _ = config;
    _ = lease_ops;
    _ = protocol;
    _ = transport;
}
