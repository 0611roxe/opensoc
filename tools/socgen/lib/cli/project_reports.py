"""Render catalog and resolved project reports without changing the input model."""

import sys
from collections import defaultdict
from typing import NamedTuple, NoReturn

from socgen.lib.diagnostics import Error
from socgen.lib.planning import fabric_budget


def cli_error(message: str, code: str = "SOCGEN-E423") -> NoReturn:
    raise Error(message, code=code, context="project CLI")


def list_ip(entries: dict[str, dict]) -> None:
    print("type\tkind\tinstances\tprotocols\tdefault_size\taliases\tinterrupt_role")
    for name, entry in entries.items():
        limits = entry["instances"]
        address = entry["address"]
        print(
            name,
            entry["kind"],
            f"{limits['min']}..{limits['max']}",
            ",".join(entry["interface"]["protocols"]),
            hex(address["default_size"]),
            "yes" if address["aliases"] else "no",
            entry["interrupts"]["role"],
            sep="\t",
        )
    print(f"SOCGEN_CONFIG_LIST_IP_PASS entries={len(entries)}")


def region_range(region: dict) -> str:
    return f"{region['name']}:{region['start']:#x}-{region['end']:#x}"


def inspect_project(ir: dict, path_query: str | None) -> None:
    if path_query is not None:
        inspect_path(ir, path_query)
        return
    fabric = ir["fabric"]
    print("field\tvalue")
    print(f"config\t{ir['config']}")
    print(f"backend\t{ir['backend']}")
    print(f"fabric\t{fabric['data_width']}bit/id{fabric['local_id_width']}")
    for role in ("master", "target"):
        for node in sorted(ir[role + "s"], key=lambda item: item["index"]):
            endpoint = node["endpoint"]
            print(
                f"{role}[{node['index']}]\t{node['name']}:{endpoint['protocol']}:"
                f"{endpoint['data_width']}bit:{endpoint['clock_domain']}"
            )
    for region in sorted(ir["regions"], key=lambda item: item["start"]):
        print(f"region\t{region_range(region)}:{region['target']}:{','.join(region['access'])}")
    for irq in sorted(
        ir.get("interrupts", []), key=lambda item: (item.get("source", 0), item["name"])
    ):
        print(f"irq\t{irq['name']}:source{irq.get('source', 0)}:{irq.get('owner', 'none')}")
    print(
        f"SOCGEN_CONFIG_INSPECT_PASS config={ir['config']} masters={len(ir['masters'])} "
        f"targets={len(ir['targets'])} regions={len(ir['regions'])}"
    )


def path_endpoint(ir: dict, role: str, name: str) -> dict:
    for node in ir[role + "s"]:
        if node["name"] == name:
            return node
    cli_error(f"unknown path {role} {name}")


def inspect_path(ir: dict, query: str) -> None:
    start, _, end = query.partition(":")
    if not start or not end or ":" in end:
        cli_error("--path must be MASTER:TARGET")
    master = path_endpoint(ir, "master", start)
    target = path_endpoint(ir, "target", end)
    path = next((p for p in ir["paths"] if p["master"] == start and p["target"] == end), None)
    if path is None:
        cli_error(f"path {query} is not reachable", "SOCGEN-E425")
    regions = sorted(
        (
            region
            for region in ir["regions"]
            if region["target"] == end and start in region["access"]
        ),
        key=lambda item: item["start"],
    )
    budget = next(row for row in fabric_budget.build(ir)["targets"] if row["name"] == end)
    cdc = budget["cdc"]
    acls = dict.fromkeys(",".join(region["access"]) for region in regions)
    print("field\tvalue")
    print(f"path\t{query}")
    print("regions", ",".join(map(region_range, regions)), sep="\t")
    print("acl", "|".join(acls), sep="\t")
    for role, node in (("master", master), ("target", target)):
        endpoint = node["endpoint"]
        print(
            f"{role}_endpoint\t{endpoint['protocol']}:{endpoint['data_width']}bit:id{endpoint['id_width']}"
        )
    print("ingress_adapters", "|".join(master["adapter_chain"]), sep="\t")
    print("target_adapters", "|".join(target["adapter_chain"]), sep="\t")
    print(
        f"cdc\t{'yes' if path['cdc'] else 'no'}:depth={cdc['command_fifo_depth'] or 0}:penalty={cdc['estimated_penalty_cycles']}"
    )
    print(f"outstanding\trequested={budget['requested_outstanding']}:limit={budget['path_limit']}")
    print(
        f"latency\testimated_min={budget['estimated_min_latency_cycles']}:budget={budget['latency_budget_cycles'] or 'none'}"
    )
    print(
        f"SOCGEN_CONFIG_INSPECT_PATH_PASS config={ir['config']} path={query} regions={len(regions)}"
    )


class Edge(NamedTuple):
    master: str
    target: str
    region: str
    master_domain: str
    target_domain: str
    cdc: str
    initiator: str
    requirement: str
    irq_sources: str

    def dot(self) -> str:
        return (
            f'  "{self.master}" -> "{self.target}" [label="{self.region} '
            f"{self.master_domain}->{self.target_domain} cdc={self.cdc} initiator={self.initiator} "
            f'{self.requirement} irq={self.irq_sources}"];'
        )


def graph_edges(ir: dict) -> list[Edge]:
    resolution = ir.get("source_contract", {}).get("project_resolution") or {}
    expectations = resolution.get("simulation_contract", {}).get("master_expectations", {})
    masters = {m["name"]: m["endpoint"] for m in ir["masters"]}
    domains = {t["name"]: t["endpoint"]["clock_domain"] for t in ir["targets"]}
    owners = {i["name"]: i["target"] for i in resolution.get("instances", [])}
    sources = defaultdict(list)
    for irq in ir.get("interrupts", []):
        if irq.get("owner") in owners:
            sources[owners[irq["owner"]]].append(irq.get("source", 0))
    irqs = {name: ",".join(map(str, sorted(ids))) for name, ids in sources.items()}
    crossings = {(p["master"], p["target"]) for p in ir["paths"] if p["cdc"]}
    edges = []
    for region in ir["regions"]:
        target = region["target"]
        for master in region["access"]:
            endpoint = masters[master]
            edges.append(
                Edge(
                    master,
                    target,
                    region["name"],
                    endpoint["clock_domain"],
                    domains[target],
                    "yes" if (master, target) in crossings else "no",
                    endpoint["protocol"],
                    "required" if expectations.get(master, {}).get("required") else "optional",
                    irqs.get(target, ""),
                )
            )
    return sorted(edges)


def graph(ir: dict, format_: str) -> None:
    edges = graph_edges(ir)
    if format_ == "dot":
        print("digraph socgen {")
        for edge in edges:
            print(edge.dot())
        print("}")
    else:
        print("\t".join(Edge._fields))
        for edge in edges:
            print("\t".join(edge))
    print(
        f"SOCGEN_CONFIG_GRAPH_PASS config={ir['config']} format={format_} edges={len(edges)}",
        file=sys.stderr,
    )
