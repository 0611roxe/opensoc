import unittest
from dataclasses import FrozenInstanceError

import socgen.lib.contracts.verification_settings as verification_settings
import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import is_frozen


class TestVerificationSettings(unittest.TestCase):
    def test_settings_do_not_share_mutable_inputs(self):
        ratios = ["1:1"]
        settings = verification_settings.resolve({"features": {"cdc": {"clock_ratios": ratios}}})
        ratios.append("2:1")
        self.assertEqual(settings.features["cdc"]["clock_ratios"], ["1:1"])
        with self.assertRaises(TypeError):
            settings.features["cdc"]["clock_ratios"].append("3:1")
        with self.assertRaises(FrozenInstanceError):
            settings.runtime_iterations = 3

    def test_contract(self):
        settings = verification_settings.resolve(
            {
                "features": {
                    "cdc": {
                        "clock_ratios": ["1:1", "2:3"],
                        "random_phase": True,
                        "reset_matrix": ["por", "warm"],
                        "fifo_states": ["empty", "full"],
                    },
                    "qos": {
                        "enabled": True,
                        "policy": "fixed_priority_rr_aging",
                        "levels": 4,
                        "aging_cycles": 128,
                        "runtime_config": True,
                    },
                    "runtime_config": {"enabled": True},
                },
                "verification": {
                    "runtime_iterations": 10000,
                    "runtime_mode": "outstanding_write",
                    "runtime_window": 8,
                    "runtime_burst_length": 16,
                    "runtime_target_stall_cycles": 32,
                    "runtime_response_backpressure_period": 7,
                    "runtime_aw_w_gap_cycles": 1,
                    "runtime_response_backpressure_cycles": 32,
                    "runtime_region": "dsram",
                },
                "platform": {"kind": "simulation"},
            }
        )
        if not (
            settings.runtime_iterations == 10000
            and settings.runtime_profile.get("runtime_window") == 8
            and (settings.clock_ratios == ["1:1", "2:3"])
            and settings.qos_enabled
            and (settings.qos_levels == 4)
        ):
            self.fail("verification settings values mismatch")
        if not (
            is_frozen(settings)
            and is_frozen(settings.features)
            and is_frozen(settings.runtime_profile)
            and is_frozen(settings.clock_ratios)
        ):
            self.fail("verification settings are mutable")
        defaults = verification_settings.resolve({})
        if not (
            defaults.runtime_iterations == 1
            and defaults.runtime_profile.get("runtime_mode") == "sequential"
            and (defaults.clock_ratios == ["1:1"])
            and (not defaults.random_phase)
            and (not defaults.qos_enabled)
        ):
            self.fail("verification settings defaults mismatch")

        def build_negative(label, fragment):
            try:
                verification_settings.resolve(fragment)
                return self.fail(f"{label} unexpectedly passed")
            except diagnostics.Error as error:
                if error.code != "SOCGEN-E100":
                    return self.fail(f"{label} diagnostic mismatch")

        negative = build_negative
        negative("iterations", {"verification": {"runtime_iterations": 0}})
        negative("mode", {"verification": {"runtime_mode": "invalid"}})
        negative("burst mode", {"verification": {"runtime_burst_length": 2}})
        negative(
            "backpressure period", {"verification": {"runtime_response_backpressure_period": 1}}
        )
        negative("region", {"verification": {"runtime_region": "bad-name"}})
        negative("clock ratio", {"features": {"cdc": {"clock_ratios": ["0:1"]}}})
        negative("qos policy", {"features": {"qos": {"policy": "random"}}})
        negative("qos boolean", {"features": {"qos": {"enabled": 1}}})
        print("SOCGEN_VERIFICATION_SETTINGS_PASS defaults=1 explicit=1 frozen=4 negatives=8")
