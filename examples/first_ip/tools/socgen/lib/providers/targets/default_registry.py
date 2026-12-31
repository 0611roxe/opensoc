from socgen.lib.providers.targets.registry import Registry
from socgen.lib.providers.targets.scratch_regs import ScratchRegs


def build():
    return Registry().register("scratch_regs", abi=1, adapter=ScratchRegs())
