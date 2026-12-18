import { spawn } from "node:child_process";

export function runManagedProcess(command, args, options = {}) {
    const timeoutMs = Number(options.timeoutMs || 120_000);
    return new Promise((resolve, reject) => {
        if (options.signal?.aborted) return reject(abortError());
        const child = spawn(command, args, {
            cwd: options.cwd,
            windowsHide: true,
            detached: process.platform !== "win32",
            env: {
                ...process.env,
                HOME: process.env.HOME || process.env.USERPROFILE || process.cwd(),
                TMPDIR: process.env.TMPDIR || process.env.TEMP,
                LANG: process.env.LANG || "en_US.UTF-8",
                ...(options.env || {}),
            },
            stdio: ["ignore", "pipe", "pipe"],
        });
        options.onProcess?.(child);
        const stdoutChunks = [];
        const stderrChunks = [];
        let settled = false;
        let timedOut = false;
        let cancelled = false;
        const terminate = () => terminateProcessTree(child);
        const onAbort = () => { cancelled = true; terminate(); };
        options.signal?.addEventListener("abort", onAbort, { once: true });
        const timer = setTimeout(() => { timedOut = true; terminate(); }, timeoutMs);
        child.stdout?.on("data", (chunk) => stdoutChunks.push(Buffer.from(chunk)));
        child.stderr?.on("data", (chunk) => stderrChunks.push(Buffer.from(chunk)));
        child.on("error", (error) => finish(() => reject(error)));
        child.on("close", (code, signal) => finish(() => {
            if (cancelled) return reject(abortError());
            const stdoutBuffer = Buffer.concat(stdoutChunks);
            const stderrBuffer = Buffer.concat(stderrChunks);
            resolve({
                code: timedOut ? 124 : (Number.isInteger(code) ? code : 127),
                signal,
                timedOut,
                stdoutBuffer,
                stderrBuffer,
                stdout: options.encoding === null ? "" : stdoutBuffer.toString(options.encoding || "utf8"),
                stderr: stderrBuffer.toString(options.encoding || "utf8"),
            });
        }));

        function finish(callback) {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            options.signal?.removeEventListener("abort", onAbort);
            options.onProcess?.(null);
            callback();
        }
    });
}

export function terminateProcessTree(child) {
    if (!child?.pid || child.exitCode !== null) return false;
    return terminateProcessIdTree(child.pid, child);
}

export function terminateProcessIdTree(pid, child = null) {
    if (!Number.isInteger(Number(pid)) || Number(pid) <= 0) return false;
    try {
        if (process.platform === "win32") {
            spawn("taskkill", ["/pid", String(pid), "/T", "/F"], { windowsHide: true, stdio: "ignore" }).unref();
        } else {
            try { process.kill(-Number(pid), "SIGTERM"); } catch { child?.kill("SIGTERM"); }
            setTimeout(() => {
                if (child && child.exitCode !== null) return;
                try { process.kill(-Number(pid), "SIGKILL"); } catch { child?.kill("SIGKILL"); }
            }, 750).unref();
        }
        return true;
    } catch { return false; }
}

function abortError() { return Object.assign(new Error("Native conversion was cancelled."), { name: "AbortError", code: "JOB_CANCELLED" }); }
