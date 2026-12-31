from socgen.lib.providers.masters.axi_master import AxiMaster
from socgen.lib.providers.masters.external_axi_master import ExternalAxiMaster
from socgen.lib.providers.masters.registry import Registry


def build():
    return (
        Registry()
        .register("external_axi_master", abi=1, adapter=ExternalAxiMaster())
        .register("axi_master", abi=1, adapter=AxiMaster())
    )
