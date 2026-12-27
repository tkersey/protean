//! Native stdio peer transport. The operator supplies argv; model values can
//! select only an admitted peer name. No compiler or guest callback is used.
const std = @import("std");
const c = @import("native_c");
const json = @import("json.zig");
const values = @import("values.zig");
const protocol = @import("protocol.zig");
const contracts = @import("protean_contracts");
const p = @import("placement.zig");
const state = @import("state.zig");

pub const NoticeBuffers = struct {
    pub const Incoming = struct {
        digest: p.Digest,
        total: usize,
        bytes: std.ArrayList(u8) = .empty,
    };
    pub const Outbound = struct {
        digest: p.Digest,
        bytes: []u8,
    };

    incoming: std.AutoHashMapUnmanaged(p.Site, Incoming) = .empty,
    outbound: std.AutoHashMapUnmanaged(p.Site, std.ArrayList(Outbound)) = .empty,

    pub fn deinit(self: *NoticeBuffers, a: std.mem.Allocator) void {
        var incoming = self.incoming.valueIterator();
        while (incoming.next()) |entry| entry.bytes.deinit(a);
        self.incoming.deinit(a);
        var outbound = self.outbound.valueIterator();
        while (outbound.next()) |history| {
            for (history.items) |entry| a.free(entry.bytes);
            history.deinit(a);
        }
        self.outbound.deinit(a);
        self.* = .{};
    }

    pub fn stage(
        self: *NoticeBuffers,
        a: std.mem.Allocator,
        site: p.Site,
        digest: p.Digest,
        total_u64: u64,
        offset_u64: u64,
        chunk: []const u8,
    ) !?[]u8 {
        const total = std.math.cast(usize, total_u64) orelse return error.InvalidTransfer;
        const offset = std.math.cast(usize, offset_u64) orelse return error.InvalidTransfer;
        if (total == 0 or chunk.len == 0 or offset > total or chunk.len > total - offset)
            return error.InvalidTransfer;
        const entry = try self.incoming.getOrPut(a, site);
        if (!entry.found_existing) {
            if (offset != 0) {
                _ = self.incoming.remove(site);
                return error.InvalidTransfer;
            }
            entry.value_ptr.* = .{ .digest = digest, .total = total };
        } else if (!contracts.eql(entry.value_ptr.digest, digest) or
            entry.value_ptr.total != total)
        {
            if (offset != 0) return error.InvalidTransfer;
            entry.value_ptr.bytes.clearRetainingCapacity();
            entry.value_ptr.digest = digest;
            entry.value_ptr.total = total;
        }
        const held = entry.value_ptr;
        const have = held.bytes.items.len;
        if (offset == have) {
            try held.bytes.appendSlice(a, chunk);
        } else if (offset < have and chunk.len <= have - offset) {
            if (!std.mem.eql(u8, held.bytes.items[offset..][0..chunk.len], chunk))
                return error.InvalidTransfer;
        } else return error.InvalidTransfer;
        if (held.bytes.items.len < total) return null;
        var completed = self.incoming.fetchRemove(site).?.value;
        errdefer completed.bytes.deinit(a);
        return try completed.bytes.toOwnedSlice(a);
    }

    pub fn stagedLength(self: *const NoticeBuffers, site: p.Site) usize {
        const held = self.incoming.get(site) orelse return 0;
        return held.bytes.items.len;
    }

    pub fn putOutbound(
        self: *NoticeBuffers,
        a: std.mem.Allocator,
        site: p.Site,
        digest: p.Digest,
        owned_bytes: []u8,
    ) !void {
        const entry = try self.outbound.getOrPut(a, site);
        const history = entry.value_ptr;
        if (!entry.found_existing) history.* = .empty;
        const limit = (protocol.Limits{}).batch_elements;
        const discard = for (history.items, 0..) |item, i| {
            if (contracts.eql(item.digest, digest)) break i;
        } else if (history.items.len == limit) @as(?usize, 0) else null;
        if (discard) |i| {
            a.free(history.orderedRemove(i).bytes);
        } else try history.ensureUnusedCapacity(a, 1);
        history.appendAssumeCapacity(.{ .digest = digest, .bytes = owned_bytes });
    }

    pub fn outboundChunk(
        self: *const NoticeBuffers,
        site: p.Site,
        digest: p.Digest,
        offset_u64: u64,
    ) ![]const u8 {
        const history = self.outbound.get(site) orelse return error.InvalidTransfer;
        const held = for (history.items) |item| {
            if (contracts.eql(item.digest, digest)) break item;
        } else return error.InvalidTransfer;
        const offset = std.math.cast(usize, offset_u64) orelse return error.InvalidTransfer;
        if (offset >= held.bytes.len) return error.InvalidTransfer;
        const length = @min(p.notice_chunk_bytes, held.bytes.len - offset);
        return held.bytes[offset..][0..length];
    }
};

pub fn copyNotice(a: std.mem.Allocator, received: p.Signed(p.Notice)) !p.Signed(p.Notice) {
    return .{
        .value = .{
            .site = received.value.site,
            .fences = .{ .items = try a.dupe(state.ArchiveFence, received.value.fences.items) },
        },
        .signature = received.signature,
    };
}

pub fn reconcileThrough(
    channel: anytype,
    a: std.mem.Allocator,
    peer_site: p.Site,
    sent: p.Signed(p.Notice),
    transfer: ?p.Signed(p.NoticeTransfer),
    encoded_sent: ?[]const u8,
) !p.Signed(p.Notice) {
    if (p.noticeFitsInline(sent.value)) {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const answer = try channel.request(scratch.allocator(), .{ .notice = sent });
        const body = json.get(answer, "value") orelse return error.InvalidPeer;
        if (json.get(body, "fences") != null) {
            const received = try values.fromJson(p.Signed(p.Notice), scratch.allocator(), answer);
            try p.verify(p.Notice, scratch.allocator(), received, peer_site);
            return copyNotice(a, received);
        }
        const remote = try values.fromJson(
            p.Signed(p.NoticeTransfer),
            scratch.allocator(),
            answer,
        );
        try p.verify(p.NoticeTransfer, scratch.allocator(), remote, peer_site);
        return pullNotice(channel, a, peer_site, sent.value.site, remote);
    }
    const manifest = transfer orelse return error.FrameTooLarge;
    return reconcileChunked(channel, a, peer_site, sent, manifest, encoded_sent);
}

fn reconcileChunked(
    channel: anytype,
    a: std.mem.Allocator,
    peer_site: p.Site,
    sent: p.Signed(p.Notice),
    manifest: p.Signed(p.NoticeTransfer),
    encoded_sent: ?[]const u8,
) !p.Signed(p.Notice) {
    const owned = if (encoded_sent == null)
        try contracts.encodeOwned(p.Signed(p.Notice), a, sent)
    else
        null;
    defer if (owned) |buf| a.free(buf);
    const payload = encoded_sent orelse owned.?;
    if (payload.len == 0 or payload.len != manifest.value.bytes or
        !contracts.eql(p.noticePayloadDigest(payload), manifest.value.digest))
        return error.InvalidTransfer;
    var offset: usize = 0;
    while (offset < payload.len) {
        var step = std.heap.ArenaAllocator.init(a);
        defer step.deinit();
        const length = @min(p.notice_chunk_bytes, payload.len - offset);
        const end = offset + length;
        const raw = try channel.request(step.allocator(), .{ .notice_stage = .{
            .transfer = manifest,
            .offset = offset,
            .bytes = .{ .bytes = payload[offset..][0..length] },
        } });
        const reply = try values.fromJson(p.NoticeStageReply, step.allocator(), raw);
        switch (reply) {
            .staged => |staged| {
                if (end == payload.len or staged < end or staged > payload.len)
                    return error.InvalidPeer;
                offset = @intCast(staged);
            },
            .notice => |received| {
                if (end != payload.len) return error.InvalidPeer;
                try p.verify(p.Notice, step.allocator(), received, peer_site);
                return copyNotice(a, received);
            },
            .transfer => |remote| {
                if (end != payload.len) return error.InvalidPeer;
                try p.verify(p.NoticeTransfer, step.allocator(), remote, peer_site);
                return pullNotice(channel, a, peer_site, sent.value.site, remote);
            },
        }
    }
    return error.InvalidPeer;
}

fn pullNotice(
    channel: anytype,
    a: std.mem.Allocator,
    peer_site: p.Site,
    requester_site: p.Site,
    remote: p.Signed(p.NoticeTransfer),
) !p.Signed(p.Notice) {
    const total = std.math.cast(usize, remote.value.bytes) orelse return error.InvalidPeer;
    if (total == 0) return error.InvalidPeer;
    var assembled: std.ArrayList(u8) = .empty;
    defer assembled.deinit(a);
    while (assembled.items.len < total) {
        var step = std.heap.ArenaAllocator.init(a);
        defer step.deinit();
        const raw = try channel.request(step.allocator(), .{ .notice_chunk = .{
            .site = requester_site,
            .digest = remote.value.digest,
            .offset = assembled.items.len,
        } });
        const chunk = try values.fromJson(
            contracts.Bytes(p.notice_chunk_bytes),
            step.allocator(),
            raw,
        );
        if (chunk.bytes.len == 0 or chunk.bytes.len > total - assembled.items.len)
            return error.InvalidPeer;
        try assembled.appendSlice(a, chunk.bytes);
    }
    if (!contracts.eql(p.noticePayloadDigest(assembled.items), remote.value.digest))
        return error.InvalidPeer;
    var decode_arena = std.heap.ArenaAllocator.init(a);
    defer decode_arena.deinit();
    var decoded = contracts.decodeOwned(
        p.Signed(p.Notice),
        decode_arena.allocator(),
        assembled.items,
    ) catch |err| return if (err == error.OutOfMemory) err else error.InvalidPeer;
    defer decoded.deinit();
    try p.verify(p.Notice, decode_arena.allocator(), decoded.value, peer_site);
    return copyNotice(a, decoded.value);
}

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

    pub fn connected(self: *const Slot) bool {
        return if (self.connection) |*held| held.alive() else false;
    }

    pub fn open(
        self: *Slot,
        a: std.mem.Allocator,
        io: std.Io,
        peer: p.Peer,
        cancelled: ?*const std.atomic.Value(bool),
    ) !*Connection {
        std.debug.assert(self.claimed);
        if (self.connection) |*held| if (!held.alive()) {
            held.deinit();
            self.connection = null;
        };
        if (self.connection == null)
            self.connection = try Connection.openCancelable(a, io, peer, cancelled);
        self.connection.?.cancelled = cancelled;
        return &self.connection.?;
    }

    pub fn reopen(
        self: *Slot,
        a: std.mem.Allocator,
        io: std.Io,
        peer: p.Peer,
        cancelled: ?*const std.atomic.Value(bool),
    ) !*Connection {
        std.debug.assert(self.claimed);
        if (self.connection) |*held| {
            held.deinit();
            self.connection = null;
        }
        return self.open(a, io, peer, cancelled);
    }

    pub fn finish(self: *Slot) void {
        self.finishRetaining(false);
    }

    pub fn finishRetaining(self: *Slot, retain: bool) void {
        const wire = if (self.connection) |*held| held else return;
        wire.cancelled = null;
        if (wire.usable and (retain or wire.staged.count() != 0)) return;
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
        const initialized = try result.rpc(temporary, null, params);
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

    pub fn alive(self: *const Connection) bool {
        if (!self.usable or self.start != self.end) return false;
        const stdin_fd = (self.child.stdin orelse return false).handle;
        const stdout_fd = (self.child.stdout orelse return false).handle;
        var descriptors = [2]c.struct_pollfd{
            .{ .fd = stdin_fd, .events = c.POLLOUT, .revents = 0 },
            .{ .fd = stdout_fd, .events = c.POLLIN, .revents = 0 },
        };
        for (0..8) |_| {
            const n = c.poll(&descriptors, descriptors.len, 0);
            if (n < 0 and std.c.errno(n) == .INTR) continue;
            if (n < 0) return false;
            const bad = c.POLLERR | c.POLLHUP | c.POLLNVAL;
            if (descriptors[0].revents & bad != 0) return false;
            if (descriptors[1].revents & (c.POLLIN | bad) != 0) return false;
            return true;
        }
        return false;
    }

    pub fn deinit(self: *Connection) void {
        self.staged.deinit(self.allocator);
        // Transport closure is never a custody decision. The peer's native
        // seal owns recovery if the process stops after committing a reply.
        _ = stopChild(&self.child, self.io);
        self.allocator.free(self.frame);
    }

    fn ready(self: *Connection, fd: c_int, event: c_short, deadline: i64) !void {
        while (true) { // tiger: event-loop -- polls fd until ready, cancel, or deadline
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
        operation: ?std.meta.Tag(p.Request),
        params: json.Value,
    ) !json.Value {
        const method: []const u8 = if (operation == null) "initialize" else "placement";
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
            if (kind != .string or !std.mem.eql(u8, kind.string, "Overloaded"))
                return error.PeerRejected;
            const details = json.get(fault, "data") orelse return error.PeerBusy;
            if (operation == .resolve_control) {
                const marker = json.get(details, "work_retry_pending") orelse return error.PeerBusy;
                if (marker == .bool and marker.bool) return error.WorkRetryPending;
            } else if (operation == .accept_staged) {
                const pending = json.get(details, "preparation_pending") orelse
                    return error.PeerBusy;
                if (pending == .bool and pending.bool) return error.PreparationPending;
            }
            return error.PeerBusy;
        }
        return json.copy(a, json.get(response.value, "result") orelse return error.InvalidPeer);
    }

    pub fn request(self: *Connection, a: std.mem.Allocator, value: p.Request) !json.Value {
        var params = json.object();
        try json.put(a, &params, "request", try values.toJson(p.Request, a, value));
        const result = self.rpc(a, std.meta.activeTag(value), params) catch |err| retry: {
            if (value != .stage or err != error.PeerBusy) return err;
            try self.io.sleep(.fromMilliseconds(100), .awake);
            break :retry self.rpc(a, .stage, params) catch |again| switch (again) {
                error.PeerBusy => return error.Overloaded,
                else => return again,
            };
        };
        if (value == .refuse) _ = self.staged.remove(value.refuse.offer.value.intent.transfer);
        return result;
    }

    pub fn reconcile(
        self: *Connection,
        a: std.mem.Allocator,
        sent: p.Signed(p.Notice),
    ) !p.Signed(p.Notice) {
        return self.reconcilePrepared(a, sent, null, null);
    }

    pub fn reconcilePrepared(
        self: *Connection,
        a: std.mem.Allocator,
        sent: p.Signed(p.Notice),
        manifest: ?p.Signed(p.NoticeTransfer),
        encoded_sent: ?[]const u8,
    ) !p.Signed(p.Notice) {
        return reconcileThrough(self, a, self.site, sent, manifest, encoded_sent);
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
            keep = err == error.PreparationPending;
            return if (err == error.PeerBusy) error.Overloaded else err;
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
        while (true) _ = c.pause(); // tiger: event-loop -- test child awaits SIGKILL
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

test "notice staging buffers preserve snapshot binding across retries and reject mixing" {
    const a = std.testing.allocator;
    var buffers: NoticeBuffers = .{};
    defer buffers.deinit(a);
    const site: p.Site = .{ .key = @splat(1), .namespace = @splat(2) };
    const other: p.Site = .{ .key = @splat(3), .namespace = @splat(4) };
    const first: p.Digest = @splat(5);
    const second: p.Digest = @splat(6);

    try std.testing.expectError(
        error.InvalidTransfer,
        buffers.stage(a, site, first, 10, 4, "abcd"),
    );
    try std.testing.expectError(
        error.InvalidTransfer,
        buffers.stage(a, site, first, 10, 0, ""),
    );
    try std.testing.expectEqual(
        @as(?[]u8, null),
        try buffers.stage(a, site, first, 10, 0, "hello"),
    );
    try std.testing.expectEqual(@as(usize, 5), buffers.stagedLength(site));
    try std.testing.expectEqual(
        @as(?[]u8, null),
        try buffers.stage(a, site, first, 10, 0, "hello"),
    );
    try std.testing.expectError(
        error.InvalidTransfer,
        buffers.stage(a, site, first, 10, 0, "hxllo"),
    );
    try std.testing.expectError(
        error.InvalidTransfer,
        buffers.stage(a, site, second, 10, 5, "world"),
    );
    try std.testing.expectEqual(@as(usize, 5), buffers.stagedLength(site));
    try std.testing.expectEqual(
        @as(?[]u8, null),
        try buffers.stage(a, site, second, 8, 0, "1234"),
    );
    const done = (try buffers.stage(a, site, second, 8, 4, "5678")).?;
    defer a.free(done);
    try std.testing.expectEqualStrings("12345678", done);
    try std.testing.expectEqual(@as(usize, 0), buffers.stagedLength(site));

    const payload = try a.dupe(u8, "outbound-snapshot");
    try buffers.putOutbound(a, site, first, payload);
    try std.testing.expectEqualStrings(
        "outbound-snapshot",
        try buffers.outboundChunk(site, first, 0),
    );
    try std.testing.expectEqualStrings("snapshot", try buffers.outboundChunk(site, first, 9));
    try std.testing.expectError(error.InvalidTransfer, buffers.outboundChunk(site, second, 0));
    try std.testing.expectError(error.InvalidTransfer, buffers.outboundChunk(other, first, 0));
    try std.testing.expectError(error.InvalidTransfer, buffers.outboundChunk(site, first, 17));
}

test "retained peer connection detects exit and finishRetaining preserves usable slot" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var child = try @import("spawn.zig").child(io, .{
        .argv = &.{ "/bin/sleep", "60" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    var owned_child = true;
    errdefer if (owned_child) {
        _ = stopChild(&child, io);
    };
    var peers: Peers = .{};
    defer peers.deinit(a);
    const site = std.mem.zeroes(p.Site);
    const slot = try peers.claim(a, site);
    defer slot.release();
    const frame = try a.alloc(u8, 1);
    slot.connection = .{
        .allocator = a,
        .io = io,
        .child = child,
        .channel = .{ .argv = &.{}, .remote_name = "peer" },
        .site = site,
        .frame = frame,
    };
    owned_child = false;
    try std.testing.expect(slot.connected());
    slot.finishRetaining(true);
    try std.testing.expect(slot.connection != null);
    try std.testing.expect(slot.connected());
    _ = c.kill(slot.connection.?.child.id.?, c.SIGKILL);
    var observed_dead = false;
    for (0..50) |_| {
        if (!slot.connected()) {
            observed_dead = true;
            break;
        }
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(observed_dead);
    slot.finishRetaining(false);
    try std.testing.expect(slot.connection == null);
}

fn testConnection(a: std.mem.Allocator, frame: []u8) !Connection {
    const io = std.testing.io;
    return .{
        .allocator = a,
        .io = io,
        .child = try @import("spawn.zig").child(io, .{
            .argv = &.{"/bin/cat"},
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .inherit,
        }),
        .channel = .{ .argv = &.{}, .remote_name = "peer" },
        .site = std.mem.zeroes(p.Site),
        .frame = frame,
    };
}

test "placement retries a stalled stage but reports persistent pressure before acceptance" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var frame: [16384]u8 = undefined;
    var wire = try testConnection(a, &frame);
    defer _ = stopChild(&wire.child, io);
    const offer = std.mem.zeroes(p.Signed(p.Offer));
    const peer: state.Name = .{ .bytes = "source" };
    const probe: p.Request = .{ .stage = .{
        .peer = peer,
        .offer = offer,
        .offset = 0,
        .bytes = .{ .bytes = "" },
    } };
    const replies =
        \\{"id":"1","error":{"message":"Overloaded"}}
        \\{"id":"2","error":{"message":"Overloaded"}}
        \\{"id":"3","error":{"message":"Overloaded"}}
        \\{"id":"4","result":"2"}
        \\{"id":"5","error":{"message":"Overloaded"}}
        \\{"id":"6","error":{"message":"Overloaded"}}
        \\{"id":"7","error":{"message":"Denied"}}
        \\{"id":"8","error":{"message":"Overloaded"}}
        \\
    ;
    @memcpy(wire.input[0..replies.len], replies);
    wire.end = replies.len;
    try std.testing.expectError(error.Overloaded, wire.request(a, probe));
    const offset = try values.fromJson(u64, a, try wire.request(a, probe));
    try std.testing.expectEqual(2, offset);
    var chunk = probe;
    chunk.stage.offset = offset;
    chunk.stage.bytes.bytes = "cd";
    try std.testing.expectError(error.Overloaded, wire.request(a, chunk));
    try std.testing.expectError(error.PeerRejected, wire.request(a, probe));
    try std.testing.expectError(error.PeerBusy, wire.request(a, .{ .accept_staged = .{
        .peer = peer,
        .operation = .{ .bytes = "resume" },
        .offer = offer,
    } }));
    try std.testing.expectEqual(8, wire.sequence);
}

test "placement retries only pending staged acceptance and stops on later pressure" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var frame: [16384]u8 = undefined;
    var wire = try testConnection(a, &frame);
    defer _ = stopChild(&wire.child, io);
    const offer = std.mem.zeroes(p.Signed(p.Offer));
    const id = offer.value.intent.transfer;
    const digest = try p.digest(p.Offer, a, offer.value);
    const replies =
        \\{"id":"1","error":{"message":"Overloaded","data":{"preparation_pending":true}}}
        \\{"id":"2","error":{"message":"Overloaded"}}
        \\{"id":"3","error":{"message":"Denied"}}
        \\{"id":"4","error":{"message":"Overloaded","data":{"preparation_pending":true}}}
        \\{"id":"5","error":{"message":"Overloaded","data":{"preparation_pending":false}}}
        \\{"id":"6","error":{"message":"Overloaded","data":{"preparation_pending":"true"}}}
        \\
    ;
    @memcpy(wire.input[0..replies.len], replies);
    wire.end = replies.len;
    try wire.staged.put(a, id, digest);
    try std.testing.expectError(error.PreparationPending, wire.transfer(a, offer, "unused"));
    try std.testing.expect(wire.staged.contains(id));
    try std.testing.expectError(error.Overloaded, wire.transfer(a, offer, "unused"));
    try std.testing.expect(!wire.staged.contains(id));
    for ([_]u64{ 4, 5, 6 }) |expected| {
        try wire.staged.put(a, id, digest);
        try std.testing.expectError(error.Overloaded, wire.transfer(a, offer, "unused"));
        try std.testing.expectEqual(expected, wire.sequence);
        try std.testing.expect(!wire.staged.contains(id));
    }
}

test "placement retries delayed work only for a marked control response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var frame: [16384]u8 = undefined;
    var wire = try testConnection(a, &frame);
    defer _ = stopChild(&wire.child, std.testing.io);
    const replies =
        \\{"id":"1","error":{"message":"Overloaded","data":{"work_retry_pending":true}}}
        \\{"id":"2","error":{"message":"Overloaded","data":{"work_retry_pending":false}}}
        \\{"id":"3","error":{"message":"Overloaded","data":{"work_retry_pending":"true"}}}
        \\{"id":"4","error":{"message":"Overloaded","data":{"preparation_pending":true}}}
        \\{"id":"5","error":{"message":"Overloaded","data":{"work_retry_pending":true}}}
        \\{"id":"6","error":{"message":"Denied","data":{"work_retry_pending":true}}}
        \\
    ;
    @memcpy(wire.input[0..replies.len], replies);
    wire.end = replies.len;
    const empty = json.object();
    try std.testing.expectError(error.WorkRetryPending, wire.rpc(a, .resolve_control, empty));
    for (0..3) |_| {
        try std.testing.expectError(error.PeerBusy, wire.rpc(a, .resolve_control, empty));
    }
    try std.testing.expectError(error.PeerBusy, wire.rpc(a, .accept_staged, empty));
    try std.testing.expectError(error.PeerRejected, wire.rpc(a, .resolve_control, empty));
}
