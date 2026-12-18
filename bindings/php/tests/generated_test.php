<?php

declare(strict_types=1);

/**
 * Generated-model smoke check for the PHP binding: build matrix3.proto's Scalars3
 * through the generated classes (official-runtime shape, embedded schema),
 * encode, require the protoc reference bytes (matrix3.bin), then decode those
 * bytes back and check every field. No oracle needed; see compat_test.php for
 * the full T1–T6 differential against the pinned runtime.
 *
 *   php bindings/php/tests/generated_test.php
 */

require_once __DIR__ . '/../runtime/pbwire.php';
require_once __DIR__ . '/../runtime/generated.php';
require_once __DIR__ . '/gen/matrix3.php';
require_once __DIR__ . '/gen/oneof1.php';
require_once __DIR__ . '/gen/xdep.php';
require_once __DIR__ . '/gen/xfile.php';

use Pbwire\Gen\Structtest_Color3;
use Pbwire\Gen\Structtest_Inner3;
use Pbwire\Gen\Structtest_Scalars3;
use Pbwire\Gen\Xdep_DepMsg;
use Pbwire\Gen\Spectest_Oneof1;
use Pbwire\Gen\PbwireFile_Oneof1;
use Pbwire\Gen\PbwireFile_Matrix3;
use Pbwire\Gen\Xfile_UsesDep;

$reference = (string) file_get_contents(__DIR__ . '/../../c/tests/data/matrix3.bin');
$checks = 0;

function check(bool $ok, string $what): void
{
    global $checks;

    if (!$ok) {
        fwrite(STDERR, "FAIL $what\n");
        exit(1);
    }

    $checks++;
}

function build(): Structtest_Scalars3
{
    return (new Structtest_Scalars3())
        ->setI32(-2147483648)
        ->setI64(9223372036854775807)
        ->setU32(4294967295)
        ->setU64(-1) // 18446744073709551615 as raw 64-bit bits
        ->setS32(-2147483648)
        ->setS64(PHP_INT_MIN)
        ->setFx32(3735928559)
        ->setFx64(72623859790382856)
        ->setSfx32(-2147483648)
        ->setSfx64(PHP_INT_MIN)
        ->setF32(INF)
        ->setF64(-123456.789)
        ->setFlag(true)
        ->setStr('hello')
        ->setColor(Structtest_Color3::COLOR3_GREEN)
        ->setInner((new Structtest_Inner3())->setName('kid')->setValue(42))
        ->setNums([1, -5, 300])
        ->setTags(['a', 'bb'])
        ->setInners([
            (new Structtest_Inner3())->setName('x')->setValue(1),
            (new Structtest_Inner3())->setName('y')->setValue(-2),
        ])
        ->setOptI32(-7)
        ->setOptStr('opt')
        ->setFlags([true, false, true]);
}

function verify(Structtest_Scalars3 $m): void
{
    check($m->getI32() === -2147483648, 'i32');
    check($m->getI64() === 9223372036854775807, 'i64');
    check($m->getU32() === 4294967295, 'u32');
    check($m->getU64() === -1, 'u64');
    check($m->getS32() === -2147483648, 's32');
    check($m->getS64() === PHP_INT_MIN, 's64');
    check($m->getFx32() === 3735928559, 'fx32');
    check($m->getFx64() === 72623859790382856, 'fx64');
    check($m->getSfx32() === -2147483648, 'sfx32');
    check($m->getSfx64() === PHP_INT_MIN, 'sfx64');
    check($m->getF32() === INF, 'f32');
    check($m->getF64() === -123456.789, 'f64');
    check($m->getFlag() === true, 'flag');
    check($m->getStr() === 'hello', 'str');
    check($m->getColor() === Structtest_Color3::COLOR3_GREEN, 'color');
    check($m->hasInner() && $m->getInner()->getName() === 'kid' && $m->getInner()->getValue() === 42, 'inner');
    check(iterator_to_array($m->getNums()) === [1, -5, 300], 'nums');
    check(iterator_to_array($m->getTags()) === ['a', 'bb'], 'tags');
    check(count($m->getInners()) === 2 && $m->getInners()[1]->getValue() === -2, 'inners');
    check($m->hasOptI32() && $m->getOptI32() === -7, 'opt_i32');
    check($m->hasOptStr() && $m->getOptStr() === 'opt', 'opt_str');
    check(iterator_to_array($m->getFlags()) === [true, false, true], 'flags');
}

check(build()->serializeToString() === $reference, 'generated encode equals the protoc reference bytes');
verify(Structtest_Scalars3::fromString($reference));
check((new Structtest_Scalars3())->serializeToString() === '', 'empty generated message is empty');

$zero = new Structtest_Scalars3();
$zero->setOptI32(0);
$zeroBack = Structtest_Scalars3::fromString($zero->serializeToString());
check($zeroBack->hasOptI32() && $zeroBack->getOptI32() === 0, 'explicit zero presence round-trips');

$nested = (new Structtest_Scalars3())->setInner((new Structtest_Inner3())->setName('kid'));
check(Structtest_Scalars3::fromString($nested->serializeToString())->getInner()->getValue() === 0, 'nested generated message');

// Cross-file references resolve to the sibling file's classes (one shared
// Pbwire\Gen namespace): UsesDep names Xdep_DepMsg from xdep.php.
$xreference = (string) file_get_contents(__DIR__ . '/../../../codegen/testdata/xfile.bin');
$xbuilt = (new Xfile_UsesDep())
    ->setSingle((new Xdep_DepMsg())->setName('one')->setValue(7))
    ->setMany([(new Xdep_DepMsg())->setName('a'),
               (new Xdep_DepMsg())->setName('b')->setValue(-1)])
    ->setNote('hi');
check($xbuilt->serializeToString() === $xreference, 'xfile encode equals the protoc reference bytes');
$xback = Xfile_UsesDep::fromString($xreference);
check($xback->getSingle()->getName() === 'one' && $xback->getSingle()->getValue() === 7, 'xfile single');
check(count($xback->getMany()) === 2 && $xback->getMany()[1]->getValue() === -1, 'xfile many');
check($xback->getNote() === 'hi', 'xfile note');

// Dual registration: embedded set by default, external file via use_schema.
PbwireFile_Matrix3::preload();
check(in_array('structtest.Scalars3', PbwireFile_Matrix3::MESSAGE_NAMES, true), 'registry lists every message');
$reference_oneof = (string) file_get_contents(__DIR__ . '/../../../codegen/testdata/oneof1.bin');
$ext = \Pbwire\Schema::fromFile(__DIR__ . '/../../../codegen/testdata/oneof1.desc');
PbwireFile_Oneof1::use_schema($ext);
$back = Spectest_Oneof1::fromString($reference_oneof);
check($back->getName() === 'a' && $back->getText() === 'hi', 'external schema decodes');
check($back->serializeToString() === $reference_oneof, 'external re-encodes');
// A foreign schema resolves nothing here: decode fails loudly.
PbwireFile_Oneof1::use_schema(PbwireFile_Matrix3::schema());
$thrown = false;
try {
    Spectest_Oneof1::fromString($reference_oneof);
} catch (\Throwable $e) {
    $thrown = true;
}
check($thrown, 'foreign schema fails loudly');
// Clearing the override restores the embedded set.
PbwireFile_Oneof1::use_schema(null);
check(Spectest_Oneof1::fromString($reference_oneof)->getName() === 'a', 'cleared override restores embedded');
PbwireFile_Oneof1::init();
check(Spectest_Oneof1::fromString($reference_oneof)->getName() === 'a', 'init keeps embedded');

/* RepeatedField out-of-range reads fail like writes do (no warning+null). */
$rf = new \Pbwire\RepeatedField('int32', [1, 2]);
foreach ([2, -1, 'a'] as $badIndex) {
    try {
        $rf[$badIndex];
        check(false, "RepeatedField get at $badIndex accepted");
    } catch (\OutOfRangeException) {
        check(true, "RepeatedField get at $badIndex rejected");
    }
}
check($rf[1] === 2 && isset($rf[0]) && !isset($rf[5]), 'RepeatedField in-range access intact');

/* Non-integer offsets: isset must not deprecate or throw, and get/set must
 * fail with OutOfRangeException, not a string-conversion Error. */
check(!isset($rf[1.5]) && !isset($rf[null]) && !isset($rf[new stdClass]), 'RepeatedField isset rejects non-int offsets');
foreach ([1.5, new stdClass] as $badKey) {
    try {
        $rf[$badKey];
        check(false, 'RepeatedField get non-int accepted');
    } catch (\OutOfRangeException) {
        check(true, 'RepeatedField get non-int rejected');
    }
    try {
        $rf[$badKey] = 1;
        check(false, 'RepeatedField set non-int accepted');
    } catch (\OutOfRangeException) {
        check(true, 'RepeatedField set non-int rejected');
    }
}

printf("generated_test: %d checks passed\n", $checks);
