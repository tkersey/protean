const std = @import("std");
const kosmos = @import("kosmos");

pub const Scope = struct {
    threadlocal var active: ?*Scope = null;
    failure: ?kosmos.Error = null,
    capture_allocation: bool = false,
    reason: ?[]const u8 = null,

    const TrackedError = kosmos.Error || error{CapturedWorkspaceRefusal};

    fn Tracked(comptime T: type) type {
        return TrackedError!@typeInfo(T).error_union.payload;
    }

    pub fn track(result: anytype) Tracked(@TypeOf(result)) {
        return result catch |err| {
            const scope = active orelse return err;
            if (err == error.OutOfMemory and !scope.capture_allocation) return err;
            scope.failure = err;
            scope.reason = kosmos.Diagnostics.refusal();
            return error.CapturedWorkspaceRefusal;
        };
    }

    pub fn exchange(scope: ?*Scope) ?*Scope {
        const previous = active;
        active = scope;
        return previous;
    }

    pub fn run(
        self: *Scope,
        comptime f: anytype,
        args: anytype,
    ) @TypeOf(@call(.auto, f, args)) {
        const prior = exchange(self);
        defer _ = exchange(prior);
        self.failure = null;
        self.reason = null;
        const value = @call(.auto, f, args) catch |err| {
            if (@as(anyerror, err) == error.CapturedWorkspaceRefusal) {
                if (self.failure) |failure| return @errorCast(failure);
            }
            self.reason = null;
            return err;
        };
        self.reason = null;
        return value;
    }

    pub fn stableCode(name: []const u8) bool {
        for (@typeInfo(kosmos.Error).error_set.error_names.?) |entry| {
            if (std.mem.eql(u8, name, entry)) return true;
        }
        return false;
    }

    pub fn code(err: anyerror) anyerror {
        if (err == error.CapturedWorkspaceRefusal) {
            if (active) |scope| if (scope.failure) |failure| return failure;
        }
        return err;
    }
};
