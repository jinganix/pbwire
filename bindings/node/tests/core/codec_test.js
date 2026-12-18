'use strict';

/* Codec behaviour: byte equality against the fixtures the C tests pin,
 * decode/encode round trips, unknown retention (unknown numbers and
 * wrong-wire-type occurrences, input order), groups, packed runs, oneof
 * last-wins, presence, proto3 UTF-8 validation, proto2 required fields and
 * the byte/depth limits. */

const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');

const { Schema, fromObject, getField, oneofCase, rawPayload, toObject } = require('../../lib/core/schema.js');
const { CoreError } = require('../../lib/core/wire.js');
const { Msg } = require('../../lib/core/tree.js');

const data = path.join(__dirname, '..', '..', '..', 'c', 'tests', 'data');

function typeOf(file, name) {
    return Schema.fromFile(path.join(data, file)).message(name);
}

function fixture(file) {
    return new Uint8Array(fs.readFileSync(path.join(data, file)));
}

function u8(...bytes) {
    return Uint8Array.from(bytes);
}

/** Concatenates byte arrays into one input buffer. */
function cat(...parts) {
    const n = parts.reduce((acc, p) => acc + p.length, 0);
    const out = new Uint8Array(n);
    let off = 0;
    for (const p of parts) {
        out.set(p, off);
        off += p.length;
    }
    return out;
}

/* matrix3.txt: every scalar at an edge, both repeated forms, nested message. */
const matrix3 = {
    i32: -2147483648,
    i64: 9223372036854775807n,
    u32: 4294967295,
    u64: 18446744073709551615n,
    s32: -2147483648,
    s64: -9223372036854775808n,
    fx32: 3735928559,
    fx64: 72623859790382856n,
    sfx32: -2147483648,
    sfx64: -9223372036854775808n,
    f32: Infinity,
    f64: -123456.789,
    flag: true,
    str: 'hello',
    color: 2,
    inner: { name: 'kid', value: 42 },
    nums: [1, -5, 300],
    tags: ['a', 'bb'],
    inners: [
        { name: 'x', value: 1 },
        { name: 'y', value: -2 },
    ],
    opt_i32: -7,
    opt_str: 'opt',
    flags: [true, false, true],
};

test('matrix3: object -> wire is byte-identical to protoc', () => {
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    const wire = type.encodeObject(matrix3);
    assert.deepEqual(Buffer.from(wire), Buffer.from(fixture('matrix3.bin')));
});

test('matrix3: decode exposes every value and re-encodes byte-exactly', () => {
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    const bin = fixture('matrix3.bin');
    const msg = type.decode(bin);
    assert.equal(getField(msg, 'i32'), -2147483648);
    assert.equal(getField(msg, 'u32'), 4294967295);
    assert.equal(getField(msg, 'i64'), 9223372036854775807n);
    assert.equal(getField(msg, 'u64'), 18446744073709551615n);
    assert.equal(getField(msg, 's64'), -9223372036854775808n);
    assert.equal(getField(msg, 'fx64'), 72623859790382856n);
    assert.equal(getField(msg, 'sfx64'), -9223372036854775808n);
    assert.equal(getField(msg, 'f32'), Infinity);
    assert.equal(getField(msg, 'f64'), -123456.789);
    assert.equal(getField(msg, 'flag'), true);
    assert.equal(getField(msg, 'str'), 'hello');
    assert.equal(getField(msg, 'color'), 2);
    assert.deepEqual(getField(msg, 'nums'), [1, -5, 300]);
    assert.deepEqual(getField(msg, 'tags'), ['a', 'bb']);
    assert.deepEqual(getField(msg, 'flags'), [true, false, true]);
    assert.equal(getField(msg, 'opt_i32'), -7);
    assert.equal(getField(msg, 'opt_str'), 'opt');
    assert.equal(getField(getField(msg, 'inner'), 'value'), 42);
    assert.deepEqual(toObject(msg), matrix3);
    assert.deepEqual(Buffer.from(type.encode(msg)), Buffer.from(bin));
});

test('matrix2: proto2 required fields, defaults and unpacked runs', () => {
    const type = typeOf('matrix2.desc', 'structtest.Scalars2');
    const bin = fixture('matrix2.bin');
    const msg = type.decode(bin);
    assert.equal(getField(msg, 'id'), 99);
    assert.equal(getField(msg, 's64'), -1n);
    assert.equal(getField(msg, 'shade'), -2);
    assert.deepEqual(getField(msg, 'nums'), [4, 5]);
    assert.deepEqual(getField(msg, 'packed_nums'), [6, 7, 8]);
    assert.equal(getField(getField(msg, 'inner'), 'name'), 'req');
    assert.deepEqual(Buffer.from(type.encode(msg)), Buffer.from(bin));

    // A missing required field fails the decode with PBW_ERR_REQUIRED (6):
    // the first field of the fixture is `id`, so drop it.
    assert.throws(
        () => type.decode(bin.subarray(2)),
        (e) => e instanceof CoreError && e.status === 6 && /missing required field/.test(e.message),
    );
});

test('grouptest: groups decode and re-encode byte-exactly', () => {
    const type = typeOf('grouptest.desc', 'structtest.GroupTest');
    const bin = fixture('grouptest.bin');
    const msg = type.decode(bin);
    const inner = getField(msg, 'inner');
    assert.ok(inner instanceof Msg);
    assert.equal(inner.def.fullName, 'structtest.GroupTest.Inner');
    assert.equal(getField(inner, 'x'), 5);
    assert.equal(getField(inner, 's'), 'g');
    assert.deepEqual(
        getField(msg, 'item').map((g) => getField(g, 'v')),
        [1, -2],
    );
    assert.equal(getField(msg, 'id'), 9);
    assert.deepEqual(Buffer.from(type.encode(msg)), Buffer.from(bin));

    // A group that never closes is a parse failure, not a silent skip.
    // Dropping the last byte leaves a tag with no value behind it.
    assert.throws(() => type.decode(bin.subarray(0, bin.length - 1)), CoreError);
});

test('oneoftest: last member wins and the case follows', () => {
    const type = typeOf('oneoftest.desc', 'structtest.OneOfTest');
    const bin = fixture('oneoftest.bin');
    const msg = type.decode(bin);
    assert.equal(oneofCase(msg, 'kind'), 2);
    assert.equal(getField(msg, 'text'), 'hi');
    assert.equal(getField(msg, 'num'), undefined);
    assert.deepEqual(Buffer.from(type.encode(msg)), Buffer.from(bin));

    // num then text: the text member replaces the number, not merges.
    const both = u8(0x08, 0x03, 0x12, 0x02, 0x68, 0x69, 0x28, 0x01);
    const last = type.decode(both);
    assert.equal(oneofCase(last, 'kind'), 2);
    assert.equal(getField(last, 'num'), undefined);
    // Only the set member is emitted, so the cleared number is gone.
    assert.deepEqual(Buffer.from(type.encode(last)), Buffer.from(u8(0x12, 0x02, 0x68, 0x69, 0x28, 0x01)));
});

test('unknown fields are retained verbatim, in input order', () => {
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    const bin = fixture('matrix3.bin');
    // Field 99 varint 5, then field 100 length-delimited "zz".
    const unknownA = u8(0x98, 0x06, 0x05);
    const unknownB = u8(0xa2, 0x06, 0x02, 0x7a, 0x7a);
    const wire = cat(unknownA, bin, unknownB);
    const msg = type.decode(wire);
    // Known fields keep their values; both unknowns survive, in input order.
    assert.equal(getField(msg, 'str'), 'hello');
    const out = Buffer.from(type.encode(msg));
    const expected = Buffer.concat([
        Buffer.from(bin),
        Buffer.from(unknownA),
        Buffer.from(unknownB),
    ]);
    assert.deepEqual(out, expected);

    // Unknowns only, nothing dropped: a message of pure unknowns re-encodes
    // to itself.
    const only = type.decode(cat(unknownA, unknownB));
    assert.deepEqual(Buffer.from(type.encode(only)), Buffer.from(cat(unknownA, unknownB)));
});

test('a known field with the wrong wire type is retained as unknown', () => {
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    // i32 (field 1) declared varint, sent as length-delimited.
    const wrong = u8(0x0a, 0x01, 0x00);
    const msg = type.decode(wrong);
    assert.equal(getField(msg, 'i32'), undefined);
    assert.deepEqual(Buffer.from(type.encode(msg)), Buffer.from(wrong));

    // A group wire type on a scalar field is also unknown, and its body is
    // validated (field 1 start group, end group) before retention.
    const group = u8(0x0b, 0x0c);
    const kept = type.decode(group);
    assert.deepEqual(Buffer.from(type.encode(kept)), Buffer.from(group));
});

test('packed and unpacked forms are both accepted', () => {
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    // nums = 17: unpacked elements (tag 0x88 0x01) for 1 and -5.
    const unpacked = cat(
        u8(0x88, 0x01, 0x01),
        u8(0x88, 0x01, 0xfb, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01),
    );
    const msg = type.decode(unpacked);
    assert.deepEqual(getField(msg, 'nums'), [1, -5]);
    // The encoder writes the declared packed form, which is what the
    // reference emits for the same tree.
    const packed = u8(
        0x8a, 0x01, 0x0b, 0x01, // 1
        0xfb, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01, // -5, sign-extended
    );
    assert.deepEqual(Buffer.from(type.encode(msg)), Buffer.from(packed));

    // A packed run with the wrong length fails instead of reading past it.
    assert.throws(() => type.decode(u8(0x8a, 0x01, 0x02, 0x01)), CoreError);
});

test('an empty packed run leaves the field absent', () => {
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    const msg = type.decode(u8(0x8a, 0x01, 0x00));
    assert.equal(getField(msg, 'nums'), undefined);
    assert.equal(type.encode(msg).length, 0);
});

test('proto3: a wide varint that truncates to zero is an implicit zero', () => {
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    // i32 field 1 with the varint 2^32: the reference truncates to int32 0
    // and drops the field as an implicit zero, so the output is empty.
    const msg = type.decode(u8(0x08, 0x80, 0x80, 0x80, 0x80, 0x10));
    assert.equal(getField(msg, 'i32'), undefined);
    assert.equal(type.encode(msg).length, 0);
});

test('proto3 strings must be valid UTF-8; proto2 strings are passed through', () => {
    const proto3 = typeOf('matrix3.desc', 'structtest.Scalars3');
    // str = 14, one 0xFF byte.
    assert.throws(() => proto3.decode(u8(0x72, 0x01, 0xff)), /invalid UTF-8/);

    // matrix2 str is proto2: the bytes are kept and re-emitted unchanged.
    const proto2 = typeOf('matrix2.desc', 'structtest.Scalars2');
    const id = u8(0x08, 0x01);
    const str = u8(0x3a, 0x02, 0xff, 0xfe);
    const msg = proto2.decode(cat(id, str));
    assert.deepEqual(Buffer.from(type2encode(proto2, msg)), Buffer.from(cat(id, str)));
});

function type2encode(type, msg) {
    return type.encode(msg);
}

function deepType() {
    const field = [
        ...ld(1, [...Buffer.from('kid')]),
        ...vint(3, 1),
        ...vint(4, 1),
        ...vint(5, 11),
        ...ld(6, [...Buffer.from('.deep.Node')]),
    ];
    const message = [...ld(1, [...Buffer.from('Node')]), ...ld(2, field)];
    const file = [
        ...ld(1, [...Buffer.from('deep.proto')]),
        ...ld(2, [...Buffer.from('deep')]),
        ...ld(4, message),
        ...ld(12, [...Buffer.from('proto3')]),
    ];
    return Schema.fromBytes(Uint8Array.from(ld(1, file))).message('deep.Node');
}

test('limits: byte cap and nesting cap', () => {
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    const bin = fixture('matrix3.bin');
    assert.throws(
        () => type.decode(bin, { maxBytes: 10, maxDepth: 0 }),
        (e) => e instanceof CoreError && e.status === 5,
    );
    assert.deepEqual(Buffer.from(type.encode(type.decode(bin, { maxBytes: bin.length, maxDepth: 0 }))), Buffer.from(bin));

    // A self-nesting message from a synthetic descriptor: eight levels of
    // `kid` must be rejected by a cap of four and accepted by the default.
    let body = u8();
    for (let i = 0; i < 8; i++) {
        body = cat(u8(0x0a, body.length), body);
    }
    const deep = deepType();
    assert.throws(
        () => deep.decode(body, { maxBytes: 0, maxDepth: 4 }),
        (e) => e instanceof CoreError && /nesting exceeds/.test(e.message),
    );
    deep.decode(body);

    // The same cap applies to an unknown group chain, which the decoder
    // walks through skipGroup.
    let groups = u8(0x0c);
    for (let i = 0; i < 8; i++) {
        groups = cat(u8(0x0b), groups, u8(0x0c));
    }
    assert.throws(
        () => type.decode(groups, { maxBytes: 0, maxDepth: 2 }),
        (e) => e instanceof CoreError && /nesting exceeds/.test(e.message),
    );

    // Boundary pin: exactly 100 nestings decode, 101 trip the cap
    // (the C core's PBW_MAX_DEPTH).
    let atCap = u8();
    for (let i = 0; i < 100; i++) {
        atCap = Uint8Array.from(ld(1, Array.from(atCap)));
    }
    assert.doesNotThrow(() => deep.decode(atCap));
    let pastCap = u8();
    for (let i = 0; i < 101; i++) {
        pastCap = Uint8Array.from(ld(1, Array.from(pastCap)));
    }
    assert.throws(
        () => deep.decode(pastCap),
        (e) => e instanceof CoreError && e.status === 4,
    );
});

test('plain-object walks hit the nesting cap instead of the stack', () => {
    // deep.Node is self-nesting (`kid`): 100 nested levels encode on both
    // the direct and the tree path; the 101st is refused, as on the wire.
    const nest = (levels) => {
        let value = {};
        for (let i = 0; i < levels; i++) value = { kid: value };
        return value;
    };
    const deep = deepType();
    assert.doesNotThrow(() => deep.encodeObjectDirect(nest(100)));
    assert.doesNotThrow(() => deep.encodeObject(nest(100)));
    assert.throws(() => deep.encodeObjectDirect(nest(101)), /nesting exceeds/);
    assert.throws(() => deep.encodeObject(nest(101)), /nesting exceeds/);
    // A cycle through the recursive type ends at the same cap.
    const cyclic = {};
    cyclic.kid = cyclic;
    assert.throws(() => deep.encodeObject(cyclic), /nesting exceeds/);
    assert.throws(() => deep.encodeObjectDirect(cyclic), /nesting exceeds/);
    // A hand-built cyclic Msg tree is refused by toObject, not a RangeError.
    const m = deep.newMessage();
    m.v[0] = m;
    assert.throws(() => toObject(m), /nesting exceeds/);
});

test('a getter reentering the shared workspace cannot corrupt the outer encode', () => {
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    const plain = { i32: 1 };
    let innerError = null;
    Object.defineProperty(plain, 'str', { enumerable: true,
        get() {
            try { type.encodeObjectDirect({ str: 'inner' }); }
            catch (e) { innerError = e; }
            return 'outer';
        } });
    const wire = type.encodeObjectDirect(plain);
    assert.match(innerError.message, /reentrant encode/);
    // The inner call reset `pos` under the outer walk: without the guard the
    // already-written i32 bytes were silently replaced by the inner ones.
    assert.deepStrictEqual(type.decodeObjectDirect(wire),
                           { i32: 1, str: 'outer' });
});

test('maptest and extensiontest fixtures round trip', () => {
    const maps = typeOf('maptest.desc', 'structtest.Maps');
    const mapBin = fixture('maptest.bin');
    assert.deepEqual(Buffer.from(maps.encode(maps.decode(mapBin))), Buffer.from(mapBin));

    const ext = typeOf('extensiontest.desc', 'exttest.HasExt');
    const extBin = fixture('extensiontest.bin');
    const msg = ext.decode(extBin);
    assert.deepEqual(Buffer.from(ext.encode(msg)), Buffer.from(extBin));
});

test('rawPayload returns the bytes of a length-delimited field', () => {
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    const msg = type.decode(fixture('matrix3.bin'));
    // The decoded bytes field (tags[0]) is still a slice until read; read
    // the raw image through the field's type instead.
    const slot = msg.def.byName.get('str');
    const raw = msg.v[slot];
    assert.deepEqual(Buffer.from(rawPayload(raw)), Buffer.from('hello'));
    assert.equal(getField(msg, 'str'), 'hello');
});

/* A hand-built FileDescriptorSet for a self-nesting proto3 message:
 *   syntax = "proto3"; package deep; message Node { Node kid = 1; }
 * The depth test needs a recursive type and no toolchain, so the descriptor
 * is assembled here instead of shelling out to protoc. */
function varint(v) {
    const out = [];
    while (v > 0x7f) {
        out.push((v & 0x7f) | 0x80);
        v >>>= 7;
    }
    out.push(v);
    return out;
}

function ld(fnum, payload) {
    return [fnum * 8 + 2, ...varint(payload.length), ...payload];
}

function vint(fnum, v) {
    return [fnum * 8, ...varint(v)];
}

test('stage A: per-kind packed writer table pins varint sizes and bytes', () => {
    const { writerForKind } = require('../../lib/core/encode.js');
    const { W } = require('../../lib/core/wire.js');
    const { K } = require('../../lib/core/descriptor.js');
    const cases = [
        [K.INT32, 1],
        [K.INT32, -2147483648],
        [K.UINT32, 4294967295],
        [K.SINT32, -2147483648],
        [K.INT64, 9223372036854775807n],
        [K.UINT64, 18446744073709551615n],
        [K.SINT64, -9223372036854775808n],
    ];
    for (const [kind, v] of cases) {
        const t = writerForKind(kind);
        const w = new W();
        t.write(w, v);
        assert.equal(w.pos, t.size(v), `size matches bytes for ${v}`);
    }
});

test('stage A: x100-scale packed payload round-trips through the hoisted loops', () => {
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    const nums = [];
    const tags = [];
    const inners = [];
    const flags = [];
    for (let i = 0; i < 100; i++) {
        nums.push(i - 3);
        tags.push('tag');
        inners.push({ name: 'grandkid', value: i + 1 });
        flags.push(i % 2 === 0);
    }
    const obj = { ...matrix3, nums, tags, inners, flags };
    assert.deepEqual(type.decodeObject(type.encodeObject(obj)), obj);
});

test('stage B: direct encode is byte-identical to tree encode', () => {
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    const scaled = {
        ...matrix3,
        nums: Array.from({ length: 100 }, (_, i) => i - 3),
        tags: Array.from({ length: 100 }, () => 'tag'),
        inners: Array.from({ length: 100 }, (_, i) => ({ name: 'grandkid', value: i + 1 })),
        flags: Array.from({ length: 100 }, (_, i) => i % 2 === 0),
    };
    for (const obj of [matrix3, scaled]) {
        assert.deepEqual(
            Buffer.from(type.encodeObjectDirect(obj)),
            Buffer.from(type.encodeObject(obj)),
        );
    }
    assert.deepEqual(type.decodeObject(type.encodeObjectDirect(scaled)), scaled);
    // Oneof: both members set, last in descriptor order wins, like setSlot.
    const one = typeOf('oneoftest.desc', 'structtest.OneOfTest');
    const both = { num: 3, text: 'hi' };
    assert.deepEqual(
        Buffer.from(one.encodeObjectDirect(both)),
        Buffer.from(one.encodeObject(both)),
    );
    // Required: missing throws status 6 naming the field, like the tree path.
    const two = typeOf('matrix2.desc', 'structtest.Scalars2');
    assert.throws(
        () => two.encodeObjectDirect({}),
        (e) => e instanceof CoreError && e.status === 6,
    );
});

test('both paths refuse wrong-typed plain values instead of reinterpreting them', () => {
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    const one = typeOf('oneoftest.desc', 'structtest.OneOfTest');
    // Each of these used to silently become a different value on both paths
    // (3.7 -> 3, 2^31 wraps, "false" -> true, 42 -> empty bytes), and a
    // non-object nested value encoded as {} on the direct path while the
    // tree path threw. The addon refuses the same values; so does the core.
    const bad = [
        [type, { i32: 3.7 }], [type, { i32: 2147483648 }], [type, { i32: '5' }],
        [type, { u32: -1 }], [type, { flag: 1 }], [type, { flag: 'false' }],
        [type, { str: 42 }], [type, { str: {} }], [type, { f32: '1.5' }],
        [type, { i64: 9223372036854775808n }], [type, { i64: true }],
        [type, { inner: 42 }], [type, { inners: [null] }], [type, { inners: [42] }],
        [one, { blob: 42 }], [one, { blob: 'ab' }], [one, { blob: [1, 300] }],
    ];
    for (const [t, obj] of bad) {
        const label = JSON.stringify(obj, (k, v) => (typeof v === 'bigint' ? v.toString() : v));
        assert.throws(() => t.encodeObject(obj), CoreError, label);
        assert.throws(() => t.encodeObjectDirect(obj), CoreError, label);
    }
    // Values that were always legitimate keep working on both paths.
    const okBelow = { str: 'x', flag: false };
    assert.deepEqual(Buffer.from(type.encodeObjectDirect(okBelow)),
                     Buffer.from(type.encodeObject(okBelow)));
    assert.deepEqual(Buffer.from(one.encodeObjectDirect({ blob: [1, 2] })),
                     Buffer.from(one.encodeObject({ blob: Uint8Array.from([1, 2]) })));
    // A negative cap fails closed instead of silently uncapping.
    const wire = type.encodeObject({ str: 'x' });
    assert.throws(() => type.decode(wire, { maxBytes: -1, maxDepth: 0 }), /maxBytes/);
    assert.throws(() => type.decode(wire, { maxBytes: 0, maxDepth: -2 }), /maxDepth/);
});

test('stage B: TextEncoder long-string path is byte-exact', () => {
    const { stringThreshold } = require('../../lib/core/encode.js');
    assert.ok(stringThreshold() >= 16, 'a sane char threshold');
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    const longs = [
        'x'.repeat(200),
        'y'.repeat(20000),
        'héllo世界\ud83d\ude00'.repeat(100),
        '\ud800'.repeat(100),
    ];
    for (const str of longs) {
        const obj = { ...matrix3, str, tags: [str] };
        const treeBytes = Buffer.from(type.encodeObject(obj));
        assert.deepEqual(Buffer.from(type.encodeObjectDirect(obj)), treeBytes);
        // Lone surrogates are lossy on the wire (U+FFFD bytes), identically
        // on both paths: compare decodes, not against the input.
        assert.equal(
            type.decodeObject(type.encodeObjectDirect(obj)).str,
            type.decodeObject(treeBytes).str,
        );
    }
});

test('stage B: direct decode matches tree decode values', () => {
    const { tagBytes } = require('../../lib/core/wire.js');
    const type = typeOf('matrix3.desc', 'structtest.Scalars3');
    const bin = fixture('matrix3.bin');
    assert.deepEqual(type.decodeObjectDirect(bin), type.decodeObject(bin));
    // Optional presence survives the direct path.
    assert.equal(type.decodeObjectDirect(bin).opt_i32, -7);
    assert.equal(type.decodeObjectDirect(bin).opt_str, 'opt');
    // Oneof on the wire: last tag wins, like the tree decoder.
    const one = typeOf('oneoftest.desc', 'structtest.OneOfTest');
    const both = Uint8Array.from([0x08, 0x03, 0x12, 0x02, 0x68, 0x69]);
    assert.deepEqual(one.decodeObjectDirect(both), one.decodeObject(both));
    assert.equal(one.decodeObjectDirect(both).text, 'hi');
    // Non-minimal lengths, unknown fields and wrong-wire-type occurrences
    // vanish into values identically on both paths.
    const inum = type.def.fields.find((f) => f.name === 'inner').number;
    const itag = Array.from(tagBytes(inum, 2));
    const merged = Uint8Array.from([
        ...itag, 5, 0x0a, 0x01, 0x61, 0x10, 0x01, // inner {name:'a',value:1}
        ...itag, 5, 0x0a, 0x01, 0x62, 0x10, 0x02, // inner {name:'b',value:2}
        0x92, 0x01, 0x81, 0x00, 0x61, // tags[0]='a', non-minimal length
        0x98, 0x06, 0x07, // unknown field 99, varint 7
        0x7a, 0x01, 0x02, // color as LEN: wrong wire type, dropped
    ]);
    assert.deepEqual(type.decodeObjectDirect(merged), type.decodeObject(merged));
    assert.deepEqual(type.decodeObjectDirect(merged).inner, { name: 'b', value: 2 });
    // Groups decode through the direct path too.
    const gtype = typeOf('grouptest.desc', 'structtest.GroupTest');
    const gbin = fixture('grouptest.bin');
    assert.deepEqual(gtype.decodeObjectDirect(gbin), gtype.decodeObject(gbin));
    // A missing required field fails with status 6, like the tree path.
    const two = typeOf('matrix2.desc', 'structtest.Scalars2');
    assert.throws(
        () => two.decodeObjectDirect(new Uint8Array(0)),
        (e) => e instanceof CoreError && e.status === 6 && /missing required field/.test(e.message),
    );
});

test('stage C: validated-string fast decode matches utf8Decode', () => {
    const { validStringDecoder } = require('../../lib/core/decode.js');
    const { utf8Decode } = require('../../lib/core/wire.js');
    const strings = [
        '',
        'a',
        'hello',
        'héllo世界',
        'astral \ud83d\ude00 pair',
        'x'.repeat(200),
        'y'.repeat(20000),
    ];
    for (const s of strings) {
        const payload = Buffer.from(s, 'utf8');
        const b = new Uint8Array(payload.buffer, payload.byteOffset, payload.length);
        const dec = validStringDecoder(b);
        assert.equal(dec(0, payload.length), utf8Decode(b, 0, payload.length));
        assert.equal(dec(0, payload.length), s);
    }
});

test('a synthetic descriptor set loads (self-nesting message)', () => {
    const field = [
        ...ld(1, [...Buffer.from('kid')]),
        ...vint(3, 1), // number
        ...vint(4, 1), // LABEL_OPTIONAL
        ...vint(5, 11), // TYPE_MESSAGE
        ...ld(6, [...Buffer.from('.deep.Node')]),
    ];
    const message = [...ld(1, [...Buffer.from('Node')]), ...ld(2, field)];
    const file = [
        ...ld(1, [...Buffer.from('deep.proto')]),
        ...ld(2, [...Buffer.from('deep')]),
        ...ld(4, message),
        ...ld(12, [...Buffer.from('proto3')]),
    ];
    const schema = Schema.fromBytes(Uint8Array.from(ld(1, file)));
    const node = schema.message('deep.Node');
    assert.equal(node.def.fields.length, 1);
    assert.equal(node.def.fields[0].msgType, node.def, 'the field points back at Node');
});

test('closed enum unknown numbers divert to unknown fields', () => {
    const scalars = typeOf('matrix2.desc', 'structtest.Scalars2');
    // id (required) = 1, then shade (closed proto2 enum) = 9 (undeclared).
    const wire = u8(0x08, 0x01, 0x40, 0x09);
    const msg = scalars.decode(wire);
    assert.equal(getField(msg, 'shade'), undefined);
    assert.deepEqual(Buffer.from(scalars.encode(msg)), Buffer.from(wire));
    assert.equal(scalars.decodeObject(wire).shade, undefined);
    assert.equal(scalars.decodeObjectDirect(wire).shade, undefined);
    // A packed run keeps the declared values and diverts the rest, unpacked.
    const legacy = Schema.fromFile(
        path.join(__dirname, '..', 'data', 'legacy.desc'),
    ).message('legacy.Legacy');
    const packed = u8(0x12, 0x02, 0x09, 0x01); // colors: packed [9, 1]
    const tree = legacy.decode(packed);
    assert.deepEqual(toObject(tree).colors, [1]);
    assert.deepEqual(
        Buffer.from(legacy.encode(tree)),
        Buffer.from(u8(0x10, 0x01, 0x10, 0x09)),
    );
    assert.deepEqual(legacy.decodeObjectDirect(packed).colors, [1]);
});
