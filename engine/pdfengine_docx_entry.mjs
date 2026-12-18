import { readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";
// Resolved by the development bundler from the local pdfengine checkout.
import { convert } from "@pdfengine/engine";

const [root, wasmPath] = process.argv.slice(2);
const wasm = await readFile(wasmPath);
const result = await convert(new Uint8Array(await readFile(join(root, "input.pdf"))), {
    to: "docx",
    mode: "hybrid",
    wasm: { wasmBinary: wasm.buffer.slice(wasm.byteOffset, wasm.byteOffset + wasm.byteLength) },
});
if (result.blob.size > 100 * 1024 * 1024) throw new Error("DOCX_OUTPUT_LIMIT");
await writeFile(join(root, "result.docx"), Buffer.from(await result.blob.arrayBuffer()), { flag: "wx" });
const codes = [...new Set(result.report.warnings.map(warning => warning.code))]
    .filter(code => typeof code === "string" && /^[A-Z0-9_]{1,80}$/.test(code));
await writeFile(join(root, "docx-warnings.json"), JSON.stringify(codes.slice(0, 40)), { flag: "wx" });
