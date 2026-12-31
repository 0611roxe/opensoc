from pathlib import Path


def prepare_candidate(path):
    Path(path).mkdir(parents=True, exist_ok=True)


def write_candidate(path, contents, mode=None):
    dest = Path(path)
    prepare_candidate(dest.parent)
    dest.write_bytes(contents) if isinstance(contents, bytes) else dest.write_text(contents)
    if mode is not None:
        dest.chmod(mode)
    return path
