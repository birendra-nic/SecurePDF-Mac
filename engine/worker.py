"""Protocol v1 supervisor. No third-party Python packages or HTTP service.

Inspection reuses SecurePDF's JS validator verbatim, NOT a pre-existing Python
PDF algorithm. Compressed object streams fail closed (no external pdfinfo).
"""
import dataclasses
import json
import os
from pathlib import Path
import resource
import stat
import subprocess
import sys
import uuid

MAX_FRAME = 16384
COMMANDS = ('health', 'capabilities', 'inspect_document')

class Rejected(Exception):
    def __init__(self, code):
        self.code = code

@dataclasses.dataclass(frozen=True)
class Request:
    requestId: str
    command: str
    input: dict

    @classmethod
    def parse(cls, data):
        if not isinstance(data, dict) or set(data) != {'protocolVersion', 'requestId', 'command', 'input', 'options'}:
            raise Rejected('INVALID_REQUEST')
        if type(data['protocolVersion']) is not int or data['protocolVersion'] != 1:
            raise Rejected('PROTOCOL_MISMATCH')
        try:
            uuid.UUID(data['requestId'])
        except (ValueError, TypeError, AttributeError):
            raise Rejected('INVALID_REQUEST')
        if data['command'] not in COMMANDS:
            raise Rejected('COMMAND_UNSUPPORTED')
        if not isinstance(data['input'], dict) or data['options'] != {}:
            raise Rejected('INVALID_REQUEST')
        if set(data['input']) != ({'filePath'} if data['command'] == 'inspect_document' else set()):
            raise Rejected('INVALID_REQUEST')
        return cls(data['requestId'], data['command'], data['input'])

def emit(request_id, status, result=None, error=None, progress=None):
    print(json.dumps(dict(protocolVersion=1, requestId=request_id, status=status,
                          result=result, warnings=[], error=error, progress=progress)), flush=True)

def inspect(request, root, node):
    raw = request.input['filePath']
    if not isinstance(raw, str) or raw != str(root / 'input.pdf'):
        raise Rejected('PATH_REJECTED')
    # Root must be a private, caller-created directory, never a user-selected tree.
    info = root.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise Rejected('PATH_REJECTED')
    fd = os.open(raw, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size > 104857600:
            raise Rejected('INPUT_LIMIT')
        # The unchanged validator can spawn pdfinfo for object streams; this
        # demonstrator rejects those instead of trusting an ambient executable.
        with os.fdopen(os.dup(fd), 'rb') as source:
            carry = b''
            while chunk := source.read(65536):
                if b'/ObjStm' in carry + chunk:
                    raise Rejected('COMPRESSED_OBJECTS_UNSUPPORTED')
                carry = chunk[-32:]
        emit(request.requestId, 'progress', progress=0.25)
        completed = subprocess.run([node, '--max-old-space-size=256', str(Path(__file__).with_name('inspect.mjs')), raw],
                                   capture_output=True, timeout=20, check=False,
                                   env={'PATH': '/usr/bin:/bin', 'LANG': 'en_US.UTF-8'})
        if len(completed.stdout) > 65536:
            raise Rejected('OUTPUT_LIMIT')
        data = json.loads(completed.stdout)
        if completed.returncode or 'error' in data:
            raise Rejected(data.get('error', {}).get('code', 'ENGINE_FAILED'))
        return data['result']
    finally:
        os.close(fd)

def main():
    # The app cancels/timeouts by terminating this entire process group.
    # Foundation.Process may already make the child a process-group leader.
    if os.getpgrp() != os.getpid():
        os.setsid()
    resource.setrlimit(resource.RLIMIT_CPU, (25, 25))
    resource.setrlimit(resource.RLIMIT_FSIZE, (10485760, 10485760))
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    root = Path(sys.argv[1])
    node = sys.argv[2]
    request_id = str(uuid.UUID(int=0))
    try:
        frame = sys.stdin.buffer.readline(MAX_FRAME + 1)
        if len(frame) > MAX_FRAME or not frame.endswith(b'\n'):
            raise Rejected('FRAME_LIMIT')
        request = Request.parse(json.loads(frame))
        request_id = request.requestId
        if request.command == 'health':
            result = {'engine': 'SecurePDF desktop adapter', 'python': sys.version.split()[0]}
        elif request.command == 'capabilities':
            result = {'commands': list(COMMANDS), 'inspectionProvider': 'existing-securepdf-js-validator', 'mutations': False}
        else:
            result = inspect(request, root, node)
        emit(request_id, 'success', result=result)
    except Rejected as error:
        emit(request_id, 'error', error={'code': error.code, 'message': 'Request could not be completed safely.'})
    except subprocess.TimeoutExpired:
        emit(request_id, 'error', error={'code': 'JOB_TIMEOUT', 'message': 'Inspection timed out.'})
    except Exception:
        emit(request_id, 'error', error={'code': 'ENGINE_FAILED', 'message': 'Worker failed. No document paths were logged.'})

if __name__ == '__main__':
    main()
