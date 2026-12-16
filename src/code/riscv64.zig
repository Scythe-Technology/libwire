const std = @import("std");
const builtin = @import("builtin");

const common = @import("../common.zig");
const rv = @import("../asm/riscv64.zig");
const mem = @import("../mem.zig");

pub const ir = @import("ir.zig");

const code_body = @import("body.zig");

pub const Value = ir.Value;

pub const AssemblyBuilder = rv.AssemblyBuilder;
const EmitError = error{ OutOfMemory, NotIntegerRegister, NotFloatRegister, OffsetOutOfRange, ImmediateTooWide, BadScratch };
const Register = AssemblyBuilder.Register;

const gp_regs = rv.ArgumentRegistery;
const fp_regs = rv.FloatingPointRegistery;

// User values live only in a0–a7 and fa0–fa7. t0/t1 may hold a value and must
// be spilled before reuse. t2 builds an out-of-range address, t6 is the
// indirect callee, ft0 is the FP scratch: none of those three is a binding.
const fp_reg = Register.s0;
const tmp_ptr = Register.t0;
const tmp = Register.t1;
const callee_reg = Register.t6;
const addr_tmp = Register.t2;
const fp_tmp = Register.ft0;

/// Where an outgoing or incoming argument sits. `spilled` in `classify` is
/// separate: an HFA that misses `fa` and fits in `a` is `fp_in_gp`, not a spill.
const Place = union(enum) {
    gp: struct { base: usize, n: usize },
    fp: struct { base: usize, n: usize },
    /// One GPR per HFA field (`fmv.x` / `lw`/`ld` of the bits). Not a stack spill,
    /// so later arguments may still use leftover `fa` or `a` registers.
    fp_in_gp: struct { base: usize, n: usize },
    /// Integer aggregate that filled the remaining GPRs and continued on the stack.
    /// Only legal before the first spill. The stack tail is `stack_words` slots.
    split: struct { gp_base: usize, gp_n: usize, stack: usize, stack_words: usize },
    /// One FP real and one integer real, each in its own register. Field order
    /// lives on the type (`fpccMixed`). Missing either register falls back to
    /// the integer memory image and does not by itself set `spilled`.
    mixed: struct { gp: usize, fp: usize },
    stack: usize,
};

fn intWords(size: usize) usize {
    if (size == 0) return 1;
    return (size + 7) / 8;
}

fn wordBytes(ty: common.Type, word: usize) usize {
    if (ty.size == 0) return 8;
    const start = word * 8;
    if (start >= ty.size) return 0;
    return @min(8, ty.size - start);
}

/// `.mem` or larger than 16 bytes is one pointer. Same predicate for arguments
/// and results: the hidden result pointer is `a0` and shifts later GPRs.
pub fn needsByPointer(ty: common.Type) bool {
    return ty.class == .mem or ty.size > 16;
}

pub fn isMemoryClass(ty: common.Type) bool {
    return needsByPointer(ty);
}

pub fn isStructureReturn(ty: common.Type) bool {
    if (ty.size == 0) return false;
    return needsByPointer(ty);
}

/// No return address and no red zone. At entry, stack arguments are at [sp].
/// After the prologue, `s0` is that entry SP, so the same slots are [s0 + off].
pub fn incomingStackBase() comptime_int {
    return 0;
}

fn stackBytes(ty: common.Type) usize {
    if (needsByPointer(ty)) return 8;
    return intWords(ty.size) * 8;
}

/// `{f32,f32}` is one 8-byte chunk if you ask `eightbyte`, and two FP registers
/// here. Only call this for `.sse` (a non-sse value with offsets reports the
/// field count, which is not an HFA width).
fn hfaCount(ty: common.Type) usize {
    return rv.hfaFieldCount(ty);
}

fn fieldSize(ty: common.Type, field_index: usize) usize {
    if (ty.field_sizes) |sizes| {
        if (field_index < sizes.len) return sizes[field_index];
    }
    const n = hfaCount(ty);
    if (n == 0) return @max(ty.size, 1);
    const sz = ty.size / n;
    return if (sz == 0) 1 else sz;
}

/// LP64D float+int pair. `class` stays `.int`. The eightbyte slots are the
/// two member classes, and `field_sizes` is the real width (the gap in
/// `{i32,f64}` is padding, not part of the int).
const FpccMixed = struct {
    float_index: usize,
    int_index: usize,
    float_size: usize,
    int_size: usize,
};

fn fpccMixed(ty: common.Type) ?FpccMixed {
    if (ty.class != .int or needsByPointer(ty)) return null;
    const sizes = ty.field_sizes orelse return null;
    if (sizes.len != 2) return null;
    const float_index: usize = switch (ty.eightbytes.low) {
        .sse => if (ty.eightbytes.high == .int) 0 else return null,
        .int => if (ty.eightbytes.high == .sse) 1 else return null,
        else => return null,
    };
    const int_index = 1 - float_index;
    return .{
        .float_index = float_index,
        .int_index = int_index,
        .float_size = sizes[float_index],
        .int_size = sizes[int_index],
    };
}

fn fieldOff(ty: common.Type, field_index: usize) i32 {
    const n = hfaCount(ty);
    const elem: usize = if (n == 0) 0 else ty.size / n;
    return @intCast(rv.hfaFieldOffset(ty, field_index, elem));
}

/// A value that cannot stay in one register. Two f32 fields are 8 bytes and
/// still need a home: each field has its own register. `{f32,i32}` is also
/// 8 bytes and still two registers, so it is an object too.
pub fn isObject(ty: common.Type) bool {
    if (ty.class == .mem or ty.size > 8) return true;
    if (fpccMixed(ty) != null) return true;
    if (ty.class == .sse) return hfaCount(ty) > 1;
    return false;
}

fn fitsI12(imm: i64) bool {
    return imm >= -2048 and imm <= 2047;
}

/// LP64D. `sret` consumes `a0`. An HFA is never split across `fa`, `a`, and
/// memory. FP-to-GP overflow is not a spill. A float+int pair takes one `fa`
/// and one `a` when both are free; if either is missing, the pair uses the
/// integer memory image and that miss does not set `spilled`. A free `fa`
/// is still used after a spill. Integer arguments, and FP values that do
/// not fit in `fa`, do not backfill once any part has landed on the stack.
pub fn classify(args: []const common.Type, sret: bool) [32]Place {
    var places: [32]Place = undefined;
    std.debug.assert(args.len <= places.len);

    var gp: usize = if (sret) 1 else 0;
    var fp: usize = 0;
    var stack: usize = 0;
    var spilled = false;

    for (args, 0..) |arg, i| {
        if (needsByPointer(arg)) {
            if (!spilled and gp < gp_regs.len) {
                places[i] = .{ .gp = .{ .base = gp, .n = 1 } };
                gp += 1;
            } else {
                places[i] = .{ .stack = stack };
                stack += 8;
                spilled = true;
            }
            continue;
        }
        if (arg.class == .sse) {
            const n = hfaCount(arg);
            // A free `fa` is used even after an earlier argument spilled.
            // psABI: FP registers are chosen whether or not the integer
            // registers are exhausted. The `!spilled` gate stays on the
            // GPR fallback below, so there is still no integer backfill.
            if (fp + n <= fp_regs.len) {
                places[i] = .{ .fp = .{ .base = fp, .n = n } };
                fp += n;
            } else if (!spilled and gp + n <= gp_regs.len) {
                places[i] = .{ .fp_in_gp = .{ .base = gp, .n = n } };
                gp += n;
            } else {
                places[i] = .{ .stack = stack };
                stack += stackBytes(arg);
                spilled = true;
            }
            continue;
        }
        // Both files must be free. A miss is not a spill: the integer path
        // below may still place the memory image in GPRs.
        if (!spilled and fpccMixed(arg) != null and fp < fp_regs.len and gp < gp_regs.len) {
            places[i] = .{ .mixed = .{ .gp = gp, .fp = fp } };
            gp += 1;
            fp += 1;
            continue;
        }
        const words = intWords(arg.size);
        if (!spilled and gp + words <= gp_regs.len) {
            places[i] = .{ .gp = .{ .base = gp, .n = words } };
            gp += words;
        } else if (!spilled and gp < gp_regs.len) {
            const gp_n = gp_regs.len - gp;
            const stack_words = words - gp_n;
            places[i] = .{ .split = .{
                .gp_base = gp,
                .gp_n = gp_n,
                .stack = stack,
                .stack_words = stack_words,
            } };
            stack += stack_words * 8;
            gp = gp_regs.len;
            spilled = true;
        } else {
            places[i] = .{ .stack = stack };
            stack += stackBytes(arg);
            spilled = true;
        }
    }
    return places;
}

pub fn outgoingBytes(args: []const common.Type, places: []const Place, sret: bool) u32 {
    _ = sret;
    var stack_end: usize = 0;
    for (args, 0..) |arg, i| {
        switch (places[i]) {
            .stack => |off| stack_end = @max(stack_end, off + stackBytes(arg)),
            .split => |s| stack_end = @max(stack_end, s.stack + s.stack_words * 8),
            .gp, .fp, .fp_in_gp, .mixed => {},
        }
    }
    return @intCast(std.mem.Alignment.@"16".forward(stack_end));
}

pub const Code = code_body.Code(@This());

const callee_saved_regs = [_]Register{ .s1, .s2, .s3, .s4, .s5, .s6 };
const alloc_gp_regs = [_]Register{ .t1, .t0, .t3, .t4, .t5, .a7, .a6, .a5, .a4, .a3, .a2, .a1, .a0 };
const alloc_fp_regs = [_]Register{
    .ft1, .ft2, .ft3, .ft4, .ft5, .ft6, .ft7,
    .fa7, .fa6, .fa5, .fa4, .fa3, .fa2, .fa1,
    .fa0,
};

fn regBit(reg: Register) u32 {
    return @as(u32, 1) << reg.toInt();
}

fn calleeSavedIndex(reg: Register) ?usize {
    for (callee_saved_regs, 0..) |cs, i| {
        if (cs == reg) return i;
    }
    return null;
}

fn isCalleeSaved(reg: Register) bool {
    return calleeSavedIndex(reg) != null;
}

fn sameReturnAbi(a: common.Type, b: common.Type) bool {
    if (a.size != b.size or a.class != b.class) return false;
    if (a.size <= 2 and a.class == .int and a.signed != b.signed) return false;
    if (fpccMixed(a) != null or fpccMixed(b) != null) {
        const ma = fpccMixed(a) orelse return false;
        const mb = fpccMixed(b) orelse return false;
        return ma.float_index == mb.float_index and ma.float_size == mb.float_size and ma.int_size == mb.int_size;
    }
    if (a.class == .sse) return hfaCount(a) == hfaCount(b);
    return true;
}

fn extendImmBits(bits: u64, ty: common.Type) u64 {
    if (ty.class != .int) return bits;
    return switch (ty.size) {
        1 => if (ty.signed)
            @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(bits))))))
        else
            bits & 0xFF,
        2 => if (ty.signed)
            @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(bits))))))
        else
            bits & 0xFFFF,
        4 => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(bits)))))),
        else => bits,
    };
}

const Where = union(enum) {
    none,
    gp: Register,
    fp: Register,
    stack: i32,
    frame_addr: i32,
};

pub const Slot = struct {
    where: Where = .none,
    home: ?i32 = null,
    type: common.Type,
    is_object: bool = false,
    pref_gp: ?Register = null,
    pref_fp: ?Register = null,
};

pub const Lower = struct {
    assembler: *AssemblyBuilder,
    slots: []Slot,
    info: []const ir.VRegInfo,
    inst_count: u32 = 0,
    return_type: common.Type = .void,
    ret_value: ?Value = null,
    sret_vreg: ?ir.VReg = null,
    instruction_idx: u32 = 0,
    /// Bytes below `s0`. Starts at -16 so the first home does not cover the
    /// saved `ra`/`s0` pair at [s0-16, s0).
    local_offset: i32 = -16,
    callee_saved_mask: u8 = 0,
    cross_call_gp_count: u16 = 0,
    has_incoming_stack: bool = false,
    has_called: bool = false,
    tail_called: bool = false,
    marshaled_gp: u32 = 0,
    marshaled_fp: u32 = 0,

    fn liveAfter(self: Lower, v: ir.VReg) bool {
        const last = self.info[v.int()].last_use;
        return last > self.instruction_idx and last != ir.no_use;
    }

    fn liveHere(self: Lower, v: ir.VReg) bool {
        const last = self.info[v.int()].last_use;
        return last >= self.instruction_idx and last != ir.no_use;
    }

    fn used(self: Lower, v: ir.VReg) bool {
        return self.info[v.int()].last_use != ir.no_use;
    }

    fn wantsCalleeSaved(self: Lower, v: ir.VReg) bool {
        const vi = self.info[v.int()];
        const s = self.slots[v.int()];
        if (!(vi.crosses_call and !vi.addr_taken and !s.is_object and s.type.class != .sse))
            return false;
        return vi.use_count >= 2 or self.cross_call_gp_count == 1;
    }

    pub fn analyzePreferences(self: *Lower, insts: []const ir.Inst) void {
        var cross_gp: u16 = 0;
        for (self.info, self.slots) |vi, s| {
            if (vi.crosses_call and !vi.addr_taken and !s.is_object and s.type.class != .sse)
                cross_gp += 1;
        }
        self.cross_call_gp_count = cross_gp;
        for (insts) |inst| {
            switch (inst) {
                .call => |c| {
                    switch (c.callee) {
                        .virtual => |v| {
                            if (!self.info[v.int()].crosses_call and self.slots[v.int()].pref_gp == null)
                                self.slots[v.int()].pref_gp = callee_reg;
                        },
                        else => {},
                    }
                    var arg_types: [32]common.Type = undefined;
                    for (c.arguments, 0..) |arg, i| arg_types[i] = arg.type;
                    const sret = c.structure_return_dest != null and isStructureReturn(c.return_type);
                    const places = classify(arg_types[0..c.arguments.len], sret);
                    if (sret) switch (c.structure_return_dest.?) {
                        .virtual => |v| {
                            if (!self.info[v.int()].crosses_call and self.slots[v.int()].pref_gp == null)
                                self.slots[v.int()].pref_gp = .a0;
                        },
                        else => {},
                    };
                    for (c.arguments, 0..) |arg, i| {
                        const v = switch (arg.ref) {
                            .virtual => |vr| vr,
                            else => continue,
                        };
                        if (self.info[v.int()].crosses_call or self.slots[v.int()].is_object) continue;
                        switch (places[i]) {
                            .gp => |g| {
                                if (g.n == 1 and self.slots[v.int()].pref_gp == null)
                                    self.slots[v.int()].pref_gp = gp_regs[g.base];
                            },
                            .fp => |f| {
                                if (f.n == 1 and self.slots[v.int()].pref_fp == null)
                                    self.slots[v.int()].pref_fp = fp_regs[f.base];
                            },
                            .fp_in_gp, .mixed, .split, .stack => {},
                        }
                    }
                },
                else => {},
            }
        }
        if (self.ret_value) |r| {
            if (r.location == .virtual) {
                const v = r.location.virtual;
                if (!self.info[v.int()].crosses_call and !self.slots[v.int()].is_object and !isStructureReturn(self.return_type)) {
                    if (r.type.class == .sse) {
                        if (self.slots[v.int()].pref_fp == null)
                            self.slots[v.int()].pref_fp = .fa0;
                    } else {
                        if (self.slots[v.int()].pref_gp == null)
                            self.slots[v.int()].pref_gp = .a0;
                    }
                }
            }
        }
    }

    fn allocHome(self: *Lower, ty: common.Type) i32 {
        const size: usize = if (ty.size == 0) 8 else @max(ty.size, 8);
        const alignment = ty.alignment.max(.@"8");
        var next = @as(usize, @intCast(-self.local_offset)) + size;
        next = alignment.forward(next);
        self.local_offset = -@as(i32, @intCast(next));
        return self.local_offset;
    }

    fn ensureHome(self: *Lower, v: ir.VReg) i32 {
        if (self.slots[v.int()].home) |h| return h;
        const h = self.allocHome(self.slots[v.int()].type);
        self.slots[v.int()].home = h;
        return h;
    }

    fn occupantGp(self: *const Lower, reg: Register) ?ir.VReg {
        for (self.slots, 0..) |s, i| {
            switch (s.where) {
                .gp => |r| if (r == reg) return .fromInt(@intCast(i)),
                else => {},
            }
        }
        return null;
    }

    fn occupantFp(self: *const Lower, reg: Register) ?ir.VReg {
        for (self.slots, 0..) |s, i| {
            switch (s.where) {
                .fp => |r| if (r == reg) return .fromInt(@intCast(i)),
                else => {},
            }
        }
        return null;
    }

    fn clearIfReg(self: *Lower, v: ir.VReg) void {
        switch (self.slots[v.int()].where) {
            .gp, .fp => self.slots[v.int()].where = .none,
            else => {},
        }
    }

    fn allocCalleeSaved(self: *Lower) ?Register {
        for (callee_saved_regs, 0..) |r, idx| {
            if (self.occupantGp(r)) |occ| {
                if (self.liveHere(occ)) continue;
                self.slots[occ.int()].where = .none;
            }
            self.callee_saved_mask |= @as(u8, 1) << @intCast(idx);
            return r;
        }
        return null;
    }

    fn findFreeGp(self: *Lower, avoid1: ?Register, avoid2: ?Register, dead_src: ?ir.VReg) ?Register {
        for (alloc_gp_regs) |r| {
            if (avoid1 != null and r == avoid1.?) continue;
            if (avoid2 != null and r == avoid2.?) continue;
            if ((self.marshaled_gp & regBit(r)) != 0) continue;
            if (self.occupantGp(r)) |occ| {
                if (dead_src != null and occ == dead_src.?) return r;
                if (self.liveHere(occ)) continue;
                self.slots[occ.int()].where = .none;
            }
            return r;
        }
        return null;
    }

    fn findFreeFp(self: *Lower, avoid: ?Register) ?Register {
        for (alloc_fp_regs) |r| {
            if (avoid != null and r == avoid.?) continue;
            if ((self.marshaled_fp & regBit(r)) != 0) continue;
            if (self.occupantFp(r)) |occ| {
                if (self.liveHere(occ)) continue;
                self.slots[occ.int()].where = .none;
            }
            return r;
        }
        return null;
    }

    fn allocGp(self: *Lower, pref: ?Register, avoid: ?Register, dead_src: ?ir.VReg, protect: ?Register) !Register {
        if (pref) |p| {
            if (avoid == null or p != avoid.?) {
                if (self.occupantGp(p)) |occ| {
                    if ((dead_src != null and occ == dead_src.?) or !self.liveHere(occ)) {
                        if (!(dead_src != null and occ == dead_src.?))
                            self.slots[occ.int()].where = .none;
                        return p;
                    }
                    if (self.wantsCalleeSaved(occ)) {
                        if (self.allocCalleeSaved()) |cs| {
                            try self.gpCopy(cs, p);
                            self.bindGp(occ, cs);
                            return p;
                        }
                    }
                    if (self.slots[occ.int()].pref_gp) |op| {
                        if (op != p and (protect == null or op != protect.?)) {
                            const free = if (self.occupantGp(op)) |o2| !self.liveHere(o2) else true;
                            if (free) {
                                if (self.occupantGp(op)) |o2| self.slots[o2.int()].where = .none;
                                try self.gpCopy(op, p);
                                self.bindGp(occ, op);
                                return p;
                            }
                        }
                    }
                    if (self.findFreeGp(p, protect, null)) |bounce| {
                        try self.gpCopy(bounce, p);
                        self.bindGp(occ, bounce);
                        return p;
                    }
                } else {
                    return p;
                }
            }
        }
        if (self.findFreeGp(avoid, null, dead_src)) |r| return r;
        const fallback: Register = if (avoid != null and avoid.? == tmp) tmp_ptr else tmp;
        try self.takeGp(fallback);
        return fallback;
    }

    fn allocFp(self: *Lower, pref: ?Register) !Register {
        if (pref) |p| {
            if (self.occupantFp(p)) |occ| {
                if (!self.liveHere(occ)) {
                    self.slots[occ.int()].where = .none;
                    return p;
                }
                if (self.findFreeFp(p)) |bounce| {
                    if (self.slots[occ.int()].type.size <= 4)
                        try self.assembler.fmv_s(bounce, p)
                    else
                        try self.assembler.fmv_d(bounce, p);
                    self.bindFp(occ, bounce);
                    return p;
                }
            } else {
                return p;
            }
        }
        if (self.findFreeFp(null)) |r| return r;
        try self.takeFp(.fa0);
        return .fa0;
    }

    fn takeGp(self: *Lower, reg: Register) !void {
        if (self.occupantGp(reg)) |v| {
            if (self.liveHere(v))
                try self.spill(v)
            else
                self.slots[v.int()].where = .none;
        }
    }

    fn takeFp(self: *Lower, reg: Register) !void {
        if (self.occupantFp(reg)) |v| {
            if (self.liveHere(v))
                try self.spill(v)
            else
                self.slots[v.int()].where = .none;
        }
    }

    fn bindGp(self: *Lower, v: ir.VReg, reg: Register) void {
        if (self.occupantGp(reg)) |old| {
            if (old != v) self.slots[old.int()].where = .none;
        }
        self.slots[v.int()].where = .{ .gp = reg };
    }

    fn bindFp(self: *Lower, v: ir.VReg, reg: Register) void {
        if (self.occupantFp(reg)) |old| {
            if (old != v) self.slots[old.int()].where = .none;
        }
        self.slots[v.int()].where = .{ .fp = reg };
    }

    fn gpCopy(self: *Lower, dest: Register, src: Register) !void {
        if (dest == src) return;
        try self.assembler.mv(dest, src);
    }

    fn spill(self: *Lower, v: ir.VReg) EmitError!void {
        const home = self.ensureHome(v);
        const ty = self.slots[v.int()].type;
        switch (self.slots[v.int()].where) {
            .gp => |r| {
                if (ty.class == .sse and !needsByPointer(ty)) {
                    if (ty.size <= 4)
                        try self.assembler.fmv_w_x(fp_tmp, r)
                    else
                        try self.assembler.fmv_d_x(fp_tmp, r);
                    try self.storeFp(fp_reg, home, fp_tmp, @max(ty.size, 1));
                } else {
                    try self.storeRegBytes(fp_reg, home, r, @max(@min(ty.size, 8), 1));
                }
            },
            .fp => |r| try self.storeFp(fp_reg, home, r, @max(ty.size, 1)),
            .frame_addr => |d| {
                try self.takeGp(tmp);
                try self.assembler.addImm(tmp, fp_reg, d, addr_tmp);
                try self.storeSized(fp_reg, home, tmp, 8);
            },
            .stack, .none => {},
        }
        self.slots[v.int()].where = .{ .stack = home };
    }

    fn spillLiveAcrossCall(self: *Lower) !void {
        for (self.slots, 0..) |s, i| {
            const v: ir.VReg = .fromInt(@intCast(i));
            if (!self.liveAfter(v)) continue;
            switch (s.where) {
                .gp => |r| {
                    if (isCalleeSaved(r)) continue;
                    if (self.wantsCalleeSaved(v)) {
                        if (self.allocCalleeSaved()) |cs| {
                            try self.gpCopy(cs, r);
                            self.bindGp(v, cs);
                            continue;
                        }
                    }
                    try self.spill(v);
                },
                .fp => try self.spill(v),
                else => {},
            }
        }
    }

    /// Map-only. Physical `a0`/`fa0` still hold the call result until
    /// `bindCallResult` reads them.
    fn clobberCallerSaved(self: *Lower) void {
        for (self.slots) |*s| {
            switch (s.where) {
                .gp => |r| if (!isCalleeSaved(r)) {
                    s.where = if (s.home) |h| .{ .stack = h } else .none;
                },
                .fp => s.where = if (s.home) |h| .{ .stack = h } else .none,
                else => {},
            }
        }
    }

    pub fn bindIncoming(
        self: *Lower,
        param_types: []const common.Type,
        param_values: []const Value,
        sret_vreg: ?ir.VReg,
        sret: bool,
    ) !void {
        const places = classify(param_types, sret);
        if (sret_vreg) |v| self.bindGp(v, .a0);

        for (param_types, 0..) |ty, i| {
            const v = param_values[i].location.virtual;
            if (!self.used(v)) continue;
            const by_ptr = needsByPointer(ty);
            switch (places[i]) {
                .gp => |g| {
                    if (by_ptr or (!self.slots[v.int()].is_object and g.n == 1)) {
                        self.bindGp(v, gp_regs[g.base]);
                        if (by_ptr) self.slots[v.int()].is_object = false;
                    } else {
                        try self.parkGpWords(v, ty, g.base, g.n);
                    }
                },
                .fp => |f| {
                    if (!self.slots[v.int()].is_object and f.n == 1) {
                        self.bindFp(v, fp_regs[f.base]);
                    } else {
                        try self.parkFp(v, ty, f.base, f.n);
                    }
                },
                .fp_in_gp => |f| {
                    if (f.n == 1) {
                        self.bindGp(v, gp_regs[f.base]);
                    } else {
                        try self.parkFpBits(v, ty, f.base, f.n);
                    }
                },
                .mixed => |m| try self.parkMixed(v, ty, m),
                .split => |s| try self.parkSplit(v, ty, s),
                .stack => |off| {
                    self.has_incoming_stack = true;
                    const disp: i32 = @intCast(incomingStackBase() + off);
                    self.slots[v.int()].home = disp;
                    self.slots[v.int()].where = .{ .stack = disp };
                    if (by_ptr) self.slots[v.int()].is_object = false;
                },
            }
        }
    }

    fn parkGpWords(self: *Lower, v: ir.VReg, ty: common.Type, base: usize, n: usize) !void {
        const home = self.ensureHome(v);
        self.slots[v.int()].is_object = true;
        for (0..n) |w| {
            const disp = home + @as(i32, @intCast(w * 8));
            try self.storeRegBytes(fp_reg, disp, gp_regs[base + w], wordBytes(ty, w));
        }
        self.slots[v.int()].where = .{ .stack = home };
    }

    fn parkFp(self: *Lower, v: ir.VReg, ty: common.Type, base: usize, n: usize) !void {
        const home = self.ensureHome(v);
        self.slots[v.int()].is_object = true;
        for (0..n) |w| {
            try self.storeFp(fp_reg, home + fieldOff(ty, w), fp_regs[base + w], fieldSize(ty, w));
        }
        self.slots[v.int()].where = .{ .stack = home };
    }

    fn parkFpBits(self: *Lower, v: ir.VReg, ty: common.Type, base: usize, n: usize) !void {
        const home = self.ensureHome(v);
        self.slots[v.int()].is_object = true;
        for (0..n) |w| {
            const sz = fieldSize(ty, w);
            if (sz <= 4)
                try self.assembler.fmv_w_x(fp_tmp, gp_regs[base + w])
            else
                try self.assembler.fmv_d_x(fp_tmp, gp_regs[base + w]);
            try self.storeFp(fp_reg, home + fieldOff(ty, w), fp_tmp, sz);
        }
        self.slots[v.int()].where = .{ .stack = home };
    }

    fn parkMixed(self: *Lower, v: ir.VReg, ty: common.Type, m: @FieldType(Place, "mixed")) !void {
        const info = fpccMixed(ty).?;
        const home = self.ensureHome(v);
        self.slots[v.int()].is_object = true;
        try self.storeFp(fp_reg, home + fieldOff(ty, info.float_index), fp_regs[m.fp], info.float_size);
        try self.storeRegBytes(fp_reg, home + fieldOff(ty, info.int_index), gp_regs[m.gp], info.int_size);
        self.slots[v.int()].where = .{ .stack = home };
    }

    fn parkSplit(self: *Lower, v: ir.VReg, ty: common.Type, s: @FieldType(Place, "split")) !void {
        const home = self.ensureHome(v);
        self.slots[v.int()].is_object = true;
        for (0..s.gp_n) |w| {
            const disp = home + @as(i32, @intCast(w * 8));
            try self.storeRegBytes(fp_reg, disp, gp_regs[s.gp_base + w], wordBytes(ty, w));
        }
        for (0..s.stack_words) |w| {
            const word = s.gp_n + w;
            const chunk = wordBytes(ty, word);
            const src: i32 = @intCast(incomingStackBase() + s.stack + w * 8);
            const dst = home + @as(i32, @intCast(word * 8));
            try self.copyMem(fp_reg, src, fp_reg, dst, chunk);
        }
        self.slots[v.int()].where = .{ .stack = home };
    }

    const MemLoc = struct { base: Register, disp: i32 };

    fn resolvePtr(self: *Lower, ref: ir.Ref, off: i32) !MemLoc {
        switch (ref) {
            .virtual => |v| switch (self.slots[v.int()].where) {
                .frame_addr => |d| return .{ .base = fp_reg, .disp = d + off },
                .gp => |r| return .{ .base = r, .disp = off },
                else => {
                    try self.takeGp(tmp_ptr);
                    try self.loadVregToGp(tmp_ptr, v, 0);
                    return .{ .base = tmp_ptr, .disp = off };
                },
            },
            .immediate => |b| {
                try self.takeGp(tmp_ptr);
                try self.assembler.li(tmp_ptr, b);
                return .{ .base = tmp_ptr, .disp = off };
            },
            .pointer => |p| {
                try self.takeGp(tmp_ptr);
                try self.assembler.li(tmp_ptr, @intCast(@intFromPtr(p)));
                return .{ .base = tmp_ptr, .disp = off };
            },
        }
    }

    pub fn emitInst(self: *Lower, inst: ir.Inst) !void {
        switch (inst) {
            .allocate => |i| {
                const home = self.ensureHome(i.destination);
                self.slots[i.destination.int()].is_object = true;
                self.slots[i.destination.int()].where = .{ .stack = home };
            },
            .address_of => |i| {
                const disp = try self.ensureInMemory(i.source);
                self.slots[i.destination.int()].where = .{ .frame_addr = disp };
            },
            .load => |i| try self.emitLoad(i.destination, i.pointer, i.offset, i.type),
            .store => |i| {
                const loc = try self.resolvePtr(i.pointer, i.offset);
                const needs_tmp = switch (i.source) {
                    .virtual => |v| switch (self.slots[v.int()].where) {
                        .gp, .fp => false,
                        else => true,
                    },
                    .immediate, .pointer => true,
                };
                const base = if (needs_tmp and loc.base == tmp) blk: {
                    try self.takeGp(tmp_ptr);
                    try self.gpCopy(tmp_ptr, tmp);
                    break :blk tmp_ptr;
                } else loc.base;
                try self.copyRefToMem(i.source, i.type, base, loc.disp);
            },
            .load_effective_address => |i| {
                if (i.base == .virtual) {
                    const bv = i.base.virtual;
                    if (self.slots[bv.int()].where == .frame_addr) {
                        const d = self.slots[bv.int()].where.frame_addr;
                        self.slots[i.destination.int()].where = .{ .frame_addr = d + i.offset };
                        return;
                    }
                }
                const dead_base: ?ir.VReg = switch (i.base) {
                    .virtual => |v| if (!self.liveAfter(v)) v else null,
                    else => null,
                };
                const loc = try self.resolvePtr(i.base, i.offset);
                const reg = if (self.wantsCalleeSaved(i.destination))
                    self.allocCalleeSaved() orelse try self.allocGp(self.slots[i.destination.int()].pref_gp, null, dead_base, loc.base)
                else
                    try self.allocGp(self.slots[i.destination.int()].pref_gp, null, dead_base, loc.base);
                try self.assembler.addImm(reg, loc.base, loc.disp, addr_tmp);
                if (dead_base) |db| self.clearIfReg(db);
                self.bindGp(i.destination, reg);
            },
            .call => |c| try self.emitCall(c),
        }
    }

    fn canTailCall(self: Lower, c: ir.Inst.Call, outgoing: u32, sret: bool) bool {
        if (self.has_called) return false;
        if (self.instruction_idx + 1 != self.inst_count) return false;
        if (c.arguments.len == 0) return false;
        if (outgoing != 0 or self.local_offset != -16 or self.callee_saved_mask != 0 or self.has_incoming_stack)
            return false;
        if (self.return_type.size == 0) {
            return c.return_type.size == 0 or sret;
        }
        if (isStructureReturn(self.return_type)) return false;
        const dst = c.destination orelse return false;
        const ret_v = self.ret_value orelse return false;
        return ret_v.location == .virtual and ret_v.location.virtual == dst and sameReturnAbi(self.return_type, c.return_type);
    }

    fn vregUsedInCallArgs(v: ir.VReg, args: []const ir.Arg, sret_dest: ?ir.Ref) bool {
        if (sret_dest) |d| switch (d) {
            .virtual => |sv| if (sv == v) return true,
            else => {},
        };
        for (args) |a| switch (a.ref) {
            .virtual => |av| if (av == v) return true,
            else => {},
        };
        return false;
    }

    fn emitCall(self: *Lower, c: ir.Inst.Call) !void {
        try self.materializeCallee(c.callee, c.arguments, c.structure_return_dest);
        try self.spillLiveAcrossCall();

        var arg_types: [32]common.Type = undefined;
        for (c.arguments, 0..) |arg, i| arg_types[i] = arg.type;
        const sret = c.structure_return_dest != null and isStructureReturn(c.return_type);
        const places = classify(arg_types[0..c.arguments.len], sret);
        const outgoing = outgoingBytes(arg_types[0..c.arguments.len], places[0..c.arguments.len], sret);

        if (outgoing > 0) try self.adjustSp(outgoing, true);

        self.marshaled_gp = 0;
        self.marshaled_fp = 0;
        defer {
            self.marshaled_gp = 0;
            self.marshaled_fp = 0;
        }

        if (sret) {
            try self.evictForDest(.{ .gp = .a0 }, c.structure_return_dest.?, c.arguments);
            try self.loadRefTo(.a0, c.structure_return_dest.?);
            self.marshaled_gp |= regBit(.a0);
        }
        for (c.arguments, 0..) |arg, i|
            try self.marshalArg(arg, places[i], c.arguments[i + 1 ..]);

        if (self.canTailCall(c, outgoing, sret)) {
            try self.assembler.jalr(.zero, callee_reg, 0);
            self.tail_called = true;
            return;
        }

        self.has_called = true;
        try self.assembler.jalr(.ra, callee_reg, 0);
        if (outgoing > 0) try self.adjustSp(outgoing, false);

        self.clobberCallerSaved();
        if (c.destination) |dst| try self.bindCallResult(dst, c.return_type);
    }

    fn materializeCallee(self: *Lower, callee: ir.Callee, args: []const ir.Arg, sret_dest: ?ir.Ref) !void {
        switch (callee) {
            .immediate => |p| {
                try self.takeGp(callee_reg);
                try self.assembler.li(callee_reg, @intCast(@intFromPtr(p)));
            },
            .virtual => |v| {
                const already = switch (self.slots[v.int()].where) {
                    .gp => |r| r == callee_reg,
                    else => false,
                };
                if (!already) try self.loadVregToGp(callee_reg, v, 0);
                if (!self.liveAfter(v) and !vregUsedInCallArgs(v, args, sret_dest)) {
                    self.clearIfReg(v);
                }
            },
        }
    }

    fn marshalArg(self: *Lower, arg: ir.Arg, place: Place, later: []const ir.Arg) !void {
        const by_ptr = needsByPointer(arg.type);
        switch (place) {
            .gp => |g| {
                if (by_ptr) {
                    try self.evictForDest(.{ .gp = gp_regs[g.base] }, arg.ref, later);
                    try self.loadArgPointer(gp_regs[g.base], arg);
                    self.marshaled_gp |= regBit(gp_regs[g.base]);
                    return;
                }
                for (0..g.n) |w| {
                    try self.evictForDest(.{ .gp = gp_regs[g.base + w] }, arg.ref, later);
                    try self.loadMemberToGp(gp_regs[g.base + w], arg, w);
                    self.marshaled_gp |= regBit(gp_regs[g.base + w]);
                }
            },
            .fp => |f| {
                for (0..f.n) |w| {
                    try self.evictForDest(.{ .fp = fp_regs[f.base + w] }, arg.ref, later);
                    try self.loadMemberToFp(fp_regs[f.base + w], arg, w);
                    self.marshaled_fp |= regBit(fp_regs[f.base + w]);
                }
            },
            .fp_in_gp => |f| {
                for (0..f.n) |w| {
                    try self.evictForDest(.{ .gp = gp_regs[f.base + w] }, arg.ref, later);
                    try self.loadFpBitsToGp(gp_regs[f.base + w], arg, w);
                    self.marshaled_gp |= regBit(gp_regs[f.base + w]);
                }
            },
            .mixed => |m| {
                const info = fpccMixed(arg.type).?;
                try self.evictForDest(.{ .fp = fp_regs[m.fp] }, arg.ref, later);
                try self.loadMemberToFp(fp_regs[m.fp], arg, info.float_index);
                self.marshaled_fp |= regBit(fp_regs[m.fp]);
                try self.evictForDest(.{ .gp = gp_regs[m.gp] }, arg.ref, later);
                try self.loadIntField(gp_regs[m.gp], arg, info.int_index);
                self.marshaled_gp |= regBit(gp_regs[m.gp]);
            },
            .split => |s| {
                for (0..s.gp_n) |w| {
                    try self.evictForDest(.{ .gp = gp_regs[s.gp_base + w] }, arg.ref, later);
                    try self.loadMemberToGp(gp_regs[s.gp_base + w], arg, w);
                    self.marshaled_gp |= regBit(gp_regs[s.gp_base + w]);
                }
                for (0..s.stack_words) |w| {
                    try self.loadMemberToGp(tmp, arg, s.gp_n + w);
                    const disp: i32 = @intCast(s.stack + w * 8);
                    try self.storeSized(.sp, disp, tmp, 8);
                }
            },
            .stack => |off| {
                const disp: i32 = @intCast(off);
                if (by_ptr) {
                    try self.loadArgPointer(tmp, arg);
                    try self.storeSized(.sp, disp, tmp, 8);
                    return;
                }
                if (arg.type.class == .sse) {
                    try self.marshalFpStack(arg, disp);
                    return;
                }
                const n = intWords(arg.type.size);
                for (0..n) |w| {
                    try self.loadMemberToGp(tmp, arg, w);
                    try self.storeSized(.sp, disp + @as(i32, @intCast(w * 8)), tmp, 8);
                }
            },
        }
    }

    fn evictForDest(self: *Lower, dest: Where, src: ir.Ref, later: []const ir.Arg) !void {
        const occ: ?ir.VReg = switch (dest) {
            .gp => |r| self.occupantGp(r),
            .fp => |r| self.occupantFp(r),
            else => null,
        };
        const v = occ orelse return;
        switch (src) {
            .virtual => |sv| if (sv == v) return,
            else => {},
        }
        var needed_later = self.liveAfter(v);
        if (!needed_later) {
            for (later) |a| switch (a.ref) {
                .virtual => |lv| if (lv == v) {
                    needed_later = true;
                    break;
                },
                else => {},
            };
        }
        if (!needed_later) {
            self.slots[v.int()].where = .none;
            return;
        }
        switch (dest) {
            .gp => |dreg| {
                if (self.findFreeGp(dreg, null, null)) |bounce| {
                    try self.gpCopy(bounce, dreg);
                    self.bindGp(v, bounce);
                } else {
                    try self.spill(v);
                }
            },
            .fp => |dreg| {
                if (self.findFreeFp(dreg)) |bounce| {
                    if (self.slots[v.int()].type.size <= 4)
                        try self.assembler.fmv_s(bounce, dreg)
                    else
                        try self.assembler.fmv_d(bounce, dreg);
                    self.bindFp(v, bounce);
                } else {
                    try self.spill(v);
                }
            },
            else => {},
        }
    }

    fn marshalFpStack(self: *Lower, arg: ir.Arg, disp: i32) !void {
        const ty = arg.type;
        if (ty.size == 4) {
            try self.loadMemberToFp(fp_tmp, arg, 0);
            try self.storeFp(.sp, disp, fp_tmp, 4);
            return;
        }
        if (!isObject(ty)) {
            try self.loadMemberToFp(fp_tmp, arg, 0);
            try self.storeFp(.sp, disp, fp_tmp, 8);
            return;
        }
        switch (arg.ref) {
            .virtual => |v| {
                const home = try self.ensureInMemory(v);
                const n = intWords(ty.size);
                for (0..n) |w| {
                    const off: i32 = @intCast(w * 8);
                    try self.loadFp(fp_tmp, fp_reg, home + off, 8);
                    try self.storeFp(.sp, disp + off, fp_tmp, 8);
                }
            },
            else => {
                const n = hfaCount(ty);
                for (0..n) |w| {
                    try self.loadMemberToFp(fp_tmp, arg, w);
                    try self.storeFp(.sp, disp + fieldOff(ty, w), fp_tmp, fieldSize(ty, w));
                }
            },
        }
    }

    fn loadArgPointer(self: *Lower, dest: Register, arg: ir.Arg) !void {
        switch (arg.ref) {
            .virtual => |v| {
                if (!needsByPointer(self.slots[v.int()].type)) {
                    try self.loadVregToGp(dest, v, 0);
                    return;
                }
                const disp = try self.ensureInMemory(v);
                try self.takeGp(dest);
                try self.assembler.addImm(dest, fp_reg, disp, addr_tmp);
            },
            else => try self.loadRefTo(dest, arg.ref),
        }
    }

    fn bindCallResult(self: *Lower, dst: ir.VReg, ty: common.Type) !void {
        if (isStructureReturn(ty) or !self.used(dst)) return;
        self.slots[dst.int()].type = ty;
        if (fpccMixed(ty) != null) {
            try self.parkMixed(dst, ty, .{ .gp = 0, .fp = 0 });
            return;
        }
        if (isObject(ty)) {
            if (ty.class == .sse)
                try self.parkFp(dst, ty, 0, hfaCount(ty))
            else
                try self.parkGpWords(dst, ty, 0, intWords(ty.size));
            return;
        }
        if (ty.class == .sse) {
            self.bindFp(dst, .fa0);
            return;
        }
        if (self.wantsCalleeSaved(dst)) {
            if (self.allocCalleeSaved()) |cs| {
                try self.gpCopy(cs, .a0);
                self.bindGp(dst, cs);
                return;
            }
        }
        self.bindGp(dst, .a0);
    }

    fn emitLoad(self: *Lower, dst: ir.VReg, ptr: ir.Ref, off: i32, ty: common.Type) !void {
        const dead_ptr: ?ir.VReg = switch (ptr) {
            .virtual => |v| if (!self.liveAfter(v)) v else null,
            else => null,
        };
        const loc = try self.resolvePtr(ptr, off);
        self.slots[dst.int()].type = ty;
        if (isObject(ty)) {
            const base = if (loc.base == tmp) blk: {
                try self.takeGp(tmp_ptr);
                try self.gpCopy(tmp_ptr, tmp);
                break :blk tmp_ptr;
            } else loc.base;
            const home = self.ensureHome(dst);
            self.slots[dst.int()].is_object = true;
            try self.copyMem(base, loc.disp, fp_reg, home, @max(ty.size, 1));
            self.slots[dst.int()].where = .{ .stack = home };
            if (dead_ptr) |dp| self.clearIfReg(dp);
        } else if (ty.class == .sse) {
            const reg = try self.allocFp(self.slots[dst.int()].pref_fp);
            try self.loadFpNoTake(reg, loc.base, loc.disp, @max(ty.size, 1));
            if (dead_ptr) |dp| self.clearIfReg(dp);
            self.bindFp(dst, reg);
        } else {
            const odd = ty.size == 3 or ty.size == 5 or ty.size == 6 or ty.size == 7;
            const avoid: ?Register = if (odd) loc.base else null;
            const reg = if (self.wantsCalleeSaved(dst))
                self.allocCalleeSaved() orelse try self.allocGp(self.slots[dst.int()].pref_gp, avoid, dead_ptr, loc.base)
            else
                try self.allocGp(self.slots[dst.int()].pref_gp, avoid, dead_ptr, loc.base);
            try self.loadIntegerWordNoTake(reg, loc.base, loc.disp, @max(ty.size, 1), scalarSigned(ty));
            if (dead_ptr) |dp| self.clearIfReg(dp);
            self.bindGp(dst, reg);
        }
    }

    pub fn emitReturn(self: *Lower, return_type: common.Type, ret: ?Value, sret_vreg: ?ir.VReg) !void {
        if (self.tail_called or return_type.size == 0) return;
        const v = ret.?;
        if (isStructureReturn(return_type)) {
            const dest = sret_vreg orelse return error.MissingReturnValue;
            try self.loadVregToGp(tmp_ptr, dest, 0);
            try self.copyRefToMem(v.location, v.type, tmp_ptr, 0);
            try self.takeGp(.a0);
            try self.gpCopy(.a0, tmp_ptr);
            return;
        }
        try self.loadValueToReturnRegs(v);
    }

    fn loadValueToReturnRegs(self: *Lower, v: Value) !void {
        const arg: ir.Arg = .{ .ref = v.location, .type = v.type };
        if (fpccMixed(v.type)) |info| {
            try self.loadMemberToFp(.fa0, arg, info.float_index);
            try self.loadIntField(.a0, arg, info.int_index);
            return;
        }
        if (v.type.class == .sse and !needsByPointer(v.type)) {
            const n = hfaCount(v.type);
            for (0..n) |w| try self.loadMemberToFp(fp_regs[w], arg, w);
            return;
        }
        const n = intWords(v.type.size);
        for (0..n) |w| try self.loadMemberToGp(gp_regs[w], arg, w);
    }

    /// `s0` becomes the entry SP. Saved `ra`/`s0` occupy [s0-16, s0). Homes
    /// are negative displacements below that.
    pub fn wrapFrame(self: *Lower) !void {
        if (self.tail_called) return;
        const a = self.assembler.allocator;
        const emitted = try self.assembler.array.toOwnedSlice(a);
        defer a.free(emitted);

        var cs_list: [callee_saved_regs.len]Register = undefined;
        var cs_count: usize = 0;
        for (callee_saved_regs, 0..) |r, idx| {
            if ((self.callee_saved_mask & (@as(u8, 1) << @intCast(idx))) != 0) {
                cs_list[cs_count] = r;
                cs_count += 1;
            }
        }
        const local_size: usize = @as(usize, @intCast(-self.local_offset)) - 16;

        // Fast path: 1 callee-saved reg, no stack locals, no incoming stack args.
        // `s0` is unused, so save `cs_list[0]` in the `0(sp)` slot instead.
        if (local_size == 0 and !self.has_incoming_stack and cs_count == 1) {
            self.assembler.array = try std.ArrayList(AssemblyBuilder.Instruction).initCapacity(a, emitted.len + 8);
            try self.assembler.addi(.sp, .sp, -16);
            try self.assembler.sd(.ra, .sp, 8);
            try self.assembler.sd(cs_list[0], .sp, 0);
            try self.assembler.appendInsnSlice(emitted);
            try self.assembler.ld(.ra, .sp, 8);
            try self.assembler.ld(cs_list[0], .sp, 0);
            try self.assembler.addi(.sp, .sp, 16);
            try self.assembler.ret();
            return;
        }

        self.assembler.array = try std.ArrayList(AssemblyBuilder.Instruction).initCapacity(a, emitted.len + cs_count * 2 + 16);
        const total_bytes = @as(usize, @intCast(-self.local_offset)) + cs_count * 8;
        const frame: i64 = @intCast(std.mem.Alignment.@"16".forward(total_bytes));
        try self.assembler.addImm(.sp, .sp, -frame, tmp_ptr);
        try self.accessFrameSlot(frame, false);
        try self.assembler.addImm(fp_reg, .sp, frame, tmp_ptr);
        var save_off: i32 = self.local_offset;
        for (cs_list[0..cs_count]) |r| {
            save_off -= 8;
            try self.storeSized(fp_reg, save_off, r, 8);
        }
        try self.assembler.appendInsnSlice(emitted);
        save_off = self.local_offset;
        for (cs_list[0..cs_count]) |r| {
            save_off -= 8;
            try self.loadSized(r, fp_reg, save_off, 8);
        }
        try self.accessFrameSlot(frame, true);
        try self.assembler.addImm(.sp, .sp, frame, tmp_ptr);
        try self.assembler.ret();
    }

    fn accessFrameSlot(self: *Lower, frame: i64, do_load: bool) !void {
        const ra_off = frame - 8;
        if (ra_off <= 2047) {
            const hi: i32 = @intCast(ra_off);
            const lo: i32 = @intCast(frame - 16);
            if (do_load) {
                try self.assembler.ld(.ra, .sp, hi);
                try self.assembler.ld(fp_reg, .sp, lo);
            } else {
                try self.assembler.sd(.ra, .sp, hi);
                try self.assembler.sd(fp_reg, .sp, lo);
            }
            return;
        }
        try self.assembler.addImm(addr_tmp, .sp, ra_off, tmp_ptr);
        if (do_load) {
            try self.assembler.ld(.ra, addr_tmp, 0);
            try self.assembler.ld(fp_reg, addr_tmp, -8);
        } else {
            try self.assembler.sd(.ra, addr_tmp, 0);
            try self.assembler.sd(fp_reg, addr_tmp, -8);
        }
    }

    fn adjustSp(self: *Lower, bytes: u32, subtract: bool) !void {
        if (bytes == 0) return;
        const imm: i64 = if (subtract) -@as(i64, bytes) else @as(i64, bytes);
        if (!fitsI12(imm)) {
            if (self.occupantGp(tmp_ptr)) |occ| {
                if (self.liveHere(occ)) {
                    if (self.findFreeGp(tmp_ptr, null, null)) |bounce| {
                        try self.gpCopy(bounce, tmp_ptr);
                        self.bindGp(occ, bounce);
                    } else {
                        try self.spill(occ);
                    }
                } else {
                    self.slots[occ.int()].where = .none;
                }
            }
        }
        try self.assembler.addImm(.sp, .sp, imm, tmp_ptr);
    }

    fn ensureInMemory(self: *Lower, v: ir.VReg) !i32 {
        switch (self.slots[v.int()].where) {
            .stack => |d| return d,
            else => {
                try self.spill(v);
                return self.slots[v.int()].home.?;
            },
        }
    }

    fn loadRefTo(self: *Lower, dest: Register, ref: ir.Ref) !void {
        switch (ref) {
            .virtual => |v| try self.loadVregToGp(dest, v, 0),
            .immediate => |b| {
                try self.takeGp(dest);
                try self.assembler.li(dest, b);
            },
            .pointer => |p| {
                try self.takeGp(dest);
                try self.assembler.li(dest, @intCast(@intFromPtr(p)));
            },
        }
    }

    fn loadVregToGp(self: *Lower, dest: Register, v: ir.VReg, word: usize) !void {
        const ty = self.slots[v.int()].type;
        const as_bits = ty.class == .sse and !needsByPointer(ty);
        const already = word == 0 and switch (self.slots[v.int()].where) {
            .gp => |r| r == dest,
            else => false,
        };
        if (!already) try self.takeGp(dest);
        switch (self.slots[v.int()].where) {
            .gp => |r| {
                std.debug.assert(word == 0);
                try self.gpCopy(dest, r);
            },
            .frame_addr => |d| {
                std.debug.assert(word == 0);
                try self.assembler.addImm(dest, fp_reg, d, addr_tmp);
            },
            .fp => |r| {
                std.debug.assert(word == 0);
                if (ty.size <= 4)
                    try self.assembler.fmv_x_w(dest, r)
                else
                    try self.assembler.fmv_x_d(dest, r);
            },
            .stack => |d| {
                if (as_bits) {
                    const sz = fieldSize(ty, word);
                    const disp = d + fieldOff(ty, word);
                    if (sz <= 4)
                        try self.loadSized(dest, fp_reg, disp, 4)
                    else
                        try self.loadSized(dest, fp_reg, disp, 8);
                } else {
                    const disp = d + @as(i32, @intCast(word * 8));
                    try self.loadIntegerWordNoTake(dest, fp_reg, disp, wordBytes(ty, word), scalarSigned(ty));
                }
            },
            .none => {
                std.debug.assert(self.used(v));
                try self.spill(v);
                try self.loadVregToGp(dest, v, word);
            },
        }
    }

    fn loadIntField(self: *Lower, dest: Register, arg: ir.Arg, field_index: usize) !void {
        const sz = fieldSize(arg.type, field_index);
        const add = fieldOff(arg.type, field_index);
        switch (arg.ref) {
            .virtual => |v| switch (self.slots[v.int()].where) {
                .stack => |d| try self.loadIntegerWord(dest, fp_reg, d + add, sz, true),
                else => unreachable,
            },
            else => unreachable,
        }
    }

    fn loadMemberToGp(self: *Lower, dest: Register, arg: ir.Arg, word: usize) !void {
        if (arg.type.class == .sse and !needsByPointer(arg.type)) {
            try self.loadFpBitsToGp(dest, arg, word);
            return;
        }
        switch (arg.ref) {
            .virtual => |v| try self.loadVregToGp(dest, v, word),
            .immediate => |bits| {
                std.debug.assert(word == 0);
                try self.takeGp(dest);
                try self.assembler.li(dest, extendImmBits(bits, arg.type));
            },
            .pointer => |p| {
                std.debug.assert(word == 0);
                try self.takeGp(dest);
                try self.assembler.li(dest, @intCast(@intFromPtr(p)));
            },
        }
    }

    fn loadFpBitsToGp(self: *Lower, dest: Register, arg: ir.Arg, word: usize) !void {
        switch (arg.ref) {
            .virtual => |v| try self.loadVregToGp(dest, v, word),
            .immediate => |bits| {
                std.debug.assert(word == 0);
                try self.takeGp(dest);
                try self.assembler.li(dest, bits);
            },
            .pointer => unreachable,
        }
    }

    fn loadMemberToFp(self: *Lower, dest: Register, arg: ir.Arg, word: usize) !void {
        const size = fieldSize(arg.type, word);
        const add = fieldOff(arg.type, word);
        switch (arg.ref) {
            .virtual => |v| switch (self.slots[v.int()].where) {
                .fp => |r| {
                    std.debug.assert(word == 0);
                    try self.fpCopy(dest, r, size);
                },
                .stack => |d| try self.loadFp(dest, fp_reg, d + add, size),
                .gp => |r| {
                    std.debug.assert(word == 0);
                    try self.takeFp(dest);
                    if (size <= 4)
                        try self.assembler.fmv_w_x(dest, r)
                    else
                        try self.assembler.fmv_d_x(dest, r);
                },
                .frame_addr => unreachable,
                .none => {
                    try self.spill(v);
                    try self.loadMemberToFp(dest, arg, word);
                },
            },
            .immediate => |bits| {
                try self.takeFp(dest);
                if (bits == 0) {
                    if (size <= 4)
                        try self.assembler.fmv_w_x(dest, .zero)
                    else
                        try self.assembler.fmv_d_x(dest, .zero);
                    return;
                }
                const scratch_gp = self.findFreeGp(null, null, null) orelse blk: {
                    try self.takeGp(tmp_ptr);
                    break :blk tmp_ptr;
                };
                try self.assembler.li(scratch_gp, bits);
                if (size <= 4)
                    try self.assembler.fmv_w_x(dest, scratch_gp)
                else
                    try self.assembler.fmv_d_x(dest, scratch_gp);
            },
            .pointer => unreachable,
        }
    }

    fn fpCopy(self: *Lower, dest: Register, src: Register, size: usize) !void {
        if (dest == src) return;
        try self.takeFp(dest);
        if (size <= 4)
            try self.assembler.fmv_s(dest, src)
        else
            try self.assembler.fmv_d(dest, src);
    }

    fn copyMem(self: *Lower, src_base: Register, src_off: i32, dst_base: Register, dst_off: i32, size: usize) !void {
        std.debug.assert(src_base != tmp and dst_base != tmp);
        try self.takeGp(tmp);
        var done: usize = 0;
        while (done < size) {
            const left = size - done;
            const chunk: usize = if (left >= 8) 8 else if (left >= 4) 4 else if (left >= 2) 2 else 1;
            const sd = src_off + @as(i32, @intCast(done));
            const dd = dst_off + @as(i32, @intCast(done));
            try self.loadSized(tmp, src_base, sd, chunk);
            try self.storeSized(dst_base, dd, tmp, chunk);
            done += chunk;
        }
    }

    fn copyRefToMem(self: *Lower, ref: ir.Ref, ty: common.Type, dst_base: Register, dst_off: i32) !void {
        switch (ref) {
            .virtual => |v| switch (self.slots[v.int()].where) {
                .stack => |d| try self.copyMem(fp_reg, d, dst_base, dst_off, @max(ty.size, 1)),
                .gp => |r| {
                    if (ty.class == .sse and !needsByPointer(ty) and ty.size <= 8) {
                        if (ty.size <= 4)
                            try self.assembler.fmv_w_x(fp_tmp, r)
                        else
                            try self.assembler.fmv_d_x(fp_tmp, r);
                        try self.storeFp(dst_base, dst_off, fp_tmp, @max(ty.size, 1));
                        return;
                    }
                    if (ty.size > 8) {
                        try self.spill(v);
                        try self.copyRefToMem(ref, ty, dst_base, dst_off);
                        return;
                    }
                    try self.storeRegBytes(dst_base, dst_off, r, @max(ty.size, 1));
                },
                .fp => |r| {
                    if (ty.size > 8) {
                        try self.spill(v);
                        try self.copyRefToMem(ref, ty, dst_base, dst_off);
                        return;
                    }
                    try self.storeFp(dst_base, dst_off, r, @max(ty.size, 1));
                },
                .frame_addr => |d| {
                    try self.takeGp(tmp);
                    try self.assembler.addImm(tmp, fp_reg, d, addr_tmp);
                    try self.storeSized(dst_base, dst_off, tmp, 8);
                },
                .none => {
                    try self.spill(v);
                    try self.copyRefToMem(ref, ty, dst_base, dst_off);
                },
            },
            .immediate => |bits| {
                try self.takeGp(tmp);
                try self.assembler.li(tmp, bits);
                try self.storeRegBytes(dst_base, dst_off, tmp, @max(@min(ty.size, 8), 1));
            },
            .pointer => |p| {
                try self.takeGp(tmp);
                try self.assembler.li(tmp, @intCast(@intFromPtr(p)));
                try self.storeSized(dst_base, dst_off, tmp, 8);
            },
        }
    }

    /// Aggregates keep signed `lb`/`lh`. A scalar `uint8` or `uint16` is
    /// zero-extended. Size 4 stays `lw` for both `i32` and `u32`.
    fn scalarSigned(ty: common.Type) bool {
        if (ty.offsets != null or ty.size > 2) return true;
        return ty.signed;
    }

    fn loadIntegerWord(self: *Lower, dest: Register, base: Register, disp: i32, nbytes: usize, sign: bool) !void {
        try self.takeGp(dest);
        try self.loadIntegerWordNoTake(dest, base, disp, nbytes, sign);
    }

    fn loadIntegerWordNoTake(self: *Lower, dest: Register, base: Register, disp: i32, nbytes: usize, sign: bool) !void {
        switch (nbytes) {
            1 => try self.loadSizedSigned(dest, base, disp, 1, sign),
            2 => try self.loadSizedSigned(dest, base, disp, 2, sign),
            4 => try self.loadSized(dest, base, disp, 4),
            8 => try self.loadSized(dest, base, disp, 8),
            3, 5, 6, 7 => try self.packWord(dest, base, disp, nbytes),
            else => unreachable,
        }
    }

    fn loadSizedSigned(self: *Lower, dest: Register, base: Register, disp: i32, size: usize, sign: bool) !void {
        if (sign) {
            try self.loadSized(dest, base, disp, size);
            return;
        }
        const where = try self.rawAddr(base, disp, size);
        switch (size) {
            1 => try self.assembler.lbu(dest, where[0], where[1]),
            2 => try self.assembler.lhu(dest, where[0], where[1]),
            else => unreachable,
        }
    }

    fn packWord(self: *Lower, dest: Register, base: Register, disp: i32, nbytes: usize) !void {
        std.debug.assert(dest != addr_tmp);
        var left = nbytes;
        var off: i32 = 0;
        var bit: u6 = 0;
        var first = true;
        while (left > 0) {
            const n: usize = if (left >= 4) 4 else if (left >= 2) 2 else 1;
            const rd: Register = if (first) dest else addr_tmp;
            const where = try self.rawAddr(base, disp + off, n);
            switch (n) {
                4 => try self.assembler.lwu(rd, where[0], where[1]),
                2 => try self.assembler.lhu(rd, where[0], where[1]),
                else => try self.assembler.lbu(rd, where[0], where[1]),
            }
            if (!first) {
                try self.assembler.slli(rd, rd, bit);
                try self.assembler.add(dest, dest, rd);
            }
            first = false;
            bit += @intCast(n * 8);
            off += @intCast(n);
            left -= n;
        }
        const sh: u6 = @intCast(64 - nbytes * 8);
        try self.assembler.slli(dest, dest, sh);
        try self.assembler.srai(dest, dest, sh);
    }

    fn shiftTemp(src: Register, base: Register) Register {
        if (tmp != src and tmp != base) return tmp;
        if (tmp_ptr != src and tmp_ptr != base) return tmp_ptr;
        if (Register.t3 != src and Register.t3 != base) return .t3;
        return addr_tmp;
    }

    fn storeRegBytes(self: *Lower, base: Register, disp: i32, src: Register, nbytes: usize) !void {
        switch (nbytes) {
            1, 2, 4, 8 => try self.storeSized(base, disp, src, nbytes),
            else => {
                const shift_tmp = shiftTemp(src, base);
                if (shift_tmp != addr_tmp) try self.takeGp(shift_tmp);
                var left = nbytes;
                var off: i32 = 0;
                var bit: u6 = 0;
                while (left > 0) {
                    const n: usize = if (left >= 4) 4 else if (left >= 2) 2 else 1;
                    const rd: Register = if (bit == 0) src else shift_tmp;
                    if (bit != 0) try self.assembler.srli(shift_tmp, src, bit);
                    try self.storeSized(base, disp + off, rd, n);
                    bit += @intCast(n * 8);
                    off += @intCast(n);
                    left -= n;
                }
            },
        }
    }

    fn spanFits(disp: i32, size: usize) bool {
        if (size == 0) return fitsI12(disp);
        const last = disp + @as(i32, @intCast(size - 1));
        return disp >= -2048 and last <= 2047 and last >= disp;
    }

    fn rawAddr(self: *Lower, base: Register, disp: i32, size: usize) !struct { Register, i32 } {
        if (spanFits(disp, size)) return .{ base, disp };
        std.debug.assert(base != addr_tmp);
        try self.assembler.addImm(addr_tmp, base, disp, tmp_ptr);
        return .{ addr_tmp, 0 };
    }

    fn loadSized(self: *Lower, dest: Register, base: Register, disp: i32, size: usize) !void {
        const where = try self.rawAddr(base, disp, size);
        switch (size) {
            1 => try self.assembler.lb(dest, where[0], where[1]),
            2 => try self.assembler.lh(dest, where[0], where[1]),
            4 => try self.assembler.lw(dest, where[0], where[1]),
            8 => try self.assembler.ld(dest, where[0], where[1]),
            else => unreachable,
        }
    }

    fn storeSized(self: *Lower, base: Register, disp: i32, src: Register, size: usize) !void {
        const where = try self.rawAddr(base, disp, size);
        switch (size) {
            1 => try self.assembler.sb(src, where[0], where[1]),
            2 => try self.assembler.sh(src, where[0], where[1]),
            4 => try self.assembler.sw(src, where[0], where[1]),
            8 => try self.assembler.sd(src, where[0], where[1]),
            else => unreachable,
        }
    }

    fn loadFpNoTake(self: *Lower, dest: Register, base: Register, disp: i32, size: usize) !void {
        const n: usize = if (size <= 4) 4 else 8;
        const where = try self.rawAddr(base, disp, n);
        if (size <= 4)
            try self.assembler.flw(dest, where[0], where[1])
        else
            try self.assembler.fld(dest, where[0], where[1]);
    }

    fn loadFp(self: *Lower, dest: Register, base: Register, disp: i32, size: usize) !void {
        try self.takeFp(dest);
        try self.loadFpNoTake(dest, base, disp, size);
    }

    fn storeFp(self: *Lower, base: Register, disp: i32, src: Register, size: usize) !void {
        const n: usize = if (size <= 4) 4 else 8;
        const where = try self.rawAddr(base, disp, n);
        if (size <= 4)
            try self.assembler.fsw(src, where[0], where[1])
        else
            try self.assembler.fsd(src, where[0], where[1]);
    }
};

fn requireRiscv() !void {
    if (comptime builtin.cpu.arch != .riscv64) return error.SkipZigTest;
}

fn expectPlace(places: [32]Place, i: usize, want: Place) !void {
    try std.testing.expectEqual(want, places[i]);
}

test "riscv64 code classify i64" {
    const places = classify(&.{.int64}, false);
    try expectPlace(places, 0, .{ .gp = .{ .base = 0, .n = 1 } });
}

test "riscv64 code classify two i64" {
    const places = classify(&.{ .int64, .int64 }, false);
    try expectPlace(places, 0, .{ .gp = .{ .base = 0, .n = 1 } });
    try expectPlace(places, 1, .{ .gp = .{ .base = 1, .n = 1 } });
}

test "riscv64 code classify f64" {
    const places = classify(&.{.float64}, false);
    try expectPlace(places, 0, .{ .fp = .{ .base = 0, .n = 1 } });
}

test "riscv64 code classify f32 pair" {
    const pair: common.Type = .{ .size = 8, .alignment = .@"4", .class = .sse };
    const places = classify(&.{pair}, false);
    try expectPlace(places, 0, .{ .fp = .{ .base = 0, .n = 2 } });

    const allocator = std.testing.allocator;
    const built = try rv.createStruct(allocator, &.{ .float32, .float32 }, null);
    defer built.free(allocator);
    const again = classify(&.{built}, false);
    try expectPlace(again, 0, .{ .fp = .{ .base = 0, .n = 2 } });
}

test "riscv64 code classify wrapped fp aggregate is gpr" {
    const allocator = std.testing.allocator;

    const one = try rv.createStruct(allocator, &.{.float32}, null);
    defer one.free(allocator);
    const one_f64 = try rv.createStruct(allocator, &.{.float64}, null);
    defer one_f64.free(allocator);
    try expectPlace(classify(&.{one}, false), 0, .{ .fp = .{ .base = 0, .n = 1 } });
    try expectPlace(classify(&.{one_f64}, false), 0, .{ .fp = .{ .base = 0, .n = 1 } });

    const pair = try rv.createStruct(allocator, &.{ .float32, .float32 }, null);
    defer pair.free(allocator);
    const wrapped = try rv.createStruct(allocator, &.{pair}, null);
    defer wrapped.free(allocator);
    // Both floats ride in a0. fa0 would be one `fld` of the wrapper.
    try expectPlace(classify(&.{wrapped}, false), 0, .{ .gp = .{ .base = 0, .n = 1 } });

    const two_f64 = try rv.createStruct(allocator, &.{ .float64, .float64 }, null);
    defer two_f64.free(allocator);
    const wrapped_f64 = try rv.createStruct(allocator, &.{two_f64}, null);
    defer wrapped_f64.free(allocator);
    try expectPlace(classify(&.{wrapped_f64}, false), 0, .{ .gp = .{ .base = 0, .n = 2 } });

    const triple = try rv.createStruct(allocator, &.{ .float32, .float32, .float32 }, null);
    defer triple.free(allocator);
    const wrapped_triple = try rv.createStruct(allocator, &.{triple}, null);
    defer wrapped_triple.free(allocator);
    try expectPlace(classify(&.{wrapped_triple}, false), 0, .{ .gp = .{ .base = 0, .n = 2 } });

    const deeper = try rv.createStruct(allocator, &.{wrapped}, null);
    defer deeper.free(allocator);
    try expectPlace(classify(&.{deeper}, false), 0, .{ .gp = .{ .base = 0, .n = 1 } });

    // `{ {f32} }` is an aggregate member, not a bare f32, so it is a0.
    const wrapped_one = try rv.createStruct(allocator, &.{one}, null);
    defer wrapped_one.free(allocator);
    try expectPlace(classify(&.{wrapped_one}, false), 0, .{ .gp = .{ .base = 0, .n = 1 } });
}

fn loadReturnBytes(allocator: std.mem.Allocator, ty: common.Type) ![]u8 {
    var c = try Code.init(allocator, &.{.pointer}, ty);
    defer c.deinit();
    const loaded = try c.load(c.param(0), 0, ty);
    return c.compileAlloc(allocator, loaded);
}

test "riscv64 code wrapped f32 pair returns in a0" {
    const allocator = std.testing.allocator;
    const pair = try rv.createStruct(allocator, &.{ .float32, .float32 }, null);
    defer pair.free(allocator);
    const wrapped = try rv.createStruct(allocator, &.{pair}, null);
    defer wrapped.free(allocator);

    const wrapped_bytes = try loadReturnBytes(allocator, wrapped);
    defer allocator.free(wrapped_bytes);
    const int_bytes = try loadReturnBytes(allocator, .int64);
    defer allocator.free(int_bytes);
    const fp_bytes = try loadReturnBytes(allocator, .float64);
    defer allocator.free(fp_bytes);
    const flat_bytes = try loadReturnBytes(allocator, pair);
    defer allocator.free(flat_bytes);

    // One GPR, the same sequence as an i64. Not fa0, and not the flat pair's fa0/fa1.
    try std.testing.expectEqualSlices(u8, int_bytes, wrapped_bytes);
    try std.testing.expect(!std.mem.eql(u8, fp_bytes, wrapped_bytes));
    try std.testing.expect(!std.mem.eql(u8, flat_bytes, wrapped_bytes));

    const two_f64 = try rv.createStruct(allocator, &.{ .float64, .float64 }, null);
    defer two_f64.free(allocator);
    const wrapped_f64 = try rv.createStruct(allocator, &.{two_f64}, null);
    defer wrapped_f64.free(allocator);
    const two_i64 = try rv.createStruct(allocator, &.{ .int64, .int64 }, null);
    defer two_i64.free(allocator);
    const wide_bytes = try loadReturnBytes(allocator, wrapped_f64);
    defer allocator.free(wide_bytes);
    const wide_int = try loadReturnBytes(allocator, two_i64);
    defer allocator.free(wide_int);
    const wide_fp = try loadReturnBytes(allocator, two_f64);
    defer allocator.free(wide_fp);
    try std.testing.expectEqualSlices(u8, wide_int, wide_bytes);
    try std.testing.expect(!std.mem.eql(u8, wide_fp, wide_bytes));
}

test "riscv64 code classify ninth f64 is fp_in_gp" {
    var args: [9]common.Type = undefined;
    @memset(&args, .float64);
    const places = classify(&args, false);
    try expectPlace(places, 8, .{ .fp_in_gp = .{ .base = 0, .n = 1 } });
}

test "riscv64 code classify ninth and tenth i64 on stack" {
    var args: [10]common.Type = undefined;
    @memset(&args, .int64);
    const places = classify(&args, false);
    try expectPlace(places, 8, .{ .stack = 0 });
    try expectPlace(places, 9, .{ .stack = 8 });
    try std.testing.expectEqual(@as(u32, 16), outgoingBytes(&args, &places, false));
}

test "riscv64 code classify mem is one pointer" {
    const mem_ty: common.Type = .{ .size = 24, .alignment = .@"8", .class = .mem };
    const places = classify(&.{ mem_ty, .int64 }, false);
    try expectPlace(places, 0, .{ .gp = .{ .base = 0, .n = 1 } });
    try expectPlace(places, 1, .{ .gp = .{ .base = 1, .n = 1 } });
    try std.testing.expect(needsByPointer(mem_ty));
    try std.testing.expect(isStructureReturn(mem_ty));
    try std.testing.expect(!isStructureReturn(.void));
}

test "riscv64 code classify sret shifts gp" {
    const places = classify(&.{.int64}, true);
    try expectPlace(places, 0, .{ .gp = .{ .base = 1, .n = 1 } });
}

test "riscv64 code classify split after seven i64" {
    const big: common.Type = .{ .size = 16, .alignment = .@"8" };
    var args: [8]common.Type = undefined;
    @memset(&args, .int64);
    args[7] = big;
    const places = classify(&args, false);
    try expectPlace(places, 7, .{ .split = .{ .gp_base = 7, .gp_n = 1, .stack = 0, .stack_words = 1 } });
}

test "riscv64 code classify three f32 array is int" {
    const ty = rv.createArray(.float32, 3);
    const places = classify(&.{ty}, false);
    try expectPlace(places, 0, .{ .gp = .{ .base = 0, .n = 2 } });
}

test "riscv64 code outgoingBytes nine i64 is 16" {
    var args: [9]common.Type = undefined;
    @memset(&args, .int64);
    const places = classify(&args, false);
    try std.testing.expectEqual(@as(u32, 16), outgoingBytes(&args, &places, false));
}

test "riscv64 code classify ten f64 then f64 pair stays in gp" {
    const pair: common.Type = .{ .size = 16, .alignment = .@"8", .class = .sse };
    var args: [11]common.Type = undefined;
    @memset(&args, .float64);
    args[10] = pair;
    const places = classify(&args, false);
    try expectPlace(places, 8, .{ .fp_in_gp = .{ .base = 0, .n = 1 } });
    try expectPlace(places, 9, .{ .fp_in_gp = .{ .base = 1, .n = 1 } });
    try expectPlace(places, 10, .{ .fp_in_gp = .{ .base = 2, .n = 2 } });
}

test "riscv64 code classify sret puts eighth int on stack" {
    var args: [8]common.Type = undefined;
    @memset(&args, .int64);
    const places = classify(&args, true);
    try expectPlace(places, 0, .{ .gp = .{ .base = 1, .n = 1 } });
    try expectPlace(places, 6, .{ .gp = .{ .base = 7, .n = 1 } });
    try expectPlace(places, 7, .{ .stack = 0 });
}

test "riscv64 code classify no backfill after hfa stack miss" {
    const pair: common.Type = .{ .size = 16, .alignment = .@"8", .class = .sse };
    var args: [17]common.Type = undefined;
    for (0..8) |i| args[i] = .float64;
    for (8..15) |i| args[i] = .int64;
    args[15] = pair;
    args[16] = .int64;
    const places = classify(&args, false);
    try expectPlace(places, 15, .{ .stack = 0 });
    try expectPlace(places, 16, .{ .stack = 16 });
}

test "riscv64 code classify mixed f64 i64 uses fa and a" {
    const allocator = std.testing.allocator;
    const ty = try rv.createStruct(allocator, &.{ .float64, .int64 }, null);
    defer ty.free(allocator);
    const places = classify(&.{ty}, false);
    try expectPlace(places, 0, .{ .mixed = .{ .gp = 0, .fp = 0 } });
}

test "riscv64 code classify mixed i32 f64 uses fa and a" {
    const allocator = std.testing.allocator;
    const ty = try rv.createStruct(allocator, &.{ .int32, .float64 }, null);
    defer ty.free(allocator);
    const places = classify(&.{ty}, false);
    try expectPlace(places, 0, .{ .mixed = .{ .gp = 0, .fp = 0 } });
}

test "riscv64 code classify f32 i32 is mixed not one gpr" {
    const allocator = std.testing.allocator;
    const ty = try rv.createStruct(allocator, &.{ .float32, .int32 }, null);
    defer ty.free(allocator);
    const places = classify(&.{ty}, false);
    try expectPlace(places, 0, .{ .mixed = .{ .gp = 0, .fp = 0 } });
    try std.testing.expect(isObject(ty));
}

test "riscv64 code classify f32 f64 is two fa" {
    const allocator = std.testing.allocator;
    const ty = try rv.createStruct(allocator, &.{ .float32, .float64 }, null);
    defer ty.free(allocator);
    const places = classify(&.{ty}, false);
    try expectPlace(places, 0, .{ .fp = .{ .base = 0, .n = 2 } });
}

test "riscv64 code classify quad stays two gpr" {
    const allocator = std.testing.allocator;
    const ty = try rv.createStruct(allocator, &.{ .float32, .float32, .int32, .int32 }, null);
    defer ty.free(allocator);
    const places = classify(&.{ty}, false);
    try expectPlace(places, 0, .{ .gp = .{ .base = 0, .n = 2 } });
}

test "riscv64 code classify mixed misses fa without spilling" {
    const allocator = std.testing.allocator;
    const ty = try rv.createStruct(allocator, &.{ .float64, .int64 }, null);
    defer ty.free(allocator);
    var args: [10]common.Type = undefined;
    @memset(&args, .float64);
    args[8] = ty;
    args[9] = .int64;
    const places = classify(&args, false);
    // fa0–fa7 are full. The pair is the 16-byte integer image in a0/a1.
    // That miss does not close the GP file, so the next i64 still uses a2.
    try expectPlace(places, 8, .{ .gp = .{ .base = 0, .n = 2 } });
    try expectPlace(places, 9, .{ .gp = .{ .base = 2, .n = 1 } });
}

test "riscv64 code classify sret mixed shifts only gp" {
    const allocator = std.testing.allocator;
    const ty = try rv.createStruct(allocator, &.{ .float64, .int64 }, null);
    defer ty.free(allocator);
    const places = classify(&.{ty}, true);
    try expectPlace(places, 0, .{ .mixed = .{ .gp = 1, .fp = 0 } });
}

test "riscv64 code classify f64 after nine i64 stays in fa" {
    var args: [10]common.Type = undefined;
    @memset(&args, .int64);
    args[9] = .float64;
    const places = classify(&args, false);
    try expectPlace(places, 8, .{ .stack = 0 });
    try expectPlace(places, 9, .{ .fp = .{ .base = 0, .n = 1 } });
}

test "riscv64 code classify hfa miss keeps a later fa" {
    const pair: common.Type = .{ .size = 16, .alignment = .@"8", .class = .sse };
    var args: [9]common.Type = undefined;
    @memset(&args, .float64);
    args[7] = pair;
    const places = classify(&args, false);
    try expectPlace(places, 7, .{ .fp_in_gp = .{ .base = 0, .n = 2 } });
    try expectPlace(places, 8, .{ .fp = .{ .base = 7, .n = 1 } });
}

const identity_bytes = [_]u8{
    0x13, 0x01, 0x01, 0xff, // addi sp, sp, -16
    0x23, 0x34, 0x11, 0x00, // sd ra, 8(sp)
    0x23, 0x30, 0x81, 0x00, // sd s0, 0(sp)
    0x13, 0x04, 0x01, 0x01, // addi s0, sp, 16
    0x83, 0x30, 0x81, 0x00, // ld ra, 8(sp)
    0x03, 0x34, 0x01, 0x00, // ld s0, 0(sp)
    0x13, 0x01, 0x01, 0x01, // addi sp, sp, 16
    0x67, 0x80, 0x00, 0x00, // ret
};

fn containsInsn(bytes: []const u8, insn: [4]u8) bool {
    var i: usize = 0;
    while (i + 4 <= bytes.len) : (i += 4) {
        if (std.mem.eql(u8, bytes[i..][0..4], &insn)) return true;
    }
    return false;
}

test "riscv64 code identity i64" {
    const allocator = std.testing.allocator;
    var c = try Code.init(allocator, &.{.int64}, .int64);
    defer c.deinit();
    const a = c.param(0);
    const bytes = try c.compileAlloc(allocator, a);
    defer allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, &identity_bytes, bytes);
    // `mv a0, a0` is `addi a0, a0, 0`.
    try std.testing.expect(!containsInsn(bytes, .{ 0x13, 0x05, 0x05, 0x00 }));
}

test "riscv64 code call through param0 noargs" {
    const allocator = std.testing.allocator;
    var c = try Code.init(allocator, &.{.pointer}, .void);
    defer c.deinit();
    const fn_ptr = c.param(0);
    _ = try c.call(.value(fn_ptr), &.{}, .void);
    const bytes = try c.compileAlloc(allocator, null);
    defer allocator.free(bytes);
    const call_bytes = [_]u8{
        0x93, 0x0f, 0x05, 0x00, // mv t6, a0
        0xe7, 0x80, 0x0f, 0x00, // jalr ra, t6, 0
    };
    try std.testing.expectEqualSlices(u8, identity_bytes[0..16], bytes[0..16]);
    try std.testing.expectEqualSlices(u8, &call_bytes, bytes[16..24]);
    try std.testing.expectEqualSlices(u8, identity_bytes[16..], bytes[24..]);
}

test "riscv64 code large frame addr encodes" {
    const allocator = std.testing.allocator;
    var c = try Code.init(allocator, &.{}, .void);
    defer c.deinit();
    const ty: common.Type = .{ .size = 3000, .alignment = .@"8" };
    const obj = try c.alloc(ty);
    _ = try c.addrOf(obj);
    const bytes = try c.compileAlloc(allocator, null);
    defer allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), bytes.len % 4);
    try std.testing.expect(bytes.len > identity_bytes.len);
}

test "riscv64 code identity i64 runs" {
    try requireRiscv();
    const allocator = std.testing.allocator;
    var c = try Code.init(allocator, &.{.int64}, .int64);
    defer c.deinit();
    const a = c.param(0);
    const bytes = try c.compileAlloc(allocator, a);
    defer allocator.free(bytes);
    const dynm = try mem.Block.initWithBytes(bytes);
    defer dynm.deinit();
    try dynm.executable();
    const f: *const fn (i64) callconv(.c) i64 = @ptrCast(dynm.buffer);
    try std.testing.expectEqual(@as(i64, 5), f(5));
    try std.testing.expectEqual(@as(i64, -1), f(-1));
}

fn jitStoreByte() !mem.Block {
    var b = try rv.AssemblyBuilder.initCapacity(std.testing.allocator, 4);
    defer b.deinit();
    try b.li(.a1, 0x5A);
    try b.sb(.a1, .a0, 0);
    try b.ret();
    const bytes = try b.compile(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    const dynm = try mem.Block.initWithBytes(bytes);
    try dynm.executable();
    return dynm;
}

test "riscv64 code by-pointer aggregate is a copy" {
    try requireRiscv();
    const allocator = std.testing.allocator;
    const stub = try jitStoreByte();
    defer stub.deinit();
    const ty = try rv.createStruct(allocator, &.{ .int64, .int64, .int64 }, null);
    defer ty.free(allocator);
    try std.testing.expect(needsByPointer(ty));

    var c = try Code.init(allocator, &.{.pointer}, .uint8);
    defer c.deinit();
    const arg = try c.loadCallArg(c.param(0), 0, ty);
    _ = try c.call(.imm(@ptrCast(stub.buffer.ptr)), &.{arg}, .void);
    const wrote = try c.load(arg, 0, .uint8);

    const bytes = try c.compileAlloc(allocator, wrote);
    defer allocator.free(bytes);
    const dynm = try mem.Block.initWithBytes(bytes);
    defer dynm.deinit();
    try dynm.executable();
    const f: *const fn (*[24]u8) callconv(.c) u8 = @ptrCast(dynm.buffer);
    var src: [24]u8 align(8) = @splat(0x11);
    try std.testing.expectEqual(@as(u8, 0x5A), f(&src));
    const want: [24]u8 = @splat(0x11);
    try std.testing.expectEqualSlices(u8, &want, &src);
}

test "riscv64 code 3-byte load store keeps the pointer" {
    // The loaded bytes sit in t1 and the destination pointer sits in t0.
    // Shifting the tail through either register stores to the wrong address.
    try requireRiscv();
    const allocator = std.testing.allocator;
    const ty: common.Type = .{ .size = 3, .alignment = .@"1" };
    var c = try Code.init(allocator, &.{ .pointer, .pointer }, .void);
    defer c.deinit();
    const v = try c.load(c.param(0), 0, ty);
    try c.store(c.param(1), 0, v);

    const bytes = try c.compileAlloc(allocator, null);
    defer allocator.free(bytes);
    const dynm = try mem.Block.initWithBytes(bytes);
    defer dynm.deinit();
    try dynm.executable();
    const f: *const fn (*const [4]u8, *[4]u8) callconv(.c) void = @ptrCast(dynm.buffer);

    var src: [4]u8 align(8) = .{ 1, 2, 3, 0xAA };
    var dst: [4]u8 align(8) = @splat(0xAA);
    f(&src, &dst);
    try std.testing.expectEqualSlices(u8, src[0..3], dst[0..3]);
    try std.testing.expectEqual(@as(u8, 0xAA), dst[3]);
    try std.testing.expectEqual(@as(u8, 0xAA), src[3]);
}

test "riscv64 code lua-shaped three f32 calls preserve all args" {
    try requireRiscv();
    const allocator = std.testing.allocator;
    const Vec3 = extern struct { x: f32, y: f32, z: f32 };
    const ctx = struct {
        var out: Vec3 = .{ .x = 0, .y = 0, .z = 0 };
        fn ext1(_: usize) callconv(.c) f32 {
            return 1.0;
        }
        fn ext2(_: usize) callconv(.c) f32 {
            return 2.0;
        }
        fn ext3(_: usize) callconv(.c) f32 {
            return 3.0;
        }
        fn make(x: f32, y: f32, z: f32) callconv(.c) Vec3 {
            return .{ .x = x, .y = y, .z = z };
        }
        fn push(_: usize, v: Vec3) callconv(.c) void {
            out = v;
        }
    };

    const vec3_ty = try rv.createStruct(allocator, &.{ .float32, .float32, .float32 }, null);
    defer vec3_ty.free(allocator);

    var c = try Code.init(allocator, &.{ .pointer, .pointer }, .void);
    defer c.deinit();

    const l = c.param(0);
    const fn_ptr = c.param(1);
    const a = (try c.call(.imm(@ptrCast(&ctx.ext1)), &.{l}, .float32)).?;
    const b = (try c.call(.imm(@ptrCast(&ctx.ext2)), &.{l}, .float32)).?;
    const d = (try c.call(.imm(@ptrCast(&ctx.ext3)), &.{l}, .float32)).?;
    const res = (try c.call(.value(fn_ptr), &.{ a, b, d }, vec3_ty)).?;
    _ = try c.call(.imm(@ptrCast(&ctx.push)), &.{ l, res }, .void);

    const bytes = try c.compileAlloc(allocator, null);
    defer allocator.free(bytes);
    const dynm = try mem.Block.initWithBytes(bytes);
    defer dynm.deinit();
    try dynm.executable();

    const f: *const fn (usize, *const fn (f32, f32, f32) callconv(.c) Vec3) callconv(.c) void = @ptrCast(dynm.buffer);
    ctx.out = .{ .x = 0, .y = 0, .z = 0 };
    f(0x11, &ctx.make);
    try std.testing.expectEqual(@as(f32, 1.0), ctx.out.x);
    try std.testing.expectEqual(@as(f32, 2.0), ctx.out.y);
    try std.testing.expectEqual(@as(f32, 3.0), ctx.out.z);
}

test "riscv64 code two sequential calls without locals keep frame" {
    try requireRiscv();
    const allocator = std.testing.allocator;
    const ctx = struct {
        var seen: f32 = 0;
        fn make() callconv(.c) f32 {
            return 3.5;
        }
        fn take(v: f32) callconv(.c) void {
            seen = v;
        }
    };

    var c = try Code.init(allocator, &.{}, .void);
    defer c.deinit();

    const v = (try c.call(.imm(@ptrCast(&ctx.make)), &.{}, .float32)).?;
    _ = try c.call(.imm(@ptrCast(&ctx.take)), &.{v}, .void);

    const bytes = try c.compileAlloc(allocator, null);
    defer allocator.free(bytes);
    const dynm = try mem.Block.initWithBytes(bytes);
    defer dynm.deinit();
    try dynm.executable();

    const f: *const fn () callconv(.c) void = @ptrCast(dynm.buffer);
    ctx.seen = 0;
    f();
    try std.testing.expectEqual(@as(f32, 3.5), ctx.seen);
}

test "riscv64 code negative i32 immediate sign-extends to 64 bits" {
    try requireRiscv();
    const allocator = std.testing.allocator;
    const widen = struct {
        fn inner(x: i32) callconv(.c) i64 {
            return @as(i64, x) *% 3;
        }
    }.inner;

    var c = try Code.init(allocator, &.{}, .int64);
    defer c.deinit();
    const neg: i32 = -123456789;
    const r = try c.call(.imm(@ptrCast(&widen)), &.{.imm(.int32, @as(u32, @bitCast(neg)))}, .int64);

    const bytes = try c.compileAlloc(allocator, r);
    defer allocator.free(bytes);
    const dynm = try mem.Block.initWithBytes(bytes);
    defer dynm.deinit();
    try dynm.executable();

    const f: *const fn () callconv(.c) i64 = @ptrCast(dynm.buffer);
    try std.testing.expectEqual(widen(neg), f());
}
