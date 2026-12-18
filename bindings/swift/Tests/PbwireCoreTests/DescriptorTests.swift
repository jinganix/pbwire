// Stage 1 gate for the pure-Swift core: the descriptor reader over the same
// `FileDescriptorSet` subset the C core reads (`src/descriptor_set.c`).
//
// Only facts the codec depends on: field count and order, the four presence
// kinds, repetition and packedness, kind mapping, oneofs, groups and the
// transitive required closure. Every assertion comes from a `.desc` fixture the
// C tests already pin, so the two readers cannot drift.
import XCTest

@testable import PbwireCore

final class DescriptorTests: XCTestCase {
    private static let dataDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // PbwireCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // swift
        .appendingPathComponent("../c/tests/data")

    private func load(_ file: String) throws -> Schema {
        let path = Self.dataDir.appendingPathComponent(file).path
        return try Schema(contentsOfFile: path)
    }

    private func type(_ file: String, _ name: String) throws -> MessageType {
        try load(file).message(name)
    }

    private func field(_ ty: MessageType, _ name: String) throws -> Field {
        try ty.field(name)
    }

    /// The descriptor test surface: 22 fields of `structtest.Scalars3`, the four
    /// presence kinds, proto2 requiredness, groups and oneofs.
    func testDescriptor() throws {
        // ---------------------------------------------------------- matrix3
        let ty = try type("matrix3.desc", "structtest.Scalars3")
        let def = ty.def
        XCTAssertEqual(def.fullName, "structtest.Scalars3")
        XCTAssertEqual(def.fields.count, 22, "matrix3.desc: 22 fields")
        for (i, f) in def.fields.enumerated() {
            XCTAssertEqual(f.number, UInt32(i + 1), "field \(i + 1) is numbered \(f.number)")
        }
        XCTAssertEqual(def.fields[0].name, "i32", "first field is i32")
        XCTAssertEqual(def.fields[21].name, "flags", "last field is flags")

        // proto3 plain scalars have no has-bit...
        XCTAssertEqual(try field(ty, "i32").presence, .implicit)
        XCTAssertEqual(try field(ty, "str").presence, .implicit)
        // ...while `optional` in a proto3 file is explicit presence.
        XCTAssertEqual(try field(ty, "opt_i32").presence, .explicit)
        XCTAssertEqual(try field(ty, "opt_str").presence, .explicit)
        // ...and a message field always has it.
        XCTAssertEqual(try field(ty, "inner").presence, .messagePresence)

        let flags = try field(ty, "flags")
        XCTAssertTrue(flags.repeated, "flags repeated")
        XCTAssertEqual(flags.kind, .bool, "flags is bool")
        XCTAssertTrue(flags.packed, "proto3 repeated numerics default to packed")
        XCTAssertEqual(flags.wt, 2, "a packed field encodes under the LEN tag")

        let nums = try field(ty, "nums")
        XCTAssertTrue(nums.repeated, "nums repeated")
        XCTAssertEqual(nums.kind, .int32, "nums is int32")
        XCTAssertTrue(nums.packed, "nums packed")
        XCTAssertEqual(nums.elemWt, 0, "the unpacked element form is still accepted")

        XCTAssertEqual(try field(ty, "i64").kind, .int64)
        XCTAssertEqual(try field(ty, "u64").kind, .uint64)
        XCTAssertEqual(try field(ty, "s64").kind, .sint64)
        XCTAssertEqual(try field(ty, "fx64").kind, .fixed64)
        XCTAssertEqual(try field(ty, "sfx64").kind, .sfixed64)
        XCTAssertEqual(try field(ty, "f32").kind, .float)
        XCTAssertEqual(try field(ty, "f64").kind, .double)
        XCTAssertEqual(try field(ty, "color").kind, .enumeration)
        XCTAssertEqual(try field(ty, "inner").kind, .message)
        XCTAssertEqual(
            ty.schema.messages[try field(ty, "inner").msgType!].fullName, "structtest.Inner3",
            "inner type")
        // proto3 strings verify UTF-8 on parse.
        XCTAssertTrue(try field(ty, "str").utf8, "proto3 str verifies utf8")
        // The enum is open (proto3), and its values are indexed by name.
        let color = ty.schema.enums[try field(ty, "color").enumType!]
        XCTAssertFalse(color.closed, "proto3 enum is open")
        XCTAssertEqual(color.byName["COLOR3_GREEN"], 2)
        XCTAssertEqual(color.byNumber[2], "COLOR3_GREEN")

        // ---------------------------------------------------------- matrix2
        let ty2 = try type("matrix2.desc", "structtest.Scalars2")
        XCTAssertEqual(try field(ty2, "id").presence, .required, "proto2 required")
        XCTAssertTrue(ty2.def.hasRequired, "Scalars2 has a required field")
        // Inner2.name is required, so Scalars2 is required transitively too.
        XCTAssertTrue(
            try type("matrix2.desc", "structtest.Inner2").def.hasRequired,
            "Inner2 has a required field")
        XCTAssertTrue(ty2.def.deepRequired, "Scalars2 is transitively required")

        // proto2 packs only with [packed = true].
        let p2nums = try field(ty2, "nums")
        XCTAssertTrue(p2nums.repeated && !p2nums.packed, "proto2 nums is unpacked")
        XCTAssertTrue(try field(ty2, "packed_nums").packed, "proto2 packed_nums is packed")
        // proto2 strings do not verify UTF-8.
        XCTAssertFalse(try field(ty2, "str").utf8, "proto2 str does not verify utf8")

        // ------------------------------------------------------- grouptest
        let g = try type("grouptest.desc", "structtest.GroupTest")
        let ginner = try field(g, "inner")
        XCTAssertEqual(ginner.kind, .group, "inner is a group")
        XCTAssertEqual(ginner.wt, 3, "start-group tag")
        XCTAssertEqual(
            g.schema.messages[ginner.msgType!].fullName, "structtest.GroupTest.Inner", "group type")
        XCTAssertEqual(ginner.tag.bytes, [0x0b], "start tag 0x0b")
        XCTAssertEqual(ginner.tagEnd.bytes, [0x0c], "end tag 0x0c")
        let gitem = try field(g, "item")
        XCTAssertEqual(gitem.kind, .group, "item is a group")
        XCTAssertTrue(gitem.repeated, "item is repeated")

        // ------------------------------------------------------- oneoftest
        let o = try type("oneoftest.desc", "structtest.OneOfTest")
        XCTAssertEqual(o.def.oneofCount, 1, "one oneof")
        XCTAssertEqual(o.def.oneofByName["kind"], 0, "oneof kind is slot 0")
        for name in ["num", "text", "sub", "blob"] {
            let f = try field(o, name)
            XCTAssertEqual(f.oneof, 0, "\(name) is a member of the oneof")
            XCTAssertEqual(f.presence, .explicit, "\(name) has explicit presence")
        }
        XCTAssertEqual(try field(o, "id").oneof, -1, "id is not in the oneof")

        // ------------------------------------------------------- synthetic
        let node = try deepType()
        XCTAssertEqual(node.def.fields.count, 1, "synthetic: one field")
        let kid = node.def.fields[0]
        XCTAssertEqual(kid.msgType, 0, "the field points back at Node (index 0)")
        XCTAssertEqual(node.schema.messages[kid.msgType!].fullName, "deep.Node")
        XCTAssertFalse(kid.utf8, "a message field carries no utf8 flag")
        XCTAssertFalse(node.def.hasRequired, "proto3 message has no required field")
    }

    /// Descriptor-set loads cap at 1 MiB by default, like the C core: an
    /// oversized set fails LIMIT, while an explicit uncapped limit passes the
    /// size gate (zeros skip as unknown).
    func testSchemaLoadLimits() throws {
        let big = [UInt8](repeating: 0, count: (1 << 20) + 1)
        do {
            _ = try Schema(bytes: big)
            XCTFail("an oversized descriptor set must fail with defaults")
        } catch let e as CoreError {
            XCTAssertEqual(e.status, 5, "oversized set hits LIMIT with defaults")
        }
        do {
            _ = try Schema(bytes: big, limits: Limits())
        } catch let e as CoreError {
            XCTAssertNotEqual(e.status, 5, "explicit uncapped must not hit LIMIT")
        }
    }

    /// A message field without a type name cannot link (the decoder would
    /// have no message type to build), and duplicate field numbers/names
    /// shadow each other in the slot maps: the C loader rejects both.
    func testUnlinkableAndDuplicateFieldsAreRejected() throws {
        func field(_ name: String, _ number: UInt32, _ type: UInt32, _ typeName: String?) -> [UInt8] {
            var f = ld(1, Array(name.utf8))
            f.append(contentsOf: vint(3, UInt64(number)))
            f.append(contentsOf: vint(4, 1))
            f.append(contentsOf: vint(5, UInt64(type)))
            if let typeName { f.append(contentsOf: ld(6, Array(typeName.utf8))) }
            return f
        }
        func setWith(_ fields: [[UInt8]]) -> [UInt8] {
            var msg = ld(1, Array("Node".utf8))
            for f in fields { msg.append(contentsOf: ld(2, f)) }
            var file = ld(1, Array("deep.proto".utf8))
            file.append(contentsOf: ld(2, Array("deep".utf8)))
            file.append(contentsOf: ld(4, msg))
            file.append(contentsOf: ld(12, Array("proto3".utf8)))
            return ld(1, file)
        }
        // Message-typed field with no type_name.
        XCTAssertThrowsError(try Schema(bytes: setWith([field("kid", 1, 11, nil)])))
        // Enum-typed field with no type_name, and one naming a missing enum.
        XCTAssertThrowsError(try Schema(bytes: setWith([field("e", 1, 14, nil)])))
        XCTAssertThrowsError(try Schema(bytes: setWith([field("e", 1, 14, ".deep.Nope")])))
        // Duplicate field number, then duplicate field name.
        XCTAssertThrowsError(try Schema(bytes: setWith([
            field("a", 1, 5, nil), field("b", 1, 5, nil),
        ])))
        XCTAssertThrowsError(try Schema(bytes: setWith([
            field("a", 1, 5, nil), field("a", 2, 5, nil),
        ])))
        // Two extensions sharing one name load fine (the conformance
        // suite's MessageSetCorrect declares two `message_set_extension`
        // extensions with different numbers): only the number identifies
        // an extension, like the C loader.
        func extensionField(_ number: UInt32) -> [UInt8] {
            var f = ld(1, Array("ext".utf8))
            f.append(contentsOf: ld(2, Array(".deep.Node".utf8)))
            f.append(contentsOf: vint(3, UInt64(number)))
            f.append(contentsOf: vint(4, 1))
            f.append(contentsOf: vint(5, 5))
            return f
        }
        var msgSet = ld(1, Array("Node".utf8))
        msgSet.append(contentsOf: ld(2, field("id", 1, 5, nil)))
        var fileSet = ld(1, Array("deep.proto".utf8))
        fileSet.append(contentsOf: ld(2, Array("deep".utf8)))
        fileSet.append(contentsOf: ld(4, msgSet))
        fileSet.append(contentsOf: ld(7, extensionField(100)))
        fileSet.append(contentsOf: ld(7, extensionField(101)))
        fileSet.append(contentsOf: ld(12, Array("proto2".utf8)))
        let setSchema = try Schema(bytes: ld(1, fileSet))
        XCTAssertEqual(try setSchema.message("deep.Node").def.fields.count, 3)
    }

    /// The `contentsOfFile` cap fires on the file size, before the oversized
    /// file is read into memory.
    func testOversizedFileIsRejectedBySize() throws {
        let path = NSTemporaryDirectory() + "pbwire-oversized-\(UUID().uuidString).desc"
        FileManager.default.createFile(atPath: path, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.truncate(atOffset: (1 << 20) + 1)
        try handle.close()
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertThrowsError(try Schema(contentsOfFile: path)) { error in
            XCTAssertEqual((error as? CoreError)?.status, 5)
        }
    }

    /// Field numbers past protobuf's 2^29-1 maximum (or encoded negative)
    /// are rejected at load; they cannot form a five-byte tag.
    func testFieldNumberRangeIsValidated() throws {
        for number in [UInt64(536_870_912), UInt64.max] {
            var fld = ld(1, Array("kid".utf8))
            fld.append(contentsOf: vint(3, number))
            fld.append(contentsOf: vint(4, 1))
            fld.append(contentsOf: vint(5, 11))
            fld.append(contentsOf: ld(6, Array(".deep.Node".utf8)))
            var msg = ld(1, Array("Node".utf8))
            msg.append(contentsOf: ld(2, fld))
            var file = ld(1, Array("deep.proto".utf8))
            file.append(contentsOf: ld(2, Array("deep".utf8)))
            file.append(contentsOf: ld(4, msg))
            file.append(contentsOf: ld(12, Array("proto3".utf8)))
            XCTAssertThrowsError(try Schema(bytes: ld(1, file)), "field number \(number) must fail")
        }
    }

    /// `deepRequired` propagates along a long message chain declared
    /// leaf-first (the ordering that defeats a repeated fixpoint scan):
    /// M0 -> M1 -> ... -> M1999, the last carrying a required field, all
    /// under the default 1 MiB load cap.
    func testDeepRequiredPropagatesAlongAChain() throws {
        func msgField(_ name: String, _ number: UInt32, _ target: String) -> [UInt8] {
            var f = ld(1, Array(name.utf8))
            f.append(contentsOf: vint(3, UInt64(number)))
            f.append(contentsOf: vint(4, 1))
            f.append(contentsOf: vint(5, 11))
            f.append(contentsOf: ld(6, Array(target.utf8)))
            return f
        }
        let n = 2000
        var file = ld(1, Array("chain.proto".utf8))
        file.append(contentsOf: ld(2, Array("t".utf8)))
        // proto2: `optional`/`required` labels carry presence.
        file.append(contentsOf: ld(12, Array("proto2".utf8)))
        for i in (0..<n).reversed() {
            var msg = ld(1, Array("M\(i)".utf8))
            if i + 1 < n {
                msg.append(contentsOf: ld(2, msgField("next", 1, ".t.M\(i + 1)")))
            } else {
                var req = ld(1, Array("id".utf8))
                req.append(contentsOf: vint(3, 1))
                req.append(contentsOf: vint(4, 2)) // LABEL_REQUIRED
                req.append(contentsOf: vint(5, 5)) // TYPE_INT32
                msg.append(contentsOf: ld(2, req))
            }
            file.append(contentsOf: ld(4, msg))
        }
        let schema = try Schema(bytes: ld(1, file))
        XCTAssertTrue(try schema.message("t.M\(n - 1)").def.hasRequired)
        XCTAssertTrue(
            try schema.message("t.M0").def.deepRequired,
            "required-ness reaches the head of the chain")
        XCTAssertTrue(try schema.message("t.M\(n / 2)").def.deepRequired)
    }

    // ------------------------------------------------------------ fixtures

    private func varint(_ v: UInt64) -> [UInt8] {
        var x = v
        var out: [UInt8] = []
        while x > 0x7f {
            out.append(UInt8(truncatingIfNeeded: x) & 0x7f | 0x80)
            x >>= 7
        }
        out.append(UInt8(x))
        return out
    }

    private func ld(_ fnum: UInt32, _ payload: [UInt8]) -> [UInt8] {
        var out = varint(UInt64(fnum) * 8 + 2)
        out.append(contentsOf: varint(UInt64(payload.count)))
        out.append(contentsOf: payload)
        return out
    }

    private func vint(_ fnum: UInt32, _ v: UInt64) -> [UInt8] {
        var out = varint(UInt64(fnum) * 8)
        out.append(contentsOf: varint(v))
        return out
    }

    /// A hand-built `FileDescriptorSet` for a self-nesting proto3 message:
    /// `syntax = "proto3"; package deep; message Node { Node kid = 1; }`.
    private func deepType() throws -> MessageType {
        var fld = ld(1, Array("kid".utf8))
        fld.append(contentsOf: vint(3, 1))  // number
        fld.append(contentsOf: vint(4, 1))  // label optional
        fld.append(contentsOf: vint(5, 11))  // type message
        fld.append(contentsOf: ld(6, Array(".deep.Node".utf8)))
        var msg = ld(1, Array("Node".utf8))
        msg.append(contentsOf: ld(2, fld))
        var file = ld(1, Array("deep.proto".utf8))
        file.append(contentsOf: ld(2, Array("deep".utf8)))
        file.append(contentsOf: ld(4, msg))
        file.append(contentsOf: ld(12, Array("proto3".utf8)))
        let set = ld(1, file)
        let schema = try Schema(bytes: set, limits: Limits())
        return try schema.message("deep.Node")
    }
}
