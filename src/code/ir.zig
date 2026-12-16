const std = @import("std");
const common = @import("../common.zig");

/// Straight-line virtual register. Assigned densely from 0 at build time.
pub const VReg = enum(u32) {
    _,

    pub fn int(v: VReg) u32 {
        return @backingInt(v);
    }

    pub fn fromInt(i: u32) VReg {
        return @fromBackingInt(i);
    }
};
/// Operand of an instruction: a vreg or a compile-time constant.
pub const Ref = union(enum) {
    virtual: VReg,
    /// Integer/float bit pattern; type lives on the instruction that uses it.
    immediate: u64,
    /// Absolute address baked at generation.
    pointer: *const anyopaque,

    pub fn vreg(v: VReg) Ref {
        return .{ .virtual = v };
    }

    pub fn imm(bits: u64) Ref {
        return .{ .immediate = bits };
    }
    pub fn ptr(p: *const anyopaque) Ref {
        return .{ .pointer = p };
    }
};

pub const Value = struct {
    type: common.Type,
    location: Ref,

    pub fn symbol(p: *const anyopaque) Value {
        return .{
            .type = .pointer,
            .location = .{ .pointer = p },
        };
    }

    pub fn imm(ty: common.Type, value: u64) Value {
        return .{
            .type = ty,
            .location = .{ .immediate = value },
        };
    }
};

pub const Callee = union(enum) {
    immediate: *const anyopaque,
    virtual: VReg,

    pub fn imm(ptr: *const anyopaque) Callee {
        return .{ .immediate = ptr };
    }
    pub fn vreg(v: VReg) Callee {
        return .{ .virtual = v };
    }
    pub fn value(v: Value) Callee {
        std.debug.assert(v.location == .virtual);
        return .{ .virtual = v.location.virtual };
    }
};

pub const Arg = struct {
    ref: Ref,
    type: common.Type,
};

/// Linear IR. No control flow — last-use is a single forward scan.
pub const Inst = union(enum) {
    /// Stack object. Always has a frame home.
    allocate: struct {
        destination: VReg,
        type: common.Type,

        pub fn with(destination: VReg, @"type": common.Type) @This() {
            return .{
                .destination = destination,
                .type = @"type",
            };
        }
    },
    /// `dst = lea(src)`. Forces `src` into memory.
    address_of: struct {
        destination: VReg,
        source: VReg,

        pub fn with(destination: VReg, source: VReg) @This() {
            return .{
                .destination = destination,
                .source = source,
            };
        }
    },
    /// `dst = *(ptr + off)`.
    load: struct {
        destination: VReg,
        pointer: Ref,
        offset: i32,
        type: common.Type,

        pub fn with(destination: VReg, pointer: Ref, offset: i32, @"type": common.Type) @This() {
            return .{
                .destination = destination,
                .pointer = pointer,
                .offset = offset,
                .type = @"type",
            };
        }
    },
    /// `*(ptr + off) = src`.
    store: struct {
        pointer: Ref,
        offset: i32,
        source: Ref,
        type: common.Type,

        pub fn with(pointer: Ref, offset: i32, source: Ref, @"type": common.Type) @This() {
            return .{
                .pointer = pointer,
                .offset = offset,
                .source = source,
                .type = @"type",
            };
        }
    },
    /// `dst = lea(base + off)` — pointer arithmetic, not a stack object.
    load_effective_address: struct {
        destination: VReg,
        base: Ref,
        offset: i32,

        pub fn with(destination: VReg, base: Ref, offset: i32) @This() {
            return .{
                .destination = destination,
                .base = base,
                .offset = offset,
            };
        }
    },
    call: Call,

    pub const Call = struct {
        destination: ?VReg,
        callee: Callee,
        arguments: []const Arg,
        return_type: common.Type,
        structure_return_dest: ?Ref,

        pub fn stage(
            destination: ?VReg,
            callee: Callee,
            arguments: []const Arg,
            return_type: common.Type,
            structure_return_dest: ?Ref,
        ) @This() {
            return .{
                .destination = destination,
                .callee = callee,
                .arguments = arguments,
                .return_type = return_type,
                .structure_return_dest = structure_return_dest,
            };
        }
    };

    pub fn def(self: Inst) ?VReg {
        return switch (self) {
            .allocate => |i| i.destination,
            .address_of => |i| i.destination,
            .load => |i| i.destination,
            .store => null,
            .load_effective_address => |i| i.destination,
            .call => |c| c.destination,
        };
    }
};

pub fn uses(buf: []VReg, inst: Inst) usize {
    std.debug.assert(buf.len > 0);
    var n: usize = 0;
    switch (inst) {
        .allocate => {},
        .address_of => |i| {
            buf[n] = i.source;
            return 1;
        },
        .load => |i| switch (i.pointer) {
            .virtual => |v| {
                buf[0] = v;
                return 1;
            },
            else => {},
        },
        .store => |i| {
            switch (i.pointer) {
                .virtual => |v| {
                    buf[n] = v;
                    n += 1;
                },
                else => {},
            }
            switch (i.source) {
                .virtual => |v| {
                    buf[n] = v;
                    n += 1;
                },
                else => {},
            }
            return n;
        },
        .load_effective_address => |i| switch (i.base) {
            .virtual => |v| {
                buf[n] = v;
                return 1;
            },
            else => {},
        },
        .call => |c| {
            switch (c.callee) {
                .virtual => |v| {
                    buf[n] = v;
                    n += 1;
                },
                else => {},
            }
            if (c.structure_return_dest) |d| switch (d) {
                .virtual => |v| {
                    buf[n] = v;
                    n += 1;
                },
                else => {},
            };
            for (c.arguments) |a| switch (a.ref) {
                .virtual => |v| {
                    buf[n] = v;
                    n += 1;
                },
                else => {},
            };
            return n;
        },
    }
    return 0;
}

pub const no_use: u32 = std.math.maxInt(u32);

pub const VRegInfo = struct {
    def_idx: i32 = -1,
    last_use: u32 = no_use,
    use_count: u16 = 0,
    crosses_call: bool = false,
    addr_taken: bool = false,
    /// True when any use reads bits beyond the value's byte width (call arg,
    /// return value, pointer, or widened store). False when only stored at its
    /// own size or passed to address_of.
    needs_extend: bool = false,
};

pub fn analyze(
    allocator: std.mem.Allocator,
    insts: []const Inst,
    vreg_types: []const common.Type,
    extra: []const VReg,
) ![]VRegInfo {
    const info = try allocator.alloc(VRegInfo, vreg_types.len);
    @memset(info, .{});

    var call_indices_buf: [64]u32 = undefined;
    var n_calls: usize = 0;

    for (insts, 0..) |inst, i| {
        const idx: u32 = @intCast(i);
        if (inst.def()) |d| {
            info[d.int()].def_idx = @intCast(i);
        }
        switch (inst) {
            .allocate => {},
            .address_of => |x| {
                const s = &info[x.source.int()];
                s.last_use = idx;
                s.use_count +|= 1;
                s.addr_taken = true;
            },
            .load => |x| switch (x.pointer) {
                .virtual => |v| {
                    const s = &info[v.int()];
                    s.last_use = idx;
                    s.use_count +|= 1;
                    s.needs_extend = true;
                },
                else => {},
            },
            .store => |x| {
                switch (x.pointer) {
                    .virtual => |v| {
                        const s = &info[v.int()];
                        s.last_use = idx;
                        s.use_count +|= 1;
                        s.needs_extend = true;
                    },
                    else => {},
                }
                switch (x.source) {
                    .virtual => |v| {
                        const s = &info[v.int()];
                        s.last_use = idx;
                        s.use_count +|= 1;
                        if (x.type.size > vreg_types[v.int()].size)
                            s.needs_extend = true;
                    },
                    else => {},
                }
            },
            .load_effective_address => |x| switch (x.base) {
                .virtual => |v| {
                    const s = &info[v.int()];
                    s.last_use = idx;
                    s.use_count +|= 1;
                    s.needs_extend = true;
                },
                else => {},
            },
            .call => |c| {
                if (n_calls < call_indices_buf.len) {
                    call_indices_buf[n_calls] = idx;
                }
                n_calls += 1;
                switch (c.callee) {
                    .virtual => |v| {
                        const s = &info[v.int()];
                        s.last_use = idx;
                        s.use_count +|= 1;
                        s.needs_extend = true;
                    },
                    else => {},
                }
                if (c.structure_return_dest) |d| switch (d) {
                    .virtual => |v| {
                        const s = &info[v.int()];
                        s.last_use = idx;
                        s.use_count +|= 1;
                        s.needs_extend = true;
                    },
                    else => {},
                };
                for (c.arguments) |a| switch (a.ref) {
                    .virtual => |v| {
                        const s = &info[v.int()];
                        s.last_use = idx;
                        s.use_count +|= 1;
                        s.needs_extend = true;
                    },
                    else => {},
                };
            },
        }
    }

    const finish_idx: u32 = @intCast(insts.len);
    for (extra) |v| {
        const s = &info[v.int()];
        s.last_use = finish_idx;
        s.use_count +|= 1;
        s.needs_extend = true;
    }

    if (n_calls > 0) {
        if (n_calls <= call_indices_buf.len) {
            const calls = call_indices_buf[0..n_calls];
            for (info) |*s| {
                if (s.last_use == no_use) continue;
                for (calls) |ci| {
                    if (@as(i64, s.def_idx) < @as(i64, ci) and ci < s.last_use) {
                        s.crosses_call = true;
                        break;
                    }
                }
            }
        } else {
            for (info) |*s| {
                if (s.last_use == no_use) continue;
                for (insts, 0..) |inst, i| {
                    if (inst != .call) continue;
                    const ci: u32 = @intCast(i);
                    if (@as(i64, s.def_idx) < @as(i64, ci) and ci < s.last_use) {
                        s.crosses_call = true;
                        break;
                    }
                }
            }
        }
    }

    return info;
}

pub fn lastUse(
    allocator: std.mem.Allocator,
    insts: []const Inst,
    n_vregs: usize,
    extra: []const VReg,
) ![]u32 {
    const last = try allocator.alloc(u32, n_vregs);
    @memset(last, no_use);
    var buf: [36]VReg = undefined;
    for (insts, 0..) |inst, i| {
        const amt = uses(buf[0..], inst);
        for (buf[0..amt]) |v|
            last[v.int()] = @intCast(i);
    }
    const finish_idx: u32 = @intCast(insts.len);
    for (extra) |v|
        last[v.int()] = finish_idx;
    return last;
}

test "lastUse unused param is no_use" {
    // v0 unused, v1 used as callee of inst 0.
    const insts = [_]Inst{.{
        .call = .stage(null, .vreg(@fromBackingInt(1)), &.{}, .void, null),
    }};
    const last = try lastUse(std.testing.allocator, &insts, 2, &.{});
    defer std.testing.allocator.free(last);
    try std.testing.expectEqual(no_use, last[0]);
    try std.testing.expectEqual(@as(u32, 0), last[1]);
}

test "lastUse live across call" {
    const args = [_]Arg{.{ .ref = .vreg(@fromBackingInt(0)), .type = .int64 }};
    const insts = [_]Inst{
        .{
            .call = .stage(@fromBackingInt(1), .imm(@ptrFromInt(1)), &args, .int64, null),
        },
        .{
            .call = .stage(@fromBackingInt(2), .imm(@ptrFromInt(1)), &args, .int64, null),
        },
    };
    const last = try lastUse(std.testing.allocator, &insts, 3, &.{@fromBackingInt(2)});
    defer std.testing.allocator.free(last);
    try std.testing.expectEqual(@as(u32, 1), last[0]); // used at second call
    try std.testing.expectEqual(no_use, last[1]); // dst of first, never consumed
    try std.testing.expectEqual(@as(u32, 2), last[2]); // returned at finish
}
