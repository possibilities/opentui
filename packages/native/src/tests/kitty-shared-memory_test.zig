const std = @import("std");
const builtin = @import("builtin");
const shared_memory = @import("../kitty-shared-memory.zig");

fn openReadOnly(object: *const shared_memory.Object) !std.Io.File {
    const flags: c_int = @bitCast(std.c.O{ .ACCMODE = .RDONLY });
    const fd = std.c.shm_open(object.path(), flags, @as(c_uint, 0));
    if (std.c.errno(fd) != .SUCCESS) return error.SharedMemoryOpenFailed;
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

test "Kitty shared memory uses bounded private names and exact mapped bytes" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    var ring = shared_memory.Ring.init();
    defer ring.deinit();
    const expected = [_]u8{ 1, 2, 3, 4, 5, 6, 7 };
    const object = ring.create(&expected) orelse return error.SharedMemoryCreateFailed;

    try std.testing.expect(object.path().len <= shared_memory.max_name_length);
    try std.testing.expect(object.path().len < 31);
    const file = try openReadOnly(&object);
    defer file.close(std.testing.io);
    const stat = try file.stat(std.testing.io);
    // macOS reports the VM object rounded to its allocation granularity.
    try std.testing.expect(stat.size >= expected.len);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    const mapping = try std.posix.mmap(
        null,
        expected.len,
        .{ .READ = true },
        std.c.MAP{ .TYPE = .SHARED },
        file.handle,
        0,
    );
    defer std.posix.munmap(mapping);
    try std.testing.expectEqualSlices(u8, &expected, mapping[0..expected.len]);
}

test "Kitty shared memory ring reclaims an unconsumed slot on wrap" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    var ring = shared_memory.Ring.init();
    defer ring.deinit();
    const first = ring.create(&.{1}) orelse return error.SharedMemoryCreateFailed;
    for (1..shared_memory.slot_count) |value| {
        _ = ring.create(&.{@intCast(value + 1)}) orelse return error.SharedMemoryCreateFailed;
    }
    const replacement = ring.create(&.{99}) orelse return error.SharedMemoryCreateFailed;

    try std.testing.expectEqualStrings(first.path(), replacement.path());
    try std.testing.expectEqual(@as(u64, 1), ring.reclaims);
    const file = try openReadOnly(&replacement);
    defer file.close(std.testing.io);
    const mapping = try std.posix.mmap(
        null,
        1,
        .{ .READ = true },
        std.c.MAP{ .TYPE = .SHARED },
        file.handle,
        0,
    );
    defer std.posix.munmap(mapping);
    try std.testing.expectEqual(@as(u8, 99), mapping[0]);
}

test "Kitty shared memory ring deinit unlinks every live slot" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    var ring = shared_memory.Ring.init();
    const object = ring.create(&.{1}) orelse return error.SharedMemoryCreateFailed;
    ring.deinit();

    const flags: c_int = @bitCast(std.c.O{ .ACCMODE = .RDONLY });
    const fd = std.c.shm_open(object.path(), flags, @as(c_uint, 0));
    if (fd >= 0) _ = std.c.close(fd);
    try std.testing.expectEqual(std.posix.E.NOENT, std.c.errno(fd));
}

test "Kitty shared memory stops attempting setup after its circuit breaker trips" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    var ring = shared_memory.Ring.init();
    defer ring.deinit();
    ring.consecutive_failures = shared_memory.failure_limit;
    ring.disabled = true;
    try std.testing.expect(ring.isDisabled());
    try std.testing.expect(ring.create(&.{1}) == null);
    try std.testing.expectEqual(@as(u8, 0), ring.next_slot);
}
