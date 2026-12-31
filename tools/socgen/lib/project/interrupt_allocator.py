import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    as_dict,
    filtered,
    group_by,
    has_value,
    inspect_value,
    items,
    lookup,
    parse_int,
    sorted_entries,
    stringify,
)

LOCK_VERSION = 1
STRATEGY = "lowest_free"
MODES = ["fixed", "auto", "locked_auto"]


def allocate(
    *,
    interrupts=None,
    requests=None,
    max_source=None,
    source_count=None,
    lock=None,
    previous_lock=None,
):
    try:
        if not (interrupts is None or requests is None):
            reject_input("specify interrupts or requests, not both")
        if interrupts is None and requests is None:
            reject_input("interrupts or requests are required")
        if not (lock is None or previous_lock is None):
            reject_input("specify lock or previous_lock, not both")
        if not interrupts:
            interrupts = requests
        if not lock:
            lock = previous_lock or {}
        maximum = source_limit(max_source, source_count)
        entries = normalize_interrupts(interrupts)
        ensure_unique_keys(entries)
        lock_entries = normalize_lock(lock)
        active_keys = [entry.get("allocation_key") for entry in entries]
        fixed_keys = [
            entry.get("allocation_key")
            for entry in [entry for entry in entries if entry.get("irq_mode") == "fixed"]
        ]
        retained_lock = filtered(
            lock_entries, lambda key, _entry: not (key in active_keys and key in fixed_keys)
        )
        occupied = {0: "PLIC source 0 (reserved)"}
        placed = {}
        for entry in sorted(
            [entry for entry in entries if entry.get("irq_mode") == "fixed"],
            key=lambda entry: stable_key(entry),
        ):
            place_required(entry, entry["requested_source"], maximum, occupied, placed, "fixed")

        def build_key(key, _entry):
            return key.lower()

        for key, raw_lock in sorted_entries(
            items(retained_lock), key=lambda pair: build_key(*pair)
        ):
            try:
                active = next(
                    (entry for entry in entries if entry.get("allocation_key") == key), None
                )
                entry = active or stale_lock_interrupt(key, raw_lock)
                source = integer(raw_lock["source"], f"IRQ lock {key}.source")
                place_required(
                    entry,
                    source,
                    maximum,
                    occupied,
                    placed,
                    "lock" if has_value(active) else "stale_lock",
                )
            except KeyError as exception:
                reject_input(f"IRQ lock {key} is missing {stringify(exception.args[0])}")
        for entry in sorted(
            [entry for entry in entries if entry.get("allocation_key") not in placed],
            key=lambda entry: stable_key(entry),
        ):
            source = next(
                (candidate for candidate in range(1, maximum + 1) if candidate not in occupied),
                None,
            )
            if not has_value(source):
                reject_input(
                    f"PLIC sources are exhausted while allocating {stringify(entry.get('allocation_key'))}",
                    hint="increase the PLIC source limit or remove an interrupt source",
                )
            place(entry, source, occupied, placed, entry.get("irq_mode"))
        ordered = [
            placed[entry.get("allocation_key")]
            for entry in sorted_entries(entries, key=lambda entry: stable_key(entry))
        ]
        result = {}
        for key, raw in items(retained_lock):
            result[key] = canonical_lock_entry(raw)
        candidate_lock = result
        for entry in [entry for entry in ordered if entry.get("irq_mode") != "fixed"]:
            candidate_lock[entry.get("allocation_key")] = lock_entry(entry)
        return {
            "interrupts": ordered,
            "allocations": {entry.get("allocation_key"): entry for entry in ordered},
            "lock": {
                "version": LOCK_VERSION,
                "strategy": STRATEGY,
                "interrupts": as_dict(sorted_entries(candidate_lock)),
            },
        }
    except KeyError as exception:
        return reject_input(f"IRQ allocation input is missing {stringify(exception.args[0])}")


def source_limit(max_source, source_count):
    if max_source is not None and source_count is not None:
        reject_input("specify max_source or source_count, not both")
    elif max_source is not None:
        maximum = integer(max_source, "max_source")
    elif source_count is not None:
        count = integer(source_count, "source_count")
        if not count >= 2:
            reject_input(
                "source_count must include reserved source 0 and at least one usable source"
            )
        maximum = count - 1
    else:
        reject_input("max_source or source_count is required")
    if not maximum > 0:
        reject_input("max_source must be positive")
    return maximum


def normalize_interrupts(interrupts):
    if not isinstance(interrupts, list):
        reject_input("interrupts must be an array")

    def parse_normalize_interrupt(raw):
        try:
            if not isinstance(raw, dict):
                reject_input("interrupt entry must be a map")
            entry = stringify_keys(raw)
            name = stringify(entry["name"])
            if not name:
                reject_input("interrupt name must not be empty")
            irq_index = integer(entry.get("irq_index", 0), f"interrupt {name}.irq_index")
            if irq_index < 0:
                reject_input(f"interrupt {name}.irq_index must be non-negative")
            allocation_key = stringify(
                entry.get(
                    "allocation_key", name if irq_index == 0 else f"{name}:{stringify(irq_index)}"
                )
            )
            if not allocation_key:
                reject_input(f"interrupt {name} allocation_key must not be empty")
            (mode, requested) = parse_irq(entry, allocation_key)
            return {
                **entry,
                **{
                    "name": name,
                    "irq_index": irq_index,
                    "allocation_key": allocation_key,
                    "irq_mode": mode,
                    "requested_source": requested,
                },
            }
        except KeyError as exception:
            return reject_input(f"interrupt entry is missing {stringify(exception.args[0])}")

    return [parse_normalize_interrupt(raw) for raw in interrupts]


def parse_irq(entry, key):
    if "irq" in entry:
        value = entry.get("irq")
    else:
        value = None
    if value is None and "source" in entry:
        value = entry.get("source")
    if value is None:
        value = "auto"
    requested = None
    if isinstance(value, int):
        mode = "fixed"
        requested = value
    elif isinstance(value, dict):
        normalized = stringify_keys(value)
        mode = stringify(normalized["mode"])
        requested = normalized.get("source") or normalized.get("value")
    else:
        (mode, _, encoded) = stringify(value).partition(":")
        encoded = encoded or None
        if encoded is not None:
            requested = encoded
    if requested is None and mode == "fixed":
        requested = entry.get("source")
    if mode not in MODES:
        reject_input(f"interrupt {key} has unsupported IRQ mode {inspect_value(mode)}")
    if mode == "fixed" and requested is None:
        reject_input(f"interrupt {key} fixed mode requires a source")
    if mode != "fixed" and requested is not None:
        reject_input(f"interrupt {key} {mode} mode must not specify a source")
    return [mode, None if requested is None else integer(requested, f"interrupt {key}.source")]


def normalize_lock(lock):
    if not isinstance(lock, dict):
        reject_input("IRQ lock must be a map")
    entries = lock.get("interrupts") or lock.get("interrupts")
    if entries is None and "version" not in lock and ("version" not in lock):
        entries = lock
    if not entries:
        entries = {}
    if not isinstance(entries, dict):
        reject_input("IRQ lock interrupts must be a map")
    result = {}
    for key, entry in items(entries):
        if not isinstance(entry, dict):
            reject_input(f"IRQ lock {key} must be a map")
        result[stringify(key)] = stringify_keys(entry)
    return result


def stale_lock_interrupt(key, raw):
    name = stringify(raw.get("name", key))
    irq_index = integer(raw.get("irq_index", 0), f"IRQ lock {key}.irq_index")
    return {
        "name": name,
        "type": raw.get("type", ""),
        "irq_index": irq_index,
        "allocation_key": key,
        "irq_mode": "auto",
    }


def place_required(entry, source, maximum, occupied, placed, status):
    if source == 0:
        reject_input(
            f"interrupt {stringify(entry.get('allocation_key'))} cannot use reserved PLIC source 0"
        )
    if not 1 <= source <= maximum:
        reject_input(
            f"interrupt {stringify(entry.get('allocation_key'))} source {stringify(source)} is outside 1..{stringify(maximum)}"
        )
    owner = lookup(occupied, source)
    if has_value(owner):
        reject_input(
            f"PLIC source {stringify(source)} conflict: {stringify(entry.get('allocation_key'))} conflicts with {stringify(owner)}",
            hint=f"set {stringify(entry.get('allocation_key'))}.irq to auto or select another source",
        )
    return place(entry, source, occupied, placed, status)


def place(entry, source, occupied, placed, status):
    result = {**entry, **{"source": source, "allocation": status}}
    occupied[source] = entry.get("allocation_key")
    placed[entry.get("allocation_key")] = result
    return placed[entry.get("allocation_key")]


def stable_key(entry):
    return [
        stringify(entry.get("type", "")).lower(),
        entry.get("name").lower(),
        entry.get("irq_index"),
        entry.get("allocation_key").lower(),
    ]


def ensure_unique_keys(entries):
    keys_ = [entry.get("allocation_key") for entry in entries]
    duplicate = next(
        (
            (_key, values_)
            for (_key, values_) in items(group_by(keys_, key=lambda element: element))
            if len(values_) > 1
        ),
        None,
    )
    if has_value(duplicate):
        return reject_input(
            f"interrupt allocation keys must be unique: {stringify(lookup(duplicate, 0))}"
        )


def lock_entry(entry):
    return {
        "source": entry.get("source"),
        "name": entry.get("name"),
        "irq_index": entry.get("irq_index"),
        "type": entry.get("type", ""),
        "mode": entry.get("irq_mode"),
    }


def canonical_lock_entry(raw):
    result = stringify_keys(raw)
    if "source" in result:
        result["source"] = integer(result.get("source"), "IRQ lock.source")
    if "irq_index" in result:
        result["irq_index"] = integer(result.get("irq_index"), "IRQ lock.irq_index")
    return result


def integer(value, label):
    try:
        if type(value) is int:
            return value
        return parse_int(stringify(value).replace("_", ""), 0)
    except (ValueError, TypeError):
        return reject_input(f"{label} must be an integer")


def stringify_keys(hash_):
    result = {}
    for key, value in items(hash_):
        result[stringify(key)] = value
    return result


def reject_input(message, *, hint=None):
    raise diagnostics.Error(message, code="SOCGEN-E421", context="interrupt allocation", hint=hint)
