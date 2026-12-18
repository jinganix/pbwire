'use strict';

/* Stage-A split profile: where does the pure-TS core spend each op?
 * encode: fill (nativeObject) | tree-build (fromObject) | encode-tree (encode)
 * decode: decode-tree (decode) | materialize (toObject)
 * Fixed counts, best of 3. Totals should land near bench.js core rows. */

const path = require('node:path');

const { Schema, fromObject, toObject } = require(path.join(__dirname, '..', 'lib', 'core', 'schema.js'));
const { nativeObject, TIERS } = require('./payload');
const coreArm = require('./c-core');

const type = (() => {
    const schema = Schema.fromFile(path.join(__dirname, '..', 'benchmarks', 'gen', 'matrix3.desc'));
    return schema.message('structtest.Scalars3');
})();

const COUNTS = { small: 20000, medium: 20000, large: 2000, xlarge: 500 };

function best(count, op) {
    op(); // warm up
    let bestNs = Infinity;
    for (let p = 0; p < 3; p++) {
        const start = process.hrtime.bigint();
        for (let i = 0; i < count; i++) {
            op();
        }
        const ns = Number(process.hrtime.bigint() - start) / count;
        if (ns < bestNs) {
            bestNs = ns;
        }
    }
    return bestNs;
}

for (const { label, repeats, bytes } of TIERS) {
    const count = COUNTS[label];
    const wire = Buffer.from(coreArm.marshal(nativeObject(repeats)));
    if (wire.length !== bytes) {
        console.log(`FAIL ${label}: ${wire.length} bytes, want ${bytes}`);
        process.exitCode = 1;
        continue;
    }
    const obj = nativeObject(repeats);
    const tree = fromObject(type.def, obj);
    const fill = best(count, () => nativeObject(repeats));
    const build = best(count, () => fromObject(type.def, nativeObject(repeats)));
    const enc = best(count, () => type.encode(fromObject(type.def, nativeObject(repeats))));
    // Tree-encode and full marshal for cross-check (prebuilt tree, no fill/build).
    const encTree = best(count, () => type.encode(tree));
    const full = best(count, () => coreArm.marshal(nativeObject(repeats)));
    const direct = best(count, () => type.encodeObjectDirect(nativeObject(repeats)));
    const decTree = best(count, () => type.decode(wire));
    const msg = type.decode(wire);
    const mat = best(count, () => toObject(type.decode(wire)));
    const fullDec = best(count, () => coreArm.unmarshal(wire));
    const directDec = best(count, () => type.decodeObjectDirect(wire));
    const fmt = (ns) => `${ns.toFixed(0).padStart(10)} ${(bytes / ns * 1000).toFixed(1).padStart(8)}`;
    console.log(`${label}: ${bytes} bytes x${repeats}, n=${count}`);
    console.log(`  fill      ${fmt(fill)}   (ns/op, MB/s)`);
    console.log(`  build     ${fmt(build)}`);
    console.log(`  enc-tree  ${fmt(encTree)}`);
    console.log(`  enc-total ${fmt(enc)}   sum(fill+build+enctree)=${(fill + build + encTree).toFixed(0)} full-marshal=${full.toFixed(0)} direct=${direct.toFixed(0)}`);
    console.log(`  dec-tree  ${fmt(decTree)}`);
    console.log(`  material  ${fmt(mat)}`);
    console.log(`  dec-total ${(decTree + mat).toFixed(0).padStart(10)}   full-unmarshal=${fullDec.toFixed(0)} direct-dec=${directDec.toFixed(0)}`);
}
