"use strict";
/*
 * Encoder: one pass into a reusable buffer, fields in schema (field-number)
 * order, unknown fields appended verbatim in input order. Nested payloads use
 * a one-byte length placeholder patched afterwards, packed varint runs use
 * one size pre-pass and then branch-free writes, and untouched Raw slices
 * copy verbatim (tag included), so a decode/encode round trip is byte-exact.
 *
 * The TS twin of bindings/java/runtime/GenericCodec.encodeInto.
 */
Object.defineProperty(exports, "__esModule", { value: true });
exports.stringThreshold = stringThreshold;
exports.encodeObjectDirect = encodeObjectDirect;
exports.writerForKind = writerForKind;
exports.encode = encode;
const descriptor_1 = require("./descriptor");
const tree_1 = require("./tree");
const wire_1 = require("./wire");
/* One workspace buffer: an encode pays no allocation but the result copy.
 * A getter on the source object runs user JS mid-walk; a reentrant encode
 * would reset `pos` under the outer walk and silently corrupt its bytes, so
 * the workspace is single-entry and a reentrant call fails loudly instead. */
const WORKSPACE = new wire_1.W();
let workspaceBusy = false;
const TE = new TextEncoder();
/** Char count at and above which `TextEncoder.encodeInto` beats the JS loop
 * (measured crossover ~20-40 chars; 64 stays clearly in the win zone). */
const TE_MIN_CHARS = 64;
function stringThreshold() {
    return TE_MIN_CHARS;
}
function encodeObjectDirect(def, obj) {
    if (obj === null || typeof obj !== 'object') {
        throw new wire_1.CoreError(def.fullName + ': needs an object');
    }
    if (workspaceBusy) {
        throw new wire_1.CoreError('reentrant encode');
    }
    const w = WORKSPACE;
    workspaceBusy = true;
    try {
        w.pos = 0;
        encodeDirect(def, obj, w, 0);
        return w.b.slice(0, w.pos);
    }
    finally {
        workspaceBusy = false;
    }
}
/**
 * Fused build+encode: the `fromObject` conversion and the `encodeInto` field
 * walk in one pass over the plain object, with no `Msg` tree. Conversion and
 * error wrapping match the tree path field for field (nested conversion
 * errors wrap once per level, structural errors propagate raw), so the bytes
 * — and the failures — are identical.
 */
function encodeDirect(def, src, w, depth) {
    // Same refusal as the tree path's fromObject: a non-object nested value
    // (42, null) must fail here too, not encode as an empty message.
    if (src === null || typeof src !== 'object') {
        throw new wire_1.CoreError(def.fullName + ': needs an object');
    }
    if (depth > wire_1.MAX_DEPTH) {
        throw new wire_1.CoreError('nesting exceeds ' + wire_1.MAX_DEPTH, 4);
    }
    const noRequired = !def.hasRequired; // proto3: skip the check
    const fields = def.fields;
    // Oneof collapse happens at build time on the tree path (setSlot keeps
    // the last member in descriptor order); a direct pass cannot unwrite, so
    // each oneof's winner is found first. Only messages with oneofs pay.
    let winner = null;
    if (def.oneofCount > 0) {
        winner = new Int32Array(def.oneofCount);
        for (let s = 0; s < fields.length; s++) {
            const f = fields[s];
            if (f.oneof >= 0) {
                const v = src[f.name];
                if (v !== undefined && v !== null) {
                    winner[f.oneof] = s + 1;
                }
            }
        }
    }
    for (let s = 0; s < fields.length; s++) {
        const f = fields[s];
        const v = src[f.name];
        if (v === undefined || v === null) {
            if (!noRequired && f.presence === descriptor_1.REQUIRED) {
                throw new wire_1.CoreError('missing required field ' + def.fullName + '.' + f.name, 6);
            }
            continue;
        }
        if (winner !== null && f.oneof >= 0 && winner[f.oneof] !== s + 1) {
            continue;
        }
        if (f.repeated) {
            if (!Array.isArray(v)) {
                throw new wire_1.CoreError(def.fullName + '.' + f.name + ': needs an array');
            }
            writeDirectRep(w, def, f, v, depth);
            continue;
        }
        if (f.kind === descriptor_1.K.MESSAGE || f.kind === descriptor_1.K.GROUP) {
            writeDirectMessage(w, def, f, v, depth);
            continue;
        }
        let c;
        try {
            c = (0, tree_1.fromJs)(f, v);
        }
        catch (e) {
            throw wrapFieldError(def, f, e);
        }
        if ((0, descriptor_1.isPackable)(f.kind)) {
            // Only implicit defaults skip here; explicit defaults emit.
            if (isZero(c) && f.presence === descriptor_1.IMPLICIT) {
                continue;
            }
            writeSingularNum(w, f, c);
            continue;
        }
        // Implicit empty strings and bytes stay silent, everything else emits.
        if (f.presence === descriptor_1.IMPLICIT) {
            if (typeof c === 'string' && c.length === 0) {
                continue;
            }
            if (c instanceof Uint8Array && c.length === 0) {
                continue;
            }
        }
        if (f.kind === descriptor_1.K.STRING) {
            writeStringElement(w, f.tag, c);
        }
        else {
            (0, wire_1.wBytes)(w, f.tag, c);
        }
    }
}
/** Structural encode errors (depth, required) propagate raw, like `encodeInto`;
 * conversion errors wrap once per level, like `fromObject`. */
function wrapFieldError(def, f, e) {
    if (e instanceof wire_1.CoreError && (e.status === 4 || e.status === 6)) {
        throw e;
    }
    const why = e instanceof Error ? e.message : String(e);
    return new wire_1.CoreError(def.fullName + '.' + f.name + ': ' + why);
}
/** One repeated field straight from plain values: convert, then the shared
 * packed/unpacked writers. Packed runs convert once into a flat temp array
 * (primitives only, no `Msg`), never per element twice. */
function writeDirectRep(w, def, f, v, depth) {
    if (v.length === 0) {
        return;
    }
    if (f.kind === descriptor_1.K.MESSAGE) {
        for (let i = 0; i < v.length; i++) {
            const item = v[i];
            if (item instanceof tree_1.Msg) {
                writeMessageElement(w, f.tag, item, depth);
                continue;
            }
            try {
                framed(w, f.tag, () => encodeDirect(f.msgType, item, w, depth + 1));
            }
            catch (e) {
                throw wrapFieldError(def, f, e);
            }
        }
        return;
    }
    let arr;
    try {
        arr = new Array(v.length);
        for (let i = 0; i < v.length; i++) {
            arr[i] = (0, tree_1.fromJs)(f, v[i], depth + 1);
        }
    }
    catch (e) {
        throw wrapFieldError(def, f, e);
    }
    if ((0, descriptor_1.isPackable)(f.kind)) {
        encodeRepNum(w, f, arr);
        return;
    }
    repUnpacked(w, f, arr, depth);
}
/** One singular message/group straight from a plain value (or a `Msg`). */
function writeDirectMessage(w, def, f, v, depth) {
    if (v instanceof tree_1.Msg) {
        if (f.kind === descriptor_1.K.GROUP) {
            (0, wire_1.wTag)(w, f.tag);
            encodeInto(v, w, depth + 1);
            (0, wire_1.wTag)(w, f.tagEnd);
            return;
        }
        writeMessageElement(w, f.tag, v, depth);
        return;
    }
    if (f.kind === descriptor_1.K.GROUP) {
        // Groups are rare: build the tree and use the shared path.
        let m;
        try {
            m = (0, tree_1.fromObject)(f.msgType, v, depth + 1);
        }
        catch (e) {
            throw wrapFieldError(def, f, e);
        }
        (0, wire_1.wTag)(w, f.tag);
        encodeInto(m, w, depth + 1);
        (0, wire_1.wTag)(w, f.tagEnd);
        return;
    }
    try {
        framed(w, f.tag, () => encodeDirect(f.msgType, v, w, depth + 1));
    }
    catch (e) {
        throw wrapFieldError(def, f, e);
    }
}
function var32(size, write) {
    return {
        size: (v) => size(v),
        write: (w, v) => write(w, v),
    };
}
function var64(size, write) {
    return {
        size: (v) => size(v),
        write: (w, v) => write(w, v),
    };
}
function negVar32(w, x) {
    if (x >= 0) {
        (0, wire_1.wVar32)(w, x);
    }
    else {
        (0, wire_1.wVar64)(w, BigInt(x));
    }
}
/* One entry per packable varint kind, built once: the packed loop below
 * picks its writer once per field and then writes branch-free. */
const int32Writer = var32(wire_1.sizeInt32, negVar32);
const PACKED_VARINT = {
    [descriptor_1.K.INT32]: int32Writer,
    [descriptor_1.K.ENUM]: int32Writer,
    [descriptor_1.K.UINT32]: var32(wire_1.sizeVar32, (w, x) => (0, wire_1.wVar32)(w, x)),
    [descriptor_1.K.SINT32]: var32((x) => (0, wire_1.sizeVar32)((0, wire_1.zig32)(x)), (w, x) => (0, wire_1.wVar32)(w, (0, wire_1.zig32)(x))),
    [descriptor_1.K.INT64]: var64(wire_1.sizeVar64, (w, x) => (0, wire_1.wVar64)(w, x)),
    [descriptor_1.K.UINT64]: var64(wire_1.sizeVar64, (w, x) => (0, wire_1.wVar64)(w, x)),
    [descriptor_1.K.SINT64]: var64((x) => (0, wire_1.sizeVar64)((0, wire_1.zig64)(x)), (w, x) => (0, wire_1.wVar64)(w, (0, wire_1.zig64)(x))),
};
/** The size+write pair for a packable varint kind; throws when not packable. */
function writerForKind(kind) {
    const t = PACKED_VARINT[kind];
    if (t === undefined) {
        throw new wire_1.CoreError('not packable');
    }
    return t;
}
function encode(m) {
    if (workspaceBusy) {
        throw new wire_1.CoreError('reentrant encode');
    }
    const w = WORKSPACE;
    workspaceBusy = true;
    try {
        w.pos = 0;
        encodeInto(m, w, 0);
        return w.b.slice(0, w.pos);
    }
    finally {
        workspaceBusy = false;
    }
}
function isZero(v) {
    return v === 0 || v === 0n;
}
function encodeInto(m, w, depth) {
    if (depth > wire_1.MAX_DEPTH) {
        throw new wire_1.CoreError('nesting exceeds ' + wire_1.MAX_DEPTH, 4);
    }
    const def = m.def;
    const noRequired = !def.hasRequired; // proto3: skip the check
    const fields = def.fields;
    for (let s = 0; s < fields.length; s++) {
        const v = m.v[s];
        if (v === undefined) {
            if (!noRequired && fields[s].presence === descriptor_1.REQUIRED) {
                (0, tree_1.checkPresentRequired)(m, s); // throws
            }
            continue;
        }
        const f = fields[s];
        if (f.repeated) {
            const arr = v;
            if (arr.length === 0) {
                continue;
            }
            if ((0, descriptor_1.isPackable)(f.kind)) {
                encodeRepNum(w, f, arr);
            }
            else {
                repUnpacked(w, f, arr, depth);
            }
            continue;
        }
        if ((0, descriptor_1.isPackable)(f.kind)) {
            // Only implicit defaults skip here; explicit defaults (and
            // required) emit once set.
            if (isZero(v) && f.presence === descriptor_1.IMPLICIT) {
                continue;
            }
            writeSingularNum(w, f, v);
            continue;
        }
        // Implicit empty strings and bytes stay silent, everything else emits.
        if (f.presence === descriptor_1.IMPLICIT) {
            if (typeof v === 'string' && v.length === 0) {
                continue;
            }
            if (v instanceof Uint8Array && v.length === 0) {
                continue;
            }
        }
        writeValue(w, f, v, depth);
    }
    if (m.unknown !== null) {
        // Unknown fields last, in input order.
        for (const u of m.unknown) {
            (0, wire_1.ensure)(w, u.length);
            w.b.set(u, w.pos);
            w.pos += u.length;
        }
    }
}
/** One dispatch per repeated field; the loops below it are branch-free. */
function repUnpacked(w, f, arr, depth) {
    switch (f.kind) {
        case descriptor_1.K.MESSAGE:
            for (let i = 0; i < arr.length; i++) {
                writeMessageElement(w, f.tag, arr[i], depth);
            }
            return;
        case descriptor_1.K.STRING:
            for (let i = 0; i < arr.length; i++) {
                const e = arr[i];
                // Decoded trees hold Raw slices here: verbatim, tag included.
                if (e instanceof tree_1.Raw) {
                    writeValue(w, f, e, depth);
                }
                else {
                    writeStringElement(w, f.tag, e);
                }
            }
            return;
        case descriptor_1.K.BYTES:
            for (let i = 0; i < arr.length; i++) {
                const e = arr[i];
                if (e instanceof tree_1.Raw) {
                    writeValue(w, f, e, depth);
                }
                else {
                    (0, wire_1.wBytes)(w, f.tag, e);
                }
            }
            return;
        default:
            // Groups and unpacked numerics: rare shapes, keep the shared path.
            for (let i = 0; i < arr.length; i++) {
                writeValue(w, f, arr[i], depth);
            }
            return;
    }
}
function writeStringElement(w, tag, s) {
    if (s.length >= TE_MIN_CHARS) {
        writeStringLong(w, tag, s);
        return;
    }
    const n = (0, wire_1.utf8Length)(s);
    (0, wire_1.ensure)(w, tag.length + 5 + n);
    let p = w.pos;
    const b = w.b;
    for (let i = 0; i < tag.length; i++) {
        b[p++] = tag[i];
    }
    let x = n;
    while (x > 0x7f) {
        b[p++] = (x & 0x7f) | 0x80;
        x >>>= 7;
    }
    b[p++] = x;
    w.pos = p;
    (0, wire_1.utf8Write)(w, s);
}
/** Long strings: measure once with the JS walk, encode with the platform
 * encoder. Same bytes as `utf8Write` (lone surrogates become U+FFFD on both
 * paths); the length prefix is exact because `utf8Length` counts the same
 * replacement. */
function writeStringLong(w, tag, s) {
    const n = (0, wire_1.utf8Length)(s);
    (0, wire_1.ensure)(w, tag.length + 5 + n);
    let p = w.pos;
    const b = w.b;
    for (let i = 0; i < tag.length; i++) {
        b[p++] = tag[i];
    }
    let x = n;
    while (x > 0x7f) {
        b[p++] = (x & 0x7f) | 0x80;
        x >>>= 7;
    }
    b[p++] = x;
    w.pos = p;
    const { written } = TE.encodeInto(s, b.subarray(p, p + n));
    if (written !== n) {
        // Unreachable with matching length/write conventions; fall back
        // rather than emitting a corrupt length prefix.
        utf8WriteAt(w, s, p, n);
        return;
    }
    w.pos = p + written;
}
/** `utf8Write` of `s` at the absolute position `p`, growing the buffer to
 * exactly `p + n`. Only the defensive fallback above uses this. */
function utf8WriteAt(w, s, p, n) {
    (0, wire_1.ensure)(w, p + n - w.pos);
    w.pos = p;
    (0, wire_1.utf8Write)(w, s);
}
function framed(w, tag, body) {
    (0, wire_1.ensure)(w, tag.length + 1);
    let p = w.pos;
    const b = w.b;
    for (let i = 0; i < tag.length; i++) {
        b[p++] = tag[i];
    }
    const lp = p;
    b[p++] = 0;
    w.pos = p;
    body();
    (0, wire_1.patchLen)(w, lp);
}
function writeMessageElement(w, tag, v, depth) {
    // Inlined tag + length placeholder + patch: a repeated message
    // field is the hottest nesting shape.
    framed(w, tag, () => encodeInto(v, w, depth + 1));
}
function writeValue(w, f, v, depth) {
    if (v instanceof tree_1.Raw) {
        // Tag included: a verbatim copy stays byte-exact.
        (0, wire_1.ensure)(w, v.len);
        w.b.set(v.b.subarray(v.off, v.off + v.len), w.pos);
        w.pos += v.len;
        return;
    }
    switch (f.kind) {
        case descriptor_1.K.STRING:
            writeStringElement(w, f.tag, v);
            return;
        case descriptor_1.K.BYTES:
            (0, wire_1.wBytes)(w, f.tag, v);
            return;
        case descriptor_1.K.MESSAGE:
            writeMessageElement(w, f.tag, v, depth);
            return;
        default: {
            // K.GROUP: start tag, body, end tag.
            (0, wire_1.wTag)(w, f.tag);
            encodeInto(v, w, depth + 1);
            (0, wire_1.wTag)(w, f.tagEnd);
            return;
        }
    }
}
/** Singular numeric write: one fused tag+value call per field. */
function writeSingularNum(w, f, v) {
    switch (f.kind) {
        case descriptor_1.K.INT32:
        case descriptor_1.K.ENUM: {
            // Encode the int32 interpretation, sign-extended: the reference
            // truncates a wide varint to int32 and re-emits a negative as 10
            // bytes.
            const x = v;
            if (x >= 0) {
                (0, wire_1.wTagVar32)(w, f.tag, x);
            }
            else {
                (0, wire_1.wTagVar64)(w, f.tag, BigInt(x));
            }
            return;
        }
        case descriptor_1.K.UINT32:
            (0, wire_1.wTagVar32)(w, f.tag, v);
            return;
        case descriptor_1.K.SINT32:
            (0, wire_1.wTagVar32)(w, f.tag, (0, wire_1.zig32)(v));
            return;
        case descriptor_1.K.INT64:
        case descriptor_1.K.UINT64:
            (0, wire_1.wTagVar64)(w, f.tag, v);
            return;
        case descriptor_1.K.SINT64:
            (0, wire_1.wTagVar64)(w, f.tag, (0, wire_1.zig64)(v));
            return;
        case descriptor_1.K.BOOL:
            (0, wire_1.wTagVar32)(w, f.tag, v === 0 ? 0 : 1);
            return;
        case descriptor_1.K.FIXED32:
        case descriptor_1.K.SFIXED32:
        case descriptor_1.K.FLOAT:
            (0, wire_1.wTagFixed32)(w, f.tag, v);
            return;
        default: // K.FIXED64, K.SFIXED64, K.DOUBLE
            (0, wire_1.wTagFixed64)(w, f.tag, v);
            return;
    }
}
/** One dispatch per field; the loops below it are branch-free writes. */
function encodeRepNum(w, f, arr) {
    const n = arr.length;
    if (f.packed) {
        if (f.kind === descriptor_1.K.BOOL) {
            (0, wire_1.wTag)(w, f.tag);
            (0, wire_1.wVar32)(w, n);
            (0, wire_1.ensure)(w, n);
            for (let i = 0; i < n; i++) {
                w.b[w.pos++] = arr[i] === 0 ? 0 : 1;
            }
            return;
        }
        if (f.kind === descriptor_1.K.FIXED32 || f.kind === descriptor_1.K.SFIXED32 || f.kind === descriptor_1.K.FLOAT) {
            (0, wire_1.wTag)(w, f.tag);
            (0, wire_1.wVar32)(w, n * 4);
            (0, wire_1.ensure)(w, n * 4);
            for (let i = 0; i < n; i++) {
                const v = arr[i];
                let p = w.pos;
                const b = w.b;
                b[p++] = v & 0xff;
                b[p++] = (v >>> 8) & 0xff;
                b[p++] = (v >>> 16) & 0xff;
                b[p++] = (v >>> 24) & 0xff;
                w.pos = p;
            }
            return;
        }
        if (f.kind === descriptor_1.K.FIXED64 || f.kind === descriptor_1.K.SFIXED64 || f.kind === descriptor_1.K.DOUBLE) {
            (0, wire_1.wTag)(w, f.tag);
            (0, wire_1.wVar32)(w, n * 8);
            (0, wire_1.ensure)(w, n * 8);
            for (let i = 0; i < n; i++) {
                (0, wire_1.wFixed64)(w, arr[i]);
            }
            return;
        }
        // Varint kinds: one size pre-pass, then tag + length + branch-free
        // writes: no placeholder, no memmove.
        const t = writerForKind(f.kind);
        let len = 0;
        for (let i = 0; i < n; i++) {
            len += t.size(arr[i]);
        }
        (0, wire_1.wTag)(w, f.tag);
        (0, wire_1.wVar32)(w, len);
        (0, wire_1.ensure)(w, len);
        for (let i = 0; i < n; i++) {
            t.write(w, arr[i]);
        }
        return;
    }
    for (let i = 0; i < n; i++) {
        (0, wire_1.wTag)(w, f.tag);
        writeNumSingle(w, f.kind, arr[i]);
    }
}
function writeNumSingle(w, kind, v) {
    switch (kind) {
        case descriptor_1.K.INT32:
        case descriptor_1.K.ENUM: {
            const x = v;
            if (x >= 0) {
                (0, wire_1.wVar32)(w, x);
            }
            else {
                (0, wire_1.wVar64)(w, BigInt(x));
            }
            return;
        }
        case descriptor_1.K.UINT32:
            (0, wire_1.wVar32)(w, v);
            return;
        case descriptor_1.K.SINT32:
            (0, wire_1.wVar32)(w, (0, wire_1.zig32)(v));
            return;
        case descriptor_1.K.INT64:
        case descriptor_1.K.UINT64:
            (0, wire_1.wVar64)(w, v);
            return;
        case descriptor_1.K.SINT64:
            (0, wire_1.wVar64)(w, (0, wire_1.zig64)(v));
            return;
        case descriptor_1.K.BOOL:
            (0, wire_1.ensure)(w, 1);
            w.b[w.pos++] = v === 0 ? 0 : 1;
            return;
        case descriptor_1.K.FIXED32:
        case descriptor_1.K.SFIXED32:
        case descriptor_1.K.FLOAT:
            (0, wire_1.wFixed32)(w, v);
            return;
        default: // K.FIXED64, K.SFIXED64, K.DOUBLE
            (0, wire_1.wFixed64)(w, v);
            return;
    }
}
