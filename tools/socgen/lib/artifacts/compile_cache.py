"""Publish validated cache entries and copy only verified builds."""

import fcntl
import hashlib
import json
import shutil
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]
CACHE = ROOT / "build/socgen/cache"


def inside(name, root, label):
    path = Path(name).resolve()
    if root not in path.parents or Path(name).is_symlink():
        raise ValueError(f"{label} escapes {root}")
    return path


def records(root):
    files = []
    for p in sorted(root.rglob("*")):
        if p.is_symlink():
            raise ValueError("cache payload contains symbolic link")
        if p.is_file() and p != root / "manifest.json":
            files.append(
                [
                    p.relative_to(root).as_posix(),
                    hashlib.sha256(p.read_bytes()).hexdigest(),
                    p.stat().st_size,
                ]
            )
    return sorted(files)


def content_sha256(metadata, files):
    data = json.dumps(
        dict(metadata=metadata, files=files), separators=(",", ":"), ensure_ascii=False
    )
    return hashlib.sha256(data.encode()).hexdigest()


def verify(entry):
    try:
        entry = Path(entry)
        data = json.loads((entry / "manifest.json").read_text())
        files = records(entry)
        return (
            data["schema"] == 2
            and data["files"] == files
            and data["content_sha256"] == content_sha256(data["metadata"], files)
        )
    except (OSError, KeyError, ValueError, TypeError):
        return False


def restore(entry, destination):
    if not verify(entry):
        return 1
    shutil.copytree(
        entry,
        destination,
        dirs_exist_ok=True,
        ignore=lambda p, n: ["manifest.json"] if Path(p) == entry else [],
    )
    print(f"SOCGEN_CACHE_HIT entry={entry}")
    return 0


def publish(source, entry, metadata):
    if not source.is_dir():
        raise ValueError("source is missing")
    if entry.is_relative_to(source) or source.is_relative_to(entry):
        raise ValueError("cache entry overlaps payload")
    entry.parent.mkdir(parents=True, exist_ok=True)
    with open(f"{entry}.publish.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if verify(entry):
            return 0
        with tempfile.TemporaryDirectory(dir=entry.parent, prefix=f".{entry.name}.staging.") as tmp:
            staged = Path(tmp) / "payload"
            shutil.copytree(source, staged)
            files = records(staged)
            manifest = dict(
                schema=2,
                created_at=datetime.now(timezone.utc).isoformat(),
                metadata=metadata,
                files=files,
                content_sha256=content_sha256(metadata, files),
            )
            (staged / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
            if not verify(staged):
                raise ValueError("staged entry failed integrity verification")
            if entry.exists():
                shutil.rmtree(entry)
            staged.rename(entry)
    print(f"SOCGEN_CACHE_PUBLISH entry={entry}")
    return 0


def cleanup(root, days):
    if not 1 <= days <= 3650:
        raise ValueError("retention must be 1..3650 days")
    removed = 0
    for path in root.rglob("manifest.json"):
        if (
            path.stat().st_mtime < time.time() - days * 86400
            and path.parent != root
            and verify(path.parent)
        ):
            shutil.rmtree(path.parent)
            removed += 1
    print(f"SOCGEN_CACHE_CLEAN_PASS removed={removed} retention_days={days}")


def main(cmd, *args):
    CACHE.mkdir(parents=True, exist_ok=True)
    if cmd == "cleanup":
        return cleanup(CACHE, int(args[0]) if args else 14)
    if cmd == "publish":
        return publish(
            inside(args[0], ROOT, "source"),
            inside(args[1], CACHE, "cache entry"),
            json.loads(args[2]),
        )
    entry = inside(args[0], CACHE, "cache entry")
    if cmd == "restore":
        return restore(entry, inside(args[1], ROOT, "destination"))
    if cmd != "verify":
        raise ValueError(f"unknown command {cmd}")
    if not verify(entry):
        raise ValueError("integrity verification failed")
    print(f"SOCGEN_CACHE_VERIFY_PASS entry={entry}")


if __name__ == "__main__":
    try:
        sys.exit(main(*sys.argv[1:]))
    except (ValueError, OSError, IndexError) as e:
        sys.exit(f"SOCGEN_CACHE_ERROR {e}")
