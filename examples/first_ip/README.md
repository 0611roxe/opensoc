# 给项目增加一个 APB4 外设

从 OpenSoC 根目录执行。需要 Bash、Python 3.10+、PyYAML 和 GNU Make，无需额外 RTL、交叉编译器或仿真器。

```bash
bash examples/first_ip/run.sh
```

[脚本](run.sh)把本目录作为输入包，创建独立工作区。它先用 `make soc-list-ip` 查到一种类型 `scratch_regs`，再用 `add` 在已有 `regs0` 的[项目](soc/projects/demo.yaml)中增加 `regs1`。终端最后打印两个实例和 `FIRST_IP_PASS project=...`，可以打开该路径查看修改后的 YAML。脚本还会核对源码索引、注册信息和三个输入文件是否存在，打印 `FIRST_IP_BINDINGS_PASS`。原始示例保持不变。

注意 `regs0.address` 是指定的地址，`regs1.address` 是 `locked_auto`。这个阶段只检查项目字段并记录分配请求，地址要到完整工程执行 `resolve` 时才会确定。

## 自己执行每一步

如果想换个实例名，从仓库根目录执行下面的命令。再次执行时给 `SOCGEN_WORKSPACE` 换一个未使用的名字，并同步修改 `cd` 的路径。

```bash
make soc-workspace SOCGEN_INPUTS="$PWD/examples/first_ip" SOCGEN_WORKSPACE=manual_ip
cd build/workspaces/manual_ip
make soc-list-ip
PYTHON=$(bash tools/env/python.sh)
"$PYTHON" tools/socgen/socgen.py add --project soc/projects/demo.yaml --type scratch_regs --name regs1
cat soc/projects/demo.yaml
```

## 文件怎么对应

| 示例中的文件 | 换成自己的外设时要改什么 |
| --- | --- |
| [Catalog 规则](soc/catalog/catalog_schema.yaml) | 列出允许的协议、宽度、时钟域、实现名和适配器名。已有平台要合并这些列表，保留其他类型 |
| [类型声明](soc/catalog/peripherals/scratch_regs.yaml) | `type` 必须与文件主名一致。这里声明 32 位 APB4、4 KiB 窗口、无中断，最多 16 个实例 |
| [项目 YAML](soc/projects/demo.yaml) | `peripherals.regs0.type` 选择类型，`island` 选择 `islands.apb_sys`。同类型可复用这一配置 |
| [源码索引](soc/source_bundles.yaml) 和 [RTL 清单](soc/ip/providers/scratch_regs.yaml) | `variants.default.source_bundle` 对应索引里的键。清单中按照编译顺序填写外部源码路径 |
| [适配器注册表](tools/socgen/lib/providers/targets/default_registry.py) 和 [适配器](tools/socgen/lib/providers/targets/scratch_regs.py) | 注册名和 ABI 对应 `adapter_contract`。按实际模块改时钟、复位和 APB 端口。工作区提供 [Registry](../../tools/socgen/lib/providers/targets/registry.py) 和 [Base](../../tools/socgen/lib/providers/targets/base.py) |
| [软件登记表](soc/software_providers.yaml) | `software_adapter` 对应表中的键。使用未占用的正整数 ID，列出自己的驱动和测试源码 |

前三项用于 `make soc-list-ip` 和 `add`。脚本还检查后三项的绑定，编译和运行 RTL 则在完整工程中进行。

## 接到真实工程

本例使用仓库自带的测试模型和软件样例。`demo_platform`、`demo_cpu`、`demo_core` 和 `demo_ram` 是示例名称。`make soc-validate SOCGEN_PROJECT=...`、`make soc-generate SOCGEN_PROJECT=...` 和固件仿真需要[完整输入包](../../docs/INPUT_PACKAGE.md#完整工程需要哪些输入)。

- 已有平台时，在外部工程合并上表的外设条目、索引和注册项。保留平台自己的项目 YAML、基础配置、其他适配器及驱动 ID。
- [APB4 测试目标](../../rtl/platform/providers/ocn_platform_apb4_reg_target.sv)带 `clk_i`、低有效 `rst_ni` 和 `apb` 从接口。接入自己的 RTL 时，把清单中的路径、适配器里的模块名和端口一起替换。
- 本例的 `generic_register` 假定基地址处有可读写的 32 位寄存器。查看[通用驱动头](../../software/socgen/include/socgen_driver.h)和[寄存器测试](../../software/socgen/src/socgen_register.c)。项目中的[启动文件](../../software/tests/simple_soc/minimal_start.S)和[测试程序](../../software/tests/simple_soc/reference.c)只演示路径格式，实际启动时要提供符合目标 ABI 和结束邮箱约定的固件。

合并完成后按[追加实例](../../docs/EXTEND_SOC.md)创建新工作区，检查地址和 IRQ，再运行工程仿真。只想看生成与仿真产物时，可直接运行仓库自带的[无 IP 拓扑](../../docs/FIRST_SOC.md#无-ip-拓扑)。
