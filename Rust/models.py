"""Fetch the two pinned TinyASR files for a full source build."""
from pathlib import Path
import hashlib
import urllib.request

url = "https://raw.githubusercontent.com/dkaraush/tinyasr/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/models/"
for name, digest in {
    "en-ru-uk.tzf.gz": "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53",
    "silero_vad.onnx.gz": "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13",
}.items():
    for platform in ("macOS", "Windows"):
        path = Path(__file__).parent / platform / "vendor/tinyasr/models" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        if path.is_file() and hashlib.sha256(path.read_bytes()).hexdigest() == digest:
            data = path.read_bytes()
        elif platform == "macOS":
            with urllib.request.urlopen(url + name, timeout=120) as response:
                data = response.read()
        if hashlib.sha256(data).hexdigest() != digest:
            raise RuntimeError("Checksum mismatch for " + name)
        path.write_bytes(data)
