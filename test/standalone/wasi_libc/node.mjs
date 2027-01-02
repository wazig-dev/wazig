// Runs a WASI Preview 1 program in Node.js: `node node.mjs PROGRAM FOLDER`. The program gets the folder as `.`.
import { readFile } from 'node:fs/promises';
import { WASI } from 'node:wasi';

const [program, folder] = process.argv.slice(2);
const wasi = new WASI({ version: 'preview1', args: [program], preopens: { '.': folder } });
const { instance } = await WebAssembly.instantiate(await readFile(program), wasi.getImportObject());
process.exit(wasi.start(instance));
