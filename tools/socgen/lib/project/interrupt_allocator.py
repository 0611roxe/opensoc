"""Allocate PLIC sources in stable order, retaining holes for removed devices."""

from dataclasses import dataclass

from socgen.lib.project.allocation_inputs import AllocationInputs, mode_value
from socgen.lib.support import stringify

LOCK_VERSION = 1
STRATEGY = "lowest_free"
MODES = ("fixed", "auto", "locked_auto")
inputs = AllocationInputs("SOCGEN-E421", "interrupt allocation")


@dataclass(frozen=True)
class Interrupt:
    raw: dict
    name: str
    index: int
    key: str
    mode: str
    requested: int | None

    def order(self) -> tuple[str, str, int, str]:
        return (
            stringify(self.raw.get("type")).lower(),
            self.name.lower(),
            self.index,
            self.key.lower(),
        )

    def record(self, source: int, status: str) -> dict:
        return {
            **self.raw,
            "name": self.name,
            "irq_index": self.index,
            "allocation_key": self.key,
            "irq_mode": self.mode,
            "requested_source": self.requested,
            "source": source,
            "allocation": status,
        }

    def lock_entry(self, source: int) -> dict:
        return {
            "source": source,
            "name": self.name,
            "irq_index": self.index,
            "type": self.raw.get("type", ""),
            "mode": self.mode,
        }


def source_limit(max_source: int | str | None, source_count: int | str | None) -> int:
    if max_source is not None and source_count is not None:
        inputs.reject("specify max_source or source_count, not both")
    if source_count is not None:
        count = inputs.integer(source_count, "source_count")
        if count < 2:
            inputs.reject(
                "source_count must include reserved source 0 and at least one usable source"
            )
        return count - 1
    if max_source is None:
        inputs.reject("max_source or source_count is required")
    maximum = inputs.integer(max_source, "max_source")
    if maximum <= 0:
        inputs.reject("max_source must be positive")
    return maximum


def parse_interrupt(raw: dict) -> Interrupt:
    entry = inputs.record(raw, "interrupt entry", "name")
    name = stringify(entry["name"])
    if not name:
        inputs.reject("interrupt name must not be empty")
    index = inputs.integer(entry.get("irq_index", 0), f"interrupt {name}.irq_index")
    if index < 0:
        inputs.reject(f"interrupt {name}.irq_index must be non-negative")
    key = stringify(entry.get("allocation_key", name if index == 0 else f"{name}:{index}"))
    if not key:
        inputs.reject(f"interrupt {name} allocation_key must not be empty")

    value = entry.get("irq")
    if value is None:
        value = entry.get("source")
    mode, requested = mode_value("auto" if value is None else value, "source")
    if mode not in MODES:
        inputs.reject(f"interrupt {key} has unsupported IRQ mode {mode!r}")
    if mode == "fixed":
        if requested is None:
            requested = entry.get("source")
        if requested is None:
            inputs.reject(f"interrupt {key} fixed mode requires a source")
    elif requested is not None:
        inputs.reject(f"interrupt {key} {mode} mode must not specify a source")
    source = None if requested is None else inputs.integer(requested, f"interrupt {key}.irq")
    return Interrupt(entry, name, index, key, mode, source)


def allocate(
    *,
    interrupts: list[dict] | None = None,
    requests: list[dict] | None = None,
    max_source: int | str | None = None,
    source_count: int | str | None = None,
    lock: dict | None = None,
    previous_lock: dict | None = None,
) -> dict:
    maximum = source_limit(max_source, source_count)
    raw = inputs.entries("interrupts", interrupts, requests)
    ordered = sorted(map(parse_interrupt, raw), key=Interrupt.order)
    occupied: dict[int, str] = {}
    placed: dict[str, tuple[int, str]] = {}

    def reserve(key: str, source: int, status: str) -> None:
        if source == 0:
            inputs.reject(f"interrupt {key} cannot use reserved PLIC source 0")
        if not 1 <= source <= maximum:
            inputs.reject(f"interrupt {key} source {source} is outside 1..{maximum}")
        if source in occupied:
            inputs.reject(
                f"PLIC source {source} conflict: {key} conflicts with {occupied[source]}",
                hint=f"set {key}.irq to auto or select another source",
            )
        occupied[source] = key
        placed[key] = source, status

    keys = set()
    for entry in ordered:
        if entry.key in keys:
            inputs.reject(f"interrupt allocation keys must be unique: {entry.key}")
        keys.add(entry.key)
        if entry.requested is not None:
            reserve(entry.key, entry.requested, "fixed")

    # Fixed entries supersede their previous locks. Removed entries still reserve IDs.
    candidate = {}
    locks = inputs.locks("interrupts", lock, previous_lock)
    for key in sorted(locks, key=str.lower):
        if key in placed:
            continue
        saved = locks[key]
        if "source" not in saved:
            inputs.reject(f"IRQ lock {key} is missing source")
        source = inputs.integer(saved["source"], f"IRQ lock {key}.source")
        reserve(key, source, "lock")
        saved["source"] = source
        if "irq_index" in saved:
            saved["irq_index"] = inputs.integer(saved["irq_index"], f"IRQ lock {key}.irq_index")
        candidate[key] = saved

    available = (i for i in range(1, maximum + 1) if i not in occupied)
    allocations = {}
    for entry in ordered:
        if entry.key in placed:
            source, status = placed[entry.key]
        else:
            free = next(available, None)
            if free is None:
                inputs.reject(
                    f"PLIC sources are exhausted while allocating {entry.key}",
                    hint="increase the PLIC source limit or remove an interrupt source",
                )
            source, status = free, entry.mode
        allocations[entry.key] = entry.record(source, status)
        if entry.mode != "fixed":
            candidate[entry.key] = entry.lock_entry(source)

    return {
        "interrupts": list(allocations.values()),
        "allocations": allocations,
        "lock": {
            "version": LOCK_VERSION,
            "strategy": STRATEGY,
            "interrupts": dict(sorted(candidate.items())),
        },
    }
