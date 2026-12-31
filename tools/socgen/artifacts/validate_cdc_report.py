"""Match Vivado CDC findings to exact reviewed source and destination pins."""

import re
import sys
from pathlib import Path

import yaml


def require(condition, message):
    if not condition:
        raise ValueError(message)


def expected(policy):
    require(
        isinstance(policy, dict)
        and set(policy) == {"description", "name", "rules", "schema"}
        and policy["schema"] == 1
        and isinstance(policy["name"], str)
        and isinstance(policy["rules"], list),
        "invalid CDC policy schema",
    )
    accepted = set()
    for rule in policy["rules"]:
        require(
            isinstance(rule, dict)
            and not set(rule) - {"id", "severity", "source", "destination", "variables"}
            and all(
                isinstance(rule.get(k), str) and rule[k]
                for k in ("id", "severity", "source", "destination")
            )
            and re.fullmatch(r"CDC-\d+", rule["id"])
            and rule["severity"] in ("Critical", "Warning"),
            "invalid CDC policy rule",
        )
        variables = rule.get("variables", {})
        require(isinstance(variables, dict), "CDC policy variables must be a map")
        rows = [{}]
        for key, values in variables.items():
            require(
                isinstance(key, str) and re.fullmatch("[a-z][a-z0-9_]*", key),
                "invalid CDC policy variable name",
            )
            if isinstance(values, dict):
                first, last = values.get("first"), values.get("last")
                require(
                    set(values) == {"first", "last"}
                    and type(first) is int
                    and type(last) is int
                    and 0 <= first <= last < first + 4096,
                    "invalid CDC policy range",
                )
                values = list(range(first, last + 1))
            require(
                isinstance(values, list)
                and values
                and all(type(v) in (str, int) for v in values)
                and len(set(values)) == len(values),
                "invalid CDC policy values",
            )
            require(len(rows) * len(values) <= 100000, "CDC policy expansion is too large")
            rows = [{**row, key: v} for row in rows for v in values]
        for row in rows:

            def render(field):
                try:
                    return re.sub(
                        r"%\{(\w+)\}|%<(\w+)>([0-9]*[dsx])",
                        lambda m: str(row[m[1]]) if m[1] else ("%" + m[3]) % row[m[2]],
                        rule[field],
                    )
                except (KeyError, ValueError, TypeError) as exc:
                    raise ValueError(f"invalid CDC policy template: {exc}") from exc

            finding = (rule["id"], rule["severity"], render("source"), render("destination"))
            require(finding not in accepted, "duplicate CDC policy tuple")
            accepted.add(finding)
    return accepted


def validate(report, policy):
    required = expected(policy)
    seen = set()
    for line in report.splitlines():
        if not re.match(r"^\s*\d+\s+CDC-\d+\s+(Critical|Warning)\b", line):
            continue
        m = re.fullmatch(r"\s*\d+\s+(CDC-\d+)\s+(Critical|Warning)\s+.*?\s+(\S+)\s+(\S+)\s*", line)
        require(m, f"malformed CDC finding: {line.strip()}")
        finding = m.groups()
        require(finding in required, f"unwaived CDC {finding[1]} finding: {line.strip()}")
        require(finding not in seen, "duplicate CDC waiver tuple: " + " ".join(finding))
        seen.add(finding)
    missing = required - seen
    if missing:
        raise ValueError(f"CDC tuple missing: {' '.join(min(missing))} ({len(missing)} missing)")
    return len(seen)


if __name__ == "__main__":
    try:
        policy = yaml.safe_load(Path(sys.argv[2]).read_text())
        count = validate(Path(sys.argv[1]).read_text(), policy)
        print(f"SOCGEN_CDC_REVIEW_PASS policy={policy['name']} tuples={count} unwaived=0")
    except (OSError, ValueError, yaml.YAMLError) as error:
        sys.exit(f"SOCGEN_CDC_REVIEW_ERROR {error}")
