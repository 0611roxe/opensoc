"""Deterministic allocation of half-open address windows."""

import re
from bisect import bisect_left
from dataclasses import dataclass

from socgen.lib.project.allocation_inputs import AllocationInputs, mode_value
from socgen.lib.support import stringify

LOCK_VERSION = 1
STRATEGY = "first_fit"
MODES = ("fixed", "auto", "preferred", "locked_auto")
inputs = AllocationInputs("SOCGEN-E420", "address allocation")
SCALES = {None: 1, "KiB": 1 << 10, "MiB": 1 << 20, "GiB": 1 << 30}


def size_integer(value: object, label: str) -> int:
    if type(value) is int:
        return value
    match = re.fullmatch(r"(0[xX][0-9a-fA-F_]+|[0-9][0-9_]*)(KiB|MiB|GiB)?", stringify(value))
    if not match:
        inputs.reject(f"{label} must be an integer or KiB/MiB/GiB size")
    return inputs.integer(match[1], label) * SCALES[match[2]]


def alignment(value: object, label: str) -> int:
    result = size_integer(value, label)
    if result <= 0 or result & (result - 1):
        inputs.reject(f"{label} must be a positive power of two")
    return result


@dataclass(frozen=True, order=True)
class Span:
    base: int
    end: int
    name: str

    def __str__(self) -> str:
        return f"{self.name} [{self.base:#x}, {self.end:#x})"


def reserve(occupied: list[Span], span: Span, *, optional: bool = False) -> bool:
    """Keep spans disjoint and sorted so only the insertion neighbours can overlap."""
    index = bisect_left(occupied, span)
    for other in occupied[max(0, index - 1) : index + 1]:
        if other.end > span.base and other.base < span.end:
            if optional:
                return False
            inputs.reject(
                f"address overlap: {span} conflicts with {other}",
                hint=f"set {span.name}.address to auto or choose another address",
            )
    occupied.insert(index, span)
    return True


@dataclass(frozen=True)
class Pool:
    name: str
    start: int
    end: int
    alignment: int

    def check(self, span: Span, align: int, limit: int, label: str) -> None:
        if span.base < 0:
            inputs.reject(f"address window {span.name} {label} is negative")
        if span.base % align:
            inputs.reject(
                f"address window {span.name} {label} {span.base:#x} is not aligned to {align:#x}"
            )
        if span.end > limit:
            inputs.reject(f"address window {span.name} {label} exceeds fabric address width")
        if span.base < self.start or span.end > self.end:
            inputs.reject(
                f"address window {span} is outside pool {self.name} [{self.start:#x}, {self.end:#x})"
            )


def parse_pools(pools: dict, limit: int) -> dict[str, Pool]:
    if not isinstance(pools, dict) or not pools:
        inputs.reject("address_pools must be a non-empty map")
    result = {}
    for key, value in pools.items():
        name = stringify(key)
        if not name:
            inputs.reject("address pool name must not be empty")
        label = f"address pool {name}"
        raw = inputs.record(value, label, "start", "end")
        start = inputs.integer(raw["start"], f"{label}.start")
        end = inputs.integer(raw["end"], f"{label}.end")
        align = alignment(raw.get("alignment", 1), f"{label} alignment")
        if not 0 <= start < end:
            inputs.reject(f"{label} must have start < end")
        if end > limit:
            inputs.reject(f"{label} exceeds the fabric address width")
        if start % align:
            inputs.reject(f"{label} start is not aligned to {align:#x}")
        result[name] = Pool(name, start, end, align)
    return result


@dataclass(frozen=True)
class Window:
    raw: dict
    name: str
    pool: Pool
    size: int
    alignment: int
    implemented: int
    mode: str
    requested: int | None

    def order(self) -> tuple[str, str, str, str]:
        return (
            self.pool.name.lower(),
            stringify(self.raw.get("island")).lower(),
            stringify(self.raw.get("type")).lower(),
            self.name.lower(),
        )

    def span(self, base: int) -> Span:
        return Span(base, base + self.size, self.name)

    def first_fit(self, occupied: list[Span]) -> int:
        mask = self.alignment - 1
        base = (self.pool.start + mask) & ~mask
        for other in occupied:
            if other.base >= base + self.size:
                break
            if other.end > base:
                base = (other.end + mask) & ~mask
        if base + self.size > self.pool.end:
            inputs.reject(
                f"address pool {self.pool.name} is exhausted while allocating {self.name}",
                hint=f"increase pool {self.pool.name} or set {self.name}.address to a legal fixed address",
            )
        return base

    def record(self, base: int, status: str) -> dict:
        result = {
            **self.raw,
            "name": self.name,
            "pool": self.pool.name,
            "size": self.size,
            "alignment": self.alignment,
            "implemented_size": self.implemented,
            "address_mode": self.mode,
        }
        if self.requested is not None:
            result["requested_base"] = self.requested
        return {
            **result,
            "base": base,
            "start": base,
            "end": base + self.size,
            "allocation": status,
        }

    def lock_entry(self, base: int) -> dict:
        return {
            "base": base,
            "start": base,
            "size": self.size,
            "pool": self.pool.name,
            "alignment": self.alignment,
            "mode": "locked_auto",
        }


def parse_address(raw: dict, name: str) -> tuple[str, int | None]:
    value = raw.get("address")
    if value is None:
        value = raw.get("address_mode", raw.get("mode", "auto"))
    mode, requested = mode_value(value, "base")
    if mode not in MODES:
        inputs.reject(f"address window {name} has unsupported address mode {mode!r}")
    if mode in ("fixed", "preferred"):
        if requested is None:
            requested = raw.get("base", raw.get("start"))
        if requested is None:
            inputs.reject(f"address window {name} {mode} mode requires a base address")
        return mode, inputs.integer(requested, f"address window {name}.address")
    if requested is not None:
        inputs.reject(f"address window {name} {mode} mode must not specify a base address")
    return mode, None


def parse_window(value: dict, pools: dict[str, Pool], limit: int) -> Window:
    raw = inputs.record(value, "address window", "name", "pool", "size")
    name, pool_name = stringify(raw["name"]), stringify(raw["pool"])
    if not name:
        inputs.reject("address window name must not be empty")
    label = f"address window {name}"
    if pool_name not in pools:
        inputs.reject(f"{label} references unknown pool {pool_name}")
    pool = pools[pool_name]
    size = size_integer(raw["size"], f"{label}.size")
    if size <= 0:
        inputs.reject(f"{label} size must be positive")
    minimum = size_integer(raw.get("min_size", 1), f"{label}.min_size")
    if size < minimum:
        inputs.reject(f"{label} size {size:#x} is below minimum {minimum:#x}")
    implemented = size_integer(raw.get("implemented_size", size), f"{label}.implemented_size")
    if implemented > size:
        inputs.reject(f"{label} implemented size exceeds decode window")
    align = max(
        pool.alignment,
        alignment(raw.get("alignment", 1), f"{label} alignment"),
        alignment(raw.get("size_alignment", 1), f"{label} size_alignment"),
    )
    mode, requested = parse_address(raw, name)
    window = Window(raw, name, pool, size, align, implemented, mode, requested)
    if requested is not None:
        pool.check(window.span(requested), align, limit, f"{mode} address")
    return window


def reserved_spans(reserved: list[dict] | None, limit: int) -> list[Span]:
    occupied: list[Span] = []
    if reserved is None:
        return occupied
    if not isinstance(reserved, list):
        inputs.reject("reserved address windows must be an array")
    for index, value in enumerate(reserved):
        raw = inputs.record(value, "reserved address window", "base", "size")
        name = stringify(raw.get("name") or f"reserved_{index}")
        base = inputs.integer(raw["base"], f"reserved window {name}.base")
        size = size_integer(raw["size"], f"reserved window {name}.size")
        if size <= 0:
            inputs.reject(f"reserved window {name} size must be positive")
        if base < 0 or base + size > limit:
            inputs.reject(f"reserved window {name} exceeds the fabric address width")
        reserve(occupied, Span(base, base + size, name))
    return occupied


def locked_span(
    name: str, saved: dict, active: Window | None, pools: dict[str, Pool], limit: int
) -> Span:
    label = f"address lock {name}"
    for field in ("pool", "size"):
        if field not in saved:
            inputs.reject(f"{label} is missing {field}")
    if "base" not in saved and "start" not in saved:
        inputs.reject(f"{label} is missing base/start")
    for field in ("base", "start", "size", "alignment"):
        if field in saved:
            saved[field] = size_integer(saved[field], f"{label}.{field}")
    base = saved.setdefault("base", saved.get("start"))
    pool_name, size = stringify(saved["pool"]), saved["size"]
    if active is not None:
        if pool_name != active.pool.name:
            inputs.reject(f"{label} pool changed from {pool_name} to {active.pool.name}")
        if size != active.size:
            inputs.reject(f"{label} size changed from {size:#x} to {active.size:#x}")
        if "alignment" in saved and saved["alignment"] != active.alignment:
            inputs.reject(
                f"{label} alignment changed from {saved['alignment']:#x} to {active.alignment:#x}"
            )
        align = active.alignment
    else:
        if pool_name not in pools:
            inputs.reject(f"{label} references unknown pool {pool_name}")
        if size <= 0:
            inputs.reject(f"{label} size must be positive")
        align = alignment(saved.get("alignment", pools[pool_name].alignment), f"{label} alignment")
    span = Span(base, base + size, name)
    pools[pool_name].check(span, align, limit, "locked address")
    if saved.setdefault("start", base) != base:
        inputs.reject(f"{label} base and start must agree")
    return span


def allocate(
    *,
    pools: dict,
    address_width: int | str,
    windows: list[dict] | None = None,
    requests: list[dict] | None = None,
    lock: dict | None = None,
    previous_lock: dict | None = None,
    reserved: list[dict] | None = None,
) -> dict:
    width = inputs.integer(address_width, "address_width")
    if not 1 <= width <= 64:
        inputs.reject("address_width must be in 1..64")
    limit = 1 << width
    pool_map = parse_pools(pools, limit)
    by_name = {}
    for raw in inputs.entries("windows", windows, requests):
        window = parse_window(raw, pool_map, limit)
        if window.name in by_name:
            inputs.reject(f"window names must be unique: {window.name}")
        by_name[window.name] = window
    occupied = reserved_spans(reserved, limit)
    placed: dict[str, tuple[int, str]] = {}
    for window in sorted(by_name.values(), key=lambda item: item.name.lower()):
        if window.mode == "fixed" and window.requested is not None:
            reserve(occupied, window.span(window.requested))
            placed[window.name] = window.requested, "fixed"

    # Removed devices keep their windows. Only locked_auto reuses an active lock.
    candidate = {}
    locks = inputs.locks("addresses", lock, previous_lock)
    for name in sorted(locks, key=str.lower):
        active = by_name.get(name)
        if active is not None and active.mode != "locked_auto":
            continue
        span = locked_span(name, locks[name], active, pool_map, limit)
        reserve(occupied, span)
        candidate[name] = locks[name]
        if active is not None:
            placed[name] = span.base, "lock"

    # Try every preference before filling gaps, including relocated preferences.
    ordered = sorted(by_name.values(), key=Window.order)
    for window in ordered:
        if window.mode == "preferred" and window.requested is not None:
            if reserve(occupied, window.span(window.requested), optional=True):
                placed[window.name] = window.requested, "preferred"

    allocations = {}
    changes = []
    for window in ordered:
        name = window.name
        if name in placed:
            base, status = placed[name]
        else:
            base = window.first_fit(occupied)
            reserve(occupied, window.span(base))
            status = window.mode
            if status == "preferred":
                status = "preferred_fallback"
                changes.append(
                    {
                        "name": name,
                        "kind": "preferred_relocated",
                        "requested_base": window.requested,
                        "allocated_base": base,
                    }
                )
        allocations[name] = window.record(base, status)
        if window.mode == "locked_auto":
            candidate[name] = window.lock_entry(base)
    return {
        "windows": list(allocations.values()),
        "allocations": allocations,
        "lock": {
            "version": LOCK_VERSION,
            "strategy": STRATEGY,
            "addresses": dict(sorted(candidate.items())),
        },
        "changes": changes,
    }
