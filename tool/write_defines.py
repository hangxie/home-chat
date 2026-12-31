#!/usr/bin/env python3
"""Collect HomeChat build-time defaults from ENV_FILE and environment variables.

Writes a chmod-600 JSON file suitable for `flutter --dart-define-from-file` so
tokens never appear in command-line arguments or process listings.
"""

import json
import os
import sys
from pathlib import Path

KEYS = [
    ("STT_URL", ["STT_URL", "CHAT_STT_URL"]),
    ("STT_MODEL", ["STT_MODEL", "CHAT_STT_MODEL"]),
    ("STT_TOKEN", ["STT_TOKEN", "CHAT_STT_TOKEN"]),
    ("LLM_URL", ["LLM_URL", "CHAT_LLM_URL"]),
    ("LLM_MODEL", ["LLM_MODEL", "CHAT_LLM_MODEL"]),
    ("LLM_TOKEN", ["LLM_TOKEN", "CHAT_LLM_TOKEN"]),
    ("TTS_URL", ["TTS_URL", "CHAT_TTS_URL"]),
    ("TTS_MODEL", ["TTS_MODEL", "CHAT_TTS_MODEL"]),
    ("TTS_TOKEN", ["TTS_TOKEN", "CHAT_TTS_TOKEN"]),
    ("VOICE", ["VOICE", "CHAT_VOICE"]),
]


def parse_env_file(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        if key.startswith("export "):
            key = key[7:].strip()
        val = val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
            val = val[1:-1]
        values[key] = val
    return values


def main() -> int:
    if len(sys.argv) != 2:
        print(f"usage: {sys.argv[0]} <output.json>", file=sys.stderr)
        return 2

    file_env = parse_env_file(Path(os.environ.get("ENV_FILE", "")))
    out: dict[str, str] = {}
    for target, aliases in KEYS:
        for name in aliases:
            val = os.environ.get(name) or file_env.get(name)
            if val:
                out[target] = val
                break

    dest = Path(sys.argv[1])
    fd = os.open(dest, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(out, handle)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
