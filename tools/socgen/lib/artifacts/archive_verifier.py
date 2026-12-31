import os
from pathlib import Path

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    basename,
    file_hash,
    freeze,
    items,
    read_yaml_text,
    stringify,
)

REQUIRED = [
    "lock.yaml",
    "project.yaml",
    "allocation_lock.yaml",
    "resolved_config.yaml",
    "project_resolution.yaml",
    "project_manifest.sha256",
    "publish_report.yaml",
]


def verify(out):
    try:
        for name in REQUIRED:
            if not os.path.isfile(os.path.join(out, name)):
                fail_verify(f"project output is missing {name}")
        metadata_path = os.path.join(out, "project_resolution.yaml")
        metadata = load_yaml(metadata_path)
        expected = {
            "project.yaml": metadata["project_sha256"],
            "allocation_lock.yaml": metadata["allocation_lock_sha256"],
            "resolved_config.yaml": metadata["resolved_config_sha256"],
            "publish_report.yaml": metadata["publish_report_sha256"],
            "project_resolution.yaml": sha256(metadata_path),
        }
        actual = Path(os.path.join(out, "project_manifest.sha256")).read_text().splitlines()
        lines = [f"{stringify(digest)}  {name}" for (name, digest) in items(expected)]
        if actual != lines:
            fail_verify("project manifest checksum list mismatch")
        for name, digest in items(expected):
            if sha256(os.path.join(out, name)) != digest:
                fail_verify(f"project archive checksum mismatch: {name}")
        return freeze(metadata)
    except KeyError as error:
        return fail_verify(f"project archive metadata is missing {stringify(error.args[0])}")


def load_yaml(path):
    try:
        return read_yaml_text(Path(path).read_text())
    except ValueError as error:
        return fail_verify(f"cannot parse {basename(path)}: {error}")


def sha256(path):
    return file_hash(path)


def fail_verify(message):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E424",
        context="project archive verification",
        hint="regenerate the project from its accepted project and allocation lock",
    )
