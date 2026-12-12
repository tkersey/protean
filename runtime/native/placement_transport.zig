//! Native stdio peer transport. The operator supplies argv; model values can
//! select only an admitted peer name. No compiler or guest callback is used.
const std = @import("std");
const c = @import("native_c");
const json = @import("json.zig");
const values = @import("values.zig");
const protocol = @import("protocol.zig");
const contracts = @import("protean_contracts");
const p = @import("placement.zig");

pub const Peers = struct {
    slots: std.AutoHashMapUnmanaged(p.Site, *Slot) = .empty,

    pub fn claim(self: *Peers, a: std.mem.Allocator, site: p.Site) !*Slot {
        const entry = try self.slots.getOrPut(a, site);
        if (!entry.found_existing) {
            errdefer _ = self.slots.remove(site);
            const slot = try a.create(Slot);
            slot.* = .{};
            entry.value_ptr.* = slot;
        }
        const slot = entry.value_ptr.*;
        if (slot.claimed) return error.PeerBusy;
        slot.claimed = true;
        return slot;
    }

    pub fn deinit(self: *Peers, a: std.mem.Allocator) void {
        var slots = self.slots.valueIterator();
        while (slots.next()) |entry| {
            const slot = entry.*;
            std.debug.assert(!slot.claimed);
            if (slot.connection) |*wire| wire.deinit();
            a.destroy(slot);
        }
        self.slots.clearAndFree(a);
    }
};

pub const Slot = struct {
    claimed: bool = false,
    connection: ?Connection = null,

    pub fn open(
        self: *Slot,
        a: std.mem.Allocator,
        io: std.Io,
        peer: p.Peer,
        cancelled: ?*const std.atomic.Value(bool),
    ) !*Connection {
        std.debug.assert(self.claimed);
        if (self.connection == null)
            self.connection = try Connection.openCancelable(a, io, peer, cancelled);
        self.connection.?.cancelled = cancelled;
        return &self.connection.?;
    }

    pub fn finish(self: *Slot) void {
        const wire = if (self.connection) |*held| held else return;
        wire.cancelled = null;
        if (wire.usable and wire.staged.count() != 0) return;
        wire.deinit();
        self.connection = null;
    }

    pub fn release(self: *Slot) void {
        std.debug.assert(self.claimed);
        self.claimed = false;
    }
};

pub const Connection = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    child: std.process.Child,
    channel: p.Channel,
    site: p.Site,
    sequence: u64 = 0,
    input: [8192]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    frame: []u8,
    cancelled: ?*const std.atomic.Value(bool) = null,
    staged: std.AutoHashMapUnmanaged(p.Digest, p.Digest) = .empty,
    usable: bool = true,

    pub fn open(a: std.mem.Allocator, io: std.Io, peer: p.Peer) !Connection {
        return openCancelable(a, io, peer, null);
    }
    pub fn openCancelable(
        a: std.mem.Allocator,
        io: std.Io,
        peer: p.Peer,
        cancelled: ?*const std.atomic.Value(bool),
    ) !Connection {
        const channel = peer.channel orelse return error.UnsupportedCapability;
        if (channel.argv.len == 0 or channel.timeout_ms == 0) return error.InvalidConfiguration;
        var child = try @import("spawn.zig").child(io, .{
            .argv = channel.argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
        });
        errdefer _ = stopChild(&child, io);
        const frame = try a.alloc(u8, (protocol.Limits{}).frame_bytes);
        errdefer a.free(frame);
        for ([_]c_int{ child.stdin.?.handle, child.stdout.?.handle }) |fd| {
            const flags = c.fcntl(fd, c.F_GETFL);
            if (flags < 0 or c.fcntl(
                fd,
                c.F_SETFL,
                flags | c.O_NONBLOCK,
            ) < 0) return error.IoUnavailable;
        }
        var result: Connection = .{
            .allocator = a,
            .io = io,
            .child = child,
            .channel = channel,
            .site = peer.site,
            .frame = frame,
            .cancelled = cancelled,
        };
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const temporary = scratch.allocator();
        var params = json.object();
        var versions: std.array_list.Managed(json.Value) = .init(temporary);
        try versions.append(json.string(protocol.version));
        try json.put(temporary, &params, "protocol_versions", .{ .array = versions });
        const initialized = try result.rpc(temporary, "initialize", params);
        if (!std.mem.eql(
            u8,
            try json.text(
                json.get(initialized, "protocol_version") orelse return error.InvalidPeer,
            ),
            protocol.version,
        )) return error.InvalidPeer;
        var challenge: p.Digest = undefined;
        try io.randomSecure(&challenge);
        const hello = try values.fromJson(
            p.Signed(p.Hello),
            temporary,
            try result.request(temporary, .{ .challenge = challenge }),
        );
        try p.verify(p.Hello, temporary, hello, peer.site);
        if (!std.meta.eql(hello.value.challenge, challenge) or !std.meta.eql(
            hello.value.native_build,
            peer.native_build,
        )) return error.InvalidPeer;
        return result;
    }

    pub fn deinit(self: *Connection) void {
        self.staged.deinit(self.allocator);
        // Transport closure is never a custody decision. The peer's native
        // seal owns recovery if the process stops after committing a reply.
        _ = stopChild(&self.child, self.io);
        self.allocator.free(self.frame);
    }

    fn ready(self: *Connection, fd: c_int, event: c_short, deadline: i64) !void {
        while (true) { // tiger: event-loop
            if (self.cancelled) |flag| if (flag.load(.acquire)) return error.Cancelled;
            const remaining = deadline - std.Io.Clock.awake.now(self.io).toMilliseconds();
            if (remaining <= 0) return error.PeerTimeout;
            var descriptor: c.struct_pollfd = .{ .fd = fd, .events = event, .revents = 0 };
            const n = c.poll(&descriptor, 1, @intCast(@min(remaining, 100)));
            if (n < 0 and std.c.errno(n) == .INTR) continue;
            if (n < 0) return error.IoUnavailable;
            if (descriptor.revents & event != 0) return;
            if (descriptor.revents & (c.POLLERR | c.POLLHUP | c.POLLNVAL) != 0) {
                return error.PeerDisconnected;
            }
        }
    }

    fn write(self: *Connection, bytes: []const u8, deadline: i64) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            try self.ready(self.child.stdin.?.handle, c.POLLOUT, deadline);
            const n = c.write(self.child.stdin.?.handle, bytes[offset..].ptr, bytes.len - offset);
            if (n < 0 and (std.c.errno(n) == .INTR or std.c.errno(n) == .AGAIN)) continue;
            if (n <= 0) return error.PeerDisconnected;
            offset += @intCast(n);
        }
    }

    fn read(self: *Connection, deadline: i64) ![]const u8 {
        var length: usize = 0;
        while (length <= self.frame.len) {
            if (self.start == self.end) {
                try self.ready(self.child.stdout.?.handle, c.POLLIN, deadline);
                const n = c.read(self.child.stdout.?.handle, &self.input, self.input.len);
                if (n < 0 and (std.c.errno(n) == .INTR or std.c.errno(n) == .AGAIN)) continue;
                if (n <= 0) return error.PeerDisconnected;
                self.start = 0;
                self.end = @intCast(n);
            }
            const byte = self.input[self.start];
            self.start += 1;
            if (byte == '\n') return self.frame[0..length];
            if (length == self.frame.len) return error.FrameTooLarge;
            self.frame[length] = byte;
            length += 1;
        }
        return error.FrameTooLarge;
    }

    fn rpc(
        self: *Connection,
        a: std.mem.Allocator,
        method: []const u8,
        params: json.Value,
    ) !json.Value {
        self.sequence = try std.math.add(u64, self.sequence, 1);
        const id = try std.fmt.allocPrint(a, "{d}", .{self.sequence});
        var call = json.object();
        try json.put(a, &call, "jsonrpc", json.string("2.0"));
        try json.put(a, &call, "id", json.string(id));
        try json.put(a, &call, "method", json.string(method));
        try json.put(a, &call, "params", params);
        const bytes = try json.canonical(a, call);
        if (bytes.len + 1 > self.frame.len) return error.FrameTooLarge;
        const deadline = try std.math.add(
            i64,
            std.Io.Clock.awake.now(self.io).toMilliseconds(),
            self.channel.timeout_ms,
        );
        self.usable = false;
        try self.write(bytes, deadline);
        try self.write("\n", deadline);
        const frame = try self.read(deadline);
        var response = try json.parseAsset(a, frame, frame.len);
        defer response.deinit();
        if (!std.mem.eql(
            u8,
            try json.text(json.get(response.value, "id") orelse return error.InvalidPeer),
            id,
        )) return error.InvalidPeer;
        self.usable = true;
        if (json.get(response.value, "error")) |fault| {
            const kind = json.get(fault, "message") orelse return error.PeerRejected;
            const busy = kind == .string and std.mem.eql(u8, kind.string, "Overloaded");
            return if (busy) error.PeerBusy else error.PeerRejected;
        }
        return json.copy(a, json.get(response.value, "result") orelse return error.InvalidPeer);
    }

    pub fn request(self: *Connection, a: std.mem.Allocator, value: p.Request) !json.Value {
        var params = json.object();
        try json.put(a, &params, "request", try values.toJson(p.Request, a, value));
        const result = try self.rpc(a, "placement", params);
        if (value == .refuse) _ = self.staged.remove(value.refuse.offer.value.intent.transfer);
        return result;
    }

    pub fn reconcile(
        self: *Connection,
        a: std.mem.Allocator,
        sent: p.Signed(p.Notice),
    ) !p.Signed(p.Notice) {
        const received = try values.fromJson(
            p.Signed(p.Notice),
            a,
            try self.request(a, .{ .notice = sent }),
        );
        try p.verify(p.Notice, a, received, self.site);
        return received;
    }

    fn stageArchive(
        self: *Connection,
        scratch: *std.heap.ArenaAllocator,
        offer: p.Signed(p.Offer),
        reader: *@import("archive.zig").Reader,
    ) !void {
        var offset = try values.fromJson(
            u64,
            scratch.allocator(),
            try self.request(scratch.allocator(), .{ .stage = .{ .peer = .{
                .bytes = self.channel.remote_name,
            }, .offer = offer, .offset = 0, .bytes = .{ .bytes = &.{} } } }),
        );
        if (offset > reader.bytes) return error.InvalidPeer;
        var buffer: [32768]u8 = undefined;
        while (offset < reader.bytes) {
            _ = scratch.reset(.retain_capacity);
            const length: usize = @intCast(@min(buffer.len, reader.bytes - offset));
            var read_count: usize = 0;
            while (read_count < length) {
                const n = c.pread(
                    reader.fd,
                    buffer[read_count..].ptr,
                    length - read_count,
                    @intCast(offset + read_count),
                );
                if (n < 0 and std.c.errno(n) == .INTR) continue;
                if (n <= 0) return error.InvalidArchive;
                read_count += @intCast(n);
            }
            const next = try values.fromJson(
                u64,
                scratch.allocator(),
                try self.request(scratch.allocator(), .{ .stage = .{ .peer = .{
                    .bytes = self.channel.remote_name,
                }, .offer = offer, .offset = offset, .bytes = .{
                    .bytes = buffer[0..length],
                } } }),
            );
            if (next != offset + length) return error.InvalidPeer;
            offset = next;
        }
    }

    pub fn transfer(
        self: *Connection,
        a: std.mem.Allocator,
        offer: p.Signed(p.Offer),
        path: []const u8,
    ) !p.Signed(p.Decision) {
        const id = offer.value.intent.transfer;
        const digest = try p.digest(p.Offer, a, offer.value);
        if (self.staged.get(id)) |previous| {
            if (!contracts.eql(previous, digest)) return error.OperationConflict;
        } else {
            try self.sendArchive(a, offer, path);
            try self.staged.put(self.allocator, id, digest);
        }
        var keep = false;
        defer if (!keep) {
            _ = self.staged.remove(id);
        };
        return self.accept(a, offer) catch |err| {
            keep = err == error.PeerBusy;
            return err;
        };
    }

    fn sendArchive(
        self: *Connection,
        a: std.mem.Allocator,
        offer: p.Signed(p.Offer),
        path: []const u8,
    ) !void {
        const archive = @import("archive.zig");
        var reader = try archive.Reader.open(a, path);
        defer reader.deinit();
        if (!std.meta.eql(
            reader.identity,
            offer.value.archive_digest,
        ) or reader.bytes != offer.value.archive_bytes) return error.InvalidTransfer;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try self.stageArchive(&scratch, offer, &reader);
    }

    fn accept(
        self: *Connection,
        a: std.mem.Allocator,
        offer: p.Signed(p.Offer),
    ) !p.Signed(p.Decision) {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const operation_name = std.fmt.bytesToHex(offer.value.intent.transfer, .lower);
        const response = self.request(scratch.allocator(), .{ .accept_staged = .{
            .operation = .{ .bytes = &operation_name },
            .peer = .{ .bytes = self.channel.remote_name },
            .offer = offer,
        } }) catch |err| {
            if (err != error.PeerRejected) return err;
            // A reported error is not evidence that acceptance did not commit.
            // The native decision owner returns any prior acceptance here.
            const decided = try self.request(scratch.allocator(), .{ .refuse = .{
                .peer = .{ .bytes = self.channel.remote_name },
                .offer = offer,
                .reason = .withdrawn,
            } });
            const decision = try values.fromJson(
                p.Signed(p.Decision),
                scratch.allocator(),
                decided,
            );
            try p.matchDecision(a, offer.value, decision);
            return decision;
        };
        const decision = try values.fromJson(p.Signed(p.Decision), scratch.allocator(), response);
        try p.matchDecision(a, offer.value, decision);
        return decision;
    }
};

fn stopChild(child: *std.process.Child, io: std.Io) ?std.process.Child.Term {
    const pid = child.id orelse return null;
    // Child.kill sends SIGTERM, which the native host interprets as semantic
    // cancellation. Closing a transport grants no such control. Kill only the
    // still-owned process, then reap it before releasing its handles.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    _ = c.kill(pid, c.SIGKILL);
    return child.wait(io) catch null;
}

test "peer transport close is physical termination rather than semantic cancellation" {
    const Handler = struct {
        fn cancel(_: c_int) callconv(.c) void {
            c._exit(42);
        }
    };
    var ready: [2]c_int = undefined;
    try std.testing.expectEqual(0, c.pipe(&ready));
    defer _ = c.close(ready[0]);
    var writer_open = true;
    defer if (writer_open) {
        _ = c.close(ready[1]);
    };
    const pid = c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        if (c.protean_native_signals_begin(Handler.cancel) != 0) c._exit(2);
        if (c.write(ready[1], "x", 1) != 1) c._exit(3);
        while (true) _ = c.pause(); // tiger: event-loop
    }
    _ = c.close(ready[1]);
    writer_open = false;
    var child: std.process.Child = .{
        .id = pid,
        .thread_handle = {},
        .stdin = null,
        .stdout = null,
        .stderr = null,
        .request_resource_usage_statistics = false,
    };
    defer _ = stopChild(&child, std.testing.io);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(1, c.read(ready[0], &byte, 1));
    // Exercise the production stop path. SIGTERM would exit 42 through the
    // installed handler; SIGKILL cannot invoke it.
    const termination = stopChild(&child, std.testing.io) orelse return error.MissingTermination;
    try std.testing.expect(termination == .signal);
    try std.testing.expectEqual(std.posix.SIG.KILL, termination.signal);
    try std.testing.expect(child.id == null);
}
