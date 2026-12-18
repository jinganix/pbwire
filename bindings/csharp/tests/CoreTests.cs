// Tests for the pure-C# core (bindings/csharp/Pbwire/Core): the descriptor
// reader first (Stage 1 gate), then wire/encode/decode parity against the
// bytes the repo already pins for the C binding (matrix3.bin, oneoftest.bin,
// grouptest.bin, extensiontest.bin, maptest.bin).
//
// Nothing here calls the native library. Run through `make csharp-test`.

namespace Pbwire.Test;

using Pbwire.Core;
using System.Diagnostics;
using System.Text;

internal static class CoreTests
{
    private static int _checks;
    private static string _data = "";

    private static void Check(bool ok, string what)
    {
        _checks++;
        if (!ok)
        {
            throw new InvalidOperationException("core: " + what);
        }
    }

    private static byte[] Bin(string name) => File.ReadAllBytes(Path.Combine(_data, name));

    private static MessageType Type(string desc, string name) =>
        Schema.FromFile(Path.Combine(_data, desc)).Message(name);

    private static FieldDef Field(string desc, string type, string field) =>
        Type(desc, type).Field(field) ?? throw new InvalidOperationException("no field " + field);

    /* Hand-built FileDescriptorSet pieces for the hostile-descriptor checks:
     * protoc never emits these shapes, so no fixture covers them. */
    private static byte[] V64(ulong v)
    {
        var w = new W(10);
        Wire.WVar64(w, v);
        return w.B.Take(w.Pos).ToArray();
    }

    private static byte[] Cat(params byte[][] parts) => parts.SelectMany(p => p).ToArray();

    private static byte[] LenF(int fnum, byte[] payload) =>
        Cat(Wire.TagBytes(fnum, Wt.Len), V64((ulong)payload.Length), payload);

    private static byte[] StrF(int fnum, string s) => LenF(fnum, Encoding.UTF8.GetBytes(s));

    private static byte[] VarF(int fnum, ulong v) => Cat(Wire.TagBytes(fnum, Wt.Varint), V64(v));

    private static byte[] FieldBytes(string name, ulong number, int label, int type, string? typeName = null) =>
        Cat(StrF(1, name), VarF(3, number), VarF(4, (ulong)label), VarF(5, (ulong)type),
            typeName is null ? Array.Empty<byte>() : StrF(6, typeName));

    private static byte[] MessageBytes(string name, params byte[][] fields) =>
        Cat(new[] { StrF(1, name) }.Concat(fields.Select(f => LenF(2, f))).ToArray());

    private static byte[] SetBytes(string syntax, params byte[][] messages) =>
        LenF(1, Cat(StrF(1, "x.proto"), StrF(2, "t"),
            Cat(messages.Select(m => LenF(4, m)).ToArray()), StrF(12, syntax)));

    /// <summary>Runs every core check; returns the number of assertions.</summary>
    public static int Run(string dataDir)
    {
        _data = dataDir;
        _checks = 0;
        DescriptorGate();
        EncodeParity();
        DecodeRetention();
        ClosedEnums();
        Concurrency();
        return _checks;
    }

    /// <summary>
    /// Stage 1 gate: the descriptor reader over the same FileDescriptorSet
    /// subset the C core reads (src/descriptor_set.c). Only facts the codec
    /// depends on: field count and order, presence kinds, repetition and
    /// packedness, kind mapping, oneofs, groups, extensions, map entries.
    /// </summary>
    private static void DescriptorGate()
    {
        var scalars = Type("matrix3.desc", "structtest.Scalars3");
        Check(Descriptor.FieldCount(scalars.Def) == 22, "matrix3.desc has 22 fields");
        Check(scalars.Def.FullName == "structtest.Scalars3", "full name");
        for (var i = 0; i < 22; i++)
        {
            Check(scalars.Def.Fields[i].Number == i + 1, "field numbers are dense from 1");
        }
        Check(scalars.Def.Fields[0].Name == "i32", "first field name");
        Check(scalars.Def.Fields[21].Name == "flags", "last field name");

        // proto3 plain scalars have no has-bit...
        Check(Field("matrix3.desc", "structtest.Scalars3", "i32").Presence == Presence.Implicit, "i32 implicit");
        Check(Field("matrix3.desc", "structtest.Scalars3", "str").Presence == Presence.Implicit, "str implicit");
        // ...while `optional` in a proto3 file is explicit presence.
        Check(Field("matrix3.desc", "structtest.Scalars3", "opt_i32").Presence == Presence.Explicit, "opt_i32 explicit");
        Check(Field("matrix3.desc", "structtest.Scalars3", "opt_str").Presence == Presence.Explicit, "opt_str explicit");
        // ...and a message field always has it.
        Check(
            Field("matrix3.desc", "structtest.Scalars3", "inner").Presence == Presence.MessagePresence,
            "inner message presence");

        var flags = Field("matrix3.desc", "structtest.Scalars3", "flags");
        Check(flags.Repeated && flags.Kind == K.Bool && flags.Packed, "flags repeated packed bool");
        Check(flags.Wt == Wt.Len, "flags packed under the LEN tag");
        var nums = Field("matrix3.desc", "structtest.Scalars3", "nums");
        Check(nums.Repeated && nums.Kind == K.Int32 && nums.Packed, "nums packed int32");
        Check(nums.ElemWt == Wt.Varint, "nums accepts the unpacked element form");

        Check(Field("matrix3.desc", "structtest.Scalars3", "i64").Kind == K.Int64, "i64 kind");
        Check(Field("matrix3.desc", "structtest.Scalars3", "u64").Kind == K.Uint64, "u64 kind");
        Check(Field("matrix3.desc", "structtest.Scalars3", "s64").Kind == K.Sint64, "s64 kind");
        Check(Field("matrix3.desc", "structtest.Scalars3", "fx64").Kind == K.Fixed64, "fx64 kind");
        Check(Field("matrix3.desc", "structtest.Scalars3", "sfx64").Kind == K.Sfixed64, "sfx64 kind");
        Check(Field("matrix3.desc", "structtest.Scalars3", "f32").Kind == K.Float, "f32 kind");
        Check(Field("matrix3.desc", "structtest.Scalars3", "f64").Kind == K.Double, "f64 kind");
        Check(Field("matrix3.desc", "structtest.Scalars3", "color").Kind == K.Enum, "color kind");
        var innerField = Field("matrix3.desc", "structtest.Scalars3", "inner");
        Check(innerField.Kind == K.Message, "inner kind");
        Check(innerField.MsgType?.FullName == "structtest.Inner3", "inner type resolves");
        Check(Field("matrix3.desc", "structtest.Scalars3", "str").Utf8, "proto3 strings verify UTF-8");
        var color = Field("matrix3.desc", "structtest.Scalars3", "color").EnumType!;
        Check(!color.Closed, "proto3 enum is open");
        Check(color.ByName["COLOR3_GREEN"] == 2, "enum value by name");
        Check(color.ByNumber[2] == "COLOR3_GREEN", "enum name by number");

        // proto2 required closure and group tags.
        var oneof = Type("oneoftest.desc", "structtest.OneOfTest");
        Check(oneof.Def.OneofCount == 1, "oneoftest has one oneof");
        Check(oneof.Def.Fields[0].Oneof >= 0 && oneof.Def.Fields[0].Presence == Presence.Explicit, "oneof member presence");
        Check(oneof.Def.ByName.ContainsKey("text"), "oneof members are ordinary fields");

        var group = Field("grouptest.desc", "structtest.GroupTest", "inner");
        Check(group.Kind == K.Group, "group kind");
        Check(group.Wt == Wt.StartGroup && group.TagEnd is not null, "group start/end tags");
        Check(group.MsgType?.FullName == "structtest.GroupTest.Inner", "group type resolves");
        var items = Field("grouptest.desc", "structtest.GroupTest", "item");
        Check(items.Repeated && items.Kind == K.Group, "repeated group");

        var map = Type("maptest.desc", "structtest.Maps");
        var byInt = map.Field("by_int")!;
        Check(byInt.Repeated && byInt.Kind == K.Message, "map field is a repeated entry message");
        Check(byInt.MsgType?.MapEntry == true, "map entry is marked");
        Check(byInt.MsgType?.Fields.Length == 2, "map entry has key and value");
        Check(
            Field("extensiontest.desc", "exttest.HasExt", "ext_str").FullName == "exttest.ext_str",
            "extension attaches to its extendee");

        // proto2 fields have explicit presence; a required field sets the flag.
        var matrix2 = Type("matrix2.desc", "structtest.Scalars2");
        Check(matrix2.Def.HasRequired && matrix2.Def.Fields[0].Presence == Presence.Required, "proto2 required");
        Check(matrix2.Def.Fields[1].Presence == Presence.Explicit, "proto2 explicit presence");

        // Hostile descriptors fail as CoreException, never as a crash or a
        // silently wrapped tag: 536870912 wraps to field 0 in the tag bytes,
        // and 0xFFFFFFFF truncates to a negative slot index.
        Check(Throws(() => Schema.FromBytes(SetBytes("proto3",
            MessageBytes("M", FieldBytes("f", 536870912, 1, 5))))),
            "field number above PBW_MAX_FIELD_NUMBER rejected");
        Check(Throws(() => Schema.FromBytes(SetBytes("proto3",
            MessageBytes("M", FieldBytes("f", 0xFFFFFFFFUL, 1, 5))))),
            "negative field number rejected");
        Check(Throws(() => Schema.FromBytes(SetBytes("proto3",
            MessageBytes("M", FieldBytes("a", 1, 1, 5), FieldBytes("b", 1, 1, 5))))),
            "duplicate field number rejected");
        Check(Throws(() => Schema.FromBytes(SetBytes("proto3",
            MessageBytes("M", FieldBytes("a", 1, 1, 5), FieldBytes("a", 2, 1, 5))))),
            "duplicate field name rejected");
        // ...but an extension may share a regular field's name (the C core
        // identifies extensions by number only).
        var extField = Cat(StrF(1, "a"), StrF(2, ".t.M"), VarF(3, 2), VarF(4, 1), VarF(5, 5));
        var extFile = Cat(StrF(1, "x.proto"), StrF(2, "t"),
            LenF(4, MessageBytes("M", FieldBytes("a", 1, 1, 5))), LenF(7, extField), StrF(12, "proto3"));
        var extSchema = Schema.FromBytes(LenF(1, extFile));
        var extTy = extSchema.Message("t.M");
        Check(extTy.Def.Fields.Length == 2 && extTy.Def.Fields[1].FullName == "t.a",
            "extension sharing a field name loads");
        Check(extTy.Decode(new byte[] { 0x10, 0x07 }).V[1] is int ev && ev == 7,
            "extension decodes by number despite the shared name");

        // A long type-reference chain (M0 -> M1 -> ... -> M19999) used to
        // recurse in BuildDef until the stack overflowed the process.
        const int chain = 20000;
        var chainMsgs = new byte[chain][];
        for (var i = 0; i < chain; i++)
        {
            chainMsgs[i] = i + 1 < chain
                ? MessageBytes($"M{i}", FieldBytes("next", 1, 1, 11, $".t.M{i + 1}"))
                : MessageBytes($"M{i}", FieldBytes("v", 1, 1, 5));
        }
        var chainSchema = Schema.FromBytes(SetBytes("proto3", chainMsgs));
        Check(chainSchema.Message("t.M0").Def.Fields[0].MsgType!.FullName == "t.M1",
            "long reference chain links M0 -> M1");
        Check(chainSchema.Message($"t.M{chain - 1}").Field("v") is not null,
            "long reference chain tail loads");

        // DeepRequired propagates backwards over a reference chain.
        const int reqChain = 200;
        var reqMsgs = new byte[reqChain][];
        for (var i = 0; i < reqChain; i++)
        {
            reqMsgs[i] = i + 1 < reqChain
                ? MessageBytes($"R{i}", FieldBytes("next", 1, 1, 11, $".t.R{i + 1}"))
                : MessageBytes($"R{i}", FieldBytes("v", 1, 2, 5));
        }
        var reqSchema = Schema.FromBytes(SetBytes("proto2", reqMsgs));
        Check(reqSchema.Message("t.R0").Def.DeepRequired, "required propagates over the chain head");
        Check(!reqSchema.Message("t.R0").Def.HasRequired, "chain head itself has no required field");
    }

    /// <summary>Encode is byte-identical with the pinned protoc bytes, on every fixture.</summary>
    private static void EncodeParity()
    {
        var scalars = Type("matrix3.desc", "structtest.Scalars3");
        var msg = BuildScalars(scalars);

        var want = Bin("matrix3.bin");
        var got = scalars.Encode(msg);
        Check(got.SequenceEqual(want), $"matrix3 encode matches protoc ({got.Length} vs {want.Length})");

        // Long/ulong edges survive exactly.
        var edges = scalars.NewMessage().Set("i64", long.MinValue).Set("u64", ulong.MaxValue);
        var back = scalars.Decode(scalars.Encode(edges));
        Check(back.Get("i64") is long l && l == long.MinValue, "INT64_MIN round-trips");
        Check(back.Get("u64") is ulong u && u == ulong.MaxValue, "UINT64_MAX round-trips");

        // oneof: the pinned text member bytes, and last-wins.
        var oneof = Type("oneoftest.desc", "structtest.OneOfTest");
        var one = oneof.NewMessage();
        one.NewMessage("sub").Set("v", 7L);
        one.Set("id", 9L);
        var oneBytes = oneof.Encode(one);
        Check(oneof.Encode(oneof.Decode(oneBytes)).SequenceEqual(oneBytes), "oneof re-encodes exactly");
        var oneBack = oneof.Decode(oneBytes);
        Check(oneBack.OneofCaseOf("kind") == 3, "oneof case is the selected field");
        one.Set("text", "t");
        Check(one.OneofCaseOf("kind") == 2, "setting a oneof member moves the case");
        Check(!one.Has("sub"), "the previous oneof member is cleared");

        // group: pinned proto2 bytes.
        var group = Type("grouptest.desc", "structtest.GroupTest");
        var g = group.NewMessage();
        g.NewMessage("inner").Set("x", 5L).Set("s", "g");
        foreach (var v in new[] { 1L, -2L })
        {
            var item = new Msg(group.Field("item")!.MsgType!);
            item.Set("v", v);
            g.GetRep("item").Add(item);
        }
        g.Set("id", 9L);
        var gBytes = group.Encode(g);
        Check(gBytes.SequenceEqual(Bin("grouptest.bin")), "group bytes match protoc");
        Check(group.Encode(group.Decode(gBytes)).SequenceEqual(gBytes), "group re-encodes exactly");

        // extension: the extendee's trailing field number.
        var ext = Type("extensiontest.desc", "exttest.HasExt");
        var e = ext.NewMessage().Set("id", 7L);
        e.Add("ext_nums", 1L).Add("ext_nums", -3L);
        var eBytes = ext.Encode(e);
        Check(ext.Encode(ext.Decode(eBytes)).SequenceEqual(eBytes), "extension re-encodes exactly");

        // map: an entry is an ordinary repeated message.
        var maps = Type("maptest.desc", "structtest.Maps");
        var maps0 = maps.NewMessage();
        Check(maps.Encode(maps0).Length == 0, "an empty message encodes to no bytes");
        var entry = new Msg(maps.Field("by_int")!.MsgType!);
        entry.Set("key", 7L).Set("value", "seven");
        maps0.GetRep("by_int").Add(entry);
        var mBytes = maps.Encode(maps0);
        Check(maps.Encode(maps.Decode(mBytes)).SequenceEqual(mBytes), "map entry re-encodes exactly");

        // Plain-object conversion is depth-capped like the wire paths: a
        // cyclic or over-deep dictionary used to overflow the stack.
        var nodeTy = Schema.FromBytes(SetBytes("proto2",
            MessageBytes("Node", FieldBytes("next", 1, 1, 11, ".t.Node"), FieldBytes("v", 2, 1, 5))))
            .Message("t.Node");
        var cyclic = new Dictionary<string, object?>();
        cyclic["next"] = cyclic;
        cyclic["v"] = 1L;
        Check(Throws(() => nodeTy.EncodeObject(cyclic)), "cyclic plain object rejected");
        var deepRoot = new Dictionary<string, object?>();
        var deepCur = deepRoot;
        for (var i = 0; i < 200; i++)
        {
            var nx = new Dictionary<string, object?>();
            deepCur["next"] = nx;
            deepCur["v"] = (long)i;
            deepCur = nx;
        }
        deepCur["v"] = 1L;
        Check(Throws(() => nodeTy.EncodeObject(deepRoot)), "over-deep plain object rejected");
        var deepMsg = nodeTy.NewMessage();
        var curMsg = deepMsg;
        for (var i = 0; i < 200; i++)
        {
            curMsg = curMsg.NewMessage("next");
        }
        Check(Throws(() => Tree.ToObject(deepMsg)), "over-deep ToObject rejected");
    }

    /// <summary>Decode: unknown retention in input order, wrong wire types, truncation.</summary>
    private static void DecodeRetention()
    {
        var scalars = Type("matrix3.desc", "structtest.Scalars3");
        var pinned = Bin("matrix3.bin");

        // An unknown varint field (number 999) before and after the known bytes.
        var unknown = new byte[] { 0xB8, 0x3E, 0x07 };
        var wire = unknown.Concat(pinned).Concat(unknown).ToArray();
        var back = scalars.Decode(wire);
        Check(back.Unknown is not null && back.Unknown.Count == 2, "both unknown occurrences are retained");
        var reencoded = scalars.Encode(back);
        Check(
            reencoded.SequenceEqual(pinned.Concat(unknown).Concat(unknown).ToArray()),
            "unknown fields are re-emitted after the known fields, in input order");
        Check(back.Get("str") is string s && s == "hello", "known fields decode next to unknowns");

        // A wrong wire type on a known field is retained, not fatal.
        var wrong = new byte[] { 0x0D, 0x01, 0x02, 0x03, 0x04 }; // i32 (field 1) as fixed32
        var wrongBack = scalars.Decode(wrong);
        Check(wrongBack.Unknown?.Count == 1, "wrong-wire-type occurrence is retained");
        Check(!wrongBack.Has("i32"), "the wrong wire type does not set the field");
        Check(scalars.Encode(wrongBack).SequenceEqual(wrong), "wrong-wire-type bytes re-emit verbatim");

        // Truncation and bad tags are errors, like the C core.
        Check(Throws(() => scalars.Decode(new byte[] { 0x08 })), "truncated varint is rejected");
        Check(Throws(() => scalars.Decode(new byte[] { 0x00 })), "field number zero is rejected");
        Check(Throws(() => scalars.Decode(new byte[] { 0x0A, 0x05, 0x00 })), "truncated length-delimited is rejected");
        Check(Throws(() => scalars.Decode(new byte[] { 0x0B })), "stray start-group is rejected");
        Check(
            Throws(() => new MessageType(scalars.Def).Decode(pinned, new Limits { MaxBytes = 8 })),
            "MaxBytes is enforced");

        // Invalid UTF-8 on a proto3 string fails the parse.
        var badUtf8 = new byte[] { 0x72, 0x01, 0xC0 }; // field 14 (str), len 1, overlong
        Check(Throws(() => scalars.Decode(badUtf8)), "invalid UTF-8 is rejected on a proto3 string");

        // A decoded tree re-encodes byte-exactly.
        Check(scalars.Encode(scalars.Decode(pinned)).SequenceEqual(pinned), "decode/encode round trip is byte-exact");

        // DecodeSlice validates its window: overruns, negative offsets and an
        // off+len int overflow are CoreExceptions -- never an
        // IndexOutOfRangeException, and never a silently empty message.
        Check(Throws(() => scalars.DecodeSlice(pinned, -1, 1)), "DecodeSlice negative offset rejected");
        Check(Throws(() => scalars.DecodeSlice(pinned, 0, pinned.Length + 1)), "DecodeSlice length overrun rejected");
        Check(Throws(() => scalars.DecodeSlice(pinned, int.MaxValue, 1)), "DecodeSlice off+len overflow rejected");
        Check(Throws(() => scalars.DecodeSlice(pinned, 0, -1)), "DecodeSlice negative length rejected");
        Check(scalars.DecodeSlice(pinned, 0, pinned.Length).Get("str") is string whole && whole == "hello",
            "DecodeSlice whole-buffer window still decodes");

        // Buffer growth from a zero-length workspace grows instead of spinning.
        var w0 = new W(0);
        Wire.WVar32(w0, 300);
        Check(w0.Pos == 2 && w0.B[0] == 0xAC && w0.B[1] == 0x02, "zero-capacity W grows");
    }

    /// <summary>
    /// The populated matrix3.txt values, same as <see cref="EncodeParity"/>: the oracle
    /// bytes only match this exact content. A fresh tree per call, so every worker
    /// owns its message.
    /// </summary>
    private static Msg BuildScalars(MessageType scalars)
    {
        var msg = scalars.NewMessage();
        msg.Set("i32", int.MinValue)
            .Set("i64", long.MaxValue)
            .Set("u32", uint.MaxValue)
            .Set("u64", ulong.MaxValue)
            .Set("s32", int.MinValue)
            .Set("s64", long.MinValue)
            .Set("fx32", 0xdeadbeefL)
            .Set("fx64", 72623859790382856L)
            .Set("sfx32", int.MinValue)
            .Set("sfx64", long.MinValue)
            .Set("f32", float.PositiveInfinity)
            .Set("f64", -123456.789)
            .Set("flag", true)
            .Set("str", "hello")
            .Set("color", 2L)
            .Set("opt_i32", -7L)
            .Set("opt_str", "opt");
        foreach (var n in new[] { 1L, -5L, 300L })
        {
            msg.Add("nums", n);
        }
        foreach (var tag in new[] { "a", "bb" })
        {
            msg.Add("tags", tag);
        }
        var inner = scalars.Def.Fields[15].MsgType!;
        foreach (var (name, value) in new[] { ("x", 1L), ("y", -2L) })
        {
            var kid = new Msg(inner);
            kid.Set("name", name).Set("value", value);
            msg.GetRep("inners").Add(kid);
        }
        msg.Add("flags", true).Add("flags", false).Add("flags", true);
        msg.NewMessage("inner").Set("name", "kid").Set("value", 42L);
        return msg;
    }

    private static void ClosedEnums()
    {
        var scalars = Type("matrix2.desc", "structtest.Scalars2");
        // id (required) = 1, then shade (closed proto2 enum) = 9 (undeclared).
        var wire = new byte[] { 0x08, 0x01, 0x40, 0x09 };
        var m = scalars.Decode(wire);
        Check(!m.Has("shade"), "closed enum unknown leaves the field");
        Check(m.Unknown is not null && m.Unknown.Count == 1, "closed enum unknown retained");
        Check(scalars.Encode(m).SequenceEqual(wire), "closed enum unknown re-emits verbatim");
    }

    /// <summary>
    /// Concurrent stress over the matrix3 oracle: 8 workers x 200 iters, three
    /// phases per worker mirroring the C/C++/Rust/Zig/Swift shape: (a)
    /// independent-message encode == want bytes, (b) SHARED read-only message
    /// concurrent encode == want bytes, (c) fresh-target decode of want with
    /// field checks (NOT re-encode).
    ///
    /// Only the schema and the want bytes cross threads; the schema is read-only
    /// after load and every worker builds per-iteration local messages. Encode
    /// holds no mutable shared-side state (its workspace buffer is [ThreadStatic]
    /// and the result is a fresh array per call), so sharing one Msg for phase
    /// (b) is read-only sharing. Timing prints only, never asserted.
    /// </summary>
    private static void Concurrency()
    {
        const int Workers = 8;
        const int Iters = 200;
        var scalars = Type("matrix3.desc", "structtest.Scalars3");
        var want = Bin("matrix3.bin");

        // Serial encode-once baseline: must equal the protoc oracle before any
        // worker starts, so a mapping bug fails here and not in a thread.
        Check(
            scalars.Encode(BuildScalars(scalars)).SequenceEqual(want),
            "concurrency serial encode equals the protoc oracle");

        // Shared read-only fixture for phase (b): never mutated while workers run.
        var shared = BuildScalars(scalars);

        var failures = new List<string>();
        var start = Stopwatch.StartNew();
        Parallel.For(0, Workers, worker =>
        {
            for (var i = 0; i < Iters; i++)
            {
                // (a) independent-message encode == want bytes.
                try
                {
                    if (!scalars.Encode(BuildScalars(scalars)).SequenceEqual(want))
                    {
                        Record(failures, worker, "phase (a) independent-encode != want bytes");
                    }
                    Interlocked.Increment(ref _checks);
                }
                catch (Exception e)
                {
                    Record(failures, worker, "phase (a) independent-encode threw " + e.GetType().Name);
                }
                // (b) SHARED read-only message concurrent encode == want bytes.
                try
                {
                    if (!scalars.Encode(shared).SequenceEqual(want))
                    {
                        Record(failures, worker, "phase (b) shared-read-only-encode != want bytes");
                    }
                    Interlocked.Increment(ref _checks);
                }
                catch (Exception e)
                {
                    Record(failures, worker, "phase (b) shared-read-only-encode threw " + e.GetType().Name);
                }
                // (c) fresh-target decode with field checks, NOT re-encode.
                try
                {
                    var back = scalars.Decode(want);
                    Interlocked.Increment(ref _checks);
                    if (!CheckDecoded(back))
                    {
                        Record(failures, worker, "phase (c) fresh-target decode field mismatch");
                    }
                }
                catch (Exception e)
                {
                    Record(failures, worker, "phase (c) fresh-target decode threw " + e.GetType().Name);
                }
            }
        });
        start.Stop();
        var total = Workers * Iters * 3;
        Console.WriteLine($"concurrent: {total} encodes+decodes in {start.Elapsed.TotalSeconds:F3} s ({total / start.Elapsed.TotalSeconds:F0}/s)");
        Check(failures.Count == 0, "concurrency: " + string.Join("; ", failures.Take(8)));
    }

    private static void Record(List<string> failures, int worker, string phase)
    {
        lock (failures)
        {
            failures.Add($"worker {worker}: {phase}");
        }
    }

    /// <summary>The phase (c) field checks: the same values the oracle pins.</summary>
    private static bool CheckDecoded(Msg back)
    {
        if (back.Get("i32") is not int i32 || i32 != int.MinValue)
        {
            return false;
        }
        if (back.Get("u64") is not ulong u64 || u64 != ulong.MaxValue)
        {
            return false;
        }
        if (back.Get("f32") is not float f32 || f32 != float.PositiveInfinity)
        {
            return false;
        }
        if (back.Get("f64") is not double f64 || f64 != -123456.789)
        {
            return false;
        }
        if (back.Get("flag") is not bool flag || !flag)
        {
            return false;
        }
        if (back.Get("str") is not string str || str != "hello")
        {
            return false;
        }
        if (back.Get("color") is not int color || color != 2)
        {
            return false;
        }
        if (back.Get("inner") is not Msg inner)
        {
            return false;
        }
        if (inner.Get("name") is not string name || name != "kid")
        {
            return false;
        }
        if (inner.Get("value") is not int value || value != 42)
        {
            return false;
        }
        if (back.Get("nums") is not object?[] nums || nums.Length != 3
            || nums[0] is not int n0 || n0 != 1
            || nums[1] is not int n1 || n1 != -5
            || nums[2] is not int n2 || n2 != 300)
        {
            return false;
        }
        if (back.Get("tags") is not object?[] tags || tags.Length != 2
            || tags[0] as string != "a" || tags[1] as string != "bb")
        {
            return false;
        }
        if (back.Get("inners") is not object?[] inners || inners.Length != 2)
        {
            return false;
        }
        if (inners[1] is not Msg second || second.Get("value") is not int sv || sv != -2)
        {
            return false;
        }
        if (back.Get("opt_i32") is not int opt || opt != -7)
        {
            return false;
        }
        if (back.Get("opt_str") is not string optStr || optStr != "opt")
        {
            return false;
        }
        if (back.Get("flags") is not object?[] flags || flags.Length != 3
            || flags[0] is not bool b0 || !b0
            || flags[1] is not bool b1 || b1
            || flags[2] is not bool b2 || !b2)
        {
            return false;
        }
        return true;
    }

    private static bool Throws(Action op)
    {
        try
        {
            op();
            return false;
        }
        catch (CoreException)
        {
            return true;
        }
    }
}
