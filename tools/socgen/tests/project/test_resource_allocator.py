import unittest

import socgen.lib.diagnostics as diagnostics
import socgen.lib.project.resource_allocator as resource_allocator


class TestResourceAllocator(unittest.TestCase):
    def test_invalid_entries_identify_the_yaml_location(self):
        for loader, data, label, location in [
            (resource_allocator.array, [None], "masters", "masters[0]"),
            (resource_allocator.mapping, {"ram": None}, "targets", "targets.ram"),
            (resource_allocator.array, [{"name": "ok"}, 42], "regions", "regions[1]"),
            (resource_allocator.array, [{}], "masters", "masters[0]"),
        ]:
            with self.subTest(location=location), self.assertRaises(diagnostics.Error) as caught:
                loader(data, label=label)
            self.assertEqual(caught.exception.code, "SOCGEN-E410")
            self.assertIn(location, str(caught.exception))

    def test_indices_are_validated_without_mutating_inputs(self):
        entries = {"b": {"index": "0x1"}, "c": {"index": 0}}
        self.assertEqual(list(resource_allocator.mapping(entries, label="targets")), ["c", "b"])
        self.assertEqual(entries["b"]["index"], "0x1")
        for index in (False, "a", None, 0, 2):
            with self.subTest(index=index), self.assertRaises(diagnostics.Error):
                resource_allocator.mapping(
                    {"one": {"index": 0}, "other": {"index": index}}, label="targets"
                )

    def test_contract(self):
        implicit = [{"name": "zeta"}, {"name": "alpha"}]
        ordered = resource_allocator.array(implicit, label="masters")
        if [[entry.get("name"), entry.get("index")] for entry in ordered] != [
            ["alpha", 0],
            ["zeta", 1],
        ]:
            self.fail("implicit stable-name allocation failed")
        explicit = [{"name": "zeta", "index": 0}, {"name": "alpha", "index": 1}]
        ordered = resource_allocator.array(explicit[::-1], label="masters")
        if [entry.get("name") for entry in ordered] != ["zeta", "alpha"]:
            self.fail("explicit allocation failed")
        targets = {
            "slow": {"index": 1, "protocol": "apb4"},
            "memory": {"index": 0, "protocol": "axi4"},
        }
        ordered_targets = resource_allocator.mapping(targets, label="targets")
        if list(ordered_targets.keys()) != ["memory", "slow"]:
            self.fail("map allocation failed")
        try:
            resource_allocator.array([{"name": "a", "index": 1}], label="masters")
            self.fail("non-contiguous index unexpectedly passed")
        except diagnostics.Error as error:
            if error.code != "SOCGEN-E410":
                self.fail("allocator error code mismatch")
        print("SOCGEN_RESOURCE_ALLOCATOR_PASS implicit=1 explicit=1 map=1 negative=1")
