import re

from socgen.lib.support import inspect_value, items, match_pattern, stringify


class Error(Exception):
    pass


def emit(resolved_ir):
    try:
        filelists = resolved_ir["filelists"]
        if not (isinstance(filelists, dict) and bool(filelists)):
            raise Error("resolved IR filelists must be a non-empty map")

        def render_emit(name, contents):
            if not match_pattern(
                stringify(name), re.compile("\\A(?:generated/)?[a-zA-Z0-9_.-]+\\.f\\Z")
            ):
                raise Error(f"invalid filelist path {inspect_value(name)}")
            if not isinstance(contents, str):
                raise Error(f"filelist {name} contents must be a string")
            return [name, contents]

        return dict(render_emit(name, contents) for (name, contents) in items(filelists))
    except KeyError as error:
        raise Error(f"resolved IR missing {stringify(error.args[0])}")
