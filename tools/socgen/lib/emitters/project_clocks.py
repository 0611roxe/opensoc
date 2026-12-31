"""Generate clock ports, synchronized reset release and CPU interrupt crossings."""

from typing import NoReturn

from socgen.lib.contracts.clock_domains import ordered_domains
from socgen.lib.emitters import interrupt_router_emitter
from socgen.lib.support import chomp


class Error(Exception):
    pass


def fail_emit(message: str) -> NoReturn:
    raise Error(message)


def clock_signal(domain: str, resolution: dict | None = None) -> str:
    declared = (resolution or {}).get("clock_domains", {}).get(domain)
    if declared is not None:
        return declared["clock_port"]
    return interrupt_router_emitter.clock_signal(domain)


def reset_signal(domain: str, resolution: dict | None = None) -> str:
    if domain in (resolution or {}).get("clock_domains", {}):
        return f"socgen_{domain}_rst_ni"
    return interrupt_router_emitter.reset_signal(domain)


def clock_ports(resolution: dict, mixed: bool) -> list[str]:
    declared = resolution.get("clock_domains", {})
    if declared:
        return list(
            dict.fromkeys(
                port
                for _, domain in ordered_domains(declared)
                for port in (domain["clock_port"], domain["reset_port"])
            )
        )
    names = ["fabric", "apb", "ahb"] if mixed else ["fabric", "apb"]
    return [port for name in names for port in (clock_signal(name), reset_signal(name))]


def clock_reset_ports(resolution: dict, mixed: bool) -> list[str]:
    return [f"  input logic {port}" for port in clock_ports(resolution, mixed)]


def clock_reset_child_connections(resolution: dict, mixed: bool) -> list[str]:
    return [f".{port}({port})" for port in clock_ports(resolution, mixed)]


def instance_for_interrupt(instances: list[dict], fragments: list, interrupt: dict) -> dict:
    for instance, fragment in zip(instances, fragments, strict=True):
        if interrupt in fragment.interrupt_outputs:
            return instance
    fail_emit(f"cannot resolve interrupt provider {interrupt['name']}")


def clock_reset_normalization(resolution: dict, *, core_domain: str | None = None) -> str:
    domains = resolution.get("clock_domains", {})
    if not domains:
        return ""
    lines = []
    for domain, contract in ordered_domains(domains):
        if contract.get("reset_active", "low") == "low":
            raw_reset = contract["reset_port"]
        else:
            raw_reset = f"~{contract['reset_port']}"
        lines.append(f"  logic socgen_{domain}_rst_ni;")
        lines.append(
            chomp(
                f"""ocn_reset_sync i_socgen_{domain}_reset_sync (
  .clk_i({contract["clock_port"]}), .arst_ni({raw_reset}),
  .rst_ni(socgen_{domain}_rst_ni)
);
"""
            )
        )
    if core_domain is not None:
        lines.extend(cpu_release_logic(domains, core_domain))
    return "\n".join(lines)


def cpu_release_logic(domains: dict, core_domain: str) -> list[str]:
    fabric = domains.get("fabric") or fail_emit(
        "static reset policy requires a fabric clock domain"
    )
    core = domains.get(core_domain) or fail_emit(
        f"CPU references unknown reset domain {core_domain}"
    )
    lines = []
    ready = ["socgen_fabric_rst_ni"]
    for domain, _contract in ordered_domains(domains):
        if domain == "fabric":
            continue
        signal = f"socgen_{domain}_ready_fabric_ni"
        ready.append(signal)
        lines.append(f"  logic {signal};")
        lines.append(
            chomp(
                f"""ocn_reset_sync i_socgen_{domain}_ready_fabric_sync (
  .clk_i({fabric["clock_port"]}), .arst_ni(socgen_{domain}_rst_ni),
  .rst_ni({signal})
);
"""
            )
        )
    lines.append("  logic socgen_reset_prereq_ni;")
    lines.append("  logic [3:0] socgen_cpu_release_q;")
    lines.append("  logic socgen_cpu_release_rst_ni;")
    lines.append(f"  assign socgen_reset_prereq_ni = {' & '.join(ready)};")
    lines.append(
        chomp(
            f"""always_ff @(posedge {fabric["clock_port"]} or negedge socgen_reset_prereq_ni) begin
  if (!socgen_reset_prereq_ni)
    socgen_cpu_release_q <= '0;
  else
    socgen_cpu_release_q <= {{socgen_cpu_release_q[2:0], 1'b1}};
end
"""
        )
    )
    if core_domain == "fabric":
        lines.append("  assign socgen_cpu_release_rst_ni = socgen_cpu_release_q[3];")
    else:
        lines.append('  (* ASYNC_REG = "TRUE" *) logic [1:0] socgen_cpu_release_sync_q;')
        lines.append(
            chomp(
                f"""always_ff @(posedge {core["clock_port"]} or negedge socgen_{core_domain}_rst_ni) begin
  if (!socgen_{core_domain}_rst_ni)
    socgen_cpu_release_sync_q <= '0;
  else
    socgen_cpu_release_sync_q <= {{socgen_cpu_release_sync_q[0], socgen_cpu_release_q[3]}};
end
assign socgen_cpu_release_rst_ni = socgen_cpu_release_sync_q[1];
"""
            )
        )
    return lines


def core_interrupt_logic(
    interrupts: dict, instances: list[dict], fragments: list, resolution: dict, core_domain: str
) -> dict[str, str]:
    declarations = []
    logic = []
    for role, interrupt in interrupts.items():
        width = interrupt["width"]
        output = f"{role}_irq_o"
        cpu_signal = f"socgen_cpu_{role}_irq"
        if role == "external":
            source_domain = "fabric"
        else:
            source_domain = instance_for_interrupt(instances, fragments, interrupt)["clock_domain"]
        if source_domain == core_domain:
            declarations.append(f"  logic [{width - 1}:0] {cpu_signal};")
            logic.append(f"  assign {cpu_signal} = {output};")
            continue
        source_signal = f"socgen_{role}_irq_source_q"
        meta_signal = f"{cpu_signal}_meta"
        declarations.append(f"  logic [{width - 1}:0] {source_signal};")
        declarations.append(
            f'  (* ASYNC_REG = "TRUE" *) logic [{width - 1}:0] {meta_signal}, {cpu_signal};'
        )
        source_clock = clock_signal(source_domain, resolution)
        source_reset = reset_signal(source_domain, resolution)
        clock = clock_signal(core_domain, resolution)
        reset = reset_signal(core_domain, resolution)
        logic.append(
            chomp(
                f"""always_ff @(posedge {source_clock} or negedge {source_reset}) begin
  if (!{source_reset})
    {source_signal} <= '0;
  else
    {source_signal} <= {output};
end
always_ff @(posedge {clock} or negedge {reset}) begin
  if (!{reset}) begin
    {meta_signal} <= '0;
    {cpu_signal} <= '0;
  end else begin
    {meta_signal} <= {source_signal};
    {cpu_signal} <= {meta_signal};
  end
end
"""
            )
        )
    return {
        "declarations": "\n".join(declarations),
        "logic": "\n".join(logic),
    }
