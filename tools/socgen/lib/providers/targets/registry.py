import re

import socgen.lib.diagnostics as diagnostics
from socgen.lib.providers.targets.fragment import Fragment
from socgen.lib.support import match_pattern, stringify


class Registry:
    def __init__(self):
        self.adapters = {}

    def register(self, name, *, abi, adapter):
        key = self.normalize_key(name, abi)
        if key in self.adapters:
            self.fail_provider(f"duplicate provider adapter {name} ABI {stringify(abi)}")
        if not (hasattr(adapter, "validate") and hasattr(adapter, "emit")):
            self.fail_provider(f"provider adapter {name} must respond to validate and emit")
        self.adapters[key] = adapter
        return self

    def fetch(self, name, *, abi):

        key = self.normalize_key(name, abi)
        if key not in self.adapters:
            self.fail_provider(f"unknown provider adapter {name} ABI {abi}")
        return self.adapters[key]

    def emit(self, binding, instance, context):
        try:
            adapter = self.fetch(binding["adapter"], abi=binding["abi"])
            adapter.validate(instance, context)
            fragment = adapter.emit(instance, context)
            if not isinstance(fragment, Fragment):
                self.fail_provider(
                    f"provider adapter {stringify(binding.get('adapter'))} returned an invalid fragment"
                )
            return fragment.bind(binding=binding, instance=instance)
        except KeyError as error:
            return self.fail_provider(f"provider binding is missing {stringify(error.args[0])}")
        except (TypeError, ValueError) as error:
            return self.fail_provider(
                f"provider adapter {stringify(binding.get('adapter'))} returned an invalid fragment: {error}"
            )

    def keys_(self):
        return sorted(self.adapters)

    def normalize_key(self, name, abi):
        if not (isinstance(name, str) and match_pattern(name, re.compile("\\A[a-z][a-z0-9_]*\\Z"))):
            self.fail_provider("provider adapter name must be a lowercase identifier")
        if not (type(abi) is int and abi > 0):
            self.fail_provider("provider adapter ABI must be a positive integer")
        return f"{name}@{stringify(abi)}"

    def fail_provider(self, message):
        raise diagnostics.Error(
            message,
            code="SOCGEN-E422",
            context="provider adapter registry",
            hint="select a registered Catalog binding ABI and a compatible provider variant",
        )
