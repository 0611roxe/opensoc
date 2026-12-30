# 生成器命令与输出

工具测试、拓扑、CDC/POR 和互连示例可从 OpenSoC 根目录执行。完整工程命令在工作区根目录执行。下文 `soc/projects/my_soc.yaml` 和矩阵文件均为用户输入路径示例，需替换为实际文件名。

## 选择入口

| 目标 | 命令或变量 | 输出与含义 |
| --- | --- | --- |
| 检查工具和目录 | `ruby tools/socgen/socgen.rb doctor` | 工具版本、目录条目数和缓存状态。未安装的可选工具可能显示 WARN |
| 查看已注册的内存和外设 | `ruby tools/socgen/socgen.rb list-ip` | 类型、数量限制、协议、默认窗口和中断角色 |
| 无 IP 拓扑 | `make soc-generate` | 默认读取 [topology.yaml](../../soc/configs/topology.yaml)。可用 `SOCGEN_CONFIG` 选择其它配置 |
| 运行双时钟互连 | `make soc-fabric` | 使用[自带配置](../../soc/configs/fabric.yaml)进行三种 POR 顺序的事务检查 |
| 测试 CDC 与数字复位 | `make soc-cdc-por` | [AXI、APB4 和复位测试](../../rtl/README.md#验证) |
| 创建工作区 | `make soc-workspace SOCGEN_INPUTS=/path/to/package SOCGEN_WORKSPACE=demo` | [复制脚本](prepare_workspace.py)在 `build/workspaces/demo/` 组合源码 |
| 生成完整工程 | `make soc-generate SOCGEN_PROJECT=soc/projects/my_soc.yaml` | 更新分配锁并生成工程，必须在已接入平台的工作区执行 |
| 检查现有产物 | `make soc-verify` | 传入与生成阶段相同的配置或工程变量，以及自定义的 `SOCGEN_OUT` |
| 运行仿真 | `make soc-run` | 默认执行拓扑检查。选择 `typed_fabric` 配置时运行互连测试。指定 `SOCGEN_PROJECT` 时运行固件启动流程 |
| 回归 | `make soc-regress` | 默认执行工具测试、记分板和结束条件检查、CDC/POR 专项测试及所选配置的仿真 |
| 单独的检查 | `make soc-test`、`make soc-checkers` | 分别测试工具和仿真检查器，不需要处理器或外设 |

`SOCGEN_PROJECT` 设为非空时优先走完整工程流程。切回拓扑前请取消 shell 中导出的同名变量。拓扑和工程的默认生成目录均为 `build/socgen/generated/<文件主名>/`。如重用同名工程时输入已变，选择新的工作区或 `SOCGEN_OUT`，避免混淆旧报告。

## 检查结果

- `resolved_ir.yaml` 是解析后的结构。`lock.yaml` 和 `source_manifest.sha256` 记录产物与输入。工程的地址、IRQ 分配锁另存于 `build/socgen/locks/<文件主名>.yaml`。
- 在输出的 `generated/` 子目录查看 `address_map.csv`、`connectivity.csv` 和 `interrupt_map.csv`，分别展示地址、访问路径和中断。核对同目录 `soc_provider_manifest.json` 中的实例和实现。
- 完整工程生成 `design.f`、`verilator.f`、`vivado.f` 和 `generated/simulation_contract.yaml`。如果所有选定实现均支持综合，还可生成 `synthesis.f`。
- 拓扑仿真和检查器在终端打印特定运行目录。固件运行目录为 `build/socgen/runs/<文件主名>_<仿真器>/`。检查 `result.tsv`，失败时先看 `stage` 对应的日志，再查 `simulation/`。再次运行会清理该运行目录，可用 `SOCGEN_RUN_OUT` 另选 `build/` 下的目录。

## 可选工作流

在进入工作区之前，可在框架目录加载 [Verilator 环境](../env/verilator.sh)或 [Vivado 环境](../env/vivado.sh)。保持 Vivado 本机配置在环境变量或仓库根目录的 `.local/vivado.sh`。仿真器可独立选择。

```bash
make soc-run SOCGEN_PROJECT=soc/projects/my_soc.yaml SOCGEN_SIMULATOR=verilator
make soc-run SOCGEN_PROJECT=soc/projects/my_soc.yaml SOCGEN_SIMULATOR=xsim
```

如果外部输入包提供 `soc/kconfig/Kconfig`、`soc/kconfig/defconfigs/project_defconfig`、`soc/project_schema.yaml`、平台模板和[前端](kconfig_socgen.py)使用的配置项，可执行 `make soc-defconfig soc-kconfig-check soc-kconfig-generate`。由 [Kconfiglib](vendor/kconfiglib/README.md) 离线解析配置。多项目回归使用 `make soc-regress SOCGEN_MATRIX=soc/matrices/cases.yaml`。矩阵模式按所选层级 `quick`、`merge` 或 `release` 运行，层级变量为 `SOCGEN_REGRESSION_TIER`。

### Vivado 独立综合

指定器件环境变量 `FPGA_PART`，并确保工程提供可综合实现。使用生成目录收集黑盒、跨时钟域、时序和 DRC 报告。

```bash
make soc-generate SOCGEN_PROJECT=soc/projects/my_soc.yaml
bash tools/socgen/runtime/run_generated_project_cdc_vivado.sh \
  build/socgen/generated/my_soc build/socgen/reports/my_soc
```

默认只收集报告。`SOCGEN_CDC_POLICY` 可以指向工作区内审核过的规则文件，逐项核对跨时钟域告警。独立综合的观测值不能证明布线后时序或实板运行情况。

## 定位错误

| 现象 | 首先检查 |
| --- | --- |
| `entries=0` 或找不到平台 | 根目录预期为空。若在组合后的工作区，检查输入包的 Catalog 和平台文件是否齐全 |
| `SOCGEN-E422` | 类型、实现变体、适配器名、ABI 版本和协议是否匹配 |
| `SOCGEN-E424` | 生成输出、源文件摘要和分配锁是否一致。先用 `diff --project FILE --lock FILE` 审查 |
| `SOCGEN-E428` | 软件适配器名、唯一 ID 和驱动清单是否匹配 |
| 固件或仿真失败 | 工具链前缀、启动地址、编译顺序、时钟复位、邮箱与监视器计数 |

[命令行](socgen.rb)调用 [工程解析](lib/project/)、[目录校验](lib/catalog/)、[规划器](lib/planning/)和[生成模板](lib/emitters/)。仿真入口在 [runtime/](runtime/)，共用测试模块在 [sim/tb/](../../sim/tb/)。
