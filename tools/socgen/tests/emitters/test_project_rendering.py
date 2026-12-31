import unittest

from socgen.lib.contracts.clock_domains import ordered_domains
from socgen.lib.emitters import project_clocks, simulation_observers


class TestProjectRendering(unittest.TestCase):
    def test_shared_clock_and_synchronous_release(self):
        domains = {
            "apb": {"clock_port": "sys_clk", "reset_port": "apb_reset", "reset_active": "high"},
            "fabric": {
                "clock_port": "sys_clk",
                "reset_port": "fabric_rst_n",
                "reset_active": "low",
            },
        }
        resolution = {"clock_domains": domains}
        self.assertEqual([name for name, _ in ordered_domains(domains)], ["fabric", "apb"])
        self.assertEqual(
            project_clocks.clock_ports(resolution, True), ["sys_clk", "fabric_rst_n", "apb_reset"]
        )
        self.assertEqual(
            project_clocks.clock_reset_child_connections(resolution, True).count(
                ".sys_clk(sys_clk)"
            ),
            1,
        )
        rtl = project_clocks.clock_reset_normalization(resolution, core_domain="fabric")
        self.assertIn(".arst_ni(~apb_reset)", rtl)
        self.assertIn("socgen_apb_ready_fabric_ni", rtl)
        self.assertIn("socgen_cpu_release_rst_ni", rtl)

    def test_activity_observers_cover_both_request_directions(self):
        ports = [
            {"name": name}
            for name in (
                "cpu_master_active_o",
                "serial_dma_rx_request_o",
                "serial_dma_tx_request_o",
                "other",
            )
        ]
        values = simulation_observers.activity_signals(ports, True)
        self.assertIn("activity_cycles_cpu_master_active_o == 0", values["metric_failure"])
        self.assertEqual(
            values["request_rises"],
            "request_rises_serial_dma_rx_request_o + request_rises_serial_dma_tx_request_o",
        )
        self.assertNotIn("other", values["special_declarations"])
        self.assertIn("request_previous_serial_dma_tx_request_o <= 1'b0", values["special_resets"])
        self.assertEqual(
            simulation_observers.activity_signals(ports, False)["metric_failure"],
            "memory_id_error_count != 0",
        )

    def test_packed_limits_and_unpacked_thresholds(self):
        entries = [
            dict(
                name=f"m{i}",
                index=i,
                required=True,
                min_accepted=i + 1,
                min_completed=i + 1,
                max_response_errors=i + 2,
                max_decerr=i + 3,
            )
            for i in range(2)
        ]
        signals = simulation_observers.master_signals(entries)
        self.assertEqual(signals["master_max_response_errors"], "3, 2")
        self.assertEqual(signals["master_max_decerr"], "4, 3")
        self.assertEqual(signals["master_min_accepted"], "1, 2")
        self.assertIn("master_min_completed[0] < 1", signals["threshold_overrides"])
