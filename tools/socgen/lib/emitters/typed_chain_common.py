"""Signal names, AXI declarations and diagnostics shared by typed chains."""

from socgen.lib.support import (
    parse_int,
    stringify,
)


class Error(Exception):
    pass


def axi_decl(name, width, id_width):
    return f"  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH({width}), .AXI_ID_WIDTH({stringify(id_width)}), .AXI_USER_WIDTH(1)) {name} ();"


def clock_signal(domain):
    if domain == "fabric":
        return "fabric_clk_i"
    return "endpoint_clk_i"


def reset_signal(domain):
    if domain == "fabric":
        return "fabric_rst_ni"
    return "endpoint_rst_ni"


def integer(value, label):
    try:
        return parse_int(value)
    except (ValueError, TypeError):
        return fail_emit(f"{label} must be an integer")


def fail_emit(message):
    raise Error(message)
