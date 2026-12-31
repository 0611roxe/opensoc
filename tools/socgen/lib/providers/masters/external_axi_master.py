import socgen.lib.diagnostics as diagnostics
from socgen.lib.providers.masters.fragment import Fragment
from socgen.lib.support import has_value


class ExternalAxiMaster:
    def validate(self, _instance, context):
        endpoint = context["endpoint"]
        valid = (
            endpoint.get("protocol") == "axi4"
            and endpoint.get("data_width") in [32, 64]
            and (context["address_width"] == 32)
            and (endpoint.get("id_width") in [1, 5, 8])
        )
        if not has_value(valid):
            self.fail_adapter("external AXI master endpoint is unsupported")
        if has_value(context.get("implementation")):
            return self.fail_adapter(
                "external AXI master must not select an implementation manifest"
            )

    def emit(self, instance, context):
        endpoint = context["endpoint"]
        return Fragment(
            top_suffix="design_top",
            master_signal="master_core",
            bus_endpoints=[
                {
                    "name": f"{instance['name']}.bus",
                    "direction": "external_initiator",
                    "protocol": endpoint["protocol"],
                    "signal": "master_core",
                    "address_width": context["address_width"],
                    "data_width": endpoint["data_width"],
                    "id_width": endpoint["id_width"],
                    "user_width": endpoint.get("user_width", 1),
                    "clock_domain": endpoint.get("clock_domain", "fabric"),
                    "required": True,
                }
            ],
            ports=["  AXI_BUS.Slave master_core"],
        )

    def fail_adapter(self, message):
        raise diagnostics.Error(
            message,
            code="SOCGEN-E531",
            context="external AXI master adapter",
            hint="select AXI4 with 32-bit addresses, 32/64-bit data and a registered ID width",
        )
