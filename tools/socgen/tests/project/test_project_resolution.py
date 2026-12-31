import unittest
from copy import deepcopy

from socgen.lib.diagnostics import Error
from socgen.lib.project import platform_profile_validator
from socgen.lib.project.project_allocation import assign_array_indices, stable_order
from socgen.lib.project.project_model import resolver_view
from socgen.lib.project.project_providers import resolved_clock_domain


class TestProjectResolution(unittest.TestCase):
    def test_indices_keep_survivors_then_base_then_new_names(self):
        previous = {"retired": 0, "z": 1, "a": 2}
        entries = [
            {"name": "a", "index": 0},
            {"name": "c"},
            {"name": "z"},
            {"name": "y", "index": 1},
            {"name": "b"},
        ]
        original = deepcopy(entries)
        for order in (entries, list(reversed(entries))):
            assigned = assign_array_indices(order, previous)
            self.assertEqual([item["name"] for item in assigned], ["z", "a", "y", "b", "c"])
            self.assertEqual([item["index"] for item in assigned], list(range(5)))
        self.assertEqual(entries, original)
        self.assertEqual(stable_order(["b", "c", "z"], previous), ["z", "b", "c"])

    def test_bad_indices_report_lock_error(self):
        for prior in ([], {"a": True}, {"a": -1}, {"a": 0, "b": 0}, {"a": "bad", "b": 0}):
            with self.subTest(prior=prior), self.assertRaises(Error) as error:
                stable_order(["a", "b"], prior)
            self.assertEqual(error.exception.code, "SOCGEN-E424")
        with self.assertRaisesRegex(Error, "duplicate fabric entry"):
            assign_array_indices([{"name": "a"}, {"name": "a"}], {})

    def test_platform_uses_declared_hart_count(self):
        project = {
            "schema": 2,
            "name": "demo",
            "base_profile": "project_base",
            "system": {},
            "address_pools": {},
            "memories": {},
            "islands": {},
            "cpu": {"provider": "cpu", "parameters": {"hart_count": 2}},
            "peripherals": {
                "plic": {"protocol": "apb4", "parameters": {"target_count": 1}},
                "timer": {"parameters": {"hart_count": 1}},
            },
        }
        profile = {
            "required_roles": {},
            "constraints": {
                "controller_protocols": ["apb4"],
                "console_interrupt_route": "none",
                "require_controller_source_capacity": False,
                "require_timer_hart_match": True,
                "require_controller_target_capacity": True,
            },
        }
        roles = {
            "plic": {"system_roles": ["interrupt_controller"]},
            "timer": {"system_roles": ["timer_software_interrupt"]},
        }
        view = resolver_view(project)

        def check():
            return platform_profile_validator.validate(
                project=view, enabled_entries=roles, profile=profile
            )

        with self.assertRaisesRegex(Error, "timer/software interrupt provider hart_count"):
            check()
        view["peripherals"]["timer"]["parameters"]["hart_count"] = 2
        with self.assertRaisesRegex(Error, "target_count is smaller"):
            check()
        view["peripherals"]["plic"]["parameters"]["target_count"] = 2
        self.assertEqual(check()["interrupt_controller"]["instances"], ["plic"])
        self.assertEqual(project["peripherals"]["timer"]["parameters"]["hart_count"], 1)

    def test_clock_priority_for_provider_and_irq_route(self):
        project = {"islands": {"apb": {"clock_domain": "peripheral"}}}
        entry = {"clocking": {"allowed_domains": ["fabric"]}}
        instance = {}
        self.assertEqual(resolved_clock_domain(instance, entry, project), "fabric")
        instance["island"] = "apb"
        self.assertEqual(resolved_clock_domain(instance, entry, project), "peripheral")
        instance["clock_domain"] = "explicit"
        self.assertEqual(resolved_clock_domain(instance, entry, project), "explicit")
        instance["clock_bindings"] = {"bus": "peripheral"}
        self.assertEqual(resolved_clock_domain(instance, entry, project), "peripheral")
