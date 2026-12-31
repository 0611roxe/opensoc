import unittest

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import has_value, is_frozen, stringify
from socgen.tests.helpers import Fragment, Registry


class TestProviderRegistry(unittest.TestCase):
    def test_contract(self):

        class FakeAdapter:
            def validate(self, instance, _context):
                if not has_value(instance.get("name")):
                    raise ValueError("missing instance name")

            def emit(self, instance, _context):
                return Fragment(instances=[f"i_{instance['name']}"])

        def expect_error(label, contains, callback=None):
            try:
                callback()
                return self.fail(f"{label} unexpectedly passed")
            except diagnostics.Error as error:
                if error.code != "SOCGEN-E422":
                    self.fail(f"{label} used wrong diagnostic {stringify(error.code)}")
                if contains not in stringify(error):
                    return self.fail(f"{label} missing text {stringify(contains)}")

        registry = Registry()
        registry.register("fake", abi=1, adapter=FakeAdapter())
        fragment = registry.emit(
            {"adapter": "fake", "abi": 1}, {"name": "uart0", "type": "fake"}, {}
        )
        if fragment.instances != ["i_uart0"]:
            self.fail("fragment payload changed")
        if not (is_frozen(fragment) and is_frozen(fragment.instances)):
            self.fail("fragment is mutable")

        def check_duplicate_abi():
            return registry.register("fake", abi=1, adapter=FakeAdapter())

        expect_error("duplicate ABI", "duplicate provider adapter", callback=check_duplicate_abi)

        def check_unknown_adapter():
            return registry.fetch("missing", abi=1)

        expect_error("unknown adapter", "unknown provider adapter", callback=check_unknown_adapter)

        def check_missing_abi():
            return registry.emit({"adapter": "fake"}, {"name": "uart0", "type": "fake"}, {})

        expect_error("missing ABI", "binding is missing", callback=check_missing_abi)

        def check_invalid_implementation():
            return registry.register("bad", abi=1, adapter=object())

        expect_error(
            "invalid implementation",
            "respond to validate and emit",
            callback=check_invalid_implementation,
        )
        try:
            Fragment(declarations="not-an-array")
            self.fail("invalid fragment unexpectedly passed")
        except ValueError as error:
            if "must be an array" not in stringify(error):
                self.fail("invalid fragment diagnostic changed")
        print("SOCGEN_PROVIDER_REGISTRY_PASS adapters=1 fragments=1 negatives=5 frozen=1")
