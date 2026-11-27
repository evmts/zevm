pub const Database = @import("database.zig").Database;
pub const Accounts = @import("accounts.zig").Accounts;
pub const Contracts = @import("contracts.zig").Contracts;
pub const state_store = @import("state_store.zig");
pub const StateStoreInterface = state_store.StateStoreInterface;
pub const VoltaireStateStore = state_store.VoltaireStateStore;
pub const checkStateStore = state_store.checkStateStore;

test {
    _ = @import("accounts.zig");
    _ = @import("contracts.zig");
    _ = @import("database_test.zig");
    _ = @import("state_store.zig");
}
