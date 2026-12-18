import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Self-check for the Java binding: plain assertions, no framework, no
 * dependencies. Exits 0 when every check passes.
 *
 * <p>Run it with the descriptor-set fixture:
 * {@code java --enable-native-access=ALL-UNNAMED -Dpbwire.library=... -cp out TestPbwire tests/data/sample.desc}
 */
public final class TestPbwire {
    private static int checks;

    private TestPbwire() {
    }

    public static void main(String[] args) throws IOException {
        String descriptorSet = args.length > 0 ? args[0] : "tests/data/sample.desc";

        try (Schema schema = Schema.fromFile(descriptorSet)) {
            check(schema.message("pbwire.test.Sample").name().equals("pbwire.test.Sample"), "descriptor set loads");
            roundTrip(schema);
            byteExactReEncode(schema);
            utf8Validation(schema);
            absentFields(schema);
            nested(schema);
            doubleClose(schema);
            unknownField(schema);
            malformedWire(schema);
            unknownPreserved(schema);
            nullValueSet(schema);
            unpackedRepeated(schema);
            singularMerge(schema);
            retainCap(schema);
            threads(schema);
        }

        try (Schema fromBytes = Schema.fromBytes(Files.readAllBytes(Path.of(descriptorSet)))) {
            check(fromBytes.message("pbwire.test.Inner").name().equals("pbwire.test.Inner"),
                    "descriptor set loads from bytes");
        }

        schemaError();
        hostileLength();
        hostileDescriptorFields();
        deepTypeChain();
        requiredChain();
        streamFeedOverflow();
        bufferLimits();
        schemaLoadLimits();
        System.out.println(checks + " checks passed");
    }

    private static void roundTrip(Schema schema) {
        MessageType sample = schema.message("pbwire.test.Sample");
        try (Message message = sample.newMessage()) {
            message.set("int32_field", -42)
                    .set("int64_field", 1L << 40)
                    .set("uint32_field", 4000000000L)
                    .set("uint64_field", Long.MAX_VALUE)
                    .set("sint32_field", -7)
                    .set("bool_field", true)
                    .set("float_field", 1.5)
                    .set("double_field", 2.25)
                    .set("string_field", "héllo")
                    .set("bytes_field", new byte[] {1, 2, 3})
                    .set("color", 2)
                    .set("numbers", 1)
                    .set("numbers", 2)
                    .set("numbers", 3);

            byte[] wire = message.encode();
            check(wire.length > 0, "encode writes bytes");

            try (Message decoded = sample.decode(wire)) {
                check(decoded.type().name().equals("pbwire.test.Sample"), "decoded message type");
                check(decoded.getInt("int32_field") == -42, "int32 round trip");
                check(decoded.getLong("int64_field") == 1L << 40, "int64 round trip");
                check(decoded.getLong("uint32_field") == 4000000000L, "uint32 round trip");
                check(decoded.getLong("uint64_field") == Long.MAX_VALUE, "uint64 round trip");
                check(decoded.getInt("sint32_field") == -7, "sint32 round trip");
                check(decoded.getBool("bool_field"), "bool round trip");
                check(decoded.getFloat("float_field") == 1.5f, "float round trip");
                check(decoded.getDouble("double_field") == 2.25, "double round trip");
                check("héllo".equals(decoded.getString("string_field")), "string round trip");
                check(Arrays.equals(new byte[] {1, 2, 3}, decoded.getBytes("bytes_field")), "bytes round trip");
                check(decoded.getInt("color") == 2, "enum round trip");
                check(decoded.getList("numbers").equals(List.of(1L, 2L, 3L)), "repeated round trip");
                check(decoded.get("int32_field").equals(-42L), "get by name");
                check(decoded.get(1).equals(-42L), "get by number");
                check(decoded.get("numbers").equals(List.of(1L, 2L, 3L)), "get() on a repeated field reads that field");
                check(decoded.get(13).equals(List.of(1L, 2L, 3L)), "get(number) on a repeated field reads that field");
                check(decoded.has("string_field"), "has() sees a set field");
            }
        }
    }

    /** proto3 `string` values are validated on parse, like the reference. */
    private static void utf8Validation(Schema schema) {
        MessageType sample = schema.message("pbwire.test.Sample");
        // string_field(9) = one 0xFF byte, bytes_field(10) = one 0xFF byte
        byte[] badString = {0x4A, 0x01, (byte) 0xFF};
        byte[] badBytes = {0x52, 0x01, (byte) 0xFF};
        byte[] goodString = {0x4A, 0x02, (byte) 0xC3, (byte) 0xA9};
        check(!decodes(sample, badString), "proto3 string with invalid UTF-8 is rejected");
        check(decodes(sample, badBytes), "bytes field is never UTF-8 checked");
        check(decodes(sample, goodString), "valid UTF-8 string decodes");
    }

    private static boolean decodes(MessageType type, byte[] wire) {
        try (Message m = type.decode(wire)) {
            return true;
        } catch (RuntimeException e) {
            return false;
        }
    }

    private static void byteExactReEncode(Schema schema) {
        MessageType sample = schema.message("pbwire.test.Sample");
        Message message = sample.newMessage().set("string_field", "x").set("int32_field", 9).set("numbers", 4);
        byte[] wire = message.encode();
        message.close();
        try (Message decoded = sample.decode(wire)) {
            check(Arrays.equals(wire, decoded.encode()), "re-encode of decoded bytes is byte exact");
        }
    }

    private static void absentFields(Schema schema) {
        MessageType sample = schema.message("pbwire.test.Sample");
        try (Message empty = sample.newMessage()) {
            check(!empty.has("int32_field"), "absent field is not present");
            check(empty.get("int32_field") == null, "absent field reads null");
            check(empty.getLong("int32_field") == 0, "absent integer reads 0");
            check(empty.getString("string_field") == null, "absent string reads null");
            check(empty.getBytes("bytes_field") == null, "absent bytes reads null");
            check(empty.getMessage("inner") == null, "absent message reads null");
            check(empty.getList("numbers").isEmpty(), "absent repeated reads empty");
            check(empty.encode().length == 0, "empty message encodes to nothing");

            empty.set("int32_field", 5);
            check(empty.has("int32_field"), "set marks the field present");
            empty.clear("int32_field");
            check(!empty.has("int32_field"), "clear drops presence");
        }
    }

    private static void nested(Schema schema) {
        MessageType sample = schema.message("pbwire.test.Sample");
        try (Message message = sample.newMessage()) {
            message.newMessage("inner").set("x", 7).set("tag", "in");
            message.newMessage("inners").set("x", 1);
            message.newMessage("inners").set("x", 2);

            try (Message decoded = sample.decode(message.encode())) {
                check(decoded.getMessage("inner").getLong("x") == 7, "nested int round trip");
                check("in".equals(decoded.getMessage("inner").getString("tag")), "nested string round trip");
                check(decoded.getMessage("inner").type().name().equals("pbwire.test.Inner"), "nested type name");

                List<Object> inners = decoded.getList("inners");
                check(inners.size() == 2, "repeated message count");
                check(((Message) inners.get(0)).getLong("x") == 1, "repeated message item 0");
                check(((Message) inners.get(1)).getLong("x") == 2, "repeated message item 1");

                decoded.getMessage("inner").set("x", 8);
                check(decoded.getMessage("inner").getLong("x") == 8, "nested view writes into the tree");
            }
        }
    }

    private static void doubleClose(Schema schema) {
        MessageType sample = schema.message("pbwire.test.Sample");
        Message message = sample.newMessage().set("int32_field", 1);
        Message child = message.newMessage("inner");
        message.close();
        message.close();
        check(true, "double close is a no-op");

        try {
            message.getLong("int32_field");
            check(false, "a closed message must throw");
        } catch (IllegalStateException expected) {
            check(true, "a closed message throws");
        }
        try {
            child.getLong("x");
            check(false, "a child view of a closed tree must throw");
        } catch (IllegalStateException expected) {
            check(true, "a child view of a closed tree throws");
        }
    }

    private static void unknownField(Schema schema) {
        MessageType sample = schema.message("pbwire.test.Sample");
        try (Message message = sample.newMessage()) {
            try {
                message.set("no_such_field", 1);
                check(false, "an unknown field name must fail");
            } catch (PbwireException expected) {
                check(expected.getMessage().contains("no_such_field"), "the error names the field: " + expected);
            }
            try {
                message.set("int32_field", "not a number");
                check(false, "a wrong value type must fail");
            } catch (PbwireException expected) {
                check(expected.getMessage().contains("needs a string"), "the error names the want: " + expected);
            }
        }
    }

    private static void malformedWire(Schema schema) {
        MessageType sample = schema.message("pbwire.test.Sample");
        byte[] reference;
        try (Message message = sampleMessage(sample)) {
            reference = message.encode();
        }
        // A truncated payload, a lone tag, field 0 and a wire type above 5
        // must all fail (Python/Ruby already pin these; Java did not).
        byte[][] bad = {
            Arrays.copyOf(reference, reference.length - 1),
            new byte[] {0x08},
            new byte[] {0x00},
            new byte[] {0x0f},
        };
        for (byte[] wire : bad) {
            try (Message ignored = sample.decode(wire)) {
                check(false, "malformed wire must fail");
            } catch (PbwireException expected) {
                check(true, "malformed wire fails");
            }
        }
    }

    private static void unknownPreserved(Schema schema) {
        MessageType sample = schema.message("pbwire.test.Sample");
        byte[] reference;
        try (Message message = sampleMessage(sample)) {
            reference = message.encode();
        }
        // Field 111, varint 1: unknown to the schema, kept verbatim.
        byte[] withUnknown = Arrays.copyOf(reference, reference.length + 3);
        withUnknown[reference.length] = (byte) 0xF8;
        withUnknown[reference.length + 1] = 0x06;
        withUnknown[reference.length + 2] = 0x01;
        try (Message decoded = sample.decode(withUnknown)) {
            check(Arrays.equals(withUnknown, decoded.encode()),
                    "unknown fields survive a decode/encode round trip");
            check(decoded.getInt("int32_field") == -42, "known fields still read");
        }
    }

    private static void unpackedRepeated(Schema schema) {
        MessageType sample = schema.message("pbwire.test.Sample");
        // Field 13 (numbers) is packed in the schema, but every protobuf
        // parser also accepts the unpacked element form (Ruby pins this).
        byte[] unpacked = new byte[] {0x68, 0x01, 0x68, 0x02, 0x68, 0x03};
        try (Message decoded = sample.decode(unpacked)) {
            check(decoded.getList("numbers").equals(List.of(1L, 2L, 3L)),
                    "unpacked occurrences of a packed field are accepted");
        }
    }

    private static void singularMerge(Schema schema) {
        MessageType sample = schema.message("pbwire.test.Sample");
        // Field 12 (inner) seen twice merges instead of replacing
        // (Python pins this on its own fixture).
        byte[] wire = new byte[] {
            0x62, 0x02, 0x08, 0x07, // inner.x = 7
            0x62, 0x04, 0x12, 0x02, 0x69, 0x6e, // inner.tag = "in"
        };
        try (Message decoded = sample.decode(wire)) {
            check(decoded.getMessage("inner").getLong("x") == 7, "merged int survives");
            check("in".equals(decoded.getMessage("inner").getString("tag")),
                    "merged string survives");
        }
    }

    private static void retainCap(Schema schema) {
        MessageType sample = schema.message("pbwire.test.Sample");
        char[] big = new char[4096];
        java.util.Arrays.fill(big, 'x');
        String payload = new String(big);
        byte[] before;
        byte[] after;

        try (Message message = sample.newMessage().set("string_field", payload)) {
            before = message.encode();
        }
        // A 64-byte ceiling drops the 4 KB buffer yet encodes identical bytes.
        PbCodec.setRetainCap(64);
        try (Message message = sample.newMessage().set("string_field", payload)) {
            after = message.encode();
            check(java.util.Arrays.equals(before, after), "retain cap keeps bytes exact");
        }
        // Zero keeps nothing and still encodes.
        PbCodec.setRetainCap(0);
        try (Message message = sample.newMessage().set("string_field", payload)) {
            check(java.util.Arrays.equals(before, message.encode()), "retain cap 0 keeps nothing yet encodes");
        }
        PbCodec.setRetainCap(1 << 20);
    }

    /**
     * A loaded schema and its message types are read-only, so threads can share
     * them; only a message (and the per-thread encode workspace) is confined.
     * 4 workers x 2000 iters, three phases per worker: (a) independent-message
     * encode == want bytes, (b) SHARED read-only message concurrent encode ==
     * want bytes (the codec never mutates the tree on encode: lazy slices copy
     * verbatim, the string cache lives in the ThreadLocal workspace), (c)
     * fresh-target decode of want with field checks, NOT re-encode. Only the
     * schema type, the shared message and the want bytes cross threads; every
     * worker owns its other messages. Timing prints only, never asserted;
     * failures name the worker and the phase.
     */
    private static void threads(Schema schema) {
        MessageType sample = schema.message("pbwire.test.Sample");
        byte[] reference;
        try (Message message = sampleMessage(sample)) {
            reference = message.encode();
        }
        // Serial oracle pin: must hold before any worker starts, so a mapping
        // bug fails here and not in a thread.
        try (Message built = sampleMessage(sample)) {
            check(Arrays.equals(built.encode(), reference), "serial encode is the oracle");
        }
        // 1-thread throughput baseline (print only).
        int serialIters = 2_000;
        long serialStart = System.nanoTime();
        for (int i = 0; i < serialIters; i++) {
            try (Message built = sampleMessage(sample)) {
                built.encode();
            }
        }
        double serialSecs = (System.nanoTime() - serialStart) / 1e9;
        // Shared read-only fixture for phase (b): filled once here, never
        // mutated while workers run, closed after they join.
        Message shared = sampleMessage(sample);
        ExecutorService pool = Executors.newFixedThreadPool(4);
        List<String> problems = java.util.Collections.synchronizedList(new java.util.ArrayList<>());
        CountDownLatch done = new CountDownLatch(4);
        long start = System.nanoTime();
        for (int thread = 0; thread < 4; thread++) {
            final int worker = thread;
            pool.execute(() -> {
                try {
                    for (int i = 0; i < 2_000; i++) {
                        try (Message built = sampleMessage(sample)) {
                            if (!Arrays.equals(built.encode(), reference)) {
                                problems.add("worker " + worker + ": phase (a) independent-encode != want bytes");
                            }
                        } catch (RuntimeException e) {
                            problems.add("worker " + worker + ": phase (a) threw " + e.getClass().getSimpleName());
                        }
                        try {
                            if (!Arrays.equals(shared.encode(), reference)) {
                                problems.add("worker " + worker + ": phase (b) shared-read-only-encode != want bytes");
                            }
                        } catch (RuntimeException e) {
                            problems.add("worker " + worker + ": phase (b) threw " + e.getClass().getSimpleName());
                        }
                        try (Message decoded = sample.decode(reference)) {
                            if (decoded.getInt("int32_field") != -42
                                    || decoded.getList("numbers").size() != 3
                                    || decoded.getMessage("inner").getLong("x") != 7) {
                                problems.add("worker " + worker + ": phase (c) fresh-decode field mismatch");
                            }
                        } catch (RuntimeException e) {
                            problems.add("worker " + worker + ": phase (c) threw " + e.getClass().getSimpleName());
                        }
                    }
                } finally {
                    done.countDown();
                }
            });
        }
        try {
            done.await();
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            problems.add("join interrupted");
        } finally {
            pool.shutdown();
        }
        shared.close();
        double parallelSecs = (System.nanoTime() - start) / 1e9;
        check(problems.isEmpty(), "4 threads share one schema, each with its own messages"
                + (problems.isEmpty() ? "" : ": " + String.join("; ", problems.subList(0, Math.min(8, problems.size())))));
        int total = 4 * 2_000 * 3;
        System.out.printf("OK   threads: serial %d encodes in %.3f s (%.0f/s), 4-thread %d phase ops in %.3f s (%.0f/s)%n",
                serialIters, serialSecs, serialIters / serialSecs, total, parallelSecs, total / parallelSecs);
    }

    /** A message with every field family the fixture has, for the thread check. */
    private static Message sampleMessage(MessageType sample) {
        Message message = sample.newMessage()
                .set("int32_field", -42)
                .set("int64_field", 1L << 40)
                .set("bool_field", true)
                .set("float_field", 1.5)
                .set("string_field", "héllo")
                .set("bytes_field", new byte[] {1, 2, 3})
                .set("color", 2)
                .set("numbers", 1)
                .set("numbers", 2)
                .set("numbers", 3);
        message.newMessage("inner").set("x", 7).set("tag", "in");
        return message;
    }

    private static void schemaError() {
        try {
            Schema.fromBytes(new byte[] {0x2a, (byte) 0xff, (byte) 0xff});
            check(false, "a malformed descriptor set must fail");
        } catch (PbwireException expected) {
            check(expected.status() > 0, "the failure carries a pbw_status");
            check(expected.getMessage().length() > "descriptor set: ".length(),
                    "the failure explains itself: " + expected.getMessage());
        }
    }

    /* The encode buffer must never spin or write past the array when a size
     * computation wraps: growth uses long math now that a >1 GiB buffer used
     * to double an int into zero and loop forever. */
    /* A length varint near Integer.MAX_VALUE must fail the load as a parse
     * error: r.pos + n wraps a negative int, which used to make the truncation
     * check pass and hand the parser a slice past the array (a raw
     * ArrayIndexOutOfBoundsException instead of PbwireException). */
    private static void hostileLength() {
        byte[] set = {0x0a, (byte) 0xff, (byte) 0xff, (byte) 0xff, (byte) 0xff, 0x07};
        try {
            Schema.fromBytes(set);
            check(false, "a length past the array must fail the load");
        } catch (PbwireException expected) {
            check(expected.status() > 0, "the hostile length carries a pbw_status");
            check(expected.getMessage().contains("length"),
                    "the failure explains itself: " + expected.getMessage());
        }
    }

    private static void bufferLimits() {
        Wire.Buf buf = new Wire.Buf();

        Wire.ensure(buf, 1 << 20);
        check(buf.b.length >= (1 << 20), "a 1 MiB reservation grows the buffer");

        /* A wrapped (negative) request fails loudly instead of writing past
         * the array. */
        buf.pos = 1 << 20;
        try {
            Wire.ensure(buf, -1);
            check(false, "a wrapped size request must fail");
        } catch (PbwireException expected) {
            check(expected.status() == -1, "the limit failure has no pbw_status");
        }

        /* A request past the array ceiling fails loudly too. */
        try {
            Wire.ensure(new Wire.Buf(), Integer.MAX_VALUE);
            check(false, "an impossible reservation must fail");
        } catch (PbwireException expected) {
            check(expected.status() == -1, "the ceiling failure has no pbw_status");
        }
    }

    /* Descriptor-set loads cap at 1 MiB by default, like the C core: an
     * oversized set fails LIMIT, while an explicit (0, 0) passes the size
     * gate (zeros skip as unknown) and a null limit stays capped. */
    private static void schemaLoadLimits() {
        byte[] big = new byte[(1 << 20) + 1];
        try {
            Schema.fromBytes(big);
            check(false, "an oversized descriptor set must fail with defaults");
        } catch (PbwireException expected) {
            check(expected.status() == 5, "oversized set hits LIMIT with defaults");
        }
        try {
            Schema.fromBytes(big, new Limits(0, 0));
        } catch (PbwireException e) {
            check(e.status() != 5, "explicit uncapped must not hit LIMIT");
        }
        try {
            Schema.fromBytes(big, null);
            check(false, "a null limit must stay capped");
        } catch (PbwireException expected) {
            check(expected.status() == 5, "null limit hits LIMIT like the plain load");
        }
        try {
            GenericCodec.Schema.load(big);
            check(false, "GenericCodec default load must stay capped");
        } catch (PbwireException expected) {
            check(expected.status() == 5, "GenericCodec oversized set hits LIMIT");
        }
    }

    /* A null String/byte[] set must fail at the set, not poison the slot
     * and die with a NullPointerException at encode time. */
    private static void nullValueSet(Schema schema) {
        MessageType sample = schema.message("pbwire.test.Sample");
        try (Message m = sample.newMessage()) {
            try {
                m.set("string_field", (String) null);
                check(false, "a null string value must be rejected");
            } catch (PbwireException expected) {
                check(!m.has("string_field"), "a rejected null leaves the field unset");
            }
            try {
                m.set("bytes_field", (byte[]) null);
                check(false, "a null bytes value must be rejected");
            } catch (PbwireException expected) {
                check(!m.has("bytes_field"), "a rejected null leaves the field unset");
            }
            m.set("string_field", "ok");
            check("ok".equals(m.getString("string_field")), "the slot still works after a rejected null");
        }
    }

    /* feed(off, n) with off + n wrapping past Integer.MAX_VALUE used to
     * slip the range check and die inside arraycopy. */
    private static void streamFeedOverflow() {
        GenericCodec.Stream st = new GenericCodec.Stream();
        try {
            st.feed(new byte[] {1}, Integer.MAX_VALUE, 1);
            check(false, "a wrapped feed range must be rejected");
        } catch (IllegalArgumentException expected) {
            check(st.buffered() == 0, "a rejected feed buffers nothing");
        }
    }

    /* Minimal hand-built FileDescriptorSet pieces for hostile field shapes
     * protoc would never emit but an untrusted descriptor set can carry. */
    private static byte[] varBytes(long v) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        while ((v & ~0x7FL) != 0) {
            out.write((int) ((v & 0x7F) | 0x80));
            v >>>= 7;
        }
        out.write((int) v);
        return out.toByteArray();
    }

    private static byte[] wireField(int num, int wt, byte[] payload) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] tag = varBytes(((long) num << 3) | wt);
        out.write(tag, 0, tag.length);
        out.write(payload, 0, payload.length);
        return out.toByteArray();
    }

    private static byte[] lenField(int num, byte[] payload) {
        return wireField(num, 2, concat(varBytes(payload.length), payload));
    }

    private static byte[] concat(byte[]... parts) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        for (byte[] p : parts) {
            out.write(p, 0, p.length);
        }
        return out.toByteArray();
    }

    private static byte[] fieldProto(String name, long number, long label,
            long type, String typeName, long oneofIndex) {
        byte[] f = concat(lenField(1, name.getBytes(StandardCharsets.UTF_8)),
                wireField(3, 0, varBytes(number)),
                wireField(4, 0, varBytes(label)),
                wireField(5, 0, varBytes(type)));
        if (typeName != null) {
            f = concat(f, lenField(6, typeName.getBytes(StandardCharsets.UTF_8)));
        }
        if (oneofIndex >= 0) {
            f = concat(f, wireField(9, 0, varBytes(oneofIndex)));
        }
        return f;
    }

    private static byte[] oneMessageSet(byte[]... fieldProtos) {
        byte[] msg = lenField(1, "M".getBytes(StandardCharsets.UTF_8));
        for (byte[] f : fieldProtos) {
            msg = concat(msg, lenField(2, f));
        }
        byte[] file = lenField(4, msg);
        return lenField(1, file);
    }

    private static void rejectsDescriptor(byte[] set, String what) {
        try {
            Schema.fromBytes(set);
            check(false, what + " must be rejected");
        } catch (PbwireException expected) {
            check(expected.status() > 0, what + " carries a pbw_status");
        }
    }

    /* Field numbers outside 1..536870911 truncated into the dense slot
     * table (ArrayIndexOutOfBounds) or wrapped tags; message/enum fields
     * without a type name and extensions without an extendee died with
     * NullPointerException; duplicates silently shadowed. The core
     * rejects all of these at load. */
    private static void hostileDescriptorFields() {
        rejectsDescriptor(oneMessageSet(fieldProto("x", -1L, 1, 5, null, -1)),
                "a negative field number");
        rejectsDescriptor(oneMessageSet(fieldProto("x", 536870912L, 1, 5, null, -1)),
                "a field number past 536870911");
        rejectsDescriptor(oneMessageSet(fieldProto("x", 0L, 1, 5, null, -1)),
                "field number zero");
        rejectsDescriptor(oneMessageSet(fieldProto("x", 1, 1, 5, null, -1),
                fieldProto("y", 1, 1, 5, null, -1)), "duplicate field numbers");
        rejectsDescriptor(oneMessageSet(fieldProto("x", 1, 1, 5, null, -1),
                fieldProto("x", 2, 1, 5, null, -1)), "duplicate field names");
        rejectsDescriptor(oneMessageSet(fieldProto("x", 1, 1, 11, null, -1)),
                "a message field without a type name");
        rejectsDescriptor(oneMessageSet(fieldProto("x", 1, 1, 14, null, -1)),
                "an enum field without a type name");
        rejectsDescriptor(oneMessageSet(fieldProto("x", 1, 1L + (1L << 32), 5, null, -1)),
                "a label past 2^32 truncating to OPTIONAL");
        rejectsDescriptor(oneMessageSet(fieldProto("x", 1, 1, 9L + (1L << 32), null, -1)),
                "a type past 2^32 truncating to STRING");
        rejectsDescriptor(oneMessageSet(fieldProto("x", 1, 1, 5, null, 4294967295L)),
                "a oneof index of 2^32-1 truncating to the -1 sentinel");
        /* Field 0 and 6-byte tags inside the descriptor itself: strict
         * tags, like the message decoders. */
        byte[] zeroTagMsg = concat(lenField(1, "M".getBytes(StandardCharsets.UTF_8)),
                wireField(0, 2, concat(varBytes(1), new byte[] {120})));
        rejectsDescriptor(lenField(1, lenField(4, zeroTagMsg)),
                "a field-0 descriptor tag");
        byte[] longTagMsg = concat(varBytes((1L << 35) | 0x0A), varBytes(1),
                new byte[] {'M'});
        rejectsDescriptor(lenField(1, lenField(4, longTagMsg)),
                "a 6-byte descriptor tag");
        rejectsDescriptor(oneMessageSet(fieldProto("", 1, 1, 5, null, -1)),
                "an empty field name");
        /* A repeated oneof member: stores never clear a sibling, so the
         * pair would encode together. Needs a declared oneof. */
        byte[] msg = concat(lenField(1, "M".getBytes(StandardCharsets.UTF_8)),
                lenField(8, lenField(1, "o".getBytes(StandardCharsets.UTF_8))),
                lenField(2, fieldProto("x", 1, 3, 5, null, 0)));
        rejectsDescriptor(lenField(1, lenField(4, msg)), "a repeated oneof member");
        /* An extension (file-level field 7) with no extendee. */
        byte[] file = lenField(7, fieldProto("x", 1, 1, 5, null, -1));
        rejectsDescriptor(lenField(1, file), "an extension without an extendee");
        /* The largest legal number still loads and round-trips. */
        try (Schema s = Schema.fromBytes(
                oneMessageSet(fieldProto("x", 536870911L, 1, 5, null, -1)))) {
            try (Message m = s.message("M").newMessage()) {
                m.set(536870911, 7);
                check(m.getInt(536870911) == 7, "field 536870911 round-trips");
            }
        }
    }

    /* A chain of distinct message types linked only by field references
     * (M0.x -> M1 -> ... -> Mn) recursed in buildDef and overflowed the
     * JVM stack at ~10k links, well under the 1 MiB load cap. The build is
     * iterative now; containment nesting stays parser-capped. */
    private static void deepTypeChain() {
        int n = 30000;
        byte[] file = new byte[0];
        for (int i = 0; i < n; i++) {
            byte[] f = i + 1 < n
                    ? fieldProto("x", 1, 1, 11, ".M" + (i + 1), -1)
                    : fieldProto("x", 1, 1, 5, null, -1);
            byte[] msg = concat(lenField(1, ("M" + i).getBytes(StandardCharsets.UTF_8)),
                    lenField(2, f));
            file = concat(file, lenField(4, msg));
        }
        try (Schema s = Schema.fromBytes(lenField(1, file), new Limits(0, 0))) {
            check(s.message("M0") != null, "a 30000-deep type chain loads");
            check(s.message("M" + (n - 1)) != null, "the chain tail loads");
        }
    }

    /* M2.id is required; M1.x -> M2, M0.x -> M1: the transitive required
     * closure must reach M0 (worklist propagation, once a rescan loop). */
    private static void requiredChain() {
        byte[] m2 = concat(lenField(1, "M2".getBytes(StandardCharsets.UTF_8)),
                lenField(2, fieldProto("id", 1, 2, 5, null, -1)));
        byte[] m1 = concat(lenField(1, "M1".getBytes(StandardCharsets.UTF_8)),
                lenField(2, fieldProto("x", 1, 1, 11, ".M2", -1)));
        byte[] m0 = concat(lenField(1, "M0".getBytes(StandardCharsets.UTF_8)),
                lenField(2, fieldProto("x", 1, 1, 11, ".M1", -1)));
        byte[] file = concat(lenField(4, m0), lenField(4, m1), lenField(4, m2));
        try (Schema s = Schema.fromBytes(lenField(1, file))) {
            MessageType t0 = s.message("M0");
            byte[] hollow = lenField(1, lenField(1, new byte[0]));
            try (Message m = t0.decode(hollow)) {
                check(false, "hollow required chain must fail");
            } catch (PbwireException e) {
                check(e.status() == 6, "chain required reports status 6");
            }
            byte[] full = lenField(1,
                    lenField(1, wireField(1, 0, varBytes(7))));
            try (Message m = t0.decode(full)) {
                check(m.getMessage("x").getMessage("x").getInt("id") == 7,
                        "required chain decodes when present");
            }
        }
    }

    private static void check(boolean condition, String what) {
        checks++;
        if (!condition) {
            throw new AssertionError("check failed: " + what);
        }
    }
}
