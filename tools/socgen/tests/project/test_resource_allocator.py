import unittest

import socgen.lib.diagnostics as diagnostics
import socgen.lib.project.resource_allocator as resource_allocator
from socgen.lib.support import reverse


class TestResourceAllocator(unittest.TestCase):
    def test_contract(self):
        implicit = [{"name": "zeta"}, {"name": "alpha"}]
        ordered = resource_allocator.array(implicit, label="masters")
        if [[entry.get("name"), entry.get("index")] for entry in ordered] != [
            ["alpha", 0],
            ["zeta", 1],
        ]:
            self.fail("implicit stable-name allocation failed")
        explicit = [{"name": "zeta", "index": 0}, {"name": "alpha", "index": 1}]
        ordered = resource_allocator.array(reverse(explicit), label="masters")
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
