# OpenSoC

OpenSoC 用 YAML 描述总线端口、时钟域、地址窗口和访问权限，生成 SystemVerilog 互连、顶层连线、软件地址表与仿真文件。支持 Verilator 和 Vivado/XSim。

仓库自带 [AXI4 互连、AHB-Lite 和 APB3/4 桥、CDC 与数字复位逻辑](rtl/README.md)，以及运行示例所需的测试模型。CPU、实际存储器、业务外设、平台策略、板级实现和应用固件由[外部输入包](docs/INPUT_PACKAGE.md)提供。

## 第一次运行

从仓库根目录开始。以下三个示例互相独立，都可以在没有外部输入包的环境运行。

| 想看什么 | 命令 | 结果 |
| --- | --- | --- |
| [如何描述和追加一个 APB4 外设](examples/first_ip/README.md) | `bash examples/first_ip/run.sh` | 在工作区的项目 YAML 中增加 `regs1`，打印新文件路径 |
| [生成并运行双时钟互连](soc/configs/fabric.yaml) | `make soc-fabric` | 三种复位释放顺序，每种 1000 次数据访问，最后打印 `SOCGEN_FABRIC_PASS` |
| [只规划端口和窗口](soc/configs/topology.yaml) | `make soc-run` | 输出 `SOCGEN_TOPOLOGY_PASS`，地址表位于 `build/socgen/generated/topology/generated/address_map.csv` |

生成器需要 **Python 3.10 或更高版本、PyYAML、Bash 和 GNU Make**。默认仿真另需 Verilator 5、GCC 和 G++。如果系统已经提供 PyYAML，可直接执行 `make soc-doctor`。也可以在仓库根目录建立独立环境。

```bash
python3 -m venv .local/venv
source .local/venv/bin/activate
python3 -m pip install -r requirements.txt
make soc-doctor
make soc-test
```

Make 从 `PATH` 选择满足版本要求且能导入 PyYAML 的 `python3`。指定解释器时，设置 `export PYTHON=/path/to/venv/bin/python3`。直接调用生成器时，也可以通过仓库脚本自动选择解释器。

```bash
PYTHON=$(bash tools/env/python.sh)
"$PYTHON" tools/socgen/socgen.py --help
```

## 分开生成、编译和仿真

以下命令默认选择 `topology.yaml`。只需要 RTL 和文件清单时，执行到 `soc-verify` 即可。

```bash
make help           # 查看命令、当前输入和输出目录
make soc-doctor     # 检查工具
make soc-list-ip    # 查看输入包注册的类型
make soc-validate   # 检查 YAML
make soc-generate   # 生成
make soc-verify     # 检查已有生成物
make soc-build      # 编译仿真模型
make soc-sim        # 只运行已有模型，可重复执行
```

也可直接运行 `make soc-run`，然后重复使用 `make soc-sim`。这两种方式共用生成物和编译目录。`soc-sim` 只运行已通过校验的模型。更改输入后，再次运行 `make soc-run` 会检查变化并复用仍有效的产物。`make soc-clean` 清理当前选择的输出，保留工作区、分配锁及编译缓存。

完整工程请先[创建工作区](docs/FIRST_SOC.md#创建完整工程工作区)。进入工作区后，将下例中的项目路径替换为自己的文件。

```bash
export SOCGEN_PROJECT=soc/projects/my_soc.yaml
make soc-run SOCGEN_SEED=1
make soc-sim SOCGEN_SEED=42
unset SOCGEN_PROJECT
```

根目录 `soc-list-ip` 显示 `entries=0` 符合预期，互连、桥和复位模块由生成器直接选用。`make soc-regress` 默认运行工具测试、检查器、[CDC/POR 专项测试](rtl/README.md#验证)、拓扑仿真、分步复用检查和双时钟互连传输。`make soc-fabric` 可以单独运行互连测试。

使用 Vivado 时，可先设置环境变量 `SOCGEN_VIVADO_SETTINGS` 指向本机 `settings64.sh`。工具已在 PATH 中时可直接执行 Make 命令。

```bash
source tools/env/vivado.sh
socgen_vivado_env_check
make soc-regress SOCGEN_SIMULATOR=xsim
```

## 按任务阅读

| 目标 | 从这里开始 |
| --- | --- |
| 从零开始、复用已有工程或新建 YAML | [首次接入](docs/FIRST_SOC.md) |
| 区分框架自带文件和用户要补的文件 | [输入包接口](docs/INPUT_PACKAGE.md) |
| 添加实例、注册新类型或变体、替换 CPU | [扩展和回归](docs/EXTEND_SOC.md) |
| 了解互连、跨域和上电复位 | [基础 RTL 和验证范围](rtl/README.md) |
| 选择仿真器、查看日志、执行 Vivado 综合 | [命令与输出](tools/socgen/README.md) |

## 仓库布局

- [soc/](soc/) 保存配置、基础清单和公共格式定义。[rtl/](rtl/) 保存互连和开源依赖。
- [examples/](examples/) 保存独立输入包示例。[software/](software/) 保存通用测试程序和驱动接口。
- [tools/socgen/](tools/socgen/) 保存生成器、命令行、仿真入口、回归和[离线 Kconfiglib](tools/socgen/vendor/kconfiglib/README.md)。
- [sim/tb/](sim/tb/) 保存验证模型、协议监视器、记分板和自检用例。
- `build/workspaces/` 是可重建的副本，清理前将项目修改及分配锁同步回外部工程。本机工具设置和许可留在环境变量或 `.local/`，生成物和报告放入 `build/` 或 `out/`。
