import os
from pathlib import Path

from socgen.lib.support import absolute_path, has_value, realpath, stringify


class Error(Exception):
    pass


def materialize(contents, *, base_dir):
    base = realpath(base_dir)

    def build_line(raw):
        line = raw.strip()
        if not line:
            return None
        if line.startswith("+incdir+"):
            return (
                f"+incdir+{stringify(resolve(line.removeprefix('+incdir+'), base, directory=True))}"
            )
        if line.startswith("-i "):
            return (
                f"-i {stringify(resolve(line.removeprefix('-i ').strip(), base, directory=True))}"
            )
        if line.startswith(("+define+", "-d ")):
            return line
        if line.startswith("-"):
            raise Error(f"unsupported filelist option {line}")
        else:
            return resolve(line, base, directory=False)

    lines = [
        entry
        for entry in (build_line(raw) for raw in contents.splitlines(True))
        if entry is not None and entry is not False
    ]
    return "\n".join(map(stringify, lines)) + "\n"


def resolve(path, base, *, directory):
    if os.path.isabs(Path(path)):
        expanded = absolute_path(path)
    else:
        expanded = absolute_path(path, base)
    if has_value(directory):
        valid = os.path.isdir(expanded)
    else:
        valid = os.path.isfile(expanded)
    if not has_value(valid):
        raise Error(f"filelist path does not exist: {path}")
    return realpath(expanded)
