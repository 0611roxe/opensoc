import socgen.lib.compiler.compiler as compiler
import socgen.lib.diagnostics as diagnostics
import socgen.lib.emitters.fpga_emitter as fpga_emitter
import socgen.lib.emitters.report_emitter as report_emitter
import socgen.lib.emitters.software_emitter as software_emitter
import socgen.lib.emitters.unified_manifest_emitter as unified_manifest_emitter


def call(resolved_ir):
    software = emit("software", resolved_ir, software_emitter, "SOCGEN-E510", "software emission")
    unified = emit(
        "unified_manifest",
        resolved_ir,
        unified_manifest_emitter,
        "SOCGEN-E510",
        "unified manifest emission",
    )
    report = emit("report", resolved_ir, report_emitter, "SOCGEN-E510", "report emission")
    platform = emit("fpga", resolved_ir, fpga_emitter, "SOCGEN-E810", "FPGA platform emission")
    return compiler.deep_freeze(
        {"software": software, "unified_manifest": unified, "report": report, "platform": platform}
    )


def emit(name, ir, emitter, code, label):
    try:

        def render_document(document):
            return emitter.emit(document)

        return compiler.EmitStage.call(name, ir, callback=render_document).payload
    except getattr(emitter, "Error", RuntimeError) as error:
        raise diagnostics.Error(
            f"{label} failed: {error}",
            code=code,
            context="artifact emission service",
            hint="fix the ResolvedIR contract before scheduling artifact emitters",
        )
