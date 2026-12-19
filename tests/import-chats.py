from pathlib import Path
import subprocess
import json
import sys
import tempfile
from uuid import uuid4

with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    sid = str(uuid4())
    output = root / "index.json"
    for file, record in [
        ("sessions/2026/rollout-a.jsonl",dict(type="session_meta",payload=dict(id=sid,cwd=temp))),
        ("sessions/2026/rollout-b.jsonl",dict(type="session_meta",payload=dict(id=sid,cwd=temp))),
        ("projects/a/session.jsonl",dict(sessionId=sid,cwd=temp)),
        ("projects/a/side.jsonl",dict(sessionId=str(uuid4()),cwd=temp,isSidechain=True)),
        ("projects/a/invalid.jsonl",dict(sessionId="invalid",cwd=temp))]:
        path = root / file
        path.parent.mkdir(parents=True,exist_ok=True)
        path.write_text("invalid\n"+json.dumps(dict(record,message="secret-fixture"))+"\n")
    for _ in range(2):
        subprocess.run([sys.executable,str(Path(__file__).resolve().parents[1]/"scripts/import-chats.py"),
                        "--codex",temp,"--claude",temp,"--output",str(output)],check=True)
        data = output.read_text(encoding="utf-8")
        rows=json.loads(data)
        assert len(rows)==2 and "secret-fixture" not in data
        assert {r["engine"] for r in rows}=={"Codex","Claude Code"}
    print("PASS import, repeat, malformed rows, sidechains, privacy")
