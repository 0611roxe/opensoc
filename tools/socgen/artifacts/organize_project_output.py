#!/usr/bin/env python3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import csv
import os
import re
import shutil

from socgen.lib.support import file_hash, read_yaml_text, yaml_text

ROOT = Path(__file__).resolve().parents[3]


def category(path, inner=False):
    if path.suffix == ".f":
        return "filelists"
    if inner:
        if path.suffix in (".sv", ".v", ".svh", ".vh"):
            return "rtl"
        if path.suffix in (".c", ".h", ".ld", ".ldh", ".dtsi"):
            return "software"
        return "contracts"
    if path.name in ("project.yaml", "normalized.yaml", "resolved_config.yaml", "resolved_ir.yaml"):
        return "config"
    if path.stem in (
        "lock",
        "allocation_lock",
        "project_resolution",
        "project_manifest",
        "publish_report",
        "source_manifest",
        "manifest",
    ):
        return "audit"
    return "contracts" if path.suffix in (".yaml", ".json", ".md", ".tsv", ".csv") else "audit"


def relocate_filelist(text, source, out):
    result = []
    for raw in text.splitlines(keepends=True):
        value = raw.strip()
        if not value or value.startswith(("#", "//", "+define+", "-d ")):
            result.append(raw)
            continue
        prefix = next((x for x in ("+incdir+", "-i ", "-f ") if value.startswith(x)), "")
        p = Path(os.path.abspath(source / value.removeprefix(prefix).strip()))
        generated = source / "generated"
        if p == generated:
            p = out / "rtl"
        elif p.is_relative_to(generated):
            p = out / category(p, True) / p.relative_to(generated)
        elif p.is_relative_to(source):
            p = out / category(p) / p.relative_to(source)
        result.append(prefix + os.path.relpath(p, out) + "\n")
    return "".join(result)


def transform(file, source, out):
    if file.suffix == ".f":
        return relocate_filelist(file.read_text(), source, out).encode()
    if file.name == "simulation_contract.yaml":
        doc = read_yaml_text(file.read_text())
        design = doc["design"]
        design["simulation_file"] = design["simulation_file"].replace("generated/", "rtl/")
        doc["firmware"]["build_contract"] = doc["firmware"]["build_contract"].replace(
            "generated/", "contracts/"
        )
        design["filelists"] = {k: "filelists/" + v for k, v in design["filelists"].items()}
        return yaml_text(doc).encode()
    if file.name == "resolved_ir.yaml":
        data = file.read_text()
        filelists = read_yaml_text(data)["filelists"]
        data = re.sub(
            r"generated/([^\s#]+)", lambda m: category(Path(m[1]), True) + "/" + m[1], data
        )
        doc = read_yaml_text(data)
        doc["filelists"] = {k: relocate_filelist(v, source, out) for k, v in filelists.items()}
        return yaml_text(doc).encode()
    return file.read_bytes()


def organize(out, project="", source=None):
    out = Path(out).resolve()
    source = Path(source or out / "generated").resolve()
    if (
        ROOT / "build" not in out.parents
        or not source.is_dir()
        or (out / "audit/layout.tsv").exists()
    ):
        sys.exit("invalid or already organized project output")
    for name in ("rtl", "software", "filelists", "config", "contracts", "audit", "simulation"):
        (out / name).mkdir(exist_ok=True, parents=True)
    rows = []
    for file in sorted(source.iterdir()):
        inner = file.name == "generated"
        for path in sorted(file.iterdir()) if inner else [file]:
            if not path.is_file():
                sys.exit(f"unsupported output: {path}")
            kind = category(path, inner)
            dest = out / kind / path.name
            if dest.exists():
                sys.exit(f"layout destination collision: {dest}")
            dest.write_bytes(transform(path, source, out))
            rows.append([source, path.name, kind, dest.relative_to(out), file_hash(dest)])
    if source == out / "generated":
        shutil.rmtree(source)
    for name in ("generate.log", "lock.log", "verify.log", "runner.log", "generated.publish.lock"):
        if (out / name).is_file():
            (out / name).replace(out / "audit" / name)
    with (out / "audit/layout.tsv").open("w") as f:
        w = csv.writer(f, delimiter="\t", lineterminator="\n")
        w.writerow("source source_path category path sha256".split())
        w.writerows(rows)
    (out / "audit/layout_version").write_text("1\n")
    (out / "README.md").write_text(
        RESULTS.replace("PROJECT_PATH", os.path.relpath(project or ROOT, ROOT))
    )
    (out / "simulation/README.md").write_text(SIMULATION)
    print(f"SOCGEN_PROJECT_OUTPUT_ORGANIZED out={out} files={len(rows)}")


RESULTS = """# OpenSoC 工程仿真结果

输入项目为 `PROJECT_PATH`。
运行状态见 `result.tsv`，仿真和固件日志见 [simulation/](simulation/)。

| 目录 | 用途 |
| --- | --- |
| `config/` | 工程配置和解析后的中间表示 |
| `contracts/` | 地址、中断、时钟复位、接口和仿真约定 |
| `rtl/` | 生成的顶层和连接代码 |
| `filelists/` | 仿真与综合源文件表，路径相对于本运行目录 |
| `software/` | 生成的驱动、头文件、链接脚本和设备树 |
| `audit/` | 输入摘要、分配锁、生成记录和文件位置 |

重新编译时还需要工作区里由文件表引用的外部 RTL。
`audit/lock.yaml` 和 `audit/manifest.tsv` 记录生成阶段的路径与摘要。
文件整理后的实际路径见 `audit/layout.tsv`。
"""
SIMULATION = """# OpenSoC 仿真工作目录

先检查 `result.tsv` 和 `run.log`，再按需查看构建过程。

- `firmware/` 保存 ELF、存储镜像、链接映射和固件清单。
- `build_result.tsv`、`BUILD_PASS` 和 `PASS` 记录构建和运行结果。
- 编译日志按仿真器分别生成，Verilator 提供 `lint.log`，XSim 提供 `xvlog.log` 和 `xelab.log`。
- `obj/` 或 `xsim.dir/` 保存可重新构建的编译对象。
"""
if __name__ == "__main__":
    organize(*sys.argv[1:])
