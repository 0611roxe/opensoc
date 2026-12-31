import socgen.lib.emitters.project_simulation_emitter as project_simulation_emitter
import socgen.lib.emitters.project_top_emitter as project_top_emitter
from socgen.lib.support import stringify


class Error(Exception):
    pass


def emit(ir):
    try:
        design = project_top_emitter.emit(ir)
        runtime = project_simulation_emitter.emit(ir, design.get("fragment_contracts"))
        return {
            "files": {**design["files"], **runtime["files"]},
            "design_names": design["design_names"],
            "simulation_names": runtime["simulation_names"],
            "simulation_sources": runtime.get("simulation_sources", []),
            "top_name": design.get("top_name"),
            "smoke_name": runtime.get("smoke_name"),
            "artifact_names": design.get("artifact_names", []),
            "fragment_contracts": design.get("fragment_contracts"),
        }
    except (project_top_emitter.Error, project_simulation_emitter.Error) as error:
        raise Error(stringify(error))
