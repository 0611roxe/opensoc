from socgen.lib.support import chomp, dig, flat_map_values, stringify, unique


class Error(Exception):
    pass


def emit(
    *, instances, fragments, plic, fabric_domain="fabric", clock_resolver=None, reset_resolver=None
):
    try:
        if not clock_resolver:
            clock_resolver = clock_signal
        if not reset_resolver:
            reset_resolver = reset_signal
        sources = [
            entry
            for entry in flat_map_values(element.interrupt_outputs for element in fragments)
            if entry.get("role") == "plic_source"
        ]
        source_count = dig(plic, "parameters", "source_count")
        target_count = dig(plic, "parameters", "target_count")
        plic_domain = plic["clock_domain"]
        assigned = flat_map_values(entry["sources"] for entry in sources)
        if any(element == 0 for element in assigned):
            fail_emit("PLIC source 0 is reserved")
        if len(unique(assigned)) != len(assigned):
            fail_emit("duplicate PLIC source assignment")
        if any(source > source_count for source in assigned):
            fail_emit("PLIC source assignment exceeds source_count")
        declarations = [
            f"  logic [{stringify(source_count - 1)}:0] plic_sources, plic_level_edge;",
            f"  logic [{stringify(target_count - 1)}:0] plic_irq_apb;",
            f'  (* ASYNC_REG = "TRUE" *) logic [{stringify(target_count - 1)}:0] plic_irq_meta, plic_irq_sync;',
        ]
        synchronizers = []

        def render_assignment(entry):
            signal = entry["signal"]
            if entry["source_domain"] != plic_domain:
                sync = f"{signal}_plic_sync"
                meta = f"{signal}_plic_meta"
                declarations.append(
                    f'  (* ASYNC_REG = "TRUE" *) logic {stringify(meta)}, {stringify(sync)};'
                )
                synchronizers.append(
                    chomp(
                        f"""always_ff @(posedge {stringify(clock_resolver(plic_domain))} or negedge {stringify(reset_resolver(plic_domain))}) begin
  if (!{stringify(reset_resolver(plic_domain))}) begin {stringify(meta)} <= 1'b0; {stringify(sync)} <= 1'b0; end
  else begin {stringify(meta)} <= {signal}; {stringify(sync)} <= {stringify(meta)}; end
end
"""
                    )
                )
                signal = sync
            source = entry["sources"][0]
            return f"    plic_sources[{stringify(source - 1)}] = {signal};"

        assignments = [render_assignment(entry) for entry in sources]
        target_irq = "plic_irq_apb"
        if plic_domain != fabric_domain:
            target_irq = "plic_irq_source_q"
            declarations.append(
                f"  logic [{stringify(target_count - 1)}:0] {stringify(target_irq)};"
            )
            synchronizers.append(
                chomp(
                    f"""always_ff @(posedge {stringify(clock_resolver(plic_domain))} or negedge {stringify(reset_resolver(plic_domain))}) begin
  if (!{stringify(reset_resolver(plic_domain))}) plic_irq_source_q <= '0;
  else plic_irq_source_q <= plic_irq_apb;
end
"""
                )
            )
        logic = """always_comb begin
  plic_sources = '0;
  plic_level_edge = '0;
{}
end
{}
always_ff @(posedge {} or negedge {}) begin
  if (!{}) begin
    plic_irq_meta <= '0;
    plic_irq_sync <= '0;
  end else begin
    plic_irq_meta <= {};
    plic_irq_sync <= plic_irq_meta;
  end
end
assign external_irq_o = plic_irq_sync;
""".format(
            stringify("\n".join(map(stringify, assignments))),
            stringify("\n".join(map(stringify, synchronizers))),
            stringify(clock_resolver(fabric_domain)),
            stringify(reset_resolver(fabric_domain)),
            stringify(reset_resolver(fabric_domain)),
            stringify(target_irq),
        )
        return {"declarations": unique(declarations), "logic": logic}
    except KeyError as error:
        return fail_emit(f"interrupt routing is missing {stringify(error.args[0])}")


def clock_signal(domain):
    if domain == "fabric" or domain == "axi" or domain == "memory":
        return "fabric_clk_i"
    if domain == "apb" or domain == "peripheral":
        return "apb_clk_i"
    if domain == "ahb":
        return "ahb_clk_i"
    return fail_emit(f"unsupported IRQ clock domain {domain}")


def reset_signal(domain):
    if domain == "fabric" or domain == "axi" or domain == "memory":
        return "fabric_rst_ni"
    if domain == "apb" or domain == "peripheral":
        return "apb_rst_ni"
    if domain == "ahb":
        return "ahb_rst_ni"
    return fail_emit(f"unsupported IRQ reset domain {domain}")


def fail_emit(message):
    raise Error(message)
