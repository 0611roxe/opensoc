import unittest

import socgen.lib.diagnostics as diagnostics
import socgen.lib.project.interrupt_allocator as interrupt_allocator
from socgen.lib.support import dig, inspect_value, items, lookup, stringify


class TestInterruptAllocator(unittest.TestCase):
    def test_empty_request_retains_removed_sources(self):
        lock = {"old": {"source": 1}}
        empty = interrupt_allocator.allocate(interrupts=[], source_count=3, previous_lock=lock)
        self.assertEqual(empty["interrupts"], [])
        self.assertEqual(empty["lock"]["interrupts"], lock)
        result = interrupt_allocator.allocate(
            requests=[{"name": "a"}], max_source=2, lock=empty["lock"]
        )
        self.assertEqual(result["allocations"]["a"]["source"], 2)

    def test_zero_source_cannot_be_hidden_by_a_fallback(self):
        request = {"name": "a", "irq": {"mode": "fixed", "source": 0}, "source": 2}
        with self.assertRaisesRegex(diagnostics.Error, "reserved PLIC source 0"):
            interrupt_allocator.allocate(interrupts=[request], max_source=3)

    def test_invalid_lock_is_not_treated_as_free_sources(self):
        for lock in ([], {"interrupts": []}):
            with self.subTest(lock=lock), self.assertRaises(diagnostics.Error) as error:
                interrupt_allocator.allocate(requests=[], max_source=3, lock=lock)
            self.assertEqual(error.exception.code, "SOCGEN-E421")

    def test_contract(self):

        def allocate(interrupts, *, max_source=8, lock=None):
            if lock is None:
                lock = {}
            return interrupt_allocator.allocate(
                interrupts=interrupts, max_source=max_source, lock=lock
            )

        def sources(result):
            return {entry["allocation_key"]: entry["source"] for entry in result["interrupts"]}

        def expect_error(label, text=None, callback=None):
            try:
                callback()
                return self.fail(f"{label} unexpectedly passed")
            except diagnostics.Error as error:
                if error.code != "SOCGEN-E421":
                    self.fail(f"{label} error code mismatch: {stringify(error.formatted())}")
                if text and text not in error.formatted():
                    return self.fail(
                        f"{label} missing {inspect_value(text)}: {stringify(error.formatted())}"
                    )

        entries = [
            {"name": "uart", "type": "uart", "irq": "fixed:3"},
            {"name": "gpio", "type": "gpio", "irq": "auto"},
            {"name": "timer", "type": "timer", "irq": "locked_auto"},
            {"name": "dma", "type": "dma", "irq_index": 1, "irq": "auto"},
            {"name": "dma", "type": "dma", "irq_index": 0, "irq": "auto"},
        ]
        result = allocate(entries[::-1])
        expected = {"dma": 1, "dma:1": 2, "gpio": 4, "timer": 5, "uart": 3}
        if sources(result) != expected:
            self.fail(f"IRQ allocation mismatch: {inspect_value(sources(result))}")
        if 0 in sources(result).values():
            self.fail("source 0 was allocated")
        if dig(result, "lock", "interrupts", "gpio", "source") != 4:
            self.fail("auto IRQ was not persisted in lock")
        if "uart" in dig(result, "lock", "interrupts"):
            self.fail("fixed IRQ must not be persisted in allocation lock")
        permuted = allocate(entries[3:] + entries[:3])
        if sources(permuted) != sources(result):
            self.fail("IRQ input ordering changed allocation")
        expanded = entries + [{"name": "aaa", "type": "aaa", "irq": "auto"}]
        locked_again = allocate(expanded, lock=result["lock"])
        for key, source in items(expected):
            if lookup(sources(locked_again), key) != source:
                self.fail(f"adding IRQ moved {key}")
        if sources(locked_again).get("aaa") != 6:
            self.fail("new IRQ did not use the lowest remaining source")
        stale_lock = allocate([{"name": "old", "irq": "auto"}], max_source=3)["lock"]
        after_delete = allocate([{"name": "new", "irq": "auto"}], max_source=3, lock=stale_lock)
        if sources(after_delete).get("new") != 2:
            self.fail("deleted IRQ source was reused")
        if dig(after_delete, "lock", "interrupts", "old", "source") != 1:
            self.fail("deleted IRQ lock was not retained")
        count_form = interrupt_allocator.allocate(interrupts=[{"name": "one"}], source_count=2)
        if sources(count_form).get("one") != 1:
            self.fail("source_count form failed")

        def check_reserved_source_zero():
            return allocate([{"name": "bad", "irq": "fixed:0"}])

        expect_error(
            "reserved source zero", "reserved PLIC source 0", callback=check_reserved_source_zero
        )

        def check_fixed_conflict():
            return allocate([{"name": "a", "irq": "fixed:2"}, {"name": "b", "irq": "fixed:2"}])

        expect_error("fixed conflict", "source 2 conflict", callback=check_fixed_conflict)

        def check_source_overflow():
            return allocate([{"name": "bad", "irq": "fixed:9"}])

        expect_error("source overflow", "outside 1..8", callback=check_source_overflow)

        def check_source_exhaustion():
            return allocate([{"name": "a"}, {"name": "b"}], max_source=1)

        expect_error("source exhaustion", "exhausted", callback=check_source_exhaustion)

        def check_lock_conflict():
            return allocate([{"name": "fixed", "irq": "fixed:1"}], max_source=3, lock=stale_lock)

        expect_error("lock conflict", "source 1 conflict", callback=check_lock_conflict)

        def check_duplicate_multi_irq_key():
            return allocate([{"name": "same", "irq_index": 1}, {"name": "same", "irq_index": 1}])

        expect_error(
            "duplicate multi-IRQ key",
            "allocation keys must be unique",
            callback=check_duplicate_multi_irq_key,
        )

        def check_bad_source_count():
            return interrupt_allocator.allocate(interrupts=[], source_count=1)

        expect_error("bad source count", "at least one usable", callback=check_bad_source_count)

        def check_ambiguous_source_limit():
            return interrupt_allocator.allocate(interrupts=[], source_count=4, max_source=3)

        expect_error("ambiguous source limit", "not both", callback=check_ambiguous_source_limit)
        alias_api = interrupt_allocator.allocate(
            requests=[{"name": "alias"}], max_source=1, previous_lock={}
        )
        if dig(alias_api, "allocations", "alias", "source") != 1:
            self.fail("requests/previous_lock IRQ API failed")
        print(
            "SOCGEN_INTERRUPT_ALLOCATOR_PASS fixed=1 auto=1 lock=1 multi_irq=1 stable=1 negatives=8 alias_api=1"
        )
