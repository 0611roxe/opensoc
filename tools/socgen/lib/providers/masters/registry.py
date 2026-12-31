import re

import socgen.lib.diagnostics as diagnostics
from socgen.lib.providers.masters.fragment import Fragment
from socgen.lib.support import match_pattern, required, stringify


class Registry:
    def __init__(self):
        self.adapters = {}

    def register(self, name, *, abi, adapter):
        key = self.key(name, abi)
        if key in self.adapters:
            self.fail_adapter(f"duplicate master adapter {key}")
        self.adapters[key] = adapter
        return self

    def emit(self, binding, instance, context):
        try:

            def render_adapter():
                return self.fail_adapter(
                    f"unknown master adapter {stringify(binding.get('adapter'))} ABI {stringify(binding.get('abi'))}"
                )

            adapter = required(
                self.adapters, self.key(binding["adapter"], binding["abi"]), render_adapter
            )
            adapter.validate(instance, context)
            fragment = adapter.emit(instance, context)
            if not isinstance(fragment, Fragment):
                self.fail_adapter("master adapter returned an invalid fragment")
            return fragment.bind(binding=binding, instance=instance)
        except KeyError as error:
            return self.fail_adapter(f"master binding is missing {stringify(error.args[0])}")
        except (TypeError, ValueError) as error:
            return self.fail_adapter(f"master adapter returned an invalid fragment: {error}")

    def keys_(self):
        return sorted(self.adapters)

    def key(self, name, abi):
        if not match_pattern(stringify(name), re.compile("\\A[a-z][a-z0-9_]*\\Z")):
            self.fail_adapter("master adapter name is invalid")
        if not (type(abi) is int and abi > 0):
            self.fail_adapter("master adapter ABI is invalid")
        return f"{name}@{stringify(abi)}"

    def fail_adapter(self, message):
        raise diagnostics.Error(
            message,
            code="SOCGEN-E531",
            context="master provider adapter",
            hint="select a registered core Catalog binding with a compatible AXI endpoint",
        )
