import { createReadStream } from "node:fs";
import { stat } from "node:fs/promises";
import { readFileRange } from "./files.mjs";
import { runManagedProcess } from "./process-control.mjs";

export async function validatePdfFile(filePath, limits = {}) {
    const maxBytes = positive(limits.maxBytes, 160 * 1024 * 1024);
    const maxPages = positive(limits.maxPages, 500);
    const maxObjects = positive(limits.maxObjects, 250_000);
    const maxDecompressionRatio = positive(limits.maxDecompressionRatio, 250);
    const info = await stat(filePath);
    if (!info.isFile() || info.size < 32) throw pdfError("PDF is empty or truncated.", "PDF_TRUNCATED");
    if (info.size > maxBytes) throw pdfError("PDF exceeds the allowed byte limit.", "PDF_TOO_LARGE");
    const head = await readFileRange(filePath, 0, Math.min(1024, info.size));
    const tail = await readFileRange(filePath, Math.max(0, info.size - 8192), Math.min(8192, info.size));
    if (!head.includes(Buffer.from("%PDF-"))) throw pdfError("PDF header is missing or invalid.", "PDF_HEADER_INVALID");
    if (!tail.includes(Buffer.from("%%EOF")) || !tail.includes(Buffer.from("startxref"))) throw pdfError("PDF cross-reference trailer is missing or truncated.", "PDF_STRUCTURE_INVALID");

    let encrypted = false;
    let pageCount = 0;
    let objectCount = 0;
    let declaredStreamBytes = 0;
    let objectStreams = false;
    let activeContent = false;
    let embeddedFiles = false;
    let carry = "";
    for await (const chunk of createReadStream(filePath, { highWaterMark: 64 * 1024 })) {
        const text = carry + chunk.toString("latin1");
        encrypted ||= /\/Encrypt\b/u.test(text);
        pageCount += (text.match(/\/Type\s*\/Page\b/gu) || []).length;
        objectCount += (text.match(/\b\d+\s+\d+\s+obj\b/gu) || []).length;
        declaredStreamBytes += (text.match(/\/Length\s+(\d+)\b/gu) || []).reduce((total, match) => total + Number(/\d+/u.exec(match)?.[0] || 0), 0);
        objectStreams ||= /\/Type\s*\/ObjStm\b/u.test(text);
        activeContent ||= /\/(JavaScript|JS|OpenAction|AA|Launch)\b/u.test(text);
        embeddedFiles ||= /\/EmbeddedFiles\b/u.test(text);
        if (pageCount > maxPages) throw pdfError(`PDF exceeds the ${maxPages}-page limit.`, "PDF_PAGE_LIMIT_EXCEEDED", { pageCount, maxPages });
        if (objectCount > maxObjects) throw pdfError(`PDF exceeds the ${maxObjects}-object limit.`, "PDF_OBJECT_LIMIT_EXCEEDED", { objectCount, maxObjects });
        if (declaredStreamBytes > info.size * maxDecompressionRatio) throw pdfError("PDF declares an unsafe stream expansion ratio.", "PDF_DECOMPRESSION_RATIO_EXCEEDED");
        carry = text.slice(-96);
    }
    if (pageCount < 1 && objectStreams) {
        const inspection = await inspectCompressedPdfPages(filePath);
        pageCount = inspection.pageCount;
        encrypted ||= inspection.encrypted;
    }
    if (pageCount > maxPages) throw pdfError(`PDF exceeds the ${maxPages}-page limit.`, "PDF_PAGE_LIMIT_EXCEEDED", { pageCount, maxPages });
    if (encrypted) throw pdfError("Encrypted or password-protected PDFs are not accepted by this conversion route.", "PDF_ENCRYPTED");
    if (activeContent) throw pdfError("PDF script or automatic-action markers are not accepted by this conversion route.", "PDF_ACTIVE_CONTENT_BLOCKED");
    if (embeddedFiles) throw pdfError("PDF embedded-file markers are not accepted by this conversion route.", "PDF_EMBEDDED_FILES_BLOCKED");
    if (pageCount < 1) throw pdfError("PDF contains no readable page objects.", "PDF_NO_PAGES");
    return Object.freeze({ bytes: info.size, pageCount, objectCount, encrypted: false, activeContent: false, embeddedFiles: false });
}

async function inspectCompressedPdfPages(filePath) {
    const binary = String(process.env.PDFINFO_BIN || (process.platform === "win32" ? "pdfinfo.exe" : "pdfinfo"));
    let result;
    try {
        result = await runManagedProcess(binary, [filePath], { timeoutMs: 10_000 });
    } catch {
        throw pdfError("PDF page objects are compressed and could not be safely inspected.", "PDF_NO_PAGES");
    }
    const output = `${result.stdout || ""}\n${result.stderr || ""}`;
    const pageCount = Number(/^Pages:\s*(\d+)\s*$/imu.exec(output)?.[1] || 0);
    const encrypted = /^Encrypted:\s*yes\b/imu.test(output);
    if (pageCount < 1) throw pdfError("PDF contains no readable page objects.", "PDF_NO_PAGES");
    return { pageCount, encrypted };
}

function positive(value, fallback) { const number = Number(value); return Number.isFinite(number) && number > 0 ? Math.floor(number) : fallback; }
function pdfError(message, code, details = null) { return Object.assign(new Error(message), { code, details }); }
