#!/usr/bin/env python3
"""Build a local resume index. Never copy messages, credentials or tool output."""
import argparse
import json
import os
from pathlib import Path
import tempfile
from uuid import UUID


def metadata(path, engine):
    with path.open("rb") as stream:
        for _ in range(100):
            line = stream.readline(2_000_001)
            if not line or len(line) > 2_000_000:
                break
            try:
                record = json.loads(line)
                if not isinstance(record, dict):
                    continue
                if engine == "Codex":
                    if record.get("type") != "session_meta":
                        continue
                    data = record.get("payload")
                    if not isinstance(data, dict) or isinstance(data.get("source"), dict):
                        continue
                    sid = data["id"]
                else:
                    if record.get("isSidechain"):
                        continue
                    data = record
                    sid = data["sessionId"]
                sid = str(UUID(str(sid)))
                cwd = Path(data["cwd"])
                if not cwd.is_absolute() or not cwd.is_dir():
                    continue
                folder = cwd.resolve()
                return dict(engine=engine, id=sid, folder=str(folder),
                            title=f"{folder.name} · {engine} · {sid[:8]}")
            except (TypeError, KeyError, ValueError, OSError):
                continue


def collect(codex, claude):
    found = {}
    for engine, root, pattern in [("Codex", codex / "sessions", "**/rollout-*.jsonl"),
                                  ("Claude Code", claude / "projects", "*/*.jsonl")]:
        for path in root.glob(pattern):
            try:
                if path.is_symlink() or not path.is_file() or root.resolve() not in path.resolve().parents:
                    continue
                row = metadata(path, engine)
                if row:
                    key = engine, row["id"]
                    modified = path.stat().st_mtime_ns
                    if key not in found or modified > found[key][0]:
                        found[key] = modified, row
            except OSError:
                continue
    return [row for _, row in sorted(found.values(), key=lambda pair: -pair[0])]


def main():
    home = Path.home()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--codex", type=Path, default=Path(os.getenv("CODEX_HOME") or home / ".codex"))
    parser.add_argument("--claude", type=Path, default=Path(os.getenv("CLAUDE_CONFIG_DIR") or home / ".claude"))
    parser.add_argument("--output", type=Path, default=home / ".chernushka" / "sessions.json")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    rows = collect(args.codex, args.claude)
    print("Codex:", sum(r["engine"] == "Codex" for r in rows),
          "Claude Code:", sum(r["engine"] == "Claude Code" for r in rows))
    if args.dry_run:
        return
    target = args.output
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=target.parent, delete=False) as tmp:
        json.dump(rows, tmp, ensure_ascii=False)
    try:
        os.replace(tmp.name, target)
    finally:
        Path(tmp.name).unlink(missing_ok=True)


if __name__ == "__main__":
    main()
