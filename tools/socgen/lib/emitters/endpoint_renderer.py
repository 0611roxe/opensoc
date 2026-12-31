import re

from socgen.lib.support import has_value, match_pattern, stringify


class Error(Exception):
    pass


def declaration(*, signal, endpoint, address_width, array_size=None):
    try:
        validate_signal(signal)
        protocol = endpoint["protocol"]
        addr = endpoint.get("address_width", address_width)
        data = endpoint["data_width"]
        id_ = endpoint.get("id_width", 0)
        validate_width(addr, "address_width")
        validate_width(data, "data_width")
        validate_nonnegative(id_, "id_width")
        suffix = array_suffix(array_size)
        if protocol == "axi4":
            if has_value(array_size):
                fail_render("AXI interface arrays are not supported by the simple composer")
            user = endpoint.get("user_width", 1)
            validate_width(user, "user_width")
            if not id_ > 0:
                fail_render("AXI id_width must be positive")
            return f"  AXI_BUS #(.AXI_ADDR_WIDTH({stringify(addr)}), .AXI_DATA_WIDTH({stringify(data)}), .AXI_ID_WIDTH({stringify(id_)}), .AXI_USER_WIDTH({stringify(user)})) {signal} ();"
        if protocol == "ahb_lite":
            if id_ != 0:
                fail_render("AHB-Lite id_width must be zero")
            return f"  OCN_AHB_LITE #(.ADDR_WIDTH({stringify(addr)}), .DATA_WIDTH({stringify(data)})) {signal}{stringify(suffix)} ();"
        if protocol == "apb3" or protocol == "apb4":
            if id_ != 0:
                fail_render(f"{stringify(protocol.upper())} id_width must be zero")
            if protocol == "apb3":
                interface = "OCN_APB3"
            else:
                interface = "APB"
            return f"  {stringify(interface)} #(.ADDR_WIDTH({stringify(addr)}), .DATA_WIDTH({stringify(data)})) {signal}{stringify(suffix)} ();"
        return fail_render(f"unsupported endpoint protocol {protocol}")
    except KeyError as error:
        return fail_render(f"endpoint is missing {stringify(error.args[0])}")


def embedded_clock_ok(endpoint):
    return endpoint["protocol"] == "ahb_lite"


def clock_assignments(*, signal, endpoint, clock, reset):
    if not embedded_clock_ok(endpoint):
        return []
    return [
        f"  assign {signal}.hclk = {clock};",
        f"  assign {signal}.hreset_n = {stringify(reset)};",
    ]


def array_suffix(size):
    if size is None:
        return ""
    if not (type(size) is int and size > 0):
        fail_render("interface array size must be a positive integer")
    return f" [{stringify(size - 1)}:0]"


def validate_signal(signal):
    if not (
        isinstance(signal, str)
        and match_pattern(signal, re.compile("\\A[a-zA-Z_][a-zA-Z0-9_]*\\Z"))
    ):
        return fail_render("interface signal must be an RTL identifier")


def validate_width(value, field):
    if not (type(value) is int and value > 0):
        return fail_render(f"endpoint {field} must be a positive integer")


def validate_nonnegative(value, field):
    if not (type(value) is int and value >= 0):
        return fail_render(f"endpoint {field} must be a non-negative integer")


def fail_render(message):
    raise Error(message)
