//! Stage 1 gate for the pure-Zig core: the descriptor reader over the same
//! `FileDescriptorSet` subset the C core reads (`src/descriptor_set.c`).
//!
//! Only facts the codec depends on: field count and order, the four presence
//! kinds, repetition and packedness, kind mapping, oneofs, groups and the
//! transitive required closure. Every assertion comes from a `.desc` fixture
//! the C tests already pin, so the two readers cannot drift.

const std = @import("std");
const core = @import("pbwire_core");

const data_dir = "../c/tests/data/";

fn load(alloc: std.mem.Allocator, file: []const u8) !core.Schema {
    const path = try std.fmt.allocPrint(alloc, "{s}{s}", .{ data_dir, file });
    defer alloc.free(path);
    return core.Schema.fromFile(alloc, path);
}

fn varint(a: std.mem.Allocator, v0: u64) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var v = v0;
    while (v > 0x7f) {
        try out.append(a, @as(u8, @truncate(v & 0x7f)) | 0x80);
        v >>= 7;
    }
    try out.append(a, @truncate(v));
    return out.toOwnedSlice(a);
}

fn ld(a: std.mem.Allocator, fnum: u32, payload: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    const tag = try varint(a, @as(u64, fnum) * 8 + 2);
    defer a.free(tag);
    try out.appendSlice(a, tag);
    const len = try varint(a, payload.len);
    defer a.free(len);
    try out.appendSlice(a, len);
    try out.appendSlice(a, payload);
    return out.toOwnedSlice(a);
}

fn vint(a: std.mem.Allocator, fnum: u32, v: u64) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    const tag = try varint(a, @as(u64, fnum) * 8);
    defer a.free(tag);
    try out.appendSlice(a, tag);
    const val = try varint(a, v);
    defer a.free(val);
    try out.appendSlice(a, val);
    return out.toOwnedSlice(a);
}

fn deepType(alloc: std.mem.Allocator) !core.Schema {
    const fld_name = try ld(alloc, 1, "kid");
    defer alloc.free(fld_name);
    const fld_num = try vint(alloc, 3, 1);
    defer alloc.free(fld_num);
    const fld_label = try vint(alloc, 4, 1);
    defer alloc.free(fld_label);
    const fld_type = try vint(alloc, 5, 11);
    defer alloc.free(fld_type);
    const fld_typename = try ld(alloc, 6, ".deep.Node");
    defer alloc.free(fld_typename);

    var fld: std.ArrayListUnmanaged(u8) = .empty;
    defer fld.deinit(alloc);
    try fld.appendSlice(alloc, fld_name);
    try fld.appendSlice(alloc, fld_num);
    try fld.appendSlice(alloc, fld_label);
    try fld.appendSlice(alloc, fld_type);
    try fld.appendSlice(alloc, fld_typename);
    const field = try ld(alloc, 2, fld.items);
    defer alloc.free(field);

    const msg_name = try ld(alloc, 1, "Node");
    defer alloc.free(msg_name);
    var msg: std.ArrayListUnmanaged(u8) = .empty;
    defer msg.deinit(alloc);
    try msg.appendSlice(alloc, msg_name);
    try msg.appendSlice(alloc, field);
    const message = try ld(alloc, 4, msg.items);
    defer alloc.free(message);

    const file_name = try ld(alloc, 1, "deep.proto");
    defer alloc.free(file_name);
    const file_pkg = try ld(alloc, 2, "deep");
    defer alloc.free(file_pkg);
    const file_syntax = try ld(alloc, 12, "proto3");
    defer alloc.free(file_syntax);
    var file: std.ArrayListUnmanaged(u8) = .empty;
    defer file.deinit(alloc);
    try file.appendSlice(alloc, file_name);
    try file.appendSlice(alloc, file_pkg);
    try file.appendSlice(alloc, message);
    try file.appendSlice(alloc, file_syntax);
    const set = try ld(alloc, 1, file.items);
    defer alloc.free(set);
    return core.Schema.fromBytes(alloc, set);
}

const FieldSpec = struct {
    name: []const u8,
    number_raw: u64,
    type_: u64,
    type_name: ?[]const u8 = null,
    label_raw: u64 = 1,
    is_packed: ?bool = null,
    oneof_index: ?u64 = null,
};

fn buildSet(alloc: std.mem.Allocator, specs: []const FieldSpec) ![]u8 {
    var msg: std.ArrayListUnmanaged(u8) = .empty;
    defer msg.deinit(alloc);
    const mname = try ld(alloc, 1, "M");
    defer alloc.free(mname);
    try msg.appendSlice(alloc, mname);
    for (specs) |s| {
        var fld: std.ArrayListUnmanaged(u8) = .empty;
        defer fld.deinit(alloc);
        const fn_ = try ld(alloc, 1, s.name);
        defer alloc.free(fn_);
        try fld.appendSlice(alloc, fn_);
        const fnum = try vint(alloc, 3, s.number_raw);
        defer alloc.free(fnum);
        try fld.appendSlice(alloc, fnum);
        const flab = try vint(alloc, 4, s.label_raw);
        defer alloc.free(flab);
        try fld.appendSlice(alloc, flab);
        if (s.oneof_index) |oi| {
            const foi = try vint(alloc, 9, oi);
            defer alloc.free(foi);
            try fld.appendSlice(alloc, foi);
        }
        if (s.is_packed) |pk| {
            // FieldOptions.packed (field 2), carried by options (field 8).
            const opt = try vint(alloc, 2, if (pk) @as(u64, 1) else 0);
            defer alloc.free(opt);
            const fopt = try ld(alloc, 8, opt);
            defer alloc.free(fopt);
            try fld.appendSlice(alloc, fopt);
        }
        const fty = try vint(alloc, 5, s.type_);
        defer alloc.free(fty);
        try fld.appendSlice(alloc, fty);
        if (s.type_name) |tn| {
            const ftn = try ld(alloc, 6, tn);
            defer alloc.free(ftn);
            try fld.appendSlice(alloc, ftn);
        }
        const field = try ld(alloc, 2, fld.items);
        defer alloc.free(field);
        try msg.appendSlice(alloc, field);
    }
    const message = try ld(alloc, 4, msg.items);
    defer alloc.free(message);
    var file: std.ArrayListUnmanaged(u8) = .empty;
    defer file.deinit(alloc);
    const fname = try ld(alloc, 1, "x.proto");
    defer alloc.free(fname);
    try file.appendSlice(alloc, fname);
    const fsyn = try ld(alloc, 12, "proto3");
    defer alloc.free(fsyn);
    try file.appendSlice(alloc, fsyn);
    try file.appendSlice(alloc, message);
    return ld(alloc, 1, file.items);
}

test "malformed descriptors are rejected, not crashed on" {
    const alloc = std.testing.allocator;
    // Negative field number (varint 0xFFFFFFFF reads back as i32 -1) and a
    // number past the 2^29-1 field range: both invalid, neither a panic.
    {
        const set = try buildSet(alloc, &.{.{ .name = "a", .number_raw = 0xFFFF_FFFF, .type_ = 5 }});
        defer alloc.free(set);
        try std.testing.expectError(core.Error.InvalidData, core.Schema.fromBytes(alloc, set));
    }
    {
        const set = try buildSet(alloc, &.{.{ .name = "a", .number_raw = 536_870_912, .type_ = 5 }});
        defer alloc.free(set);
        try std.testing.expectError(core.Error.InvalidData, core.Schema.fromBytes(alloc, set));
    }
    // Duplicate field number in one message (the C core rejects at link).
    {
        const set = try buildSet(alloc, &.{
            .{ .name = "a", .number_raw = 1, .type_ = 5 },
            .{ .name = "b", .number_raw = 1, .type_ = 5 },
        });
        defer alloc.free(set);
        try std.testing.expectError(core.Error.InvalidData, core.Schema.fromBytes(alloc, set));
    }
    // Packed on a singular field, and on a repeated non-packable field:
    // the C core rejects both at link; accepting them would silently
    // decode the field in its unpacked form instead.
    {
        const set = try buildSet(alloc, &.{.{ .name = "a", .number_raw = 1, .type_ = 5, .is_packed = true }});
        defer alloc.free(set);
        try std.testing.expectError(core.Error.InvalidData, core.Schema.fromBytes(alloc, set));
    }
    {
        const set = try buildSet(alloc, &.{.{ .name = "a", .number_raw = 1, .type_ = 9, .label_raw = 3, .is_packed = true }});
        defer alloc.free(set);
        try std.testing.expectError(core.Error.InvalidData, core.Schema.fromBytes(alloc, set));
    }
    // A repeated field cannot be a oneof member (its decode path never
    // clears a sibling case, so both would encode together).
    {
        const set = try buildSet(alloc, &.{.{ .name = "a", .number_raw = 1, .type_ = 5, .label_raw = 3, .oneof_index = 0 }});
        defer alloc.free(set);
        try std.testing.expectError(core.Error.InvalidData, core.Schema.fromBytes(alloc, set));
    }
    // A message/group/enum field without a type name has nothing to
    // decode into; the C core rejects it at link.
    {
        const set = try buildSet(alloc, &.{.{ .name = "a", .number_raw = 1, .type_ = 11 }});
        defer alloc.free(set);
        try std.testing.expectError(core.Error.InvalidData, core.Schema.fromBytes(alloc, set));
    }
    {
        const set = try buildSet(alloc, &.{.{ .name = "a", .number_raw = 1, .type_ = 14 }});
        defer alloc.free(set);
        try std.testing.expectError(core.Error.InvalidData, core.Schema.fromBytes(alloc, set));
    }
    // A relative type name with a hundred thousand components must fail
    // cleanly, not recurse until the stack blows.
    {
        var tn: std.ArrayListUnmanaged(u8) = .empty;
        defer tn.deinit(alloc);
        for (0..50_000) |_| try tn.appendSlice(alloc, "a.");
        try tn.appendSlice(alloc, "B");
        const set = try buildSet(alloc, &.{.{ .name = "a", .number_raw = 1, .type_ = 11, .type_name = tn.items }});
        defer alloc.free(set);
        try std.testing.expectError(core.Error.InvalidData, core.Schema.fromBytes(alloc, set));
    }
}

fn fieldBytes(alloc: std.mem.Allocator, name: []const u8, number: u64, type_: u64, type_name: ?[]const u8, extendee: ?[]const u8) ![]u8 {
    var fld: std.ArrayListUnmanaged(u8) = .empty;
    defer fld.deinit(alloc);
    const fn_ = try ld(alloc, 1, name);
    defer alloc.free(fn_);
    try fld.appendSlice(alloc, fn_);
    if (extendee) |ex| {
        const fe = try ld(alloc, 2, ex);
        defer alloc.free(fe);
        try fld.appendSlice(alloc, fe);
    }
    const fnum = try vint(alloc, 3, number);
    defer alloc.free(fnum);
    try fld.appendSlice(alloc, fnum);
    const flab = try vint(alloc, 4, 1);
    defer alloc.free(flab);
    try fld.appendSlice(alloc, flab);
    const fty = try vint(alloc, 5, type_);
    defer alloc.free(fty);
    try fld.appendSlice(alloc, fty);
    if (type_name) |tn| {
        const ftn = try ld(alloc, 6, tn);
        defer alloc.free(ftn);
        try fld.appendSlice(alloc, ftn);
    }
    return fld.toOwnedSlice(alloc);
}

fn extensionSet(alloc: std.mem.Allocator) ![]u8 {
    // Package ms: Item{x}, Set{regular item #5} plus two holders that each
    // declare an "item" message extension of Set (#4 and #6), the
    // MessageSetCorrect shape: same short name, distinct full names.
    const item_x = try fieldBytes(alloc, "x", 1, 5, null, null);
    defer alloc.free(item_x);
    const item_f = try ld(alloc, 2, item_x);
    defer alloc.free(item_f);
    const item_nm = try ld(alloc, 1, "Item");
    defer alloc.free(item_nm);
    var item_msg: std.ArrayListUnmanaged(u8) = .empty;
    defer item_msg.deinit(alloc);
    try item_msg.appendSlice(alloc, item_nm);
    try item_msg.appendSlice(alloc, item_f);
    const item = try ld(alloc, 4, item_msg.items);
    defer alloc.free(item);

    const reg = try fieldBytes(alloc, "item", 5, 11, ".ms.Item", null);
    defer alloc.free(reg);
    const reg_f = try ld(alloc, 2, reg);
    defer alloc.free(reg_f);
    const set_nm = try ld(alloc, 1, "Set");
    defer alloc.free(set_nm);
    var set_msg: std.ArrayListUnmanaged(u8) = .empty;
    defer set_msg.deinit(alloc);
    try set_msg.appendSlice(alloc, set_nm);
    try set_msg.appendSlice(alloc, reg_f);
    const set = try ld(alloc, 4, set_msg.items);
    defer alloc.free(set);

    var file: std.ArrayListUnmanaged(u8) = .empty;
    defer file.deinit(alloc);
    const fname = try ld(alloc, 1, "ms.proto");
    defer alloc.free(fname);
    try file.appendSlice(alloc, fname);
    const fpkg = try ld(alloc, 2, "ms");
    defer alloc.free(fpkg);
    try file.appendSlice(alloc, fpkg);
    try file.appendSlice(alloc, item);
    try file.appendSlice(alloc, set);

    for ([_]struct { name: []const u8, number: u64 }{ .{ .name = "HolderA", .number = 4 }, .{ .name = "HolderB", .number = 6 } }) |holder| {
        const ext = try fieldBytes(alloc, "item", holder.number, 11, ".ms.Item", ".ms.Set");
        defer alloc.free(ext);
        const ext_f = try ld(alloc, 6, ext);
        defer alloc.free(ext_f);
        const hnm = try ld(alloc, 1, holder.name);
        defer alloc.free(hnm);
        var hmsg: std.ArrayListUnmanaged(u8) = .empty;
        defer hmsg.deinit(alloc);
        try hmsg.appendSlice(alloc, hnm);
        try hmsg.appendSlice(alloc, ext_f);
        const hm = try ld(alloc, 4, hmsg.items);
        defer alloc.free(hm);
        try file.appendSlice(alloc, hm);
    }
    return ld(alloc, 1, file.items);
}

test "schema byte limit reports LimitExceeded, not InvalidData" {
    const alloc = std.testing.allocator;
    const set = try buildSet(alloc, &.{.{ .name = "a", .number_raw = 1, .type_ = 5 }});
    defer alloc.free(set);
    try std.testing.expectError(core.Error.LimitExceeded, core.Schema.fromBytesLimits(alloc, set, .{ .max_bytes = 1 }));
}

test "message-declared extensions keep their declaring scope" {
    const alloc = std.testing.allocator;
    const set = try extensionSet(alloc);
    defer alloc.free(set);
    var schema = try core.Schema.fromBytes(alloc, set);
    defer schema.deinit();
    const ty = try schema.messageType("ms.Set");
    const def = ty.defn();
    try std.testing.expectEqual(@as(usize, 3), def.fields.len);
    // Qualified by the declaring message, so the two holders' "item"
    // extensions stay tellable apart.
    try std.testing.expectEqualStrings("ms.HolderA.item", def.fields[0].full_name.?);
    try std.testing.expectEqual(@as(u32, 4), def.fields[0].number);
    try std.testing.expectEqualStrings("ms.HolderB.item", def.fields[2].full_name.?);
    try std.testing.expectEqual(@as(u32, 6), def.fields[2].number);
    // Plain-name lookup finds the regular field, like the C name_map.
    try std.testing.expectEqual(@as(u32, 5), (try ty.field("item")).number);
}

test "descriptor" {
    const alloc = std.testing.allocator;

    // ---------------------------------------------------------- matrix3
    {
        var schema = try load(alloc, "matrix3.desc");
        defer schema.deinit();
        const ty = try schema.messageType("structtest.Scalars3");
        const def = ty.defn();
        try std.testing.expectEqualStrings("structtest.Scalars3", def.full_name);
        try std.testing.expectEqual(@as(usize, 22), def.fields.len);
        for (def.fields, 0..) |f, i| try std.testing.expectEqual(@as(u32, @intCast(i + 1)), f.number);
        try std.testing.expectEqualStrings("i32", def.fields[0].name);
        try std.testing.expectEqualStrings("flags", def.fields[21].name);

        try std.testing.expectEqual(core.Presence.implicit, (try ty.field("i32")).presence);
        try std.testing.expectEqual(core.Presence.implicit, (try ty.field("str")).presence);
        try std.testing.expectEqual(core.Presence.explicit, (try ty.field("opt_i32")).presence);
        try std.testing.expectEqual(core.Presence.explicit, (try ty.field("opt_str")).presence);
        try std.testing.expectEqual(core.Presence.message_presence, (try ty.field("inner")).presence);

        const flags = try ty.field("flags");
        try std.testing.expect(flags.repeated);
        try std.testing.expectEqual(core.Kind.bool, flags.kind);
        try std.testing.expect(flags.is_packed);
        try std.testing.expectEqual(@as(u8, 2), flags.wt);
        const nums = try ty.field("nums");
        try std.testing.expect(nums.repeated);
        try std.testing.expectEqual(core.Kind.int32, nums.kind);
        try std.testing.expect(nums.is_packed);
        try std.testing.expectEqual(@as(u8, 0), nums.elem_wt);

        try std.testing.expectEqual(core.Kind.int64, (try ty.field("i64")).kind);
        try std.testing.expectEqual(core.Kind.uint64, (try ty.field("u64")).kind);
        try std.testing.expectEqual(core.Kind.sint64, (try ty.field("s64")).kind);
        try std.testing.expectEqual(core.Kind.fixed64, (try ty.field("fx64")).kind);
        try std.testing.expectEqual(core.Kind.sfixed64, (try ty.field("sfx64")).kind);
        try std.testing.expectEqual(core.Kind.float, (try ty.field("f32")).kind);
        try std.testing.expectEqual(core.Kind.double, (try ty.field("f64")).kind);
        try std.testing.expectEqual(core.Kind.enumeration, (try ty.field("color")).kind);
        try std.testing.expectEqual(core.Kind.message, (try ty.field("inner")).kind);
        try std.testing.expectEqualStrings("structtest.Inner3", schema.core.messages[(try ty.field("inner")).msg_type.?].full_name);
        try std.testing.expect((try ty.field("str")).utf8);
        const color = &schema.core.enums[(try ty.field("color")).enum_type.?];
        try std.testing.expect(!color.closed);
        try std.testing.expectEqual(@as(i32, 2), color.by_name.get("COLOR3_GREEN").?);
        try std.testing.expectEqualStrings("COLOR3_GREEN", color.by_number.get(2).?);
    }

    // ---------------------------------------------------------- matrix2
    {
        var schema = try load(alloc, "matrix2.desc");
        defer schema.deinit();
        const ty = try schema.messageType("structtest.Scalars2");
        try std.testing.expectEqual(core.Presence.required, (try ty.field("id")).presence);
        try std.testing.expect(ty.defn().has_required);
        const inner = try schema.messageType("structtest.Inner2");
        try std.testing.expect(inner.defn().has_required);
        try std.testing.expect(ty.defn().deep_required);
        const nums = try ty.field("nums");
        try std.testing.expect(nums.repeated and !nums.is_packed);
        try std.testing.expect((try ty.field("packed_nums")).is_packed);
        try std.testing.expect(!(try ty.field("str")).utf8);
    }

    // ------------------------------------------------------- grouptest
    {
        var schema = try load(alloc, "grouptest.desc");
        defer schema.deinit();
        const ty = try schema.messageType("structtest.GroupTest");
        const inner = try ty.field("inner");
        try std.testing.expectEqual(core.Kind.group, inner.kind);
        try std.testing.expectEqual(@as(u8, 3), inner.wt);
        try std.testing.expectEqualStrings("structtest.GroupTest.Inner", schema.core.messages[inner.msg_type.?].full_name);
        try std.testing.expectEqualSlices(u8, &[_]u8{0x0b}, inner.tag.slice());
        try std.testing.expectEqualSlices(u8, &[_]u8{0x0c}, inner.tag_end.slice());
        const item = try ty.field("item");
        try std.testing.expectEqual(core.Kind.group, item.kind);
        try std.testing.expect(item.repeated);
    }

    // ------------------------------------------------------- oneoftest
    {
        var schema = try load(alloc, "oneoftest.desc");
        defer schema.deinit();
        const ty = try schema.messageType("structtest.OneOfTest");
        try std.testing.expectEqual(@as(usize, 1), ty.defn().oneof_count);
        try std.testing.expectEqual(@as(usize, 0), ty.defn().oneof_by_name.get("kind").?);
        for ([_][]const u8{ "num", "text", "sub", "blob" }) |name| {
            const f = try ty.field(name);
            try std.testing.expectEqual(@as(i32, 0), f.oneof);
            try std.testing.expectEqual(core.Presence.explicit, f.presence);
        }
        try std.testing.expectEqual(@as(i32, -1), (try ty.field("id")).oneof);
    }

    // ------------------------------------------------------- synthetic
    {
        var schema = try deepType(alloc);
        defer schema.deinit();
        const node = try schema.messageType("deep.Node");
        try std.testing.expectEqual(@as(usize, 1), node.defn().fields.len);
        const kid = &node.defn().fields[0];
        try std.testing.expectEqual(@as(?usize, 0), kid.msg_type);
        try std.testing.expectEqualStrings("deep.Node", schema.core.messages[kid.msg_type.?].full_name);
        try std.testing.expect(!kid.utf8);
        try std.testing.expect(!node.defn().has_required);
    }
}
