import { createWriteStream } from "node:fs";
import { mkdir, open, readFile, readdir, rm, stat, unlink } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";
import { once } from "node:events";

export async function createJobWorkspace(jobId) {
    const root = path.join(os.tmpdir(), "securepdf-local-engine", jobId || crypto.randomUUID());
    await mkdir(path.join(root, "out"), { recursive: true, mode: 0o700 });
    await mkdir(path.join(root, "profiles"), { recursive: true, mode: 0o700 });
    return { root, inputPath: path.join(root, "input.pdf"), outputDir: path.join(root, "out"), profileRoot: path.join(root, "profiles") };
}

export async function writeRequestBody(request, targetPath, maxBytes) {
    const declaredLength = Number(request.headers?.["content-length"] || 0);
    if (declaredLength > maxBytes) throw limitError();
    const hash = crypto.createHash("sha256");
    const output = createWriteStream(targetPath, { flags: "wx", mode: 0o600 });
    let total = 0;
    let prefix = Buffer.alloc(0);
    try {
        for await (const rawChunk of request) {
            const chunk = Buffer.from(rawChunk);
            total += chunk.length;
            if (total > maxBytes) throw limitError();
            if (prefix.length < 1024) prefix = Buffer.concat([prefix, chunk.subarray(0, 1024 - prefix.length)]);
            hash.update(chunk);
            if (!output.write(chunk)) await once(output, "drain");
        }
        output.end();
        await once(output, "finish");
        if (total < 8 || !prefix.includes(Buffer.from("%PDF-"))) throw codedError("Request body is not a PDF.", "PDF_HEADER_INVALID");
        return { bytes: total, sha256: hash.digest("hex") };
    } catch (error) {
        output.destroy();
        await unlink(targetPath).catch(() => {});
        throw error;
    }
}

export async function calculateDirectoryBytes(root) {
    let total = 0;
    for (const entry of await readdir(root, { withFileTypes: true })) {
        const child = path.join(root, entry.name);
        if (entry.isDirectory()) total += await calculateDirectoryBytes(child);
        else if (entry.isFile()) total += (await stat(child)).size;
    }
    return total;
}

export async function readFileRange(filePath, start, length) {
    const handle = await open(filePath, "r");
    try {
        const buffer = Buffer.alloc(length);
        const { bytesRead } = await handle.read(buffer, 0, length, start);
        return buffer.subarray(0, bytesRead);
    } finally { await handle.close(); }
}

export async function isValidDocx(pathName) {
    try {
        const info = await stat(pathName);
        if (!info.isFile() || info.size < 100) return false;
        const bytes = await readFile(pathName);
        if (bytes.subarray(0, 2).toString("ascii") !== "PK") return false;
        return bytes.includes(Buffer.from("[Content_Types].xml")) && bytes.includes(Buffer.from("word/document.xml"));
    } catch { return false; }
}

export async function removeWorkspace(root) {
    if (!root) return;
    await rm(root, { recursive: true, force: true }).catch(() => {});
}

function limitError() { return codedError("PDF body exceeds the Local Engine upload limit.", "PDF_TOO_LARGE"); }
function codedError(message, code) { return Object.assign(new Error(message), { code }); }
