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

### 互连流量测试

在 `typed_fabric` 配置中，`verification.runtime_region` 选择测试的地址区域。默认的 `sequential` 模式支持[直连 APB 寄存器读写](../../docs/FIRST_SOC.md#读写直连-apb-寄存器)。`outstanding_read` 和 `outstanding_write` 使用 AXI 目标，`runtime_window` 不能超过主设备对应的读写并发上限。这两种模式与管理窗口启动流程互斥。

`write_protocol` 会故意发出错误的 `WLAST` 来检查写事务。请在测试主设备的 `performance` 中设置 `write_sanitizer_enable: true`，并保持 `max_write_outstanding: 1`。主设备直连时，测试驱动与互连共用时钟。只有入口路径包含 `axi_ingress_cdc` 时才能使用独立的驱动时钟。

## 复用与重新编译

| 改动 | 建议命令 | 复用条件 |
| --- | --- | --- |
| 只改完整工程的运行种子 | `make soc-sim SOCGEN_SEED=42` | 使用同一个已编译模型和固件 |
| 改 YAML、RTL 或固件源码 | `make soc-run` 或 `make soc-generate soc-build soc-sim` | 校验生成输入。完整工程分别检查固件与 RTL 缓存 |
| 切换仿真器 | `make soc-build soc-sim SOCGEN_SIMULATOR=xsim` | 共用生成物，使用各自的编译目录 |
| 跳过模型与固件缓存重新构建 | `make soc-build SOCGEN_COMPILE_CACHE=0` | 使用已有生成物，重新调用构建工具 |

`soc-sim` 遇到输入摘要、工具版本、分配锁或构建记录不匹配时停止。`soc-build` 和 `soc-run` 在模型仍有效时打印 `SOCGEN_BUILD_REUSED`。完整工程的 `build_result.tsv` 记录构建时的 `firmware_cache_status` 和 `compile_cache_status`。直接复用已有目录时这份记录保持原样。模型从运行目录读取固件，单独修改固件源码时可以复用未变化的 RTL 模型。

独立配置在所有生成模块成功返回后才写入文件。如果规划或模板报错，修正 YAML 后可以用相同的输出目录重试。写盘中断时，请先检查目录内容。若缺少 `lock.yaml` 且目录非空，改用新的 `SOCGEN_OUT=build/...`，保留原目录供排查。

完整工程的 Make 生成流程先在临时目录校验候选生成物并重放，再替换已有生成物并提交候选分配锁。发布过程报错时恢复原输出。单独使用 Python 的 `lock` 命令会直接写入锁，审查分配请使用 `diff` 或 `resolve`。选定完整工程后，`make soc-test` 会在临时副本中测试首次发布、故障回滚和成功替换，无需运行仿真器。

完整工程的固件输入包括启动文件、源码、显式头文件和本地递归引用。依赖扫描器支持字面量 `#include`、汇编 `.include` 和二进制 `.incbin`，并跳过注释。带引号的本地引用应在工程目录内。扫描器不执行条件预处理，条件分支中出现的本地引用也需要能解析。修改这些文件后重新运行 `make soc-generate` 和 `make soc-build`。

## 从 YAML 核对互连配置

1. `base_config` 相对于声明它的 YAML 文件解析，继承链中的基础文件应位于仓库或工作区内。子配置逐层合并字典，列表整体替换。可在 `normalized.yaml` 中查看合并和校验后的配置。
2. `masters`、`targets`、`regions` 分别编号。每组可以全部省略 `index`，此时按名称忽略大小写排序。需要固定端口号时，给同一组的所有条目指定从 0 开始、连续且不重复的编号。地址范围为左闭右开，调整地址不会改变显式编号。
3. `path_planning: explicit` 要求 `paths` 为每个允许访问的主设备和地址区域组合提供一条路径。主从时钟域不同，或任一端设置 `cdc: true` 时，路径中必须有标记为 `cdc: true` 的桥。可参考[拓扑示例](../../soc/configs/topology.yaml)。
4. `path_planning: capability` 使用 `adapter_catalog` 选择适配器。省略 `fabric.adapter_profile` 时采用目录的 `default_profile`。查看 `generated/connectivity.csv` 中的连接路径，再查 `generated/fabric_plan.yaml` 中各端口的 `planning_cost.profile` 和适配器链。后者还包含性能配置插入的寄存器和队列。可参考[基础互连配置](../../soc/configs/project_base.yaml)。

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

YAML 解析错误会在首行显示 `文件路径:行号:列号`，行号和列号从 1 开始。配置使用 `base_config` 时，报错位置可能指向被继承的文件。

| 现象 | 首先检查 |
| --- | --- |
| `No module named yaml` | 在[独立环境](../../README.md#第一次运行)安装 `requirements.txt`，并确认 Make 和直接调用的脚本使用相同的 Python |
| `entries=0` 或找不到平台 | 框架根目录的类型列表预期为空。若在工作区，检查输入包的 Catalog 和平台文件是否齐全 |
| `SOCGEN-E101`、`SOCGEN-E423` | 按提示检查配置或工程输入的缩进、括号和字段。YAML 不支持别名与自定义对象 |
| `SOCGEN-E410` | 检查报错位置的条目是否为字典，核对同组编号、适配器目录与端口能力 |
| `SOCGEN-E422` | 类型、实现变体、适配器名、ABI 版本和协议是否匹配 |
| `SOCGEN-E424` | 软件和硬件输入、生成输出及分配锁是否一致。先用 `diff --project FILE --lock FILE` 审查 |
| `SOCGEN-E428` | 软件适配器名、唯一 ID 和驱动清单是否匹配 |
| 固件或仿真失败 | 工具链前缀、启动地址、编译顺序、时钟复位、邮箱与监视器计数 |

## 按功能定位代码

[命令行入口](socgen.py)把工程命令交给[工程 CLI](lib/cli/project.py)，把独立配置和底层生成参数交给[编译器入口](lib/compiler/generator_application.py)。两种入口共用同一套编译阶段和输出校验规则。

| 要查看或修改的功能 | 代码入口 |
| --- | --- |
| 编辑项目、检查路径与连接图 | [CLI](lib/cli/project.py)、[目录和互连报告](lib/cli/project_reports.py) |
| 解析工程、检查平台和实例约束 | [工程解析](lib/project/project_resolver.py)、[输入模型](lib/project/project_model.py)、[合同校验](lib/project/project_contracts.py) |
| 分配地址和 IRQ、审查锁差异 | [工程请求与稳定编号](lib/project/project_allocation.py)、[地址](lib/project/address_allocator.py)、[中断](lib/project/interrupt_allocator.py)、[分配锁](lib/project/allocation_lock.py) |
| 连接主端口、目标、APB 岛和实例 | [互连布局与中断路由](lib/project/project_layout.py)、[实现选择与时钟复位绑定](lib/project/project_providers.py) |
| 读取配置、处理继承、校验输入 | [编译阶段](lib/compiler/compiler.py)、[配置加载](lib/compiler/config_loader.py)、[参数与总线位宽](lib/compiler/config_values.py) |
| 查找 IP 源码与适配器 | [类型目录](lib/catalog/)、[清单入口](lib/compiler/manifest_loader.py)、[文件清单](lib/compiler/manifest_sources.py)、[主设备](lib/compiler/master_manifest.py)、[目标设备](lib/compiler/target_manifest.py) |
| 检查集成配置、解析源码根目录 | [集成声明](lib/compiler/profile_manifest.py)、[集成配置解析](lib/compiler/integration_profiles.py) |
| 核对生成前的拓扑 | [输入解析](lib/compiler/input_resolution.py)、[端口和时钟域](lib/compiler/endpoint_resolution.py)、[地址窗口和中断](lib/compiler/address_map.py)、[总线路径](lib/compiler/fabric_paths.py) |
| 检查端口编号和规划结果 | [资源编号](lib/project/resource_allocator.py)、[适配器选择](lib/planning/capability_planner.py)、[拓扑计划](lib/planning/topology_planner.py)、[中间表示构建](lib/compiler/soc_ir.py)、[中间表示校验](lib/compiler/resolved_ir.py) |
| 修改仿真参数、主从设备绑定 | [运行参数](lib/contracts/verification_settings.py)、[公共字段](lib/providers/fragment.py)、[主设备](lib/providers/masters/fragment.py)、[目标设备](lib/providers/targets/fragment.py) |
| 生成互连与流量测试 | [顶层](lib/emitters/typed_chain_emitter.py)、[端口适配](lib/emitters/typed_chain_endpoints.py)、[流量路径选择](lib/emitters/typed_chain_runtime.py)、[测试平台](lib/emitters/typed_chain_smoke.py) |
| 生成 SoC 顶层与复位逻辑 | [顶层连接](lib/emitters/project_top_emitter.py)、[复位同步与 CPU 中断跨域](lib/emitters/project_clocks.py)、[时钟域顺序](lib/contracts/clock_domains.py) |
| 生成固件和驱动 | [软件入口](lib/emitters/software_emitter.py)、[设备与自测表](lib/emitters/software_devices.py)、[运行时配置驱动](lib/emitters/configuration_driver.py)、[软件依赖](lib/artifacts/software_dependencies.py) |
| 调整工程仿真 | [固件测试平台](lib/emitters/project_simulation_emitter.py)、[活动与主端口检查](lib/emitters/simulation_observers.py)、[外部 AXI 驱动](lib/emitters/external_axi_simulation.py)、[时钟、端口与存储器绑定](lib/emitters/simulation_bindings.py) |
| 调整 RTL、软件或报告 | [规划器](lib/planning/)、[结构生成](lib/compiler/structural_emission_service.py)、[软件和报告生成](lib/compiler/artifact_emission_service.py)、[模板](lib/emitters/) |
| 检查生成物、回放与发布失败 | [生成清单](lib/compiler/generation_manifest.py)、[输出摘要与回放](lib/compiler/generation_metadata.py)、[工程发布与回滚](lib/cli/project_publication.py) |
| 检查编译和仿真 | [工作目录检查](runtime/output_paths.py)、[运行脚本](runtime/)、[共用测试模块](../../sim/tb/) |

新增生成物时，让生成模块返回文件名和内容，用 `OutputFiles.add()` 登记相对路径和内容。各模块完成后，`OutputFiles.publish()` 将文件统一写入输出目录。生成器根据本次实际写出的文件计算 `lock.yaml` 中的 `outputs`，同一相对路径只能写入一次。已有目录中的其他文件不会自动加入校验范围。如果产物需要在 `manifest.tsv` 中标注用途，还需在[清单生成模块](lib/compiler/generation_manifest.py)中登记对应的角色。修改后执行 `make soc-test`，再对受影响的配置运行 `make soc-regress`。
