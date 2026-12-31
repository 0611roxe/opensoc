import copy
import unittest

import socgen.lib.diagnostics as diagnostics
import socgen.lib.project.address_allocator as address_allocator
from socgen.lib.support import delete, dig, inspect_value, stringify


class TestAddressAllocator(unittest.TestCase):
    def test_zero_base_survives_removal_and_reallocation(self):
        options = dict(pools={"ram": {"start": 0, "end": 64}}, address_width=8)
        request = {"name": "a", "pool": "ram", "size": 4}
        for fields in (
            {"address": {"mode": "fixed", "base": 0}},
            {"mode": "fixed", "base": 0},
            {"address": "preferred", "start": 0},
        ):
            with self.subTest(fields=fields):
                result = address_allocator.allocate(**options, windows=[{**request, **fields}])
                self.assertEqual(result["windows"][0]["requested_base"], 0)
        lock = {"addresses": {"old": {"base": 0, "size": 4, "pool": "ram"}}}
        removed = address_allocator.allocate(**options, windows=[], previous_lock=lock)
        self.assertEqual(removed["windows"], [])
        old = removed["lock"]["addresses"]["old"]
        self.assertEqual((old["base"], old["start"]), (0, 0))
        result = address_allocator.allocate(**options, requests=[request], lock=removed["lock"])
        self.assertEqual(result["allocations"]["a"]["base"], 4)
        self.assertNotIn("start", lock["addresses"]["old"])

    def test_invalid_lock_is_not_treated_as_free_space(self):
        options = dict(pools={"ram": {"start": 0, "end": 64}}, address_width=8, requests=[])
        for lock in (
            [],
            {"addresses": []},
            {"old": {"start": 4, "base": 0, "size": 4, "pool": "ram"}},
            {"old": {"base": 0, "size": 0, "pool": "ram"}},
        ):
            with self.subTest(lock=lock), self.assertRaises(diagnostics.Error) as error:
                address_allocator.allocate(**options, lock=lock)
            self.assertEqual(error.exception.code, "SOCGEN-E420")

    def test_contract(self):
        POOLS = {
            "memory": {"start": 0, "end": 32768, "alignment": 4096},
            "peripheral": {"start": 65536, "end": 98304, "alignment": 4096},
        }

        def allocate(windows, *, pools=POOLS, lock=None, reserved=None, width=20):
            if reserved is None:
                reserved = []
            if lock is None:
                lock = {}
            return address_allocator.allocate(
                pools=pools, windows=windows, address_width=width, lock=lock, reserved=reserved
            )

        def bases(result):
            return {entry["name"]: entry["base"] for entry in result["windows"]}

        def expect_error(label, text=None, callback=None):
            try:
                callback()
                return self.fail(f"{label} unexpectedly passed")
            except diagnostics.Error as error:
                if error.code != "SOCGEN-E420":
                    self.fail(f"{label} error code mismatch: {stringify(error.formatted())}")
                if text and text not in error.formatted():
                    return self.fail(
                        f"{label} missing {inspect_value(text)}: {stringify(error.formatted())}"
                    )

        mixed = [
            {
                "name": "fixed",
                "pool": "peripheral",
                "type": "uart",
                "size": "4KiB",
                "address": "fixed:0x12000",
            },
            {
                "name": "preferred_ok",
                "pool": "peripheral",
                "type": "uart",
                "size": 4096,
                "address": "preferred:0x14000",
            },
            {
                "name": "preferred_move",
                "pool": "peripheral",
                "type": "uart",
                "size": 4096,
                "address": "preferred:0x12000",
            },
            {
                "name": "locked",
                "pool": "peripheral",
                "island": "apb",
                "type": "plic",
                "size": 4096,
                "address": "locked_auto",
            },
            {
                "name": "auto",
                "pool": "peripheral",
                "island": "apb",
                "type": "clint",
                "size": 4096,
                "address": "auto",
            },
        ]
        result = allocate(mixed[::-1])
        expected = {
            "fixed": 73728,
            "preferred_move": 65536,
            "preferred_ok": 81920,
            "auto": 69632,
            "locked": 77824,
        }
        if bases(result) != expected:
            self.fail(f"mixed allocation mismatch: {inspect_value(bases(result))}")
        if result["changes"] != [
            {
                "name": "preferred_move",
                "kind": "preferred_relocated",
                "requested_base": 73728,
                "allocated_base": 65536,
            }
        ]:
            self.fail("preferred relocation was not reported")
        if dig(result, "lock", "addresses", "locked", "base") != 77824:
            self.fail("locked_auto missing from lock")
        if "auto" in dig(result, "lock", "addresses"):
            self.fail("plain auto must not become address ABI lock")
        permuted = allocate(mixed[2:] + mixed[:2])
        if bases(permuted) != bases(result):
            self.fail("input ordering changed allocation")
        lock = result["lock"]
        expanded = mixed + [
            {
                "name": "aaa_new",
                "pool": "peripheral",
                "island": "a",
                "type": "a",
                "size": 4096,
                "address": "locked_auto",
            }
        ]
        locked_again = allocate(expanded, lock=lock)
        if bases(locked_again).get("locked") != 77824:
            self.fail("new stable-sort predecessor moved locked window")
        stale_lock = allocate(
            [{"name": "old", "pool": "peripheral", "size": 4096, "address": "locked_auto"}]
        )["lock"]
        after_delete = allocate(
            [{"name": "new", "pool": "peripheral", "size": 4096, "address": "locked_auto"}],
            lock=stale_lock,
        )
        if bases(after_delete).get("new") != 69632:
            self.fail("deleted locked window hole was reused")
        if dig(after_delete, "lock", "addresses", "old", "base") != 65536:
            self.fail("deleted locked window was not retained")
        reserved = allocate(
            [{"name": "auto", "pool": "memory", "size": 4096, "address": "auto"}],
            reserved=[{"name": "boot", "base": 0, "size": 4096}],
        )
        if bases(reserved).get("auto") != 4096:
            self.fail("reserved boot window was not skipped")
        exact = allocate([{"name": "fill", "pool": "memory", "size": 32768, "address": "auto"}])
        if bases(exact).get("fill") != 0:
            self.fail("exact pool fill failed")
        natural = allocate(
            [
                {
                    "name": "aligned",
                    "pool": "memory",
                    "size": 4096,
                    "alignment": 8192,
                    "address": "auto",
                }
            ],
            reserved=[{"base": 0, "size": 4096}],
        )
        if bases(natural).get("aligned") != 8192:
            self.fail("IP alignment was not applied")

        def check_fixed_overlap():
            return allocate(
                [
                    {"name": "a", "pool": "memory", "size": 8192, "address": "fixed:0x0"},
                    {"name": "b", "pool": "memory", "size": 4096, "address": "fixed:0x1000"},
                ]
            )

        expect_error("fixed overlap", "address overlap", callback=check_fixed_overlap)

        def check_unaligned_fixed():
            return allocate(
                [{"name": "bad", "pool": "memory", "size": 4096, "address": "fixed:0x1"}]
            )

        expect_error("unaligned fixed", "not aligned", callback=check_unaligned_fixed)

        def check_one_byte_pool_overflow():
            return allocate(
                [{"name": "bad", "pool": "memory", "size": 4097, "address": "fixed:0x7000"}]
            )

        expect_error(
            "one byte pool overflow", "outside pool", callback=check_one_byte_pool_overflow
        )

        def check_fabric_overflow():
            small_pool = {"top": {"start": 61440, "end": 65537, "alignment": 1}}
            return allocate(
                [{"name": "bad", "pool": "top", "size": 1, "address": "fixed:0x10000"}],
                pools=small_pool,
                width=16,
            )

        expect_error("fabric overflow", "fabric address width", callback=check_fabric_overflow)

        def check_pool_exhaustion():
            return allocate(
                [
                    {"name": "a", "pool": "memory", "size": 32768, "address": "auto"},
                    {"name": "b", "pool": "memory", "size": 1, "address": "auto"},
                ]
            )

        expect_error("pool exhaustion", "exhausted", callback=check_pool_exhaustion)

        def check_lock_conflict():
            return allocate(
                [
                    {
                        "name": "new_fixed",
                        "pool": "peripheral",
                        "size": 4096,
                        "address": "fixed:0x10000",
                    }
                ],
                lock=stale_lock,
            )

        expect_error("lock conflict", "address overlap", callback=check_lock_conflict)

        def check_lock_contract_change():
            return allocate(
                [{"name": "old", "pool": "peripheral", "size": 8192, "address": "locked_auto"}],
                lock=stale_lock,
            )

        expect_error("lock contract change", "size changed", callback=check_lock_contract_change)

        def check_lock_alignment_corruption():
            corrupted = copy.deepcopy(stale_lock)
            corrupted.get("addresses").get("old")["base"] = 65537
            return allocate(
                [{"name": "old", "pool": "peripheral", "size": 4096, "address": "locked_auto"}],
                lock=corrupted,
            )

        expect_error(
            "lock alignment corruption", "not aligned", callback=check_lock_alignment_corruption
        )

        def check_minimum_size():
            return allocate(
                [
                    {
                        "name": "bad",
                        "pool": "memory",
                        "size": 4096,
                        "min_size": 8192,
                        "address": "auto",
                    }
                ]
            )

        expect_error("minimum size", "below minimum", callback=check_minimum_size)

        def check_implemented_capacity():
            return allocate(
                [
                    {
                        "name": "bad",
                        "pool": "memory",
                        "size": 4096,
                        "implemented_size": 4097,
                        "address": "auto",
                    }
                ]
            )

        expect_error(
            "implemented capacity", "implemented size exceeds", callback=check_implemented_capacity
        )

        def check_missing_required_field():
            return allocate([{"name": "bad", "pool": "memory", "address": "auto"}])

        expect_error(
            "missing required field", "missing size", callback=check_missing_required_field
        )

        def check_lock_alignment_contract_change():
            aligned_lock = allocate(
                [
                    {
                        "name": "old",
                        "pool": "memory",
                        "size": 4096,
                        "alignment": 4096,
                        "address": "locked_auto",
                    }
                ]
            )["lock"]
            return allocate(
                [
                    {
                        "name": "old",
                        "pool": "memory",
                        "size": 4096,
                        "alignment": 8192,
                        "address": "locked_auto",
                    }
                ],
                lock=aligned_lock,
            )

        expect_error(
            "lock alignment contract change",
            "alignment changed",
            callback=check_lock_alignment_contract_change,
        )
        alias_api = address_allocator.allocate(
            pools=POOLS,
            requests=[{"name": "alias", "pool": "memory", "size": 4096, "mode": "locked_auto"}],
            address_width=20,
            previous_lock={},
        )
        if dig(alias_api, "allocations", "alias", "start") != 0:
            self.fail("requests/previous_lock API or start alias failed")
        start_only_lock = copy.deepcopy(alias_api["lock"])
        delete(start_only_lock.get("addresses").get("alias"), "base")
        start_restored = address_allocator.allocate(
            pools=POOLS,
            requests=[{"name": "alias", "pool": "memory", "size": 4096, "mode": "locked_auto"}],
            address_width=20,
            previous_lock=start_only_lock,
        )
        if dig(start_restored, "allocations", "alias", "base") != 0:
            self.fail("start-only lock recovery failed")
        print(
            "SOCGEN_ADDRESS_ALLOCATOR_PASS modes=4 stable=1 lock=1 stale=1 boundaries=5 negatives=12 alias_api=1"
        )
