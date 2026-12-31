# 首次接入一个 SoC

[返回首页](../README.md) · [外部输入包](INPUT_PACKAGE.md) · [后续扩展](EXTEND_SOC.md)

| 你现在有什么 | 从哪里开始 | 能验证什么 |
| --- | --- | --- |
| 只有 OpenSoC | [无 IP 拓扑](#无-ip-拓扑) | 生成代码、地址和连接约定、仿真检查 |
| 想验证生成后的真实总线传输 | [互连与复位](../rtl/README.md#验证) | AXI 跨域、管理窗口、数据读写及 APB4 桥 |
| 想学怎么写 YAML 和注册外设 | [第一个外设](../examples/first_ip/README.md) | 在工作区登记类型、追加实例、查看 YAML |
| 有 RTL，缺平台或软件 | 对照[完整输入清单](INPUT_PACKAGE.md#完整工程需要哪些输入)准备外部包 | 先核对协议、端口和依赖 |
| 有完整输入包和平台 | [创建工作区](#创建完整工程工作区) | 复用或创建项目、生成和运行固件 |

## 无 IP 拓扑

在 OpenSoC 根目录执行。需要 Python 3.10+、PyYAML、GNU Make、Verilator 5 和 C++ 编译工具。使用 XSim 的方法见[首页](../README.md)。

```bash
make soc-doctor soc-list-ip
make soc-validate
make soc-generate
make soc-verify
cat build/socgen/generated/topology/generated/address_map.csv
make soc-build
make soc-sim
```

根目录中 `entries=0` 符合预期。[示例 YAML](../soc/configs/topology.yaml) 使用 `topology_only`，没有 IP 清单。查看 `window_a` 和 `window_b`，地址区间左闭右开，窗口大小为 `end - start`。尝试其他地址时，先复制一份配置到 `build/`，用 `SOCGEN_CONFIG` 指向副本。保持区域访问权限、路径、桥接协议和宽度匹配，`software.image_base` 应落在有效窗口内。

修改主设备、目标设备或地址区域时，先核对[编号与访问路径规则](../tools/socgen/README.md#从-yaml-核对互连配置)。生成后检查 `normalized.yaml` 中的端口顺序和 `generated/connectivity.csv` 中的访问路径。

## 验证基础互连

从 OpenSoC 根目录执行。这里使用仓库的[基础配置](../soc/configs/project_base.yaml)、[互连示例](../soc/configs/fabric.yaml)和仿真模型，无需 CPU 或固件。

```bash
make soc-cdc-por
make soc-fabric
cat build/socgen/generated/fabric/generated/connectivity.csv
```

核对 `core` 到 `boot_memory` 的 AXI 跨域路径和 `registers` 的 APB4 桥。具体测试范围见[基础 RTL](../rtl/README.md#验证)。也可以分步执行 `make soc-generate soc-build soc-sim SOCGEN_CONFIG=soc/configs/fabric.yaml`，然后用 `make soc-sim SOCGEN_CONFIG=soc/configs/fabric.yaml` 重跑。

### 读写直连 APB 寄存器

下面让 64 位 AXI 主设备访问 32 位 APB4 寄存器。`base_config` 相对于新 YAML 的目录解析。字典按键合并，列表整体替换，因此 `masters` 需要写出完整条目。`runtime_region` 填写地址区域名。

```bash
mkdir -p build
cat > build/narrow_apb.yaml <<'YAML'
base_config: ../soc/configs/fabric.yaml
name: narrow_apb
fabric: { data_width: 64 }
masters:
  - { index: 0, name: core, protocol: axi4, data_width: 64, id_width: 5,
      clock_domain: management, security: secure }
verification: { runtime_region: registers, runtime_iterations: 4 }
YAML
make soc-generate soc-verify SOCGEN_CONFIG=build/narrow_apb.yaml
make soc-build soc-sim SOCGEN_CONFIG=build/narrow_apb.yaml
```

检查日志中的 `SOCGEN_TYPED_CHAIN_RUNTIME_PASS master=core target=registers` 和 `SOCGEN_FABRIC_PASS`。仿真在三种上电复位顺序下分别读写寄存器。要用 XSim 复测，先执行 `source tools/env/vivado.sh`，再运行 `make soc-build soc-sim SOCGEN_CONFIG=build/narrow_apb.yaml SOCGEN_SIMULATOR=xsim`。

## 验证 AXI ID 位宽适配

下面用框架自带的互连发起 16 轮读写。主端 ID 从 3 位扩宽到互连的 5 位，目标端通过有状态重映射将 5 位压缩到 3 位，并在响应时恢复 ID。测试驱动优先选用 ID 位宽与互连一致的主端，也支持已规划 ID 适配的同数据位宽 AXI4 主端。

```bash
source tools/env/verilator.sh
mkdir -p build
cat > build/id_widths.yaml <<'YAML'
base_config: ../soc/configs/project_base.yaml
name: id_widths
masters:
  - { index: 0, name: core, protocol: axi4, data_width: 32, id_width: 3,
      clock_domain: fabric, security: secure }
targets:
  boot_memory: { id_width: 3 }
verification: { runtime_iterations: 16 }
YAML
make soc-run SOCGEN_CONFIG=build/id_widths.yaml
```

主端和目标端日志应分别列出 `axi_id_adapter_3_to_5` 和 `axi_id_adapter_5_to_3`，随后出现 `SOCGEN_TYPED_CHAIN_RUNTIME_PASS`。该例验证顺序读写，不覆盖多 ID 并发和重映射表饱和。

## 练习注册外设

在 OpenSoC 根目录执行，只需 Bash、Python 3.10+、PyYAML 和 GNU Make。

```bash
bash examples/first_ip/run.sh
```

在这个独立工作区中应看到 `entries=1`、新增的 `regs1` 和 `FIRST_IP_PASS`。按[示例说明](../examples/first_ip/README.md)查看输入文件和修改结果。以上练习都可以独立完成。下面的完整工程流程需要用户提供平台和实现，不能把拓扑 YAML 或外设练习直接当作可启动的工程。

## 创建完整工程工作区

从 OpenSoC 根目录开始，后续命令在同一 Bash 会话执行。将 `SOCGEN_INPUTS` 设为自己的[外部包](INPUT_PACKAGE.md)绝对路径。`soc/` 应直接位于该路径下。仅有 `soc/` 目录只能满足复制工具的入口检查。

工作区也使用 Python 3.10+ 和 PyYAML，依赖清单随工作区复制。运行固件还需 RISC-V 交叉工具链，支持 `riscv-none-elf-` 或 `riscv64-unknown-elf-` 前缀。加载环境前可设置 `SOCGEN_RISCV_TOOLCHAIN_BIN`，或把工具添加到 `PATH`。

```bash
framework=$PWD
source tools/env/verilator.sh
make soc-workspace SOCGEN_INPUTS="${SOCGEN_INPUTS:?请先设置完整输入包的绝对路径}" SOCGEN_WORKSPACE=first &&
  cd build/workspaces/first
make soc-list-ip
ls soc/catalog/cores/ soc/platform_profiles/
```

工作区名称已被占用时请选择新名称，并相应修改 `cd` 路径。创建失败时先修复输入，确认当前目录正确后再继续。`make soc-list-ip` 列出外设和内存类型，CPU provider 来自外部核条目的 `type`。平台名来自平台文件的 `name`，排除通用的 `profile_schema.yaml`。

## 选择或创建项目

**已有项目**可直接使用工作区里 `soc/projects/` 下的 schema 2 YAML。若项目已有分配锁，请按[后续流程](EXTEND_SOC.md)恢复锁并审查变化，再执行生成。

**新建项目**时，如果平台提供 `project_template`，按核条目和平台定义设置 `SOCGEN_CORE` 与 `SOCGEN_PLATFORM`。下例会创建 `my_soc.yaml`，已有同名文件时会停止。

```bash
make soc-init SOCGEN_NAME=my_soc \
  SOCGEN_PLATFORM="${SOCGEN_PLATFORM:?请指定平台名}" SOCGEN_CORE="${SOCGEN_CORE:?请指定核 provider}"
```

如果平台没有初始化配方，请按[项目字段](INPUT_PACKAGE.md#项目字段)手写 YAML 或复制同平台项目。核对启动地址和复位向量、存储器、时钟域、平台要求的角色、固件 ABI 和结束邮箱。

## 生成、校验和仿真

把 `my_soc` 换成所选 YAML 的文件主名。以下命令用于首次分配，假设项目直接位于 `soc/projects/`，名称未与自带配置重名。其他路径先用 `make help SOCGEN_PROJECT=项目路径` 查出实际输出目录和分配锁，详见[目录规则](../tools/socgen/README.md#检查结果)。

```bash
name=my_soc
project="soc/projects/$name.yaml"
lock="build/socgen/locks/$name.yaml"
export SOCGEN_PROJECT="$project"
export SOCGEN_SIMULATOR=verilator
make soc-validate
make soc-generate
make soc-verify
cat "build/socgen/generated/$name/generated/address_map.csv"
make soc-build
make soc-sim
cat "build/socgen/sim/${name}_verilator/result.tsv"
make soc-sim SOCGEN_SEED=42
```

`soc-validate` 检查项目能否解析。`soc-generate` 写地址与 IRQ 分配锁，生成顶层、文件清单和软件描述。`soc-verify` 核对已有输出及输入摘要。`soc-build` 编译固件和仿真模型。`soc-sim` 校验并运行该模型，每次运行都会更新 `result.tsv`。核对 `status` 为 `PASS`，再检查结束邮箱和事务统计。

如果希望一次完成全流程，可直接运行 `make soc-run`，然后用 `make soc-sim SOCGEN_SEED=42` 复测。完整工程的一键流程还会把本次结果归档到 `build/socgen/runs/`。后续单独仿真只更新 `build/socgen/sim/` 下的结果。XSim 复测和独立综合见[命令参考](../tools/socgen/README.md#可选工作流)。切回自带示例前执行 `unset SOCGEN_PROJECT`。

## 保存首次基线

通过验证后，将项目 YAML 和锁保存到可写的外部输入包。已有同名文件时先核对差异。工作区的 `build/` 可能被清理。

```bash
mkdir -p "$SOCGEN_INPUTS/soc/projects" "$SOCGEN_INPUTS/locks"
cp -i "$project" "$SOCGEN_INPUTS/$project"
cp -i "$lock" "$SOCGEN_INPUTS/locks/$name.yaml"
```

这里约定用外部包的 `locks/` 持久化锁，后续创建工作区时[显式恢复](EXTEND_SOC.md)。保留对应的实现和软件版本，便于比较后续地址和中断分配。
