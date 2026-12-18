"""Conservative local publication scan. Matches are never printed as secret values."""
import re

PATTERNS = {
    'user-directory': rb'/Users/' + rb'[a-zA-Z0-9._-]+/',
    'volume-directory': rb'/Volumes/' + rb'[^/\s|]+/',
    'private-key': rb'-----BEGIN (?:[A-Z0-9]+ )?PRIVATE KEY-----',
    'github-token': rb'\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{30,})\b',
    'aws-key': rb'\b(?:AKIA|ASIA)[A-Z0-9]{16}\b',
    'assigned-secret': rb'(?i:(?:api[_-]?key|password|token|secret))\s*=\s*["\'][A-Za-z0-9_./+-]{16,}["\']',
}


def private_content(data):
    return [name for name, pattern in PATTERNS.items() if re.search(pattern, data)]
