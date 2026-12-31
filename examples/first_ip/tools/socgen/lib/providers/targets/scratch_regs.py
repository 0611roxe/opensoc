"""An APB4 adapter for the first_ip example."""

from socgen.lib.providers.targets.base import Base
from socgen.lib.providers.targets.fragment import Fragment


class ScratchRegs(Base):
    def __init__(self):
        super().__init__(type_="scratch_regs", protocols=["apb4"])

    def emit(self, instance, context):
        name = instance["name"]
        rtl = f"""ocn_platform_apb4_reg_target i_{name} (
  .clk_i({self.clock(instance, context)}),
  .rst_ni({self.reset(instance, context)}),
  .apb({self.bus(instance)})
);"""
        return Fragment(
            bus_endpoints=[self.target_bus_endpoint(instance, context)], instances=[rtl]
        )
