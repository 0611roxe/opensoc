"""Select an AXI traffic path and check the limits used by the generated smoke test."""

from dataclasses import dataclass

from socgen.lib.emitters.typed_chain_common import fail_emit, integer


@dataclass(frozen=True)
class Traffic:
    mode: str
    region: str | None
    iterations: int
    window: int
    burst_length: int
    stall: int
    backpressure: int
    aw_w_gap: int
    backpressure_cycles: int

    @classmethod
    def parse(cls, profile: dict, iterations: int) -> "Traffic":
        def count(field: str, default: int = 0) -> int:
            return integer(profile.get(field, default), f"verification.{field}")

        return cls(
            profile.get("runtime_mode", "sequential"),
            profile.get("runtime_region"),
            iterations,
            count("runtime_window", 1),
            count("runtime_burst_length", 1),
            count("runtime_target_stall_cycles"),
            count("runtime_response_backpressure_period"),
            count("runtime_aw_w_gap_cycles"),
            count("runtime_response_backpressure_cycles"),
        )

    @property
    def outstanding(self) -> bool:
        return self.mode in ("outstanding_read", "outstanding_write")

    @property
    def performance(self) -> bool:
        return self.outstanding or self.mode == "write_protocol"

    @property
    def watchdog_ns(self) -> int:
        return max(
            2_000_000, self.iterations * self.burst_length * (self.stall + self.window + 100) * 10
        )

    @property
    def watchdog_cycles(self) -> int:
        estimate = self.iterations * self.burst_length * (self.stall + 64) * 10
        return min(max(10_000_000, estimate), 0xFFFFFFFF)


@dataclass(frozen=True)
class SmokePlan:
    masters: dict[str, dict]
    targets: dict[str, dict]
    master_plans: list[dict]
    target_plans: list[dict]
    fabric: dict
    regions: list[dict]
    island_by_target: dict[str, dict]
    management: dict
    traffic: Traffic

    @property
    def managed(self) -> bool:
        return self.management.get("enabled", False) is True

    @property
    def fabric_reset(self) -> str:
        return "fabric_rst_n" if self.managed else "rst_n"

    def authorized(self, name: str) -> bool:
        return not self.managed or name in self.management["authorized_masters"]

    def master_domain(self, plan: dict) -> tuple[str, str]:
        # Port wiring and the traffic driver must agree even without an ingress CDC.
        if "axi_ingress_cdc" in plan["ingress_adapters"]:
            if self.managed and self.authorized(self.masters[plan["id"]]["name"]):
                return "management_clk", "management_rst_n"
            if self.traffic.performance:
                return "runtime_source_clk", self.fabric_reset
        return "clk", self.fabric_reset

    def target_clock(self, plan: dict) -> str:
        if self.traffic.performance and "axi_target_cdc" in plan["target_adapters"]:
            return "runtime_target_clk"
        return "clk"

    def select_master(self) -> tuple[int, dict]:
        adapted = None
        for index, plan in enumerate(self.master_plans):
            endpoint = self.masters[plan["id"]]
            if not self.authorized(endpoint["name"]) or endpoint["protocol"] != "axi4":
                continue
            if integer(endpoint["data_width"], "runtime master width") != self.fabric["data_width"]:
                continue
            width = integer(endpoint["id_width"], "runtime master ID")
            local = self.fabric["local_id_width"]
            if width == local:
                return index, plan
            if adapted is None and f"axi_id_adapter_{width}_to_{local}" in plan["ingress_adapters"]:
                adapted = index, plan
        if adapted is not None:
            return adapted
        fail_emit("typed runtime requires one native fabric-width AXI master")

    def select_region(self, master: str) -> dict:
        name = self.traffic.region
        for region in self.regions:
            allowed = master in region["access"]
            if name is not None:
                if region["name"] != name:
                    continue
                if not allowed:
                    fail_emit(f"typed runtime master {master} cannot access region {name}")
                return region
            if allowed and self.targets[region["target"]]["protocol"] == "axi4":
                return region
        if name is not None:
            fail_emit(f"typed runtime region {name} is absent")
        fail_emit(f"typed runtime master {master} lacks a target region")

    def boot_index(self) -> int | None:
        if not self.managed or not self.management["boot_regions"]:
            return None
        name = self.management["boot_regions"][0]
        for index, region in enumerate(self.regions):
            if region["name"] == name:
                return index
        fail_emit(f"management boot region {name} is absent from the typed region plan")

    def validate_traffic(self, master: dict, target: dict) -> None:
        traffic = self.traffic
        master_id, target_id = master["id"], target["id"]
        if (
            traffic.mode == "write_protocol"
            and "axi_write_sanitizer" not in master["ingress_adapters"]
        ):
            fail_emit(
                f"write_protocol injects malformed AXI writes and requires master {master_id}.performance.write_sanitizer_enable=true"
            )
        if traffic.performance and self.targets[target_id]["protocol"] != "axi4":
            fail_emit(f"{traffic.mode} runtime requires an AXI target region")
        if not traffic.outstanding:
            return
        if self.managed:
            fail_emit(f"{traffic.mode} runtime is incompatible with management bootstrap")
        direction = "write" if traffic.mode == "outstanding_write" else "read"
        endpoint = self.masters[master_id]
        if traffic.window > endpoint["resolved_performance"][f"max_{direction}_outstanding"]:
            fail_emit(
                f"runtime window {traffic.window} exceeds master {master_id} {direction} capacity"
            )
        if traffic.window > 1 << integer(endpoint["id_width"], "runtime master ID width"):
            fail_emit(f"runtime window {traffic.window} exceeds master {master_id} ID capacity")
        for role, plan in (("master", master), ("target", target)):
            label = f"{role} {plan['id']}"
            if traffic.burst_length > integer(
                plan["capabilities"]["max_burst_length"], f"{label} max burst length"
            ):
                fail_emit(f"runtime burst length {traffic.burst_length} exceeds {label} capability")
        if traffic.burst_length > 1 and any(
            "incr" not in plan["capabilities"]["burst_types"] for plan in (master, target)
        ):
            fail_emit(f"runtime multi-beat INCR burst is unsupported on {master_id}->{target_id}")


def runtime_pattern(fabric_width: int, endpoint: dict) -> int:
    """A narrow register returns the same pattern in each fabric lane."""
    width = integer(endpoint["data_width"], "runtime target data width")
    value = 0x7479706564000001 & ((1 << fabric_width) - 1)
    if endpoint["protocol"] == "axi4" or width >= fabric_width:
        return value
    lane = value & ((1 << width) - 1)
    return sum(lane << offset for offset in range(0, fabric_width, width))
