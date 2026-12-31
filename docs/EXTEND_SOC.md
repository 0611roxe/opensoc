# 在已有工程中接入 IP

[首次接入](FIRST_SOC.md) · [输入包接口](INPUT_PACKAGE.md) · [验证命令](../tools/socgen/README.md)

手上只有 OpenSoC 时，先运行[外设示例](../examples/first_ip/README.md)。下面的完整流程假设你已经有能通过仿真的外部工程。

| 场景 | 需要改动的位置 |
| --- | --- |
| 同类 IP 再增加一个实例 | 项目 YAML 的 `peripherals`。复用已有类型、驱动和绑定 |
| 新外设或不同的 RTL 实现 | 先在外部输入包中[注册新类型或变体](INPUT_PACKAGE.md#注册新类型或变体)，再创建工作区 |
| 更换 CPU | 核条目、实现清单、启动参数和软件 ABI，详见[核接入](INPUT_PACKAGE.md#核接入) |
| 只修改地址、IRQ 或参数 | 保留实例名，修改项目 YAML，复查分配差异及软件可见地址 |

## 1. 从原项目和原锁开始

以下示例接续[首次接入](FIRST_SOC.md#保存首次基线)。假设外部包已保存 `soc/projects/my_soc.yaml` 和 `locks/my_soc.yaml`，本机已配置交叉工具链。每次迭代使用一个新工作区，避免新旧结果混合。从 OpenSoC 根目录开始，设置外部包的绝对路径 `SOCGEN_INPUTS`。将 `my_soc` 换成已有项目的文件主名。

```bash
source tools/env/verilator.sh
name=my_soc
project="soc/projects/$name.yaml"
lock="build/socgen/locks/$name.yaml"
make soc-workspace SOCGEN_INPUTS="${SOCGEN_INPUTS:?请设置完整输入包路径}" SOCGEN_WORKSPACE=next &&
  cd build/workspaces/next
mkdir -p build/socgen/locks
cp "$SOCGEN_INPUTS/locks/$name.yaml" "$lock"
make soc-list-ip
```

如果缺失原锁，先找回对应版本。没有锁时，`locked_auto` 会按新分配处理。直接使用 Python 命令时须显式传入 `--lock`，否则它默认寻找项目旁的 `my_soc.lock.yaml`。Make 默认使用上面的 `build/socgen/locks/my_soc.yaml`。

## 2. 增加一个已注册的实例

本例使用[外设示例](../examples/first_ip/README.md)中的 `scratch_regs`，项目有 APB4 岛 `apb_sys` 和主端口 `core`。先确认 `make soc-list-ip` 输出中已有该类型。若没有，请返回外部包[合并注册项](INPUT_PACKAGE.md#注册新类型或变体)后重新创建工作区，或改用自己的类型和岛名。核对协议、实例上限和默认窗口。两种写法任选一种。

**使用 CLI**

```bash
PYTHON=$(bash tools/env/python.sh)
"$PYTHON" tools/socgen/socgen.py add --project "$project" --type scratch_regs --name regs1
```

**手写 YAML**，将下面的 `regs1` 合并到原有 `peripherals` 中，保留其它实例。

```yaml
peripherals:
  regs1:
    type: scratch_regs
    enabled: true
    island: apb_sys
    protocol: apb4
    address: locked_auto
    size: 4096
    irq: none
    access: [core]
```

`add` 采用类型的默认协议和大小，选择首个协议匹配的 APB 岛，默认让 `core` 访问。多岛、多主端口或需要中断时，检查 YAML 的 `island`、`access`、`irq` 和 `parameters`。设备有 IRQ 输出时按目录合同选择 `auto` 或 `fixed:编号`，确认控制器容量与中断连线。

### 地址和中断如何分配

| 项目 YAML 字段 | 分配规则 |
| --- | --- |
| `address: fixed:0x10000` | 必须满足池范围、对齐和无重叠要求。若池从零开始，基址 `0` 也有效 |
| `address: locked_auto` | 首次按顺序寻找可容纳窗口的最低对齐地址。后续复用同名锁，池、大小或已记录的对齐要求改变时会报错 |
| `address: preferred:0x10000` | 在保留范围、固定窗口和锁定窗口之后尝试指定地址。若已占用，自动寻找空位。越界或未对齐仍会报错 |
| `address: auto` | 每次依据当前空位重新分配。新增设备可能改变旧设备的地址 |
| `irq: auto` | 先复用锁中的中断源编号，再从 `1` 起选择最小空闲编号。PLIC 的 `0` 为保留值 |
| `irq: fixed:3` | 固定到指定编号，来源冲突或超出控制器容量时会报错 |

移除或改名后，旧锁中的地址和中断号仍占用资源。主端口、目标、区域和岛内设备的索引会保留已有项的相对顺序并压紧空位。审查差异时同时核对软件可见地址、IRQ 和索引。使用多核配置时，平台可以按 CPU 的 `hart_count` 检查计时器核数及中断控制器的目标容量。

## 3. 在更新锁之前审查差异

```bash
make soc-validate SOCGEN_PROJECT="$project" SOCGEN_ALLOCATION_LOCK="$lock"
PYTHON=$(bash tools/env/python.sh)
"$PYTHON" tools/socgen/socgen.py diff --project "$project" --lock "$lock"
"$PYTHON" tools/socgen/socgen.py resolve --project "$project" --lock "$lock" --out build/review
cat build/review/allocation_diff.yaml
diff -u "$lock" build/review/allocation_lock.candidate.yaml || test "$?" -eq 1
```

`diff` 显示变化类别。检查候选锁中既有地址、IRQ、局部槽位、接口 ABI 和必选角色是否有意变化。重命名实例可能改变锁的匹配关系，删除实例后旧地址仍可能由锁保留。若结果不符，先修改配置。

**`make soc-generate` 和 `make soc-run` 都会在生成物校验通过后更新分配锁。** 生成阶段报错会保留原分配锁和原生成目录。后续编译或仿真失败不会撤回已经发布的生成结果。外部基线应在验证通过后再更新。

## 4. 生成和验证

```bash
make soc-generate SOCGEN_PROJECT="$project"
make soc-verify SOCGEN_PROJECT="$project"
generated="build/socgen/generated/$name/generated"
grep -w regs1 "$generated/address_map.csv"
cat "$generated/interrupt_map.csv"
make soc-build SOCGEN_PROJECT="$project" SOCGEN_SIMULATOR=verilator
make soc-sim SOCGEN_PROJECT="$project" SOCGEN_SIMULATOR=verilator
cat "build/socgen/sim/${name}_verilator/result.tsv"
```

如果仍保留首个工作区，可对比 `first` 与 `next` 下同名的 `address_map.csv`、`interrupt_map.csv` 和 `socgen_devices.c`。新增一个 APB 岛内的窗口时，目标端口数量可以保持不变。

使用 `baremetal_selftest` 时可查看 `generated/socgen_test_registry.c` 中是否有 `regs1.register_rw`。除了检查启动结果，还要为新 IP 编写可观察的测试，例如寄存器写入与读回、复位值、无效访问以及中断触发和清除。已有固件可能完全没有访问新增窗口。需要第二种仿真器时，加载 Vivado 环境并用 `SOCGEN_SIMULATOR=xsim` 重跑。检查失败时保留该工作区，避免用同名运行覆盖日志。

## 5. 更新外部基线

在外部工程的版本管理中先保留原基线，核对 YAML 和锁的差异。通过所需验证后再把两份文件同步回输入包。

```bash
diff -u "$SOCGEN_INPUTS/$project" "$project" || test "$?" -eq 1
diff -u "$SOCGEN_INPUTS/locks/$name.yaml" "$lock" || test "$?" -eq 1
```

```bash
cp -i "$project" "$SOCGEN_INPUTS/$project"
cp -i "$lock" "$SOCGEN_INPUTS/locks/$name.yaml"
```

将新增 RTL、清单、适配器、驱动、测试和配置提交到外部工程。框架仓库只接收通用生成和验证逻辑的修改。
