# pbwire Objective-C binding

A thin ARC wrapper over the C ABI: a `FileDescriptorSet`
(`protoc --descriptor_set_out`) becomes a schema at runtime, and messages are
`PBWMessage` objects with field access by name. The runtime itself needs no
generated code and no protoc plugin: Foundation only.

Mechanisms: `gen` (the optional generated `PBWGen_*` model -- typed properties
over the same `PBWMessage` tree), `tree` (`PBWMessage` handle) and `shim` (the
struct codec reading C memory in place). No `core` arm: a pure-ObjC engine is
the C engine plus message sends, so it has no separate cost profile. Contract:
[`../README.md#pbench-three-arms-one-contract`](../README.md#pbench-three-arms-one-contract).

```objc
NSError *error = nil;
PBWSchema *schema = [PBWSchema schemaFromFile:@"tests/data/probe.desc" error:&error];
PBWMessage *message = [schema messageByName:@"pbwobjc.Probe"];

[message setValue:@(1234) forField:@"i32" error:&error];
[message setValue:@"alice" forField:@"text" error:&error];
[[message addMessageForField:@"inner" error:&error] setValue:@"child" forField:@"label" error:&error];

NSData *wire = [message encode:&error];          // proto3 bytes
PBWMessage *decoded = [message decode:wire error:&error];

assert([[decoded valueForField:@"text"] isEqual:@"alice"]);
assert([[[decoded messageForField:@"inner"] valueForField:@"label"] isEqual:@"child"]);
assert([[decoded encode:&error] isEqualToData:wire]);   // byte-exact re-encode
```

## Build and run

From the repo root (macOS, Apple clang; `build/libpbwire.a` comes from `make all`,
which `build.sh` runs itself when it is missing):

```sh
make all                        # or: bindings/objc/build.sh does it for you
bindings/objc/build.sh          # self-check + example
bindings/objc/build.sh test     # self-check only
bindings/objc/build.sh example  # example only
```

`build.sh` compiles `PBWSchema.m`, `PBWMessage.m` and the driver of your choice
with `-fobjc-arc -I<repo>/include`, links `<repo>/build/libpbwire.a` with
`-framework Foundation -lpthread`, and writes the binaries to
`bindings/objc/build/` (git-ignored). `CC=... build.sh` picks another compiler.
The self-check prints `test_objc: all checks passed` and exits 0; it takes an
optional descriptor-set path as its first argument.

## API

### `PBWSchema`

| member | meaning |
|---|---|
| `+ schemaFromFile:error:` | load a serialized `FileDescriptorSet`; Foundation handles the file read (`NSCocoaErrorDomain`), the schema error is `PBWErrorDomain` |
| `+ schemaFromData:error:` | same from bytes, e.g. embedded in the app bundle |
| `- messageByName:` | an empty `PBWMessage` of that fully qualified type (`"pkg.Outer.Inner"`), or `nil` for an unknown name or an enum |
| `- serviceNames` | every service in the set, in descriptor order (empty when there are none) |
| `- methodNamesForService:` | every method of that service, or `nil` when unknown |
| `- inputTypeForService:method:` / `- outputTypeForService:method:` | fully qualified input/output message names, or `nil` when unknown (feed them to `messageByName:`) |

Use `protoc --include_imports` so every referenced type is in the set, and hold
nothing else: a message retains its schema, so keeping a message alive keeps the
descriptors valid.

### `PBWMessage`

| member | meaning |
|---|---|
| `messageName` | the message's full type name |
| `hasField:` | YES when the field has a value (set here or on the wire) |
| `valueForField:` | `NSNumber` (numeric, bool, enum), `NSString`, `NSData`, or a nested `PBWMessage`; `nil` when absent, unknown or repeated |
| `setValue:forField:error:` | store a singular field; `nil` clears it |
| `messageForField:` | the nested message of a singular message field, or `nil` |
| `addMessageForField:error:` | get-or-create the nested message and fill it in place |
| `encode:` | wire bytes |
| `encodeDeterministic:error:` | wire bytes with map entries sorted by key |
| `encodeDelimited:error:` | one length-delimited frame (varint length + message) |
| `decode:error:` | decode bytes as a message of the same type |
| `decode:limits:error:` | decode with explicit bounds (`pbw_limits`; zeros are the defaults) |
| `decodeDelimited:consumed:error:` | decode one frame; `*consumed` is the prefix + frame bytes, so concatenated frames decode in a loop |
| `decodeDelimited:consumed:limits:error:` | same with explicit bounds |
| `JSONString:` / `parseJSONString:error:` | JSON mapping round trip |
| `parseJSONString:ignoreUnknownFields:limits:error:` | JSON parse that can skip unknown fields, with explicit bounds |
| `textFormat` / `parseTextFormat:error:` | text format round trip |
| `parseTextFormat:limits:error:` | text parse with explicit bounds |
| `anyTypeURL` / `anyPayload` | fields 1/2 of an Any-shaped message (`nil` when absent) |
| `packAnyWithTypeURL:payload:error:` | a new message of the same type holding type URL + payload |
| `timestampMillis:error:` / `messageWithTimestampMillis:error:` | Timestamp as milliseconds, both directions |
| `durationMillis:error:` / `messageWithDurationMillis:error:` | Duration as milliseconds, both directions |
| `fieldMaskPaths` | FieldMask paths (field 1) without materializing the list |

Value mapping (the field's schema type decides the wire type, so an `NSNumber`
is written as whatever the `.proto` declared):

| protobuf | Objective-C |
|---|---|
| int32/int64/sint\*/sfixed\*/fixed\*/uint\* | `NSNumber` (`longLongValue` / `unsignedLongLongValue`) |
| bool | `NSNumber` (`boolValue`) |
| float/double | `NSNumber` (`floatValue` / `doubleValue`) |
| string | `NSString`, written as UTF-8 (embedded NULs survive) |
| bytes | `NSData` |
| enum | `NSNumber` (the enum number, not the name) |
| message | `PBWMessage` |

Errors never cross the C
boundary as exceptions: every `pbw_status` becomes an `NSError` in
`PBWErrorDomain` whose `code` *is* the `pbw_status`
(`PBW_ERR_INVALID`, `PBW_ERR_NOT_FOUND`, `PBW_ERR_TYPE`, `PBW_ERR_NOMEM`, ...)
and whose `localizedDescription` is `pbw_strerror()` plus the schema reason for
a bad descriptor set.

### Ownership

A message from `messageByName:` or `decode:` owns its C tree and frees it in
`-dealloc` (`pbw_message_free`, which releases the whole decoded tree, so a
double release cannot happen: a nested message is a view that frees nothing).
A nested message view retains its parent, so it cannot outlive the storage it
points into, and editing a view edits the parent's tree. ARC is required.

## Files

| Piece | Path | Role |
|---|---|---|
| runtime | `PBWSchema.h/.m`, `PBWMessage.h/.m`, `PBWError.h` | the wrapper classes and the `NSError` helper |
| example | [`examples/roundtrip.m`](examples/roundtrip.m) | build, encode, decode, assert, print |
| tests | [`tests/test_objc.m`](tests/test_objc.m) | assert-based self-check: descriptor load, full round trip, byte-exact re-encode, absent and zero fields, nested messages, schema/API errors, lifetime loop, JSON/text (options + bounds), deterministic encoding, delimited framing, explicit limits, WKT/service helpers |
| benchmark | [`benchmarks/bench_objc.m`](benchmarks/bench_objc.m) | the four standard tiers (published `gen`, ARC `tree` reference, `proxy`) against the protobuf ObjC runtime |
| fixture | [`tests/data/probe.proto`](tests/data/probe.proto) + committed `probe.desc`, [`tests/data/cover.proto`](tests/data/cover.proto) + committed `cover.desc` (WKT mirrors + one service) | regenerate with `protoc -Ibindings/objc/tests/data --descriptor_set_out=bindings/objc/tests/data/probe.desc bindings/objc/tests/data/probe.proto` (same for `cover`) |

## Benchmarks

`benchmarks/bench.sh` generates `Matrix3.pbobjc.{h,m}` with `--objc_out`, builds
the official `objectivec/GPBProtocolBuffers.m` runtime from the protobuf source
checkout (`make conformance-setup` caches it; `PBWIRE_PROTOBUF_SRC` overrides),
compiles the committed `tests/gen/matrix3.{m,_schema.m}` codegen model for the
`gen` rows, and runs the four standard tiers from
[`BENCHMARKS.md`](../../BENCHMARKS.md):

```sh
./benchmarks/bench.sh      # or: make objc-bench
```

Before anything is timed the generated arm must encode the reference bytes
exactly and read every populated field back out of a typed parse; the `tree`
arm gets the same byte gate plus a fresh-build gate.

The ARC `tree` reference beats the `protobuf-objc` runtime on decode on every
tier (2.67x/2.96x at 136-174 B, 2.48x at 2469 B, 1.06x at 74 KB); the published
`gen` arm does not (0.24x-0.33x decode, 0.98x encode at 74 KB).

#### Objective-C vs the `protobuf` ObjC runtime

![Objective-C vs the protobuf ObjC runtime — MB/s by tier](../../docs/charts/bench-objective-c-vs-the-protobuf-objc-runtime.svg)

The published rows are the generated `PBWGen_Scalars3` arm: a fresh typed
object per iteration on both sides, then encoded (formal run
`../../results/bench-objc-20261205T140400Z.json`). The `tree` arm stays in
the harness as a labeled reference. The cost is the typed materialization on
decode plus the same per-iteration build price: seventeen boxed setters and
the `str` copy, with the xlarge tier rebuilding its 74 KB `str` fixture on
both sides (pad-`str` payload).

Task 9 verdict (2026-11-24): five consecutive `make objc-bench` runs keep
xlarge encode at 0.86x-0.98x (0.858x once under load, otherwise 0.96x-0.98x),
never crossing 1.0x. A probe timing the fresh-build half alone shows both
sides pay the same ~360 us for the shared 74 KB `padded()` fixture while the
encode tail (held-tree re-encode) is ~1 us, so the C-harness buffer-reuse
shape has no asymmetric cost to align here: both sides already allocate one
fresh output buffer per iteration (`pbw_encode` malloc handed to `NSData`
vs the generated `data`'s `NSMutableData`). No binding change: the residual
2-3% is dispatch wobble inside a tier both sides build identically.

| payload | op | pbwire-objc-gen (MB/s, x protobuf-objc) | protobuf-objc (MB/s) |
|---|---|---|---|
| 136 B | encode | 37.6 (0.34x ❌) | 112.0 |
| 136 B | decode | 62.0 (0.24x ❌) | 254.4 |
| 174 B | encode | 41.6 (0.39x ❌) | 105.8 |
| 174 B | decode | 76.5 (0.26x ❌) | 293.4 |
| 2469 B | encode | 172.1 (0.86x ❌) | 200.2 |
| 2469 B | decode | 1030.8 (0.27x ❌) | 3802.6 |
| 74913 B | encode | 222.9 (0.98x ❌) | 228.4 |
| 74913 B | decode | 9608.4 (0.33x ❌) | 28846.7 |

The direct struct path is the same C code, measured by `make bench-c` (the
`shim` rows). The ARC wrapper stays in the harness as a labeled `tree`
reference (214.9 MB/s encode / 30448.8 MB/s decode at 74 KB); the published
row is the generated `PBWGen_Scalars3` model, which parses through the same
C schema and materializes a typed object per call. That costs decode: the
typed arm is 0.33x the official runtime at 74 KB where the wrapper is 1.06x.
Formal run `../../results/bench-objc-20261205T140400Z.json`.

The ARC `tree` wrapper adds one Objective-C object per call and no copy:
`encode` hands the encoder's own malloc'd buffer to `NSData` with
`dataWithBytesNoCopy:length:freeWhenDone:`, and `decode` wraps the decoder's
arena in one `PBWMessage`; that is why its decode reference stays ahead on all
four tiers. The xlarge tier is one 74 KB string, so decode is a memcpy race: the
UTF-8 validation that runs at parse is the one walk over those bytes that is
not a copy, which is why it now uses the 16-byte ASCII scan (see the [attempts ledger](../../docs/perf-attempts.md));
the `protobuf-objc` encoder
writes it into an `NSMutableData` of the final size, and the wrapper writes it
into its own buffer, which `NSData` then takes over.

## Deliberately skipped

- **No protoc plugin in the binding runtime.** Compiled languages bake a schema in at
  build time, but this binding follows the dynamic path the C ABI and the Python
  binding already take: a `FileDescriptorSet` is the runtime schema. The
  optional `codegen` models (used by the headline benchmark) are typed
  ergonomics over that same runtime, not a second codec or schema source.
- **No conformance testee.** The official suite drives the C core through
  `conformance/testee.c`; an Objective-C testee would test the same core code and
  the wrapper adds no wire behavior of its own.
- **Repeated/map field helpers.** `valuesForField:` / `setValues:forField:error:`
  move whole arrays; `entriesForField:` / `setEntries:forField:error:` move a
  map as an `NSDictionary` (entry keys are `NSString` for string keys and
  `NSNumber` otherwise). A repeated message that is not a map reads no
  dictionary.
- **JSON/text format and context/pool APIs.** `-JSONString` /
  `-parseJSONString:error:` and `-textFormat` / `-parseTextFormat:error:`
  round-trip through the C mapping; `PBWContext` (with `retainCap`) backs
  `-decode:withContext:error:` / `-encodeWithContext:error:`, and `PBWPool`
  hands out exclusive contexts (`acquire` / `releaseContext:` / `idleCount`).
  Context messages are read-only and die on the next reset.

Known limits:

- A string field whose bytes are not valid UTF-8 reads as `nil` (the C payload
  is kept, so re-encoding is still byte-exact).
- A 32-bit numeric field set out of range fails with `PBW_ERR_TYPE` instead of
  being truncated.
- `float` values are stored as 32-bit floats, `double` as 64-bit; nothing is
  widened silently.

## Generated models

`protoc-gen-pbwire` (in `../../codegen`, `--pbwire_opt=lang=objc`) generates
`NSObject` subclasses with typed properties (including `NSArray` for
repeated fields), enum constants and `-encodeWithSchema:error:` /
`+decodeWithSchema:data:error:` in `<base>.h`/`<base>.m`, plus the schema
holder `<base>_schema.h`/`<base>_schema.m` (the embedded descriptor set
plus its loader, imported by the models file). `[,model=bool]`
`[,register=bool][,registry=bool]` (all default `true`): `model=false`
leaves the holder for dynamic-only users; `register=false` drops the
`dispatch_once` load so `<Fn>Init()` (embedded bytes) or `<Fn>Use()` (an
external schema, dual registration) must run first (`<Fn>()` throws
otherwise); `registry=false` drops `<Fn>MessageNames` +
`<Fn>Preload`. The committed output is `tests/gen/` and `examples/gen/`;
`examples/roundtrip.m` assigns typed properties only. See
`../../codegen/README.md`.

