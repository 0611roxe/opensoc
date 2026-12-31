import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import stringify


class Base:
    def __init__(self, *, type_, protocols):
        self.type_ = type_
        self.protocols = protocols

    def validate(self, instance, context):
        if instance.get("type") != self.type_:
            self.fail_provider(
                f"adapter expected {stringify(self.type_)}, got {stringify(instance.get('type'))}"
            )
        if instance.get("protocol") not in self.protocols:
            self.fail_provider(
                f"{stringify(instance.get('name'))} protocol {stringify(instance.get('protocol'))} is unsupported"
            )
        for field in ["name", "target", "clock_domain", "parameters"]:
            if field not in instance:
                self.fail_provider(
                    f"{stringify(instance.get('name') or self.type_)} is missing {field}"
                )
        if not callable(context.get("target_endpoint")):
            return self.fail_provider("provider context must contain target_endpoint")

    def clock(self, instance, context, role="bus"):
        resolver = context["clock_signal"]
        return resolver(instance.get("clock_bindings", {}).get(role, instance["clock_domain"]))

    def reset(self, instance, context, role="bus"):
        resolver = context["reset_signal"]
        return resolver(instance.get("reset_bindings", {}).get(role, instance["clock_domain"]))

    def endpoint(self, instance, context):
        return context["target_endpoint"](instance["target"])

    def target_bus_endpoint(self, instance, context):
        target = self.endpoint(instance, context)
        result = {
            "name": f"{instance['name']}.bus",
            "direction": "target",
            "protocol": instance["protocol"],
            "signal": self.bus(instance),
            "target": instance["target"],
            "clock_domain": instance.get("clock_bindings", {}).get("bus", instance["clock_domain"]),
            "reset_domain": instance.get("reset_bindings", {}).get("bus", instance["clock_domain"]),
            "required": True,
        }
        if "local_index" in instance:
            result["local_index"] = instance["local_index"]
        for field in ["address_width", "data_width", "id_width", "user_width"]:
            if field in target:
                result[field] = target[field]
        return result

    def bus(self, instance):
        signal = f"provider_{instance['target']}"
        if "local_index" in instance:
            signal = signal + f"[{stringify(instance['local_index'])}]"
        return signal

    def external(self, instance, suffix):
        return f"{instance['name']}_{stringify(suffix)}"

    def fail_provider(self, message):
        raise diagnostics.Error(
            message,
            code="SOCGEN-E530",
            context="provider adapter",
            hint="fix the resolved instance binding or select a compatible adapter",
        )
