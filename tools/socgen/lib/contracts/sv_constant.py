import re

from socgen.lib.support import find_match, has_value, match_pattern, stringify


def normalize(value):
    if type(value) is int:
        return stringify(value)
    if value is True:
        return "1'b1"
    if value is False:
        return "1'b0"
    if isinstance(value, str):
        if match_pattern(value, re.compile("\\A(?:-?\\d+|'[01xXzZ])\\Z")):
            return value
        literal = find_match(
            value, re.compile("\\A[1-9]\\d*'[sS]?([bodhBODH])([0-9a-fA-F_xXzZ?]+)\\Z")
        )
        if has_value(literal):
            digits = literal[2].replace("_", "")
            pattern = {
                "b": re.compile("\\A[01xXzZ?]+\\Z"),
                "o": re.compile("\\A[0-7xXzZ?]+\\Z"),
                "d": re.compile("\\A(?:\\d+|[xXzZ?])\\Z"),
                "h": re.compile("\\A[0-9a-fA-FxXzZ?]+\\Z"),
            }
            if match_pattern(digits, pattern[literal[1].lower()]):
                return value
    raise ValueError("must be a safe SystemVerilog constant")
