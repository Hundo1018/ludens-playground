// One run of benchmarks/crowd_methods.mojo in wasm64 (Node): prints its csv. scripts/crowd_methods.py time calls it.
// usage: node scripts/crowd_methods_wasm.mjs <host.mjs> <crowd_methods.wasm> <method> <members> <seed> <pillars> <seconds> [name=value ...]
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const [host, wasm, ...words] = process.argv.slice(2);
const { instantiate } = await import(pathToFileURL(host));
const rt = await instantiate(readFileSync(wasm), { libs: [] });
const text = new TextEncoder().encode(words.join(' '));
const at = rt.alloc(text.length);
rt.bytes(at, text.length).set(text);
rt.exports.crowd_methods_csv(at, text.length);
