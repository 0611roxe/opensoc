import re

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    as_dict,
    enumerate_values,
    filtered,
    find_match,
    group_by,
    has_value,
    inspect_value,
    intersection,
    items,
    lookup,
    parse_int,
    sliding_windows,
    sorted_entries,
    stringify,
)

LOCK_VERSION = 1
STRATEGY = "first_fit"
MODES = ["fixed", "auto", "preferred", "locked_auto"]


def allocate(
    *,
    pools,
    address_width,
    windows=None,
    requests=None,
    lock=None,
    previous_lock=None,
    reserved=None,
):
    if reserved is None:
        reserved = []
    try:
        if not (windows is None or requests is None):
            reject_input("specify windows or requests, not both")
        if windows is None and requests is None:
            reject_input("address windows or requests are required")
        if not (lock is None or previous_lock is None):
            reject_input("specify lock or previous_lock, not both")
        if not windows:
            windows = requests
        if not lock:
            lock = previous_lock or {}
        width = integer(address_width, "address_width")
        if not 1 <= width <= 64:
            reject_input("address_width must be in 1..64")
        limit = 1 << width
        normalized_pools = normalize_pools(pools, limit)
        normalized_windows = normalize_windows(windows, normalized_pools, limit)
        ensure_unique_names(normalized_windows, "window")
        occupied = normalize_reserved(reserved, limit)
        validate_no_overlap(occupied)
        placed = {}
        for entry in sorted(
            [entry for entry in normalized_windows if entry.get("address_mode") == "fixed"],
            key=lambda entry: entry.get("name").lower(),
        ):
            place_required(entry, entry["requested_base"], occupied, placed, "fixed")
        lock_entries = normalize_lock(lock)
        active_names = [entry.get("name") for entry in normalized_windows]
        locked_names = [
            entry.get("name")
            for entry in [
                entry for entry in normalized_windows if entry.get("address_mode") == "locked_auto"
            ]
        ]
        retained_lock = filtered(
            lock_entries, lambda name, _entry: name not in active_names or name in locked_names
        )

        def make_allocate(name, _entry):
            return name.lower()

        for name, raw_lock in sorted_entries(
            items(retained_lock), key=lambda pair: make_allocate(*pair)
        ):
            try:
                active = next(
                    (entry for entry in normalized_windows if entry.get("name") == name), None
                )
                entry = active or stale_lock_window(name, raw_lock, normalized_pools, limit)
                validate_lock_contract(entry, raw_lock)
                base = integer(lock_base(raw_lock, name), f"address lock {name}.base")
                validate_base(
                    entry, base, normalized_pools[entry.get("pool")], limit, "locked address"
                )
                place_required(
                    entry, base, occupied, placed, "lock" if has_value(active) else "stale_lock"
                )
            except KeyError as exception:
                reject_input(f"address lock {name} is missing {stringify(exception.args[0])}")
        for entry in sorted(
            [entry for entry in normalized_windows if entry.get("address_mode") == "preferred"],
            key=lambda entry: stable_key(entry),
        ):
            base = entry["requested_base"]
            if overlaps_ok(base, base + entry.get("size"), occupied):
                continue
            place(entry, base, occupied, placed, "preferred")
        for entry in sorted(
            [entry for entry in normalized_windows if entry.get("name") not in placed],
            key=lambda entry: stable_key(entry),
        ):
            base = first_fit(entry, normalized_pools[entry.get("pool")], occupied)
            if not has_value(base):
                reject_input(
                    f"address pool {stringify(entry.get('pool'))} is exhausted while allocating {stringify(entry.get('name'))}",
                    hint=f"increase pool {stringify(entry.get('pool'))} or set {stringify(entry.get('name'))}.address to a legal fixed address",
                )
            if entry.get("address_mode") == "preferred":
                status = "preferred_fallback"
            else:
                status = "auto"
            if entry.get("address_mode") == "locked_auto":
                status = "locked_auto"
            place(entry, base, occupied, placed, status)
        ordered = [
            placed[entry.get("name")]
            for entry in sorted_entries(normalized_windows, key=lambda entry: stable_key(entry))
        ]
        validate_no_overlap(
            [
                range_record(entry.get("name"), entry.get("base"), entry.get("size"))
                for entry in ordered
            ]
        )
        result = {}
        for name, raw in items(retained_lock):
            result[name] = canonical_lock_entry(raw)
        candidate_lock = result
        for entry in [entry for entry in ordered if entry.get("address_mode") == "locked_auto"]:
            candidate_lock[entry.get("name")] = lock_entry(entry)

        def make_allocate_2(entry):
            if not (
                entry.get("address_mode") == "preferred"
                and entry.get("base") != entry.get("requested_base")
            ):
                return None
            return {
                "name": entry.get("name"),
                "kind": "preferred_relocated",
                "requested_base": entry.get("requested_base"),
                "allocated_base": entry.get("base"),
            }

        return {
            "windows": ordered,
            "allocations": {entry.get("name"): entry for entry in ordered},
            "lock": {
                "version": LOCK_VERSION,
                "strategy": STRATEGY,
                "addresses": as_dict(sorted_entries(candidate_lock)),
            },
            "changes": [
                entry
                for entry in (make_allocate_2(entry) for entry in ordered)
                if entry is not None and entry is not False
            ],
        }
    except KeyError as exception:
        return reject_input(f"address allocation input is missing {stringify(exception.args[0])}")


def normalize_pools(pools, limit):
    if not (isinstance(pools, dict) and bool(pools)):
        reject_input("address_pools must be a non-empty map")
    normalized = {}
    for raw_name, raw in items(pools):
        try:
            name = stringify(raw_name)
            if not name:
                reject_input("address pool name must not be empty")
            if not isinstance(raw, dict):
                reject_input(f"address pool {name} must be a map")
            start_address = integer(fetch_key(raw, "start"), f"address pool {name}.start")
            end_address = integer(fetch_key(raw, "end"), f"address pool {name}.end")
            alignment = integer(
                raw.get("alignment", raw.get("alignment", 1)), f"address pool {name}.alignment"
            )
            if not power_of_two_ok(alignment):
                reject_input(f"address pool {name} alignment must be a positive power of two")
            if not (start_address >= 0 and end_address > start_address):
                reject_input(f"address pool {name} must have start < end")
            if end_address > limit:
                reject_input(f"address pool {name} exceeds the fabric address width")
            if not aligned_ok(start_address, alignment):
                reject_input(f"address pool {name} start is not aligned to {hex(alignment)}")
            normalized[name] = {
                "name": name,
                "start": start_address,
                "end": end_address,
                "alignment": alignment,
            }
        except KeyError as exception:
            reject_input(f"address pool {name} is missing {stringify(exception.args[0])}")
    result = normalized
    return result


def normalize_windows(windows, pools, limit):
    if not isinstance(windows, list):
        reject_input("address windows must be an array")

    def parse_normalize_window(raw):
        try:
            if not isinstance(raw, dict):
                reject_input("address window entry must be a map")
            name = stringify(fetch_key(raw, "name"))
            pool_name = stringify(fetch_key(raw, "pool"))
            if not name:
                reject_input("address window name must not be empty")
            if pool_name not in pools:
                reject_input(
                    f"address window {name} references unknown pool {stringify(pool_name)}"
                )
            size = size_integer(fetch_key(raw, "size"), f"address window {name}.size")
            if not size > 0:
                reject_input(f"address window {name} size must be positive")
            min_size = size_integer(
                raw.get("min_size", raw.get("min_size", 1)), f"address window {name}.min_size"
            )
            if size < min_size:
                reject_input(
                    f"address window {name} size {hex(size)} is below minimum {hex(min_size)}"
                )
            implemented = size_integer(
                raw.get("implemented_size", raw.get("implemented_size", size)),
                f"address window {name}.implemented_size",
            )
            if implemented > size:
                reject_input(f"address window {name} implemented size exceeds decode window")
            pool = pools[pool_name]
            ip_alignment = size_integer(
                raw.get("alignment", raw.get("alignment", 1)), f"address window {name}.alignment"
            )
            size_alignment = size_integer(
                raw.get("size_alignment", raw.get("size_alignment", 1)),
                f"address window {name}.size_alignment",
            )
            for alignment in [ip_alignment, size_alignment]:
                if not power_of_two_ok(alignment):
                    reject_input(f"address window {name} alignment must be a positive power of two")
            alignment = max([pool.get("alignment"), ip_alignment, size_alignment])
            (mode, requested) = parse_address(raw, name)
            entry = {
                **stringify_keys(raw),
                **{
                    "name": name,
                    "pool": pool_name,
                    "size": size,
                    "alignment": alignment,
                    "implemented_size": implemented,
                    "address_mode": mode,
                },
            }
            if has_value(requested):
                validate_base(entry, requested, pool, limit, f"{mode} address")
                entry["requested_base"] = requested
            return entry
        except KeyError as exception:
            return reject_input(f"address window is missing {stringify(exception.args[0])}")

    return [parse_normalize_window(raw) for raw in windows]


def parse_address(raw, name):
    if "address" in raw:
        value = raw.get("address")
    else:
        value = raw.get("address")
    if value is None:
        value = raw.get("address_mode") or raw.get("address_mode") or "auto"
    base = raw.get("base") or raw.get("base") or raw.get("start") or raw.get("start")
    if (
        "address" not in raw
        and "address" not in raw
        and ("address_mode" not in raw)
        and ("address_mode" not in raw)
    ):
        value = raw.get("mode") or raw.get("mode") or value
    mode = None
    requested = None
    if isinstance(value, int):
        mode = "fixed"
        requested = value
    elif isinstance(value, dict):
        mode = stringify(value.get("mode") or value.get("mode"))
        requested = (
            value.get("base") or value.get("base") or value.get("value") or value.get("value")
        )
    else:
        text = stringify(value)
        (mode, _, encoded) = text.partition(":")
        encoded = encoded or None
        if encoded is not None:
            requested = encoded
    if requested is None and mode in ["fixed", "preferred"]:
        requested = base
    if mode not in MODES:
        reject_input(f"address window {name} has unsupported address mode {inspect_value(mode)}")
    if mode in ["fixed", "preferred"] and requested is None:
        reject_input(f"address window {name} {mode} mode requires a base address")
    if mode in ["auto", "locked_auto"] and requested is not None:
        reject_input(f"address window {name} {mode} mode must not specify a base address")
    return [
        mode,
        None if requested is None else integer(requested, f"address window {name}.address"),
    ]


def normalize_reserved(reserved, limit):
    if not isinstance(reserved, list):
        reject_input("reserved address windows must be an array")

    def parse_normalize_reserved(entry, index):
        try:
            if not isinstance(entry, dict):
                reject_input("reserved address entry must be a map")
            name = stringify(entry.get("name") or entry.get("name") or f"reserved_{index}")
            base = integer(fetch_key(entry, "base"), f"reserved window {name}.base")
            size = size_integer(fetch_key(entry, "size"), f"reserved window {name}.size")
            if not size > 0:
                reject_input(f"reserved window {name} size must be positive")
            if base < 0 or base + size > limit:
                reject_input(f"reserved window {name} exceeds the fabric address width")
            return range_record(name, base, size)
        except KeyError as exception:
            return reject_input(
                f"reserved address window is missing {stringify(exception.args[0])}"
            )

    return [parse_normalize_reserved(entry, index) for (entry, index) in enumerate_values(reserved)]


def normalize_lock(lock):
    if not isinstance(lock, dict):
        reject_input("address lock must be a map")
    entries = lock.get("addresses") or lock.get("addresses")
    if entries is None and "version" not in lock and ("version" not in lock):
        entries = lock
    if not entries:
        entries = {}
    if not isinstance(entries, dict):
        reject_input("address lock addresses must be a map")
    result = {}
    for name, entry in items(entries):
        if not isinstance(entry, dict):
            reject_input(f"address lock {name} must be a map")
        result[stringify(name)] = stringify_keys(entry)
    return result


def stale_lock_window(name, raw, pools, limit):
    pool_name = stringify(raw["pool"])
    if pool_name not in pools:
        reject_input(f"address lock {name} references unknown pool {stringify(pool_name)}")
    size = size_integer(raw["size"], f"address lock {name}.size")
    alignment = size_integer(
        raw.get("alignment", pools[pool_name].get("alignment")), f"address lock {name}.alignment"
    )
    if not power_of_two_ok(alignment):
        reject_input(f"address lock {name} alignment must be a positive power of two")
    entry = {
        "name": name,
        "pool": pool_name,
        "size": size,
        "alignment": alignment,
        "implemented_size": size,
        "address_mode": "locked_auto",
    }
    validate_base(
        entry,
        integer(lock_base(raw, name), f"address lock {name}.base"),
        pools[pool_name],
        limit,
        "locked address",
    )
    return entry


def validate_lock_contract(entry, raw):
    for field in ["pool", "size"]:
        if field not in raw:
            reject_input(f"address lock {stringify(entry.get('name'))} is missing {field}")
    if not ("base" in raw or "start" in raw):
        reject_input(f"address lock {stringify(entry.get('name'))} is missing base/start")
    locked_pool = stringify(raw.get("pool"))
    locked_size = size_integer(raw.get("size"), f"address lock {stringify(entry.get('name'))}.size")
    if locked_pool != entry.get("pool"):
        reject_input(
            f"address lock {stringify(entry.get('name'))} pool changed from {stringify(locked_pool)} to {stringify(entry.get('pool'))}"
        )
    if locked_size != entry.get("size"):
        reject_input(
            f"address lock {stringify(entry.get('name'))} size changed from {hex(locked_size)} to {hex(entry.get('size'))}"
        )
    if "alignment" in raw:
        locked_alignment = size_integer(
            raw.get("alignment"), f"address lock {stringify(entry.get('name'))}.alignment"
        )
        if locked_alignment != entry.get("alignment"):
            return reject_input(
                f"address lock {stringify(entry.get('name'))} alignment changed from {hex(locked_alignment)} to {hex(entry.get('alignment'))}"
            )


def place_required(entry, base, occupied, placed, status):
    conflict = overlap_for(base, base + entry.get("size"), occupied)
    if has_value(conflict):
        reject_input(
            f"address overlap: {stringify(entry.get('name'))} {stringify(format_range(base, base + entry.get('size')))} conflicts with {stringify(conflict.get('name'))} {stringify(format_range(conflict.get('base'), conflict.get('end')))}",
            hint=f"set {stringify(entry.get('name'))}.address to auto or choose another {stringify(entry.get('pool'))} address",
        )
    return place(entry, base, occupied, placed, status)


def place(entry, base, occupied, placed, status):
    result = {
        **entry,
        **{"base": base, "start": base, "end": base + entry.get("size"), "allocation": status},
    }
    placed[entry.get("name")] = result
    occupied.append(range_record(entry.get("name"), base, entry.get("size")))
    return result


def first_fit(entry, pool, occupied):
    candidate = align_up(pool.get("start"), entry.get("alignment"))
    while candidate + entry.get("size") <= pool.get("end"):
        conflict = overlap_for(candidate, candidate + entry.get("size"), occupied)
        if not has_value(conflict):
            return candidate
        candidate = align_up(conflict.get("end"), entry.get("alignment"))
    return None


def validate_base(entry, base, pool, limit, label):
    if base < 0:
        reject_input(f"address window {stringify(entry.get('name'))} {label} is negative")
    if not aligned_ok(base, entry.get("alignment")):
        reject_input(
            f"address window {stringify(entry.get('name'))} {label} {hex(base)} is not aligned to {hex(entry.get('alignment'))}"
        )
    range_end = base + entry.get("size")
    if range_end > limit:
        reject_input(
            f"address window {stringify(entry.get('name'))} {label} exceeds fabric address width"
        )
    if not (base >= pool.get("start") and range_end <= pool.get("end")):
        return reject_input(
            f"address window {stringify(entry.get('name'))} {stringify(format_range(base, range_end))} is outside pool {stringify(pool.get('name'))} {stringify(format_range(pool.get('start'), pool.get('end')))}"
        )


def validate_no_overlap(ranges):
    for left, right in sliding_windows(
        sorted_entries(
            ranges, key=lambda entry: [entry.get("base"), entry.get("end"), entry.get("name")]
        ),
        2,
    ):
        if left.get("end") <= right.get("base"):
            continue
        reject_input(
            f"address overlap: {stringify(left.get('name'))} {stringify(format_range(left.get('base'), left.get('end')))} conflicts with {stringify(right.get('name'))} {stringify(format_range(right.get('base'), right.get('end')))}"
        )
    return sliding_windows(
        sorted_entries(
            ranges, key=lambda entry: [entry.get("base"), entry.get("end"), entry.get("name")]
        ),
        2,
    )


def overlap_for(base, range_end, occupied):
    return min(
        [entry for entry in occupied if base < entry.get("end") and entry.get("base") < range_end],
        key=lambda entry: [entry.get("base"), entry.get("end"), entry.get("name")],
        default=None,
    )


def overlaps_ok(base, range_end, occupied):
    return overlap_for(base, range_end, occupied) is not None


def stable_key(entry):
    return [
        entry.get("pool").lower(),
        stringify(entry.get("island", "")).lower(),
        stringify(entry.get("type", "")).lower(),
        entry.get("name").lower(),
    ]


def lock_entry(entry):
    return {
        "base": entry.get("base"),
        "start": entry.get("base"),
        "size": entry.get("size"),
        "pool": entry.get("pool"),
        "alignment": entry.get("alignment"),
        "mode": "locked_auto",
    }


def canonical_lock_entry(raw):
    result = stringify_keys(raw)
    for field in ["base", "start", "size", "alignment"]:
        if field in result:
            result[field] = size_integer(lookup(result, field), f"address lock.{field}")
    if not result.get("base"):
        result["base"] = result.get("start")
    if not result.get("start"):
        result["start"] = result.get("base")
    return result


def lock_base(raw, name):
    if "base" in raw:
        return raw.get("base")
    if "start" in raw:
        return raw.get("start")
    raise KeyError("base/start")


def range_record(name, base, size):
    return {"name": stringify(name), "base": base, "end": base + size, "size": size}


def ensure_unique_names(entries, label):
    names = [entry.get("name") for entry in entries]
    duplicate = next(
        (
            (_name, values_)
            for (_name, values_) in items(group_by(names, key=lambda element: element))
            if len(values_) > 1
        ),
        None,
    )
    if has_value(duplicate):
        return reject_input(f"{label} names must be unique: {stringify(lookup(duplicate, 0))}")


def integer(value, label):
    try:
        if type(value) is int:
            return value
        return parse_int(stringify(value).replace("_", ""), 0)
    except (ValueError, TypeError):
        return reject_input(f"{label} must be an integer")


def size_integer(value, label):
    if type(value) is int:
        return value
    match = find_match(
        re.compile("\\A(0[xX][0-9a-fA-F_]+|[0-9][0-9_]*)(KiB|MiB|GiB)?\\Z"), stringify(value)
    )
    if not has_value(match):
        reject_input(f"{label} must be an integer or KiB/MiB/GiB size")
    scale = {None: 1, "KiB": 1 << 10, "MiB": 1 << 20, "GiB": 1 << 30}[lookup(match, 2)]
    return integer(lookup(match, 1), label) * scale


def fetch_key(hash_, key):
    if key in hash_:
        return lookup(hash_, key)
    if key in hash_:
        return lookup(hash_, key)
    raise KeyError(key)


def stringify_keys(hash_):
    result = {}
    for key, value in items(hash_):
        result[stringify(key)] = value
    return result


def power_of_two_ok(value):
    return value > 0 and intersection(value, value - 1) == 0


def aligned_ok(value, alignment):
    return intersection(value, alignment - 1) == 0


def align_up(value, alignment):
    return intersection(value + alignment - 1, ~(alignment - 1))


def format_range(base, range_end):
    return f"[{hex(base)}, {hex(range_end)})"


def hex(value):
    return "0x%x" % (value,)


def reject_input(message, *, hint=None):
    raise diagnostics.Error(message, code="SOCGEN-E420", context="address allocation", hint=hint)
