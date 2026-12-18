"""Protocol-v1 XLSX supervisor with fixed private paths and isolated local provider."""
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import uuid

COMMANDS = {"pdf_xlsx_extract", "pdf_xlsx_write", "pdf_xlsx_verify", "pdf_pptx_prepare"}


def main():
    rid = str(uuid.UUID(int=0))
    try:
        if os.getpgrp() != os.getpid():
            os.setsid()
        root = Path(sys.argv[1])
        info = root.lstat()
        if (root.parent != Path("/private/tmp") or not root.name.startswith("SPOCR-") or
                not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077 or root.resolve() != root):
            raise ValueError("XLSX_PATH_INVALID")
        raw = sys.stdin.buffer.readline(16385)
        request = json.loads(raw)
        if (len(raw) > 16384 or not raw.endswith(b"\n") or set(request) !=
                {"protocolVersion", "requestId", "command", "input", "options"} or
                type(request["protocolVersion"]) is not int or request["protocolVersion"] != 1 or
                request["command"] not in COMMANDS or request["input"] != {} or request["options"] != {}):
            raise ValueError("XLSX_REQUEST_INVALID")
        uuid.UUID(request["requestId"])
        rid = request["requestId"]
        command = request["command"]
        inputs = ("input.pdf", "pptx-mode.txt") if command == "pdf_pptx_prepare" else ("input.pdf", "xlsx-options.json") if command == "pdf_xlsx_extract" else ("xlsx-model.json",)
        for name in inputs:
            path = root / name
            item = path.lstat()
            if not stat.S_ISREG(item.st_mode) or item.st_nlink != 1 or item.st_size > 100 * 1024 * 1024:
                raise ValueError("XLSX_INPUT_INVALID")
        args = [sys.argv[2], "-I", "-B", str(Path(__file__).with_name("pdf_pptx.py" if command == "pdf_pptx_prepare" else "pdf_xlsx.py")), str(root), command, *sys.argv[3:]]
        child = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        code = "XLSX_ENGINE_FAILED"
        for line in child.stdout:
            if len(line) > 4096:
                raise ValueError("XLSX_FRAME_LIMIT")
            event = json.loads(line)
            if "progress" in event:
                print(json.dumps(dict(protocolVersion=1, requestId=rid, status="progress",
                                      progress=event["progress"], warnings=[], error=None)), flush=True)
            if "error" in event:
                code = event["error"]
        if child.wait() != 0:
            raise ValueError(code)
        print(json.dumps(dict(protocolVersion=1, requestId=rid, status="success", result={},
                              warnings=[], error=None)), flush=True)
    except Exception as error:
        code = str(error) if str(error).startswith(("XLSX_", "PPTX_")) and len(str(error)) < 80 else "XLSX_ENGINE_FAILED"
        print(json.dumps(dict(protocolVersion=1, requestId=rid, status="error", warnings=[],
                              error={"code": code, "message": code})), flush=True)
        if os.getpgrp() == os.getpid():
            # Stop any parser or OCR descendants on failure as well as cancellation.
            import signal
            os.killpg(os.getpgrp(), signal.SIGKILL)


if __name__ == "__main__":
    main()
