"""Shared input handling for address windows and PLIC sources."""

from dataclasses import dataclass
from typing import NoReturn

from socgen.lib.diagnostics import Error
from socgen.lib.support import stringify


def mode_value(value: object, field: str) -> tuple[str, object | None]:
    """Decode the integer, mode:value and mapping forms without losing zero."""
    if type(value) is int:
        return "fixed", value
    if isinstance(value, dict):
        return stringify(value.get("mode")), value.get(field, value.get("value"))
    mode, _, encoded = stringify(value).partition(":")
    return mode, encoded or None


@dataclass(frozen=True)
class AllocationInputs:
    code: str
    context: str

    def reject(self, message: str, *, hint: str | None = None) -> NoReturn:
        raise Error(message, code=self.code, context=self.context, hint=hint)

    def integer(self, value: object, label: str) -> int:
        if type(value) is int:
            return value
        if isinstance(value, str):
            try:
                return int(value.replace("_", ""), 0)
            except ValueError:
                pass
        self.reject(f"{label} must be an integer")

    def record(self, raw: object, label: str, *required: str) -> dict:
        if not isinstance(raw, dict):
            self.reject(f"{label} must be a map")
        result = {stringify(key): value for key, value in raw.items()}
        for key in required:
            if key not in result:
                self.reject(f"{label} is missing {key}")
        return result

    def entries(self, field: str, entries: list | None, requests: list | None) -> list:
        if entries is not None and requests is not None:
            self.reject(f"specify {field} or requests, not both")
        result = entries if entries is not None else requests
        if result is None:
            self.reject(f"{field} or requests are required")
        if not isinstance(result, list):
            self.reject(f"{field} must be an array")
        return result

    def locks(self, field: str, lock: dict | None, previous_lock: dict | None) -> dict[str, dict]:
        if lock is not None and previous_lock is not None:
            self.reject("specify lock or previous_lock, not both")
        raw = lock if lock is not None else previous_lock
        if raw is None:
            return {}
        label = "address lock" if field == "addresses" else "IRQ lock"
        wrapper = self.record(raw, label)
        entries = wrapper.get(field, {} if "version" in wrapper else wrapper)
        return {
            key: self.record(entry, f"{label} {key}")
            for key, entry in self.record(entries, f"{label} {field}").items()
        }
