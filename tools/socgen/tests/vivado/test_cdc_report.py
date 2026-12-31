import unittest

import socgen.artifacts.validate_cdc_report as validate_cdc_report
from socgen.lib.support import lookup, replace_text


class TestCdcReport(unittest.TestCase):
    def test_contract(self):
        policy = {
            "schema": 1,
            "name": "bus_crossing",
            "description": "Two reviewed endpoints",
            "rules": [
                {
                    "id": "CDC-15",
                    "severity": "Warning",
                    "source": "src[%{bit}]/C",
                    "destination": "dst[%{bit}]/D",
                    "variables": {"bit": {"first": 0, "last": 1}},
                }
            ],
        }
        report = "1 CDC-15 Warning bundled src[0]/C dst[0]/D\n2 CDC-15 Warning bundled src[1]/C dst[1]/D\n"
        if validate_cdc_report.validate(report, policy) != 2:
            self.fail("valid crossing count changed")
        for bad in [
            lookup(report.splitlines(True), 0),
            report + report,
            replace_text(report, "dst[1]", "dst[2]", 1),
            replace_text(report, "Warning", "Critical", 1),
        ]:
            try:
                validate_cdc_report.validate(bad, policy)
                self.fail("invalid CDC report unexpectedly passed")
            except ValueError:
                continue
        print("SOCGEN_CDC_REPORT_PASS reviewed=2 negatives=4")
