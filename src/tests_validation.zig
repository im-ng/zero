const std = @import("std");

// Root module for the memory-validation harness. These tests use a
// byte-counting allocator to prove that memory allocated under a `zero.Context`
// is released after each HTTP request, cron tick, and pub/sub message. They are
// excluded from kcov coverage (like the real-DB integration tests) and run via
// `zig build test-validation`.
pub const validation = @import("validation/memory_test.zig");

comptime {
    _ = validation;
}
