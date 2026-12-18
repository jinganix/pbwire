// Self-check against the pinned protoc bytes: build structtest.Scalars3 from
// bindings/c/tests/data/matrix3.txt, encode, compare with matrix3.bin (the same
// oracle the C binding uses), then decode it back and check the values.
//
//   dart run tests/selftest.dart [descriptor-set]

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:pbwire/pbwire.dart';

var _checks = 0;

void check(bool ok, String what) {
  _checks++;
  if (!ok) {
    stderr.writeln('FAIL $what');
    exit(1);
  }
}

void main(List<String> args) {
  final desc = args.isNotEmpty ? args[0] : '../c/tests/data/matrix3.desc';
  final oracle = File(File(desc).parent.path + '/matrix3.bin').readAsBytesSync();

  final schema = Schema.load(desc);
  final ty = schema.message('structtest.Scalars3');
  final innerTy = schema.message('structtest.Inner3');
  final name = innerTy.field('name');
  final value = innerTy.field('value');

  final msg = ty.newMessage()
    ..setInt('i32', -2147483648)
    ..setInt('i64', 9223372036854775807)
    ..setInt('u32', 4294967295)
    ..setInt('u64', -1) // u64::MAX bits
    ..setInt('s32', -2147483648)
    ..setInt('s64', -9223372036854775808)
    ..setInt('fx32', 0xdeadbeef)
    ..setInt('fx64', 72623859790382856)
    ..setInt('sfx32', -2147483648)
    ..setInt('sfx64', -9223372036854775808)
    ..setFloat('f32', double.infinity)
    ..setDouble('f64', -123456.789)
    ..setBool('flag', true)
    ..setString('str', 'hello')
    ..setInt('color', 2)
    ..setInt('opt_i32', -7)
    ..setString('opt_str', 'opt');

  for (final n in [1, -5, 300]) {
    msg.setInt('nums', n);
  }
  for (final tag in ['a', 'bb']) {
    msg.setString('tags', tag);
  }
  for (final pair in [['x', 1], ['y', -2]]) {
    msg.setMessage('inners').setString(name, pair[0] as String).setInt(value, pair[1] as int);
  }
  for (final flag in [true, false, true]) {
    msg.setBool('flags', flag);
  }
  msg.setMessage('inner').setString(name, 'kid').setInt(value, 42);

  final wire = msg.encode();
  check(_equals(wire, oracle), 'encoded bytes differ from protoc (${wire.length} vs ${oracle.length})');
  print('OK   encode matches protoc, ${oracle.length} bytes');
  msg.close();

  final decoded = ty.decode(oracle);
  check(decoded.getInt('i32') == -2147483648, 'i32');
  check(decoded.getBool('flag'), 'flag');
  check(decoded.getString('str') == 'hello', 'str');
  check(decoded.getDouble('f64') == -123456.789, 'f64');
  check(decoded.getInt('color') == 2, 'color');
  check(decoded.getInt('opt_i32') == -7, 'opt_i32');
  check(decoded.has('opt_str') && !ty.newMessage().has('i32'), 'presence');
  check(decoded.count('nums') == 3, 'nums count');
  check(decoded.at('nums', 1)?.asInt() == -5, 'nums[1]');
  check(decoded.at('tags', 1)?.asString() == 'bb', 'tags[1]');
  check(decoded.at('inners', 1)?.asMessage()?.getInt(value) == -2, 'inners[1].value');
  check(decoded.at('flags', 1)?.asBool() == false, 'flags[1]');
  check(decoded.getMessage('inner')?.getString(name) == 'kid', 'inner.name');
  {
    // A protobuf string may contain an embedded NUL; it must survive the
    // string setter, wire encode/decode and the string getter.
    final nul = ty.newMessage()..setString('str', 'a\u0000b');
    final nulWire = nul.encode();
    check(
        nulWire.length == 5 &&
            nulWire[0] == 0x72 &&
            nulWire[1] == 3 &&
            nulWire[2] == 0x61 &&
            nulWire[3] == 0 &&
            nulWire[4] == 0x62,
        'embedded NUL string encodes whole');
    final nulBack = ty.decode(nulWire);
    check(nulBack.getString('str') == 'a\u0000b', 'embedded NUL string round trip');
    nul.close();
    nulBack.close();
  }
  check(_equals(decoded.encode(), oracle), 'decode -> encode is byte-exact');
  print('OK   decode round trip, repeated and nested fields');
  decoded.close();

  // A field the schema does not declare (99, varint 7) survives re-encoding.
  final unknown = Uint8List.fromList([0x98, 0x06, 0x07]);
  final innerOnly = innerTy.decode(unknown);
  check(_equals(innerOnly.encode(), unknown), 'unknown field preserved');
  innerOnly.close();

  // Bad input is an error, not a crash.
  check(_throws(() => ty.decode([0x80])), 'truncated tag accepted');
  check(_throws(() => schema.message('structtest.Nope')), 'unknown message accepted');
  check(_throws(() => schema.message('structtest.Color3')), 'enum name accepted as message');
  check(_throws(() => ty.field('nope')), 'unknown field accepted');

  // The cases a binding can get wrong even when the core is right: payloads with
  // embedded NULs / invalid UTF-8, non-ASCII text, a negative enum, an empty
  // repeated element, proto3 optional presence with an empty value, and oneof
  // switching. tests/data/edge.bin is protoc --encode.
  final edgeOracle = File('../../tests/data/edge.bin').readAsBytesSync();
  final edgeSchema = Schema.load('../../tests/data/edge.desc');
  final edgeTy = edgeSchema.message('edge.Edge');
  final edgeInner = edgeSchema.message('edge.Inner');
  check(edgeInner.name == 'edge.Inner', 'nested message lookup returned another type');

  final edge = edgeTy.newMessage()
    ..setBytes('raw', [0x00, 0x01, 0xff])
    ..setString('text', 'héllo ☃')
    ..setInt('sign', -3)
    ..setString('maybe', '')
    ..setInt('pick_num', 5) // oneof: replaced below
    ..setString('pick_str', 'one');
  for (final tag in ['a', '', 'b']) {
    edge.setString('tags', tag);
  }
  edge.setBytes('blobs', [0x00]);
  edge.setBytes('blobs', []);
  edge.setMessage('inner').setString('tag', 'kid').setInt('n', -1);

  check(_equals(edge.encode(), edgeOracle), 'edge payload differs from protoc');
  edge.close();

  final edgeDecoded = edgeTy.decode(edgeOracle);
  check(_bytes(edgeDecoded.getBytes('raw'), [0x00, 0x01, 0xff]), 'bytes with NUL and 0xff');
  check(edgeDecoded.getString('text') == 'héllo ☃', 'non-ASCII string');
  check(edgeDecoded.getInt('sign') == -3, 'negative enum');
  check(edgeDecoded.count('tags') == 3, 'empty repeated element count');
  check(edgeDecoded.at('tags', 1)?.asString() == '', 'empty repeated element');
  check(_bytes(edgeDecoded.at('blobs', 0)?.asBytes(), [0x00]), 'bytes element with NUL');
  check(_bytes(edgeDecoded.at('blobs', 1)?.asBytes(), []), 'empty bytes element');
  check(edgeDecoded.getMessage('inner')?.getInt('n') == -1, 'nested negative');
  check(edgeDecoded.has('maybe') && edgeDecoded.getString('maybe') == '', 'optional present and empty');
  check(edgeDecoded.has('pick_str') && !edgeDecoded.has('pick_num'), 'oneof keeps only the last member');
  check(_equals(edgeDecoded.encode(), edgeOracle), 'edge decode -> encode is byte-exact');
  edgeDecoded.close();
  print('OK   edge payload: bytes, UTF-8, negative enum, empty elements, oneof');

  // A default message is zero bytes both ways.
  check(edgeTy.newMessage().encode().isEmpty, 'empty message encodes to zero bytes');
  final emptyDecoded = edgeTy.decode([]);
  check(emptyDecoded.encode().isEmpty, 'empty wire decodes and re-encodes to zero bytes');
  check(!emptyDecoded.has('text'), 'empty message has no fields');
  emptyDecoded.close();

  // A wrong value kind is refused, not written.
  check(
    _rejects(() => edgeTy.newMessage().setString('pick_num', 'not a number'), 'type mismatch'),
    'wrong-typed value rejected',
  );
  check(
    _rejects(() => edgeTy.newMessage().setMessage('text'), 'not a message field'),
    'setMessage on a scalar rejected',
  );

  // The extended surface: deterministic/delimited encode, JSON and text
  // print/parse, bounded decode, and the cheap extras.
  {
    final m = ty.newMessage()..setString('str', 'hello');
    final w = m.encode();
    check(m.encodedSize() == w.length, 'encodedSize');
    check(m.isInitialized(), 'isInitialized');
    check(_equals(m.encodeDeterministic(), w), 'deterministic');
    final framed = m.encodeDelimited();
    final dd = ty.decodeDelimited([...framed, ...framed]);
    check(_equals(dd.message.encode(), w), 'delimited round trip');
    check(dd.consumed == framed.length, 'delimited consumed');
    dd.message.close();
    final js = m.printJson();
    check(_equals(ty.parseJson(js).encode(), w), 'json round trip');
    // The printer emits UTF-8 bytes: a non-ASCII string must not come back as
    // one character per byte.
    final uni = ty.newMessage()..setString('str', 'é');
    check(uni.printJson().contains('é'), 'printJson decodes UTF-8');
    // The text printer escapes non-ASCII bytes, so the check is the round
    // trip: the escaped form must parse back to the same value.
    check(_equals(uni.encode(), ty.parseText(uni.printText()).encode()),
        'printText escapes and re-parses');
    check(_throws(() => ty.parseJson('{"nope":1}')), 'json unknown accepted');
    check(_throws(() => ty.parseJson('{"name":"x"}', maxBytes: 4)),
        'parseJson honors maxBytes');
    check(_throws(() => ty.parseText('name: "x"', maxBytes: 4)),
        'parseText honors maxBytes');
    check(_throws(() => ty.parseJson('{"name":"x"}', maxBytes: -1)),
        'parseJson rejects a negative maxBytes');
    check(_equals(ty.parseJson('{"nope":1}', ignoreUnknown: true).encode(), []),
        'json ignore unknown');
    final tx = m.printText();
    check(_equals(ty.parseText(tx).encode(), w), 'text round trip');
    check(_equals(ty.decodeLimits(w).encode(), w), 'limits defaults');
    check(_throws(() => ty.decodeLimits(w, maxBytes: 1)), 'limits maxBytes ignored');
    check(_throws(() => ty.decodeLimits(w, maxBytes: -1)),
        'a negative maxBytes is rejected, not a disabled cap');
    check(_throws(() => ty.decodeLimits(w, maxDepth: -1)),
        'a negative maxDepth is rejected');
    check(_throws(() => ty.visit(w, (_) => true, maxBytes: -1)),
        'visit rejects a negative maxBytes');
    check(_throws(() => Schema.load(desc).resolveMethod('no.Such', 'Nope')),
        'unknown service accepted');
    var seen = 0;
    ty.visit(w, (field) {
      seen++;
      return true;
    });
    check(seen > 0, 'visit saw fields');
    var stopped = 0;
    ty.visit(w, (field) {
      stopped++;
      return false;
    });
    check(stopped == 1, 'visit stops on false');
    final target = calloc<Uint8>(w.length + 12);
    try {
      check(m.encodeTo(target, w.length + 12) == w.length,
          'encodeTo writes the exact size');
      check(_equals(target.asTypedList(w.length), w),
          'encodeTo bytes match encode');
    } finally {
      calloc.free(target);
    }
    // A callback may start another scan; the outer one must still see its
    // own state (the trampoline reads one module-level slot).
    var nested = 0;
    ty.visit(w, (outer) {
      ty.visit(w, (inner) {
        nested++;
        return true;
      });
      nested++;
      return true;
    });
    check(nested == 2 * seen, 'nested visit keeps both scans intact');
    // A callback throw must surface as itself, not as a visit status.
    var propagated = false;
    try {
      ty.visit(w, (_) => throw StateError('boom from callback'));
    } on StateError {
      propagated = true;
    }
    check(propagated, 'visit callback error propagates as itself');
    // Closing the schema mid-scan would free the descriptor table the C
    // side is walking; it is refused while a visit is in flight, and the
    // schema stays usable afterwards.
    final vs = Schema.load(desc);
    final vt = vs.message('structtest.Scalars3');
    final vm = vt.newMessage()
      ..setInt('i32', 1)
      ..setInt('i64', 2);
    final vw = vm.encode();
    var closeRefused = false;
    vt.visit(vw, (f) {
      try {
        vs.close();
      } on PbwireException catch (e) {
        closeRefused = e.message.contains('visit');
      }
      return true;
    });
    check(closeRefused, 'closing the schema during a visit is refused');
    check(_equals(vm.encode(), vw), 'schema still usable after refused close');
    vm.close();
    vs.close();
    // A null output pointer is an argument error, before any native call.
    var nullThrew = false;
    try {
      m.encodeTo(nullptr, 8);
    } on ArgumentError {
      nullThrew = true;
    }
    check(nullThrew, 'encodeTo rejects a null out pointer');
    m.close();
  }

  edgeSchema.close();
  /* Lifetime: closing the schema makes every Type/Field/Message throw instead
   * of reading freed descriptor memory, and a view refuses to touch the arena
   * once its root closed. */
  {
    final closeSchema = Schema.load(desc);
    final closeTy = closeSchema.message('structtest.Inner3');
    final closeField = closeTy.field('value');
    final closeMsg = closeTy.newMessage()..setInt('value', 3);
    closeSchema.close();
    check(_rejects(() => closeTy.newMessage(), 'schema is closed'),
        'Type after Schema.close throws');
    check(_rejects(() => closeTy.field('value'), 'schema is closed'),
        'Type.field after Schema.close throws');
    check(_rejects(() => closeField.number, 'schema is closed'),
        'Field after Schema.close throws');
    check(_rejects(() => closeMsg.encode(), 'schema is closed'),
        'Message encode after Schema.close throws');
    closeMsg.close();

  }

  {
    final s2 = Schema.load(desc);
    final t2 = s2.message('structtest.Scalars3');
    final root = t2.newMessage();
    final view = root.setMessage('inner');
    root.close();
    check(_rejects(() => view.setInt('value', 1), 'parent message is closed'),
        'view after root close rejects writes');
    view.close();
    check(
        _rejects(() => view.setInt('value', 1), 'message is closed'), 'closed view rejects writes');
    s2.close();
  }

  /* Mutation invalidation: clearing or appending to a field frees (or
   * moves) the native storage an earlier view/Value points into, even
   * though the parent itself stays open. Both must refuse instead of
   * reading the freed or reused bytes. */
  {
    final s3 = Schema.load(desc);
    final t3 = s3.message('structtest.Scalars3');
    final root = t3.newMessage();
    final view = root.setMessage('inner');
    root.clear('inner');
    check(_rejects(() => view.setInt('value', 1), 'changed since'),
        'view after parent clear rejects');
    final m2 = t3.newMessage()..setString('tags', 'hello');
    final staleValue = m2.at('tags', 0);
    check(staleValue?.asString() == 'hello', 'value reads before change');
    m2.setString('tags', 'more');
    check(_rejects(() => staleValue?.asString(), 'stale'), 'value after append rejects');
    final fresh = m2.setMessage('inner')..setString('name', 'kid');
    check(fresh.getString('name') == 'kid', 'fresh view after parent mutation works');
    m2.close();
    root.close();
    s3.close();
  }

  /* Cross-type Field handles and alias views, on a 3-level schema
   * (probe.L1{child=1 L2}, L2{child=1 L3}, L3{v=1}) embedded as the
   * protoc descriptor set for deep.proto. */
  {
    final deep = Schema.fromBytes(base64Decode(
        'CqwBCgpkZWVwLnByb3RvEgVwcm9iZSISCgJMMxIMCgF2GAEgASgFUgF2IjMKAkwyEh8KBWNoaWxkGAEgASgLMgkucHJvYmUuTDNSBWNoaWxkEgwKAW4YAiABKAVSAW4iRgoCTDESHwoFY2hpbGQYASABKAsyCS5wcm9iZS5MMlIFY2hpbGQSHwoFaXRlbXMYAiADKAsyCS5wcm9iZS5MM1IFaXRlbXNiBnByb3RvMw=='));
    final l1 = deep.message('probe.L1');
    final l3again = deep.message('probe.L3');
    // A Field of another type (same number 1: L3.v scalar, L1.child
    // message) must be rejected before any number-based call can act on
    // the same-numbered field of this type.
    final root = l1.newMessage();
    check(_rejects(() => root.setMessage(l3again.field('v')), 'different message type'),
        'cross-type setMessage rejected');
    check(!root.has('child'), 'cross-type setMessage did not mutate');
    root.setMessage('child');
    check(_rejects(() => root.clear(l3again.field('v')), 'different message type'),
        'cross-type clear rejected');
    check(root.has('child'), 'cross-type clear did not mutate');
    root.close();
    // The same descriptor reached through a second Type instance is the
    // same field: only a different descriptor is rejected.
    final l3msg = l3again.newMessage();
    final l3viaOther = deep.message('probe.L3').newMessage();
    l3viaOther.setInt(l3msg.type.field('v'), 5);
    check(
        l3viaOther.getInt('v') == 5, 'field from a second Type instance of same descriptor works');
    l3msg.close();
    l3viaOther.close();
    // Alias views: two wrappers for one native subtree. Clearing through
    // the second frees the grandchild taken through the first; the
    // shared epoch must invalidate it instead of reading freed memory.
    final aroot = l1.newMessage();
    final viewA = aroot.setMessage('child');
    final viewB = aroot.getMessage('child')!;
    final grand = viewA.setMessage('child')..setInt('v', 77);
    check(grand.getInt('v') == 77, 'grandchild reads before alias clear');
    viewB.clear('child');
    check(_rejects(() => grand.getInt('v'), 'changed since'),
        'alias clear invalidates grandchild view');
    final freshGrand = viewB.setMessage('child')..setInt('v', 9);
    check(freshGrand.getInt('v') == 9, 'fresh grandchild after alias clear');
    grand.close();
    viewA.close();
    viewB.close();
    aroot.close();
    deep.close();
  }

  schema.close();
  print('OK   $_checks checks passed');
}

bool _equals(List<int> a, List<int> b) {
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

bool _rejects(void Function() op, String expected) {
  try {
    op();
    return false;
  } on PbwireException catch (e) {
    return e.message.contains(expected);
  }
}

bool _bytes(List<int>? got, List<int> want) =>
    got != null && got.length == want.length && _equals(got, want);

bool _throws(void Function() op) {
  try {
    op();
    return false;
  } on PbwireException {
    return true;
  } on ArgumentError {
    return true; // an invalid argument is a rejection too
  }
}
