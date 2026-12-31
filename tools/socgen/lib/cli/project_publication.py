"""Stage a complete, verified project next to its destination before publishing."""

import fcntl
import os
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager, nullcontext
from datetime import datetime, timezone
from pathlib import Path

from socgen.lib.artifacts import archive_verifier
from socgen.lib.compiler import generator_application as app
from socgen.lib.diagnostics import Error
from socgen.lib.project import project_resolver
from socgen.lib.support import content_hash, file_hash, read_yaml_file

ROOT = Path(app.ROOT)
POLICY = "verified_fsynced_sibling_atomic_rename"
ARCHIVE = ("project", "allocation_lock", "resolved_config", "publish_report")
REPORT_FIELDS = set(
    """schema policy replace_requested replaced_existing reused project
inner_lock_sha256 candidate_content_sha256 published_content_sha256 lock_wait_ms
cleanup_actions transaction_started_at candidate_completed_at""".split()
)


def reject(message):
    raise Error(message, code="SOCGEN-E424", context="project publication")


def hook(stage):
    if (
        os.getenv("SOCGEN_ENABLE_TEST_HOOKS") == "1"
        and os.getenv("SOCGEN_ATOMIC_TEST_FAIL_AT") == stage
    ):
        reject(f"injected atomic generation failure at {stage}")


def timestamp():
    return datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")


def sync(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def sync_tree(path):
    for directory, dirs, files in os.walk(path, topdown=False):
        for file in files:
            sync(Path(directory) / file)
        sync(directory)


@contextmanager
def staged_yaml(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        dir=path.parent, prefix=".allocation-", suffix=".yaml", mode="w", delete=False
    ) as f:
        candidate = Path(f.name)
        try:
            f.write(app.yaml_dump(value))
            f.flush()
            os.fsync(f.fileno())
            yield candidate
        finally:
            candidate.unlink(missing_ok=True)


def atomic_yaml(path, value):
    with staged_yaml(path, value) as tmp:
        tmp.replace(path)
    sync(path.parent)


def setting(name, default, low, high):
    value = int(os.getenv(name, str(default)))
    if not low <= value <= high:
        reject(f"{name} must be in [{low}, {high}]")
    return value


@contextmanager
def publication_lock(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    timeout = setting("SOCGEN_PUBLISH_LOCK_TIMEOUT_MS", 10000, 0, 60000)
    age = setting("SOCGEN_STALE_PUBLISH_AGE_SECONDS", 3600, 1, 604800)
    fd = os.open(f"{path}.publish.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "r+") as lock:
        started = time.monotonic()
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if (time.monotonic() - started) * 1000 >= timeout:
                    reject(f"timed out waiting for generator publishing {path}")
                time.sleep(0.05)
        waited = int((time.monotonic() - started) * 1000)
        if os.getenv("SOCGEN_ENABLE_TEST_HOOKS") == "1" and os.getenv("SOCGEN_ATOMIC_TEST_HOLD_MS"):
            time.sleep(setting("SOCGEN_ATOMIC_TEST_HOLD_MS", 1, 1, 5000) / 1000)
        cleaned = []
        pattern = re.compile(rf"\.{re.escape(path.name)}\.(staging|replay|backup)\.\d+\.[a-f0-9]+")
        for old in sorted(path.parent.iterdir()):
            match = pattern.fullmatch(old.name)
            if not match or old.is_symlink() or not old.is_dir():
                continue
            stat = old.stat()
            if stat.st_uid != os.getuid():
                continue
            if match[1] == "backup":
                reject(f"orphan backup requires manual recovery: {old}")
            if time.time() - stat.st_mtime >= age:
                shutil.rmtree(old)
                cleaned.append(old.name)
        if cleaned:
            sync(path.parent)
        yield waited, cleaned


def content_digest(path):
    excluded = {
        "publish_report.yaml",
        "project_resolution.yaml",
        "project_manifest.sha256",
        "socgen.config",
        "kconfig_project.json",
        "kconfig_manifest.sha256",
    }
    entries = []
    for f in sorted(path.rglob("*")):
        rel = f.relative_to(path)
        top = rel.parts[0]
        if (
            top in ("obj", "xsim", "work")
            or top.startswith("obj_")
            or str(rel) in excluded
            or f.suffix in (".log", ".jou")
        ):
            continue
        if f.is_symlink():
            reject(f"unexpected symbolic link in published content: {rel}")
        if f.is_file():
            entries.append(f"{rel}\0{file_hash(f)}\n")
    return content_hash("".join(sorted(entries)))


def inside(path):
    path = Path(path).resolve()
    if path == ROOT or not path.is_relative_to(ROOT):
        reject(f"path escapes repository: {path}")
    return path


def resolve(project, lock):
    return project_resolver.resolve(
        project_path=str(project),
        root=str(ROOT),
        previous_lock_path=str(lock) if lock.is_file() else None,
    )


def verify_sources(path, allocation):
    sources = {
        allocation["project"]: allocation["project_sha256"],
        **allocation["base_sources"],
        **allocation["catalog_sources"],
    }
    profile = allocation.get("platform_profile")
    if profile:
        sources[f"soc/platform_profiles/{profile['name']}.yaml"] = profile["sha256"]
        sources["soc/platform_profiles/profile_schema.yaml"] = profile["schema_sha256"]
    bundle = allocation.get("source_bundle_catalog")
    if bundle:
        sources[bundle["source"]] = bundle["sha256"]
    for name, expected in sources.items():
        src = inside((path if name == "project.yaml" else ROOT) / name)
        if not src.is_file() or file_hash(src) != expected:
            reject(f"project source checksum mismatch: {name}")


def inner(*args):
    try:
        app.main(list(map(str, args)))
    except SystemExit as exc:
        if exc.code:
            raise


def verify(path):
    meta = archive_verifier.verify(str(path))
    report = read_yaml_file(path / "publish_report.yaml")
    if not isinstance(report, dict) or set(report) != REPORT_FIELDS:
        reject("publish report is not a strict schema-2 map")
    if report["schema"] != 2 or report["policy"] != POLICY or report["reused"] is not False:
        reject("publish report policy mismatch")
    if (
        report["project"] != meta["name"]
        or report["inner_lock_sha256"] != meta["inner_lock_sha256"]
        or file_hash(path / "lock.yaml") != meta["inner_lock_sha256"]
    ):
        reject("publish report inner lock mismatch")
    if report["candidate_content_sha256"] != report["published_content_sha256"] or report[
        "published_content_sha256"
    ] != content_digest(path):
        reject("published content hash mismatch")
    if (
        any(type(report[k]) is not bool for k in ("replace_requested", "replaced_existing"))
        or type(report["lock_wait_ms"]) is not int
        or report["lock_wait_ms"] < 0
    ):
        reject("invalid publish report fields")
    if not isinstance(report["cleanup_actions"], list) or not all(
        isinstance(v, str) for v in report["cleanup_actions"]
    ):
        reject("invalid publish cleanup actions")
    for field in ("transaction_started_at", "candidate_completed_at"):
        datetime.fromisoformat(report[field].replace("Z", "+00:00"))
    verify_sources(path, read_yaml_file(path / "allocation_lock.yaml"))
    inner("--verify", path)
    print(f"SOCGEN_CONFIG_VERIFY_PASS project={meta['name']} out={path}")
    return meta


def archive(path, result, replace, existing, wait, cleaned, started):
    atomic_yaml(
        path / "allocation_lock.yaml",
        {
            **result["allocation_lock"],
            "project": "project.yaml",
            "project_sha256": file_hash(path / "project.yaml"),
        },
    )
    lock = read_yaml_file(path / "lock.yaml")
    for name in ("project.yaml", "allocation_lock.yaml"):
        if name in lock["sources"]:
            lock["sources"][name] = file_hash(path / name)
    atomic_yaml(path / "lock.yaml", lock)
    atomic_yaml(path / "resolved_config.yaml", result["config"])
    digest = content_digest(path)
    name = result["config"]["name"]
    inner_hash = file_hash(path / "lock.yaml")
    atomic_yaml(
        path / "publish_report.yaml",
        dict(
            schema=2,
            policy=POLICY,
            replace_requested=replace,
            replaced_existing=existing,
            reused=False,
            project=name,
            inner_lock_sha256=inner_hash,
            candidate_content_sha256=digest,
            published_content_sha256=digest,
            lock_wait_ms=wait,
            cleanup_actions=cleaned,
            transaction_started_at=started,
            candidate_completed_at=timestamp(),
        ),
    )
    hashes = {f"{k}_sha256": file_hash(path / f"{k}.yaml") for k in ARCHIVE}
    atomic_yaml(
        path / "project_resolution.yaml",
        dict(schema=1, name=name, inner_lock_sha256=inner_hash, **hashes),
    )
    (path / "project_manifest.sha256").write_text(
        "".join(
            f"{file_hash(path / (k + '.yaml'))}  {k}.yaml\n"
            for k in (*ARCHIVE, "project_resolution")
        )
    )


def sibling(out, kind):
    return out.with_name(f".{out.name}.{kind}.{os.getpid()}.{secrets.token_hex(6)}")


def verify_replay(staging, out):
    replay = sibling(out, "replay")
    try:
        subprocess.run(
            [staging / "replay.sh"],
            env={**os.environ, "PYTHON": sys.executable, "SOCGEN_REPLAY_OUT": str(replay)},
            cwd=ROOT,
            check=True,
        )
        inner("--verify", replay)

        def outputs(path):
            return {
                k: v
                for k, v in read_yaml_file(path / "lock.yaml")["outputs"].items()
                if k.startswith("generated/")
            }

        expected = outputs(staging)
        if not expected or outputs(replay) != expected:
            reject("saved configuration replay changed generated artifacts")
    finally:
        if replay.exists():
            shutil.rmtree(replay)


def generate(project, lock, out, update_lock=False, replace=False):
    if project == lock or any(v.is_relative_to(out) for v in (project, lock)) or out.is_symlink():
        reject("output, project and allocation lock must be separate")
    if out.exists() and (
        not out.is_dir() or (any(out.iterdir()) and not (out / "project_resolution.yaml").is_file())
    ):
        reject("refusing to overwrite unrecognized project output")
    with (
        publication_lock(out) as (wait, cleaned),
        publication_lock(lock) if update_lock else nullcontext(),
    ):
        result = resolve(project, lock)
        if not update_lock and not lock.is_file():
            reject("allocation lock does not exist; run lock")
        wanted = {
            **result["allocation_lock"],
            "project": "project.yaml",
            "project_sha256": file_hash(project),
        }
        with (
            staged_yaml(lock, result["allocation_lock"])
            if update_lock
            else nullcontext(lock) as candidate
        ):
            if {**read_yaml_file(candidate), "project": "project.yaml"} != wanted:
                reject("allocation lock differs from resolution; update the lock")

            def commit():
                if update_lock:
                    hook("before_lock_commit")
                    if not lock.is_file() or file_hash(candidate) != file_hash(lock):
                        candidate.replace(lock)

            reused = False
            if out.is_dir() and any(out.iterdir()):
                try:
                    verify(out)
                    reused = read_yaml_file(
                        out / "allocation_lock.yaml"
                    ) == wanted and read_yaml_file(out / "lock.yaml")["config_path"] == str(
                        project.relative_to(ROOT)
                    )
                except (Error, OSError, ValueError, KeyError):
                    if not replace:
                        raise
                if not reused and not replace:
                    reject("existing output differs; use --replace")
            if reused:
                commit()
            else:
                publish(out, project, candidate, result, replace, wait, cleaned, commit)
            if update_lock:
                sync(lock.parent)
    print(
        f"SOCGEN_CONFIG_GENERATE_PASS project={project.relative_to(ROOT)} out={out.relative_to(ROOT)} reused={int(reused)}"
    )


def publish(out, project, candidate, result, replace, wait, cleaned, commit):
    staging = sibling(out, "staging")
    backup = sibling(out, "backup")
    started = timestamp()
    staging.mkdir()
    visible = False
    try:
        args = ["--project", project, "--allocation-lock", candidate]
        hook("before_check")
        inner(*args, "--check")
        hook("after_check")
        inner(*args, "--out", staging)
        hook("after_inner")
        archive(staging, result, replace, out.exists(), wait, cleaned, started)
        hook("after_archive")
        verify(staging)
        hook("after_verify")
        verify_replay(staging, out)
        hook("after_replay")
        hook("before_fsync")
        sync_tree(staging)
        hook("after_fsync")
        if out.exists():
            out.rename(backup)
            sync(out.parent)
            hook("after_backup")
        hook("before_publish")
        staging.rename(out)
        visible = True
        hook("after_publish")
        sync(out.parent)
        commit()
    except BaseException:
        if visible:
            shutil.rmtree(out)
        if backup.exists():
            backup.rename(out)
        sync(out.parent)
        raise
    finally:
        if staging.exists():
            shutil.rmtree(staging)
    if backup.exists():
        shutil.rmtree(backup)
    sync(out.parent)
