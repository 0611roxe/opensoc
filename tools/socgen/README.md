# 生成器命令与输出

在 OpenSoC 根目录运行 `make help` 可以看到命令、当前 YAML 和输出目录。工具测试、拓扑、CDC/POR 和互连示例可直接执行。带处理器和固件的完整工程需要先[创建工作区](../../docs/FIRST_SOC.md#创建完整工程工作区)，再从工作区根目录执行。下文 `soc/projects/my_soc.yaml` 和矩阵路径均为用户输入示例。

## Python 入口

从仓库根目录或工作区执行。使用 [requirements.txt](../../requirements.txt) 安装 PyYAML 后，运行 `python3 tools/socgen/socgen.py --help` 查看工程命令，或用 `python3 tools/socgen/socgen.py generate --help` 查看单个命令。以下示例只生成和校验独立配置。

```bash
python3 tools/socgen/socgen.py --config soc/configs/fabric.yaml --check
python3 tools/socgen/socgen.py --config soc/configs/fabric.yaml --out build/socgen/generated/fabric
python3 tools/socgen/socgen.py --verify build/socgen/generated/fabric
```

`make soc-test` 用 Python 标准库 `unittest` 在 `tools/socgen/tests/` 中发现用例。未选定完整工程时跳过需要外部输入包的发布回滚测试。`make soc-regress` 还会执行硬件仿真。检查两个已生成目录的解析结果、文件清单和接口契约时，执行 `python3 tools/socgen/artifacts/socgen_semantic_compare.py 目录A 目录B --report build/socgen/compare.json`。

## 选择入口

| 命令 | 用途 |
| --- | --- |
| `make soc-doctor` | 查看工具版本、目录条目数和缓存状态。未安装的可选工具可能显示 WARN |
| `make soc-list-ip` | 列出已注册的内存和外设类型、数量限制、协议、默认窗口及中断角色 |
| `make soc-workspace SOCGEN_INPUTS=/path/to/package SOCGEN_WORKSPACE=demo` | 在 `build/workspaces/demo/` [组合源码与输入包](prepare_workspace.py) |
| `make soc-init SOCGEN_NAME=my_soc SOCGEN_PLATFORM=平台名 SOCGEN_CORE=核类型` | 使用工作区的平台模板创建 `soc/projects/my_soc.yaml`。可通过 `SOCGEN_PROJECT` 指定另一个新文件，已有文件不会被覆盖 |
| `make soc-validate` | 解析并检查当前 YAML，不生成 RTL，也不更新分配锁 |
| `make soc-generate` | 生成 RTL、文件清单和软件描述。相同输入可复用，完整工程在生成物校验成功后更新地址与 IRQ 分配锁 |
| `make soc-verify` | 对照当前选择检查已有生成物和输入摘要 |
| `make soc-build` | 从已有生成物编译仿真模型，按工程要求编译固件。此步不启动仿真 |
| `make soc-sim` | 只运行已编译的模型。缺少或不匹配时停止，完整工程支持 `SOCGEN_SEED=42` |
| `make soc-run` | 一键生成、校验、编译和仿真，共用分步目录。完整工程额外保存运行归档 |
| `make soc-synth` | 用 Vivado 独立综合已生成的完整工程，收集 CDC、时序和 DRC 报告 |
| `make soc-clean` | 清理当前选择的生成、仿真及综合输出，保留工作区、地址分配锁和编译缓存 |
| `make soc-fabric` | 运行[双时钟互连](../../soc/configs/fabric.yaml)的三种 POR 顺序和数据检查 |
| `make soc-test`、`make soc-checkers`、`make soc-cdc-por` | 分别检查工具、仿真检查器、[跨域和数字复位](../../rtl/README.md#验证) |
| `make soc-regress` | 执行工具测试、检查器、CDC/POR 和所选输入的一键仿真。默认拓扑还会检查分步复用并运行双时钟互连。设置 `SOCGEN_MATRIX` 后改用矩阵回归 |

## 分步执行

默认输入为 [topology.yaml](../../soc/configs/topology.yaml)，仿真器为 Verilator。改变 `SOCGEN_CONFIG` 可以选择其它独立配置。`SOCGEN_PROJECT` 非空时优先选择完整工程。用同一组变量执行各阶段，尤其是分开调用 Make 时。

```bash
# 在框架根目录执行
unset SOCGEN_PROJECT
make soc-generate
make soc-build
make soc-sim
make soc-sim
```

```bash
# 在已接入平台的完整工作区执行
export SOCGEN_PROJECT=soc/projects/my_soc.yaml
export SOCGEN_SIMULATOR=verilator
make soc-validate
make soc-generate soc-verify
make soc-build
make soc-sim SOCGEN_SEED=1
make soc-sim SOCGEN_SEED=42
```

也可以用 `make soc-run SOCGEN_SEED=1` 完成首轮仿真，然后直接执行 `make soc-sim SOCGEN_SEED=42`。完整工程修改分配前请先[审查差异](../../docs/EXTEND_SOC.md#3-在更新锁之前审查差异)。

## 复用与重新编译

| 改动 | 建议命令 | 复用条件 |
| --- | --- | --- |
| 只改完整工程的运行种子 | `make soc-sim SOCGEN_SEED=42` | 使用同一个已编译模型和固件 |
| 改 YAML、RTL 或固件源码 | `make soc-run` 或 `make soc-generate soc-build soc-sim` | 校验生成输入。完整工程分别检查固件与 RTL 缓存 |
| 切换仿真器 | `make soc-build soc-sim SOCGEN_SIMULATOR=xsim` | 共用生成物，使用各自的编译目录 |
| 跳过模型与固件缓存重新构建 | `make soc-build SOCGEN_COMPILE_CACHE=0` | 使用已有生成物，重新调用构建工具 |

`soc-sim` 遇到输入摘要、工具版本、分配锁或构建记录不匹配时停止。`soc-build` 和 `soc-run` 在模型仍有效时打印 `SOCGEN_BUILD_REUSED`。完整工程的 `build_result.tsv` 记录构建时的 `firmware_cache_status` 和 `compile_cache_status`。直接复用已有目录时这份记录保持原样。模型从运行目录读取固件，单独修改固件源码时可以复用未变化的 RTL 模型。

完整工程的 Make 生成流程先在临时目录校验候选生成物并重放，再替换已有生成物并提交候选分配锁。发布过程报错时恢复原输出。单独使用 Python 的 `lock` 命令会直接写入锁，审查分配请使用 `diff` 或 `resolve`。选定完整工程后，`make soc-test` 会在临时副本中测试首次发布、故障回滚和成功替换，无需运行仿真器。

## 检查结果

下表中的 `<仿真器>` 为 `verilator` 或 `xsim`。自带的 `soc/configs/{topology,fabric,project_base}.yaml` 和直接位于 `soc/projects/` 的普通 `.yaml` 项目使用文件主名作为 `<名称>`。为避免重名，其他路径、扩展名及使用保留名 `topology`、`fabric`、`project_base`、`by-path` 的项目使用 `by-path/<相对文件路径>/<文件主名>`。例如 `soc/projects/a/demo.yaml` 和 `soc/projects/b/demo.yaml` 使用各自的生成物、编译目录和分配锁。用 `make help` 查看实际路径。

| 变量 | 默认路径 | 内容 |
| --- | --- | --- |
| `SOCGEN_OUT` | `build/socgen/generated/<名称>/` | 生成物、`lock.yaml`、`source_manifest.sha256`、`resolved_ir.yaml` |
| `SOCGEN_ALLOCATION_LOCK` | `build/socgen/locks/<名称>.yaml` | 完整工程的地址与 IRQ 分配锁 |
| `SOCGEN_WORK` | `build/socgen/sim/<名称>_<仿真器>/` | `soc-build`、`soc-sim` 和 `soc-run` 共用的编译模型与最近一次仿真结果 |
| `SOCGEN_RUN_OUT` | `build/socgen/runs/<名称>_<仿真器>/` | 完整工程 `soc-run` 保存的 RTL、审计记录、仿真快照与 `result.tsv` |
| `SOCGEN_SYNTH_OUT` | `build/socgen/reports/<名称>/` | Vivado 综合报告和 `run_result.tsv` |

- 生成目录的 `generated/` 子目录中，`address_map.csv`、`connectivity.csv` 和 `interrupt_map.csv` 记录地址、访问路径和中断。完整工程还有 `generated/simulation_contract.yaml`，工程根文件清单包括 `design.f`、`verilator.f`、`vivado.f` 和可选的 `synthesis.f`。
- 分步运行时，`BUILD_PASS` 表示已编译，`PASS` 表示仿真通过。查看 `run.log` 或互连的 `por_*.log`。完整工程另有 `build_result.tsv` 和 `result.tsv`。再次执行会更新日志，比较多个种子时先保存结果。
- 完整工程再次执行 `soc-run` 会替换该次运行归档。后续单独执行 `soc-sim` 只更新 `SOCGEN_WORK`，归档仍反映当时的结果。失败时先查看 `SOCGEN_RUN_OUT/result.tsv` 中的 `stage`，再看 `generate.log`、`runner.log` 和工作目录中的日志。
- `soc-clean` 只处理当前输入和仿真器对应的目录。两种仿真器共用生成物及综合报告，另一种仿真器的编译目录会保留。独立配置只清理 `SOCGEN_OUT` 和 `SOCGEN_WORK`。指定自定义输出时，使用 `build/` 下独立的非符号链接目录。清理前可用同样的变量运行 `make help` 核对路径。

## 可选工作流

在进入工作区之前，可在框架目录加载 [Verilator 环境](../env/verilator.sh)或 [Vivado 环境](../env/vivado.sh)。保持 Vivado 本机配置在环境变量或仓库根目录的 `.local/vivado.sh`。已生成的完整工程可直接切换到 XSim 编译并复测。

```bash
make soc-build SOCGEN_PROJECT=soc/projects/my_soc.yaml SOCGEN_SIMULATOR=xsim
make soc-sim SOCGEN_PROJECT=soc/projects/my_soc.yaml SOCGEN_SIMULATOR=xsim SOCGEN_SEED=42
```

如果外部输入包提供 `soc/kconfig/Kconfig`、`soc/kconfig/defconfigs/project_defconfig`、`soc/project_schema.yaml`、平台模板和[前端](kconfig_socgen.py)使用的配置项，可执行 `make soc-defconfig soc-kconfig-check soc-kconfig-generate`。由 [Kconfiglib](vendor/kconfiglib/README.md) 离线解析配置。多项目回归使用 `make soc-regress SOCGEN_MATRIX=soc/matrices/cases.yaml`。矩阵模式按所选层级 `quick`、`merge` 或 `release` 运行，层级变量为 `SOCGEN_REGRESSION_TIER`。

### Vivado 独立综合

工程需要可综合的设计顶层和时钟定义。加载 Vivado 环境后按目标器件设置 `FPGA_PART`，可以直接复用现有生成目录，无需提前运行仿真。

```bash
make soc-generate SOCGEN_PROJECT=soc/projects/my_soc.yaml
make soc-synth SOCGEN_PROJECT=soc/projects/my_soc.yaml FPGA_PART=xcku5p-ffvb676-2-i
```

默认只收集报告。`SOCGEN_CDC_POLICY` 可以指向工作区内审核过的规则文件，逐项核对跨时钟域告警。独立综合的观测值不能证明布线后时序或实板运行情况。

## 定位错误

| 现象 | 首先检查 |
| --- | --- |
| `No module named yaml` | 在[独立环境](../../README.md#第一次运行)安装 `requirements.txt`，并确认 Make 和直接调用的脚本使用相同的 Python |
| `entries=0` 或找不到平台 | 框架根目录的类型列表预期为空。若在工作区，检查输入包的 Catalog 和平台文件是否齐全 |
| `SOCGEN-E422` | 类型、实现变体、适配器名、ABI 版本和协议是否匹配 |
| `SOCGEN-E424` | 软件和硬件输入、生成输出及分配锁是否一致。先用 `diff --project FILE --lock FILE` 审查 |
| `SOCGEN-E428` | 软件适配器名、唯一 ID 和驱动清单是否匹配 |
| 固件或仿真失败 | 工具链前缀、启动地址、编译顺序、时钟复位、邮箱与监视器计数 |

[命令行](socgen.py)调用[工程解析](lib/project/)、[目录校验](lib/catalog/)、[规划器](lib/planning/)和[生成模板](lib/emitters/)。按问题可分别查看 [IP 清单与集成配置](lib/compiler/manifest_loader.py)、[地址分配锁与差异](lib/project/allocation_lock.py)、[工程发布与回滚](lib/cli/project_publication.py)以及[工作目录检查](runtime/output_paths.py)。仿真入口在 [runtime/](runtime/)，共用测试模块在 [sim/tb/](../../sim/tb/)。
