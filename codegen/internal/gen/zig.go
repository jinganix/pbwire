package gen

import (
	"encoding/base64"
	"fmt"
	"strings"

	"pbwire-codegen/internal/model"

	"google.golang.org/protobuf/reflect/protoreflect"
)

// zigFiles emits one Zig file: generated structs over the Zig static-link runtime
// (runtime/pbwire.zig: Schema/Message/Field). The descriptor set travels
// embedded, so no .desc file is needed at use time. Oneof members are plain
// optionals. Slices decoded from the wire are dupe'd with the caller's
// allocator.
func zigFiles(f *model.File, opt Options) []File {
	// Models and schema part ways: structs in one file, the embedded
	// descriptor set plus its loader in the other. model=false leaves the
	// schema file for dynamic-only users. Loading stays explicit (there is
	// no implicit registry to gate), so register is accepted and ignored;
	// registry gates the whole-file message list plus a preload check.
	var files []File
	if opt.Model {
		var b strings.Builder
		b.WriteString(header(f, "Generated structs over the Zig static-link runtime (Schema/Message)."))
		b.WriteString("const std = @import(\"std\");\n")
		b.WriteString("const pbwire = @import(\"pbwire\");\n")
		for _, imp := range f.Imports {
			fmt.Fprintf(&b, "const %s = @import(\"%s.zig\");\n", zigIdent(stem(imp.Path)), stem(imp.Path))
		}
		b.WriteString("\n")
		// The in-place arm's row type is spelled FieldPlan in the table below,
		// so the generated file reads as a table, not a qualified expression.
		b.WriteString("const FieldPlan = pbwire.FieldPlan;\n\n")
		for _, e := range f.Enums {
			fmt.Fprintf(&b, "// %s\n", e.Full)
			fmt.Fprintf(&b, "pub const %s = enum(i32) {\n", className(f, e.Name))
			for _, v := range e.Values {
				fmt.Fprintf(&b, "    %s = %d,\n", v.Name, v.Number)
			}
			b.WriteString("};\n\n")
		}
		byLocal := map[string]*model.Message{}
		for i := range f.Messages {
			byLocal[f.Messages[i].Name] = &f.Messages[i]
		}
		for _, m := range f.Messages {
			writeZigMessage(&b, f, m)
			if p, ok := zigLayoutPlanOf(f, m, byLocal, map[string]bool{}); ok {
				writeZigLayout(&b, p, m.Full)
			}
		}
		files = append(files, File{Name: base(f) + ".zig", Content: b.String()})
	}
	var meta strings.Builder
	meta.WriteString(header(f, "Embedded descriptor set plus its loader: the schema side of the generated model."))
	meta.WriteString("const pbwire = @import(\"pbwire\");\n\n")
	meta.WriteString("const DESC: []const u8 = \"")
	raw, _ := base64.StdEncoding.DecodeString(opt.DescSetB64)
	for _, v := range raw {
		fmt.Fprintf(&meta, "\\x%02x", v)
	}
	meta.WriteString("\";\n\n")
	meta.WriteString("pub fn loadSchema() pbwire.Error!pbwire.Schema {\n")
	meta.WriteString("    return pbwire.Schema.fromBytes(DESC);\n}\n")
	if opt.Registry {
		meta.WriteString("\n/// Every message in this file, for whole-schema pre-registration.\n")
		meta.WriteString("pub const MESSAGE_NAMES: []const []const u8 = &.{\n")
		for _, m := range f.Messages {
			fmt.Fprintf(&meta, "    \"%s\",\n", m.Full)
		}
		meta.WriteString("};\n\n")
		meta.WriteString("/// Resolves every message type, so a broken set fails fast.\n")
		meta.WriteString("pub fn preload(schema: *const pbwire.Schema) pbwire.Error!void {\n")
		meta.WriteString("    for (MESSAGE_NAMES) |n| {\n")
		meta.WriteString("        _ = try schema.messageType(n);\n")
		meta.WriteString("    }\n")
		meta.WriteString("}\n")
	}
	files = append(files, File{Name: base(f) + "_meta.zig", Content: meta.String()})
	return files
}

// zigReserved are the identifiers a sibling import alias cannot take: the Zig
// keywords (a dep file named struct.proto) and the two runtime aliases.
var zigReserved = map[string]bool{
	"addrspace": true, "align": true, "allowzero": true, "and": true,
	"anyframe": true, "anytype": true, "asm": true, "async": true,
	"await": true, "break": true, "callconv": true, "catch": true,
	"comptime": true, "const": true, "continue": true, "defer": true,
	"else": true, "enum": true, "errdefer": true, "error": true,
	"export": true, "extern": true, "fn": true, "for": true, "if": true,
	"inline": true, "linksection": true, "noalias": true, "noinline": true,
	"nosuspend": true, "opaque": true, "or": true, "orelse": true,
	"packed": true, "pbwire": true, "pub": true, "resume": true,
	"return": true, "std": true, "struct": true, "suspend": true,
	"switch": true, "test": true, "threadlocal": true, "try": true,
	"union": true, "unreachable": true, "usingnamespace": true,
	"var": true, "volatile": true, "while": true,
}

// zigIdent keeps a derived identifier usable (Zig has no raw identifiers).
func zigIdent(name string) string {
	var b strings.Builder
	for _, r := range name {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') ||
			(r >= '0' && r <= '9') || r == '_' {
			b.WriteRune(r)
		} else {
			b.WriteRune('_')
		}
	}
	s := b.String()
	if s == "" {
		return "gen"
	}
	if zigReserved[s] {
		return s + "_pbwire"
	}
	return s
}

// zigMsg names the struct for a message field: the sibling module's type
// when foreign (imported above), this file's own otherwise.
func zigMsg(f *model.File, field model.Field) string {
	if field.Import != "" {
		if imp := findImport(f, field.Import); imp != nil {
			return zigIdent(stem(imp.Path)) + "." + imp.Prefix + "_" + field.Message
		}
	}
	return className(f, field.Message)
}

func zigType(f *model.File, field model.Field) string {
	if field.Message != "" {
		return zigMsg(f, field)
	}
	switch field.Kind {
	case protoreflect.Int32Kind, protoreflect.Sint32Kind, protoreflect.Sfixed32Kind:
		return "i32"
	case protoreflect.Int64Kind, protoreflect.Sint64Kind, protoreflect.Sfixed64Kind:
		return "i64"
	case protoreflect.Uint32Kind, protoreflect.Fixed32Kind:
		return "u32"
	case protoreflect.Uint64Kind, protoreflect.Fixed64Kind:
		return "u64"
	case protoreflect.FloatKind:
		return "f32"
	case protoreflect.DoubleKind:
		return "f64"
	case protoreflect.BoolKind:
		return "bool"
	case protoreflect.StringKind, protoreflect.BytesKind:
		return "[]const u8"
	case protoreflect.EnumKind:
		if field.Enum != "" {
			return className(f, field.Enum)
		}
		return "i32"
	default:
		return "i64"
	}
}

// zigProp is the Zig struct field name; `type` is a keyword, so it moves
// aside (the proto name in quotes is unchanged).
func zigProp(field model.Field) string {
	if field.Name == "type" {
		return "type_"
	}
	return field.Name
}

func zigFieldType(f *model.File, field model.Field) string {
	t := zigType(f, field)
	if field.Repeated {
		return "[]const " + t
	}
	if field.Message != "" || field.NeedsHas {
		return "?" + t
	}
	return t
}

func zigZero(t string) string {
	switch t {
	case "i32", "i64", "u32", "u64":
		return "0"
	case "f32", "f64":
		return "0"
	case "bool":
		return "false"
	case "[]const u8":
		return "\"\""
	default:
		if strings.HasPrefix(t, "[]const ") {
			return "&[_]u8{}"
		}
		if strings.HasPrefix(t, "?") {
			return "null"
		}
		return "0"
	}
}

func writeZigMessage(b *strings.Builder, f *model.File, m model.Message) {
	cls := className(f, m.Name)
	fmt.Fprintf(b, "// %s\n", m.Full)
	fmt.Fprintf(b, "pub const %s = struct {\n", cls)
	for _, field := range m.Fields {
		if field.Skip != "" {
			fmt.Fprintf(b, "    // skipped %s: %s\n", field.Name, field.Skip)
			continue
		}
		ft := zigFieldType(f, field)
		prop := zigProp(field)
		if field.Repeated {
			fmt.Fprintf(b, "    %s: %s = &[_]%s{},\n", prop, ft, zigType(f, field))
		} else if field.Message != "" || field.NeedsHas {
			fmt.Fprintf(b, "    %s: %s = null,\n", prop, ft)
		} else {
			fmt.Fprintf(b, "    %s: %s = %s,\n", prop, ft, zigDefault(f, field))
		}
	}
	b.WriteString("\n")
	// Zig 0.17 rejects `_ = x` for a parameter that is used, and rejects
	// unused named parameters: anonymous `_ : T` discards exactly the
	// parameters this message never touches.
	hasMsg, needsAlloc, hasField := false, false, false
	for _, field := range m.Fields {
		if field.Skip != "" {
			continue
		}
		hasField = true
		if field.Message != "" {
			hasMsg = true
		}
		if field.Repeated || field.Message != "" || field.Kind == protoreflect.StringKind || field.Kind == protoreflect.BytesKind {
			needsAlloc = true
		}
	}
	fillAlloc, fillSchema, fillMsg, fillTy, fillSelf := "_ : std.mem.Allocator", "_ : *const pbwire.Schema", "msg: *pbwire.Message", "ty: pbwire.MessageType", "self: *const "+cls
	if hasMsg {
		fillAlloc = "allocator: std.mem.Allocator"
		fillSchema = "schema: *const pbwire.Schema"
	}
	if !hasField {
		fillMsg = "_ : *pbwire.Message"
		fillTy = "_ : pbwire.MessageType"
		fillSelf = "_ : *const " + cls
	}
	loadAlloc, loadSchema, loadMsg, loadTy := "allocator: std.mem.Allocator", "schema: *const pbwire.Schema", "msg: *const pbwire.Message", "ty: pbwire.MessageType"
	if !needsAlloc {
		loadAlloc = "_ : std.mem.Allocator"
	}
	if !hasMsg {
		loadSchema = "_ : *const pbwire.Schema"
	}
	if !hasField {
		loadMsg = "_ : *const pbwire.Message"
		loadTy = "_ : pbwire.MessageType"
	}
	// encode fills a dynamic message and returns wire bytes.
	fmt.Fprintf(b, "    pub fn encode(self: *const %s, allocator: std.mem.Allocator, schema: *const pbwire.Schema) ![]u8 {\n", cls)
	fmt.Fprintf(b, "        const ty = try schema.messageType(%q);\n", m.Full)
	b.WriteString("        var msg = try ty.newMessage();\n")
	b.WriteString("        defer msg.deinit();\n")
	b.WriteString("        try self.fill(allocator, schema, &msg, ty);\n")
	b.WriteString("        return msg.encode(allocator);\n")
	b.WriteString("    }\n\n")
	fmt.Fprintf(b, "    pub fn fill(%s, %s, %s, %s, %s) !void {\n", fillSelf, fillAlloc, fillSchema, fillMsg, fillTy)
	for _, field := range m.Fields {
		if field.Skip != "" {
			continue
		}
		writeZigFill(b, f, field)
	}
	b.WriteString("    }\n\n")
	fmt.Fprintf(b, "    pub fn decode(allocator: std.mem.Allocator, schema: *const pbwire.Schema, wire: []const u8) !%s {\n", cls)
	fmt.Fprintf(b, "        const ty = try schema.messageType(%q);\n", m.Full)
	b.WriteString("        var msg = try ty.decode(wire);\n")
	b.WriteString("        defer msg.deinit();\n")
	b.WriteString("        return load(allocator, schema, &msg, ty);\n")
	b.WriteString("    }\n\n")
	fmt.Fprintf(b, "    pub fn load(%s, %s, %s, %s) !%s {\n", loadAlloc, loadSchema, loadMsg, loadTy, cls)
	if hasField {
		b.WriteString("        var out: " + cls + " = .{};\n")
		if needsAlloc {
			// A failed load (OOM, or a schema missing a later field) must
			// free what earlier fields already duped into `out`.
			b.WriteString("        errdefer out.deinit(allocator);\n")
		}
	} else {
		b.WriteString("        const out: " + cls + " = .{};\n")
	}
	for _, field := range m.Fields {
		if field.Skip != "" {
			continue
		}
		writeZigLoad(b, f, field)
	}
	b.WriteString("        return out;\n")
	b.WriteString("    }\n\n")
	writeZigDeinit(b, f, m, cls)
	b.WriteString("};\n\n")
}

// writeZigDeinit emits the struct's ownership inverse: free every slice
// and duped string load() may have stored, recursively for submessages.
// Zero-valued fields (the .{} defaults load starts from) free nothing:
// empty slices are skipped by length, absent optionals by the if.
func writeZigDeinit(b *strings.Builder, f *model.File, m model.Message, cls string) {
	fmt.Fprintf(b, "    pub fn deinit(self: *const %s, allocator: std.mem.Allocator) void {\n", cls)
	usesAlloc := false
	for _, field := range m.Fields {
		if field.Skip == "" && (field.Repeated || field.Message != "" || field.Kind == protoreflect.StringKind || field.Kind == protoreflect.BytesKind) {
			usesAlloc = true
		}
	}
	if !usesAlloc {
		b.WriteString("        _ = allocator;\n")
	}
	for _, field := range m.Fields {
		if field.Skip != "" {
			continue
		}
		name := zigProp(field)
		switch {
		case field.Repeated && field.Message != "":
			fmt.Fprintf(b, "        for (self.%s) |el| el.deinit(allocator);\n", name)
			fmt.Fprintf(b, "        if (self.%s.len > 0) allocator.free(self.%s);\n", name, name)
		case field.Repeated && (field.Kind == protoreflect.StringKind || field.Kind == protoreflect.BytesKind):
			fmt.Fprintf(b, "        for (self.%s) |el| { if (el.len > 0) allocator.free(el); }\n", name)
			fmt.Fprintf(b, "        if (self.%s.len > 0) allocator.free(self.%s);\n", name, name)
		case field.Repeated:
			fmt.Fprintf(b, "        if (self.%s.len > 0) allocator.free(self.%s);\n", name, name)
		case field.Message != "":
			fmt.Fprintf(b, "        if (self.%s) |v| v.deinit(allocator);\n", name)
		case field.Kind == protoreflect.StringKind || field.Kind == protoreflect.BytesKind:
			if field.NeedsHas {
				fmt.Fprintf(b, "        if (self.%s) |v| { if (v.len > 0) allocator.free(v); }\n", name)
			} else {
				fmt.Fprintf(b, "        if (self.%s.len > 0) allocator.free(self.%s);\n", name, name)
			}
		}
	}
	b.WriteString("    }\n")
}

func writeZigFill(b *strings.Builder, f *model.File, field model.Field) {
	name := zigProp(field)
	proto := field.Name
	switch {
	case field.Message != "" && !field.Repeated:
		fmt.Fprintf(b, "        if (self.%s) |v| {\n", name)
		fmt.Fprintf(b, "            const f = try ty.field(%q);\n", proto)
		b.WriteString("            var sub = try msg.setMessage(f);\n")
		fmt.Fprintf(b, "            const sty = try schema.messageType(%q);\n", zigFullName(f, field))
		b.WriteString("            try v.fill(allocator, schema, &sub, sty);\n")
		b.WriteString("        }\n")
	case field.Message != "" && field.Repeated:
		fmt.Fprintf(b, "        for (self.%s) |v| {\n", name)
		fmt.Fprintf(b, "            const f = try ty.field(%q);\n", proto)
		b.WriteString("            var sub = try msg.setMessage(f);\n")
		fmt.Fprintf(b, "            const sty = try schema.messageType(%q);\n", zigFullName(f, field))
		b.WriteString("            try v.fill(allocator, schema, &sub, sty);\n")
		b.WriteString("        }\n")
	case field.Repeated:
		fmt.Fprintf(b, "        {\n")
		fmt.Fprintf(b, "            const f = try ty.field(%q);\n", proto)
		fmt.Fprintf(b, "            for (self.%s) |v| { try %s; }\n", name, zigSetScalar(field, "msg", "f", "v"))
		b.WriteString("        }\n")
	case field.NeedsHas:
		fmt.Fprintf(b, "        if (self.%s) |v| {\n", name)
		fmt.Fprintf(b, "            const f = try ty.field(%q);\n", proto)
		fmt.Fprintf(b, "            try %s;\n", zigSetScalar(field, "msg", "f", "v"))
		b.WriteString("        }\n")
	case field.Required:
		fmt.Fprintf(b, "        {\n")
		fmt.Fprintf(b, "            const f = try ty.field(%q);\n", proto)
		fmt.Fprintf(b, "            try %s;\n", zigSetScalar(field, "msg", "f", zigSelf(field)))
		b.WriteString("        }\n")
	default:
		// Proto3 implicit: zero stays off the wire.
		fmt.Fprintf(b, "        %s\n", zigGuard(field, proto))
	}
}

func zigSelf(field model.Field) string {
	return "self." + zigProp(field)
}

// zigDefault is the default value for a non-optional struct field.
// Enum fields default to their first enumerator (an integer zero may not
// be a valid value); everything else uses the type zero.
func zigDefault(f *model.File, field model.Field) string {
	if field.Kind == protoreflect.EnumKind && field.Enum != "" {
		for _, e := range f.Enums {
			if e.Name == field.Enum && len(e.Values) > 0 {
				return "." + e.Values[0].Name
			}
		}
	}
	return zigZero(zigFieldType(f, field))
}

// zigGuard renders the write guard for an implicit-presence scalar.
func zigGuard(field model.Field, proto string) string {
	cond := ""
	switch field.Kind {
	case protoreflect.BoolKind:
		cond = "self." + zigProp(field)
	case protoreflect.StringKind, protoreflect.BytesKind:
		cond = "self." + zigProp(field) + ".len > 0"
	case protoreflect.EnumKind:
		cond = "@intFromEnum(self." + zigProp(field) + ") != 0"
	default:
		cond = "self." + zigProp(field) + " != 0"
	}
	return "if (" + cond + ") {\n" +
		"            const f = try ty.field(\"" + proto + "\");\n" +
		"            try " + zigSetScalar(field, "msg", "f", zigSelf(field)) + ";\n" +
		"        }"
}

// zigSetScalar renders one setter call for a scalar value expression.
func zigSetScalar(field model.Field, msg, f, src string) string {
	switch field.Kind {
	case protoreflect.BoolKind:
		return fmt.Sprintf("%s.setBool(%s, %s)", msg, f, src)
	case protoreflect.FloatKind:
		return fmt.Sprintf("%s.setF32(%s, %s)", msg, f, src)
	case protoreflect.DoubleKind:
		return fmt.Sprintf("%s.setF64(%s, %s)", msg, f, src)
	case protoreflect.StringKind:
		return fmt.Sprintf("%s.setStr(%s, %s)", msg, f, src)
	case protoreflect.BytesKind:
		return fmt.Sprintf("%s.setBytes(%s, %s)", msg, f, src)
	case protoreflect.EnumKind:
		return fmt.Sprintf("%s.setI64(%s, @intCast(@intFromEnum(%s)))", msg, f, src)
	default:
		// Every integer kind: raw 64-bit bits. u64 wraps with a
		// bit-cast (values above maxInt(i64) cannot @intCast).
		if field.Kind == protoreflect.Uint64Kind || field.Kind == protoreflect.Fixed64Kind {
			return fmt.Sprintf("%s.setI64(%s, @bitCast(%s))", msg, f, src)
		}
		return fmt.Sprintf("%s.setI64(%s, @intCast(%s))", msg, f, src)
	}
}

func writeZigLoad(b *strings.Builder, f *model.File, field model.Field) {
	name := zigProp(field)
	proto := field.Name
	switch {
	case field.Message != "" && !field.Repeated:
		fmt.Fprintf(b, "        {\n")
		fmt.Fprintf(b, "            const f = try ty.field(%q);\n", proto)
		b.WriteString("            if (msg.getMessage(f)) |sub| {\n")
		fmt.Fprintf(b, "                const sty = try schema.messageType(%q);\n", zigFullName(f, field))
		fmt.Fprintf(b, "                out.%s = try %s.load(allocator, schema, &sub, sty);\n", name, zigType(f, field))
		b.WriteString("            }\n")
		b.WriteString("        }\n")
	case field.Message != "" && field.Repeated:
		fmt.Fprintf(b, "        {\n")
		fmt.Fprintf(b, "            const f = try ty.field(%q);\n", proto)
		b.WriteString("            if (msg.value(f)) |v| {\n")
		fmt.Fprintf(b, "                const sty = try schema.messageType(%q);\n", zigFullName(f, field))
		// Zeroed and stored in `out` before filling, so a failed element
		// load leaves deinit() a safe, fully-owned slice to free.
		fmt.Fprintf(b, "                var xs = try allocator.alloc(%s, v.len());\n", zigType(f, field))
		fmt.Fprintf(b, "                @memset(xs, std.mem.zeroes(%s));\n", zigType(f, field))
		fmt.Fprintf(b, "                out.%s = xs;\n", name)
		b.WriteString("                for (0..v.len()) |i| {\n")
		b.WriteString("                    if (v.at(i)) |item| {\n")
		b.WriteString("                        if (item.asMessage()) |sub| {\n")
		fmt.Fprintf(b, "                            xs[i] = try %s.load(allocator, schema, &sub, sty);\n", zigType(f, field))
		b.WriteString("                        }\n")
		b.WriteString("                    }\n")
		b.WriteString("                }\n")
		b.WriteString("            }\n")
		b.WriteString("        }\n")
	case field.Repeated:
		fmt.Fprintf(b, "        {\n")
		fmt.Fprintf(b, "            const f = try ty.field(%q);\n", proto)
		b.WriteString("            if (msg.value(f)) |v| {\n")
		// Zeroed and stored in `out` before filling, so a failed element
		// dupe leaves deinit() a safe, fully-owned slice to free.
		fmt.Fprintf(b, "                var xs = try allocator.alloc(%s, v.len());\n", zigType(f, field))
		fmt.Fprintf(b, "                @memset(xs, std.mem.zeroes(%s));\n", zigType(f, field))
		fmt.Fprintf(b, "                out.%s = xs;\n", name)
		b.WriteString("                for (0..v.len()) |i| {\n")
		b.WriteString("                    if (v.at(i)) |item| {\n")
		fmt.Fprintf(b, "                        xs[i] = %s;\n", zigItemLoad(f, field, "item"))
		b.WriteString("                    }\n")
		b.WriteString("                }\n")
		b.WriteString("            }\n")
		b.WriteString("        }\n")
	case field.NeedsHas:
		fmt.Fprintf(b, "        {\n")
		fmt.Fprintf(b, "            const f = try ty.field(%q);\n", proto)
		fmt.Fprintf(b, "            if (msg.has(f)) { out.%s = %s; }\n", name, zigGetOwned(f, field, "msg", "f"))
		b.WriteString("        }\n")
	default:
		fmt.Fprintf(b, "        {\n")
		fmt.Fprintf(b, "            const f = try ty.field(%q);\n", proto)
		fmt.Fprintf(b, "            out.%s = %s;\n", name, zigGetOwned(f, field, "msg", "f"))
		b.WriteString("        }\n")
	}
}

// zigGetOwned loads a singular field, dupe'ing strings/bytes into allocator
// memory (the wire view borrows the decoded tree, which the caller frees).
func zigGetOwned(file *model.File, field model.Field, msg, f string) string {
	switch field.Kind {
	case protoreflect.StringKind, protoreflect.BytesKind:
		return fmt.Sprintf("(if (%s.getStr(%s)) |s| try allocator.dupe(u8, s) else \"\")", msg, f)
	default:
		return zigGetScalar(file, field, msg, f)
	}
}

// zigI32 renders the i64 -> i32 narrowing. Wire values for 32-bit fields
// may arrive zero-extended (fixed32) or sign-extended (varint): truncate
// to 32 bits first, then reinterpret, so both survive.
func zigI32(src string) string {
	return fmt.Sprintf("@as(i32, @truncate(%s))", src)
}

// zigItemLoad renders one repeated-item load from a list Value. Enum
// items go through std.enums.fromInt with the first enumerator as the
// fallback: @enumFromInt traps (in Debug builds) on a wire value the
// schema does not declare, and forward-compatible enums carry those.
func zigItemLoad(file *model.File, field model.Field, src string) string {
	switch field.Kind {
	case protoreflect.BoolKind:
		return fmt.Sprintf("%s.asBool()", src)
	case protoreflect.FloatKind:
		return fmt.Sprintf("%s.asF32()", src)
	case protoreflect.DoubleKind:
		return fmt.Sprintf("%s.asF64()", src)
	case protoreflect.StringKind, protoreflect.BytesKind:
		return fmt.Sprintf("(if (%s.asStr()) |s| try allocator.dupe(u8, s) else \"\")", src)
	case protoreflect.EnumKind:
		if field.Enum != "" {
			return fmt.Sprintf("std.enums.fromInt(%s, @as(i32, @truncate(%s.asI64()))) orelse %s", zigType(file, field), src, zigDefault(file, field))
		}
		return fmt.Sprintf("@intCast(%s.asI64())", src)
	case protoreflect.Int32Kind, protoreflect.Sint32Kind, protoreflect.Sfixed32Kind:
		return zigI32(fmt.Sprintf("%s.asI64()", src))
	default:
		// Raw 64-bit bits; u64 wraps with a bit-cast.
		if field.Kind == protoreflect.Uint64Kind || field.Kind == protoreflect.Fixed64Kind {
			return fmt.Sprintf("@bitCast(%s.asI64())", src)
		}
		return fmt.Sprintf("@intCast(%s.asI64())", src)
	}
}

// zigFullName resolves the fully qualified proto name of a message field
// from the same file's message table (the neutral model only carries the
// local class name).
func zigFullName(f *model.File, field model.Field) string {
	for _, m := range f.Messages {
		if m.Name == field.Message {
			return m.Full
		}
	}
	// Foreign refs resolve by fully qualified proto name in the embedded
	// schema (the dep file carries the same shape).
	if field.Full != "" {
		return field.Full
	}
	return field.Message
}

func zigGetScalar(file *model.File, field model.Field, msg, f string) string {
	switch field.Kind {
	case protoreflect.BoolKind:
		return fmt.Sprintf("%s.getBool(%s)", msg, f)
	case protoreflect.FloatKind:
		return fmt.Sprintf("%s.getF32(%s)", msg, f)
	case protoreflect.DoubleKind:
		return fmt.Sprintf("%s.getF64(%s)", msg, f)
	case protoreflect.StringKind, protoreflect.BytesKind:
		return fmt.Sprintf("(%s.getStr(%s) orelse \"\")", msg, f)
	case protoreflect.EnumKind:
		if field.Enum != "" {
			return fmt.Sprintf("std.enums.fromInt(%s, @as(i32, @truncate(%s.getI64(%s)))) orelse %s", zigType(file, field), msg, f, zigDefault(file, field))
		}
		return fmt.Sprintf("@intCast(%s.getI64(%s))", msg, f)
	case protoreflect.Int32Kind, protoreflect.Sint32Kind, protoreflect.Sfixed32Kind:
		return zigI32(fmt.Sprintf("%s.getI64(%s)", msg, f))
	default:
		// Raw 64-bit bits; u64 wraps with a bit-cast.
		if field.Kind == protoreflect.Uint64Kind || field.Kind == protoreflect.Fixed64Kind {
			return fmt.Sprintf("@bitCast(%s.getI64(%s))", msg, f)
		}
		return fmt.Sprintf("@intCast(%s.getI64(%s))", msg, f)
	}
}

/* ------------------------------------------------------------ flat layout */

// The in-place arm (plan 10): every message the C struct codec can express
// gets an `extern struct` mirror whose slots are exactly that codec's image,
// plus a comptime FieldPlan row table. Offsets are computed here with C's
// struct rules and asserted beside the table with `@offsetOf`, so an offset
// the compiler disagrees with fails the build instead of producing bytes.
// Slot sizes assume a 64-bit target: on any other target the assertions are a
// compile error, loudly, rather than a silently wrong image.
type zigLayoutSlot struct {
	name   string
	typ    string
	offset int
	size   int
	align  int
}

type zigLayoutRow struct {
	name   string
	number int
	kind   string
	offset int
	has    int
	count  int
	cs     int
	child  string // `pbwire.ChildPlan{ ... }`, "" for no child
	flags  []string
}

type zigLayoutPlan struct {
	name  string
	slots []zigLayoutSlot
	rows  []zigLayoutRow
	size  int
}

// zigLayoutKind maps one field kind to its mirror slot and the field's wire
// kind. The finer variants (sint32 vs sfixed32) share a C storage slot but
// carry different wire tags, so the row kind names the proto kind, not the
// slot.
func zigLayoutKind(field model.Field) (kind, slot string, size, align int, ok bool) {
	switch field.Kind {
	case protoreflect.Int32Kind:
		return "int32", "i32", 4, 4, true
	case protoreflect.Sint32Kind:
		return "sint32", "i32", 4, 4, true
	case protoreflect.Sfixed32Kind:
		return "sfixed32", "i32", 4, 4, true
	case protoreflect.Int64Kind:
		return "int64", "i64", 8, 8, true
	case protoreflect.Sint64Kind:
		return "sint64", "i64", 8, 8, true
	case protoreflect.Sfixed64Kind:
		return "sfixed64", "i64", 8, 8, true
	case protoreflect.Uint32Kind:
		return "uint32", "u32", 4, 4, true
	case protoreflect.Fixed32Kind:
		return "fixed32", "u32", 4, 4, true
	case protoreflect.Uint64Kind:
		return "uint64", "u64", 8, 8, true
	case protoreflect.Fixed64Kind:
		return "fixed64", "u64", 8, 8, true
	case protoreflect.BoolKind:
		// One byte, never a Zig bool: a decoder byte can never be invalid.
		return "boolean", "u8", 1, 1, true
	case protoreflect.FloatKind:
		return "float", "f32", 4, 4, true
	case protoreflect.DoubleKind:
		return "double", "f64", 8, 8, true
	case protoreflect.EnumKind:
		return "enumeration", "i32", 4, 4, true
	case protoreflect.StringKind:
		return "string", "?[*:0]const u8", 8, 8, true
	case protoreflect.BytesKind:
		return "bytes", "pbwire.Bytes", 16, 8, true
	case protoreflect.MessageKind:
		return "message", "message", 8, 8, true
	case protoreflect.GroupKind:
		return "group", "group", 8, 8, true
	}
	return "", "", 0, 0, false
}

// zigMirrorName is the mirror type of a message: the model's local name plus
// Mirror, so it cannot collide with the struct the same file emits.
func zigMirrorName(local string) string { return local + "Mirror" }

// zigMirrorRef is the mirror type expression of a message-typed field: the
// sibling module's type when foreign, this file's otherwise.
func zigMirrorRef(f *model.File, field model.Field) string {
	if field.Import != "" {
		if imp := findImport(f, field.Import); imp != nil {
			return zigIdent(stem(imp.Path)) + "." + zigMirrorName(field.Message)
		}
	}
	return zigMirrorName(field.Message)
}

// zigSlotType is the mirror slot of one field (singular). A message slot is a
// pointer to the child image; a string is a NUL-terminated pointer; bytes are
// the core's inline pointer+length.
func zigSlotType(f *model.File, field model.Field) (string, int, int) {
	_, slot, size, align, _ := zigLayoutKind(field)
	if field.Message != "" {
		return "?*" + zigMirrorRef(f, field), size, align
	}
	return slot, size, align
}

// zigLayoutSlotZero is the zero value of one mirror slot: a mirror is a plain
// image, so an all-zero image is a valid empty message.
func zigLayoutSlotZero(typ string) string {
	if typ == "pbwire.Bytes" {
		return "std.mem.zeroes(pbwire.Bytes)"
	}
	if strings.HasPrefix(typ, "?") {
		return "null"
	}
	return "0"
}

// zigLayoutSlotOf appends one slot at natural alignment and returns its offset.
func (p *zigLayoutPlan) add(name, typ string, size, align int) int {
	off := 0
	for _, s := range p.slots {
		if end := s.offset + s.size; end > off {
			off = end
		}
	}
	off = (off + align - 1) / align * align
	p.slots = append(p.slots, zigLayoutSlot{name: name, typ: typ, offset: off, size: size, align: align})
	if end := off + size; end > p.size {
		p.size = end
	}
	return off
}

// zigLayoutPlanOf builds one message's mirror and rows, or reports it as not
// expressible. A skipped field, an unknown kind, or a child that is itself not
// expressible (including a reference cycle) means the message has no mirror.
func zigLayoutPlanOf(f *model.File, m model.Message, byLocal map[string]*model.Message, seen map[string]bool) (*zigLayoutPlan, bool) {
	if seen[m.Name] {
		return nil, false // a cycle: the row tables would reference each other
	}
	seen[m.Name] = true
	defer delete(seen, m.Name)
	for _, field := range m.Fields {
		if field.Skip != "" {
			return nil, false
		}
		if _, _, _, _, ok := zigLayoutKind(field); !ok {
			return nil, false
		}
		if field.Message == "" || field.Import != "" {
			continue
		}
		cn, ok := byLocal[field.Message]
		if !ok {
			return nil, false
		}
		if _, ok := zigLayoutPlanOf(f, *cn, byLocal, seen); !ok {
			return nil, false
		}
	}
	p := &zigLayoutPlan{name: zigMirrorName(m.Name)}
	taken := map[string]bool{}
	caseOf := map[string]int{}
	unique := func(name string) string {
		for taken[name] {
			name += "0"
		}
		taken[name] = true
		return name
	}
	for _, field := range m.Fields {
		slotName := unique(zigProp(field))
		kind, _, size, align, _ := zigLayoutKind(field)
		child := ""
		if field.Message != "" {
			ref := zigMirrorRef(f, field)
			child = fmt.Sprintf("pbwire.ChildPlan{ .full_name = %q, .fields = &%s.fields, .size = @sizeOf(%s) }",
				zigFullName(f, field), ref, ref)
		}
		if field.Repeated {
			elem, _, _ := zigSlotType(f, field)
			if field.Message != "" {
				elem = zigMirrorRef(f, field)
			}
			off := p.add(slotName, "?[*]"+elem, 8, 8)
			count := p.add(unique(slotName+"_count"), "usize", 8, 8)
			var flags []string
			flags = append(flags, "repeated")
			if field.Packed {
				flags = append(flags, "packed")
			}
			p.rows = append(p.rows, zigLayoutRow{
				name: field.Name, number: int(field.Number), kind: kind,
				offset: off, count: count, child: child, flags: flags,
			})
			continue
		}
		cs := 0
		var flags []string
		if field.Oneof != "" {
			caseSlot, ok := caseOf[field.Oneof]
			if !ok {
				caseSlot = p.add(unique(field.Oneof+"_case"), "u32", 4, 4)
				caseOf[field.Oneof] = caseSlot
			}
			cs = caseSlot
			flags = append(flags, "oneof")
		}
		slot, _, _ := zigSlotType(f, field)
		off := p.add(slotName, slot, size, align)
		has := 0
		// A pointer-shaped slot is absent when NULL, a oneof uses its case
		// word; every other optional scalar needs the 4-byte has flag.
		pointer := field.Kind == protoreflect.StringKind || field.Kind == protoreflect.BytesKind ||
			field.Kind == protoreflect.MessageKind || field.Kind == protoreflect.GroupKind
		if field.Oneof == "" && (field.NeedsHas || field.Required) && !pointer {
			has = p.add(unique("has_"+field.Name), "i32", 4, 4)
		}
		if field.Required {
			flags = append(flags, "required")
		}
		p.rows = append(p.rows, zigLayoutRow{
			name: field.Name, number: int(field.Number), kind: kind,
			offset: off, has: has, cs: cs, child: child, flags: flags,
		})
	}
	// An extern struct is padded to its strictest alignment; the mirror size
	// (the repeated child array stride) must include that tail padding.
	align := 1
	for _, s := range p.slots {
		if s.align > align {
			align = s.align
		}
	}
	p.size = (p.size + align - 1) / align * align
	return p, true
}

// writeZigLayout emits one message's extern-struct mirror, its FieldPlan
// table and the comptime offset/size assertions that prove the table.
func writeZigLayout(b *strings.Builder, p *zigLayoutPlan, full string) {
	fmt.Fprintf(b, "\n/// %s as a flat native image: one C struct-codec call reads and writes it in\n/// place. Every offset below is asserted at comptime.\n", full)
	fmt.Fprintf(b, "pub const %s = extern struct {\n", p.name)
	for _, s := range p.slots {
		fmt.Fprintf(b, "    %s: %s = %s,\n", s.name, s.typ, zigLayoutSlotZero(s.typ))
	}
	b.WriteString("\n    /// Field plan rows: slot offset and has/count/oneof offsets. The\n    /// comptime block below proves every offset.\n")
	b.WriteString("    pub const fields = [_]FieldPlan{\n")
	for _, r := range p.rows {
		fmt.Fprintf(b, "        .{ .number = %d, .kind = .%s", r.number, r.kind)
		for _, flag := range r.flags {
			if flag == "packed" {
				flag = "is_packed"
			}
			b.WriteString(", ." + flag + " = true")
		}
		fmt.Fprintf(b, ", .offset = %d", r.offset)
		if r.has != 0 {
			fmt.Fprintf(b, ", .has = %d", r.has)
		}
		if r.count != 0 {
			fmt.Fprintf(b, ", .count = %d", r.count)
		}
		if r.cs != 0 {
			fmt.Fprintf(b, ", .cs = %d", r.cs)
		}
		if r.child != "" {
			b.WriteString(", .child = " + r.child)
		}
		b.WriteString(" },\n")
	}
	b.WriteString("    };\n")
	fmt.Fprintf(b, "    pub const plan = pbwire.InPlace(@This(), %q, &fields);\n", full)
	b.WriteString("};\n")
	b.WriteString("\ncomptime {\n")
	for _, s := range p.slots {
		fmt.Fprintf(b, "    std.debug.assert(@offsetOf(%s, %q) == %d);\n", p.name, s.name, s.offset)
	}
	fmt.Fprintf(b, "    std.debug.assert(@sizeOf(%s) == %d);\n", p.name, p.size)
	b.WriteString("}\n\n")
}
