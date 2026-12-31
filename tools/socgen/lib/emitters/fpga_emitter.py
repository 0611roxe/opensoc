import os

from socgen.lib.support import absolute_path


class Error(Exception):
    pass


def emit(resolved_ir):
    if not resolved_ir.get("platform", {}):
        return {}
    adapter = absolute_path(
        "../../../../tools/platforms/fpga_emitter.py", os.path.dirname(__file__)
    )
    if not os.path.isfile(adapter):
        raise Error("board support requires tools/platforms/fpga_emitter.py in the workspace")
    from platforms import fpga_emitter as SocgenBoardEmitter

    if not callable(getattr(SocgenBoardEmitter, "emit", None)):
        raise Error("board adapter must define SocgenBoardEmitter.emit(ir)")
    return SocgenBoardEmitter.emit(resolved_ir)
