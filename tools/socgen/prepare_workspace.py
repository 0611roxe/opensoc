#!/usr/bin/env python3
"""Assemble a private workspace from the framework and a trusted hardware package."""
import argparse
from pathlib import Path
import re
import shutil
import sys

ROOT = Path(__file__).resolve().parents[2]
FRAMEWORK = ('Makefile', 'requirements.txt', 'rtl', 'sim', 'soc', 'software', 'tools')
INPUTS = ('soc', 'rtl', 'software', 'sim', 'fpga', 'tools/cores', 'tools/ips',
          'tools/platforms', 'tools/socgen/lib/providers/targets')
IGNORE = {'.git', '.local', '.baseline_snapshot', 'build', 'out', '__pycache__'}


def copy_tree(source, dest):
    if source.is_symlink():
        raise ValueError(f'symlinks are unsupported in workspace inputs: {source}')
    if source.is_dir():
        dest.mkdir(parents=True, exist_ok=True)
        for item in sorted(source.iterdir()):
            if item.name not in IGNORE and item.suffix != '.pyc':
                copy_tree(item, dest / item.name)
    elif source.is_file():
        if dest.exists():
            existing, incoming = dest.read_bytes(), source.read_bytes()
            # A package may include copies of the shared schema files.
            if dest.name in {'profile_schema.yaml', 'core_schema.yaml'}:
                existing, incoming = existing.rstrip(b'\r\n'), incoming.rstrip(b'\r\n')
            if incoming != existing:
                raise ValueError(f'input conflicts with framework: {source}')
            return
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, dest)
    else:
        raise ValueError(f'expected a regular file or directory: {source}')


def prepare(inputs, name):
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_-]*', name):
        raise ValueError('use a workspace name with letters, digits, underscores or hyphens')
    if not inputs or not (Path(inputs) / 'soc').is_dir():
        raise ValueError('SOCGEN_INPUTS must point to a trusted package containing soc/')
    package = Path(inputs).resolve()
    base = ROOT / 'build' / 'workspaces'
    if base.resolve() != base:
        raise ValueError('workspace output must be inside build/workspaces/')
    dest = base / name
    if package == dest or package in dest.parents or dest in package.parents:
        raise ValueError('input and destination must be separate')
    for key in INPUTS:
        path = package / key
        if path.resolve() != path:
            raise ValueError(f'symlink in input path: {path}')
    # Exclusive creation protects existing workspaces, including allocation locks.
    dest.mkdir(parents=True)
    try:
        for key in FRAMEWORK:
            copy_tree(ROOT / key, dest / key)
        for key in INPUTS:
            if (package / key).exists():
                copy_tree(package / key, dest / key)
    except BaseException:
        shutil.rmtree(dest)
        raise
    print(f'SOCGEN_WORKSPACE_PASS root={dest}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('inputs')
    parser.add_argument('name')
    args = parser.parse_args()
    try:
        prepare(args.inputs, args.name)
    except (OSError, ValueError) as exc:
        sys.exit(f'cannot prepare workspace: {exc}')
