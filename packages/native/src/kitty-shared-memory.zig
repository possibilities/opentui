const std = @import("std");
const builtin = @import("builtin");

pub const slot_count = 8;
pub const failure_limit = 3;
pub const max_name_length = 23;
const name_capacity = 30;

var next_ring_id: std.atomic.Value(u32) = .init(0);

pub const Object = struct {
    name: [name_capacity:0]u8,
    name_len: usize,

    pub fn path(self: *const Object) [:0]const u8 {
        return self.name[0..self.name_len :0];
    }

    pub fn unlink(self: *const Object) void {
        if (comptime builtin.os.tag != .macos) return;
        _ = std.c.shm_unlink(self.path());
    }
};

pub const Command = struct {
    action: enum { query, transmit },
    format: u16,
    width: u32,
    height: u32,
    size: usize,
    id: u32,
    quiet: bool,
};

pub fn writeCommand(writer: anytype, object: *const Object, command: Command) !void {
    const action: u8 = switch (command.action) {
        .query => 'q',
        .transmit => 't',
    };
    try writer.print(
        "\x1b_Ga={c},f={d},s={d},v={d},S={d},i={d},t=s",
        .{ action, command.format, command.width, command.height, command.size, command.id },
    );
    if (command.quiet) try writer.writeAll(",q=2");
    try writer.writeAll(";");

    var encoded: [std.base64.standard.Encoder.calcSize(name_capacity)]u8 = undefined;
    const path = object.path();
    const payload = std.base64.standard.Encoder.encode(
        encoded[0..std.base64.standard.Encoder.calcSize(path.len)],
        path,
    );
    try writer.writeAll(payload);
    try writer.writeAll("\x1b\\");
}

pub const Ring = struct {
    id: ?u32 = null,
    next_slot: u8 = 0,
    consecutive_failures: u8 = 0,
    disabled: bool = false,
    reclaims: u64 = 0,

    pub fn init() Ring {
        return .{};
    }

    pub fn deinit(self: *Ring) void {
        if (comptime builtin.os.tag == .macos) {
            if (self.id) |id| {
                for (0..slot_count) |slot| objectForSlot(id, @intCast(slot)).unlink();
            }
        }
        self.* = undefined;
    }

    pub fn create(self: *Ring, bytes: []const u8) ?Object {
        if (comptime builtin.os.tag != .macos) return null;
        if (self.disabled) return null;
        if (bytes.len == 0) return null;

        const slot = self.next_slot;
        self.next_slot = (self.next_slot + 1) % slot_count;
        const object = objectForSlot(self.ensureId(), slot);
        const flags: c_int = @bitCast(std.c.O{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
        });

        var fd = std.c.shm_open(object.path(), flags, @as(c_uint, 0o600));
        if (std.c.errno(fd) == .EXIST) {
            object.unlink();
            self.reclaims +|= 1;
            fd = std.c.shm_open(object.path(), flags, @as(c_uint, 0o600));
        }
        if (std.c.errno(fd) != .SUCCESS) return self.fail();
        defer _ = std.c.close(fd);

        var keep = false;
        defer if (!keep) object.unlink();
        const length = std.math.cast(std.c.off_t, bytes.len) orelse return self.fail();
        if (std.c.errno(std.c.ftruncate(fd, length)) != .SUCCESS) return self.fail();

        const mapping = std.posix.mmap(
            null,
            bytes.len,
            .{ .READ = true, .WRITE = true },
            std.c.MAP{ .TYPE = .SHARED },
            fd,
            0,
        ) catch return self.fail();
        @memcpy(mapping[0..bytes.len], bytes);
        std.posix.munmap(mapping);

        self.consecutive_failures = 0;
        keep = true;
        return object;
    }

    pub fn isDisabled(self: *const Ring) bool {
        return self.disabled;
    }

    fn fail(self: *Ring) ?Object {
        self.consecutive_failures +|= 1;
        if (self.consecutive_failures >= failure_limit) self.disabled = true;
        return null;
    }

    fn ensureId(self: *Ring) u32 {
        if (self.id) |id| return id;
        const id = next_ring_id.fetchAdd(1, .monotonic);
        self.id = id;
        return id;
    }

    fn objectForSlot(id: u32, slot: u8) Object {
        var object: Object = undefined;
        const pid: u32 = @intCast(std.c.getpid());
        const name = std.fmt.bufPrint(
            object.name[0..name_capacity],
            "/ot-{x:0>8}-{x:0>8}-{x}",
            .{ pid, id, slot },
        ) catch unreachable;
        std.debug.assert(name.len <= max_name_length);
        object.name_len = name.len;
        object.name[name.len] = 0;
        return object;
    }
};

test "Kitty shared memory circuit breaker trips on its third consecutive setup failure" {
    var ring = Ring.init();
    for (0..failure_limit - 1) |_| {
        try std.testing.expect(ring.fail() == null);
        try std.testing.expect(!ring.isDisabled());
    }
    try std.testing.expect(ring.fail() == null);
    try std.testing.expect(ring.isDisabled());
}
