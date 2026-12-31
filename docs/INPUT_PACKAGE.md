# 外部输入包接口

[首次接入](FIRST_SOC.md) · [可运行的外设示例](../examples/first_ip/README.md) · [扩展和回归](EXTEND_SOC.md)

## 先分清三个目录

| 目录 | 包含什么 | 在哪里修改 |
| --- | --- | --- |
| OpenSoC 根目录 | [基础互连、桥和复位](../rtl/README.md)、[基础配置](../soc/configs/project_base.yaml)、[核格式](../soc/catalog/core_schema.yaml)和[平台格式](../soc/platform_profiles/profile_schema.yaml)。[外设示例](../examples/first_ip/)单独存放 | 修改通用工具或验证框架时 |
| 外部输入包 `$SOCGEN_INPUTS` | 用户提供的项目、类型、实现与软件。只练习登记类型时，可用 `examples/first_ip/` | 长期维护硬件、清单和平台配置时 |
| 工作区 `build/workspaces/<名称>/` | 框架与输入包合并后的副本，带独立的 `Makefile` 和 `build/` | 运行命令、试改项目、核对分配变更时 |

`make soc-workspace` 要求输入包至少包含 `soc/`。它只复制文件，不会为缺少的平台或实现创建模板。工作区内的改动需要手动同步回外部包。框架中的[复制脚本](../tools/socgen/prepare_workspace.py)列出了允许的输入目录。

## 注册新类型或变体

从 OpenSoC 根目录执行 `bash examples/first_ip/run.sh`，可以先看到一个 APB4 类型和两个实例。示例通过工作区引用框架自带的寄存器测试模型和驱动。下面的链接都指向仓库实有的格式样例。接入真实平台时，按相同相对路径在**外部输入包**新建文件或合并对应条目。不要用示例的单类型注册表覆盖已有平台。

1. **声明类型。** 在 [catalog_schema.yaml](../examples/first_ip/soc/catalog/catalog_schema.yaml) 允许的协议、角色和实现列表中加入新值。在 [peripherals/scratch_regs.yaml](../examples/first_ip/soc/catalog/peripherals/scratch_regs.yaml) 查看完整字段，复制时一起修改文件名和 `type`。检查窗口、对齐、IRQ、时钟域、参数、依赖与冲突。规则见 [CatalogLoader](../tools/socgen/lib/catalog/catalog_loader.py)。
2. **选择实现。** 在[清单](../examples/first_ip/soc/ip/providers/scratch_regs.yaml)中列出实现源码和依赖，按编译顺序排列。在[源码索引](../examples/first_ip/soc/source_bundles.yaml)登记清单，键名对应 `implementation.variants.<名称>.source_bundle`。清单路径和源码路径都相对于工作区根目录。
3. **连接硬件。** 在[目标注册表](../examples/first_ip/tools/socgen/lib/providers/targets/default_registry.py)注册匹配 `adapter_contract.adapter` 和 `abi` 的[适配器](../examples/first_ip/tools/socgen/lib/providers/targets/scratch_regs.py)。它继承 [Base](../tools/socgen/lib/providers/targets/base.py)，校验类型、协议和上下文，生成包含总线端点与实例连线的 [Fragment](../tools/socgen/lib/providers/targets/fragment.py)。按实际模块调整端口和参数。
4. **连接软件。** 将 `implementation.software_adapter` 绑定到[软件登记表](../examples/first_ip/soc/software_providers.yaml)的键。登记表必须覆盖所有内存和外设用到的软件类型，不能有多余的键。不同条目的 `id` 必须是唯一正整数。检查驱动、自检函数是否适合该设备的寄存器行为。
5. **创建工作区。** 在新工作区运行 `make soc-list-ip`，再按[扩展流程](EXTEND_SOC.md)修改项目。`make soc-list-ip` 读取类型目录，`add` 检查并编辑项目字段。工程解析、RTL 编译与访问测试分别验证后续环节。

**只换实现时**，如果类型、总线端口、适配器和软件接口不变，在原条目的 `implementation.variants` 增加一个键，填写 `providers.rtl`、`providers.simulation` 和 `source_bundle`，同步扩展允许列表和源码索引。项目实例用 `provider_variant` 选择该键，省略时使用 `default_variant`。若适配器写死了模块名，新实现需要提供相同接口的包装模块，或修改适配器以支持选择。

## 完整工程需要哪些输入

**框架已提供** [project_base.yaml](../soc/configs/project_base.yaml)、[互连清单](../soc/ip/fabric/ocn_generic_fabric_generated.yaml)、[仿真清单](../soc/ip/fabric/ocn_generic_fabric_generated_tb.yaml)、[总线适配规则](../soc/ip/adapters/ocn_adapter_catalog.yaml)、[配置寄存器定义](../soc/ip/registers/ocn_cfg_registers.yaml)和 [CDC/POR](../soc/ip/cdc_por.yaml)。无需在输入包里重复提供这些文件。

下表列的是**用户提供的外部包相对路径**。例如平台名为 `my_board` 时，需要创建 `$SOCGEN_INPUTS/soc/platform_profiles/my_board.yaml`。只想运行上面的外设示例时可以跳过本节。

| 输入位置 | 用户提供的内容 | 核对依据 |
| --- | --- | --- |
| `soc/platform_profiles/<平台名>.yaml` | 平台名、角色数量和约束。使用 `make soc-init` 时增加 `project_template.emitter` 和 `module`，并提供对应 Python 配方，可放在 `tools/platforms/` | [平台加载](../tools/socgen/lib/project/platform_profile_loader.py)、[初始化](../tools/socgen/lib/project/project_template.py) |
| `soc/catalog/catalog_schema.yaml`、`soc/catalog/cores/`、`soc/catalog/memories/`、`soc/catalog/peripherals/` | 类型规则、核条目、实现启动存储与数据存储的内存条目，以及满足平台角色的外设条目 | [核加载](../tools/socgen/lib/catalog/core_catalog_loader.py)、[角色校验](../tools/socgen/lib/project/platform_profile_validator.py) |
| `soc/source_bundles.yaml`、`soc/ip/` | 实际 IP 的源码索引、实现与依赖清单。保留框架已有清单 | [源码索引校验](../tools/socgen/lib/catalog/source_bundle_loader.py) |
| `rtl/`、`sim/` | 清单引用的处理器、实际存储器、外设、封装模块和附加仿真模型 | [顶层连线](../tools/socgen/lib/emitters/project_top_emitter.py)、[总线转换链](../tools/socgen/lib/emitters/typed_chain_emitter.py) |
| `tools/socgen/lib/providers/targets/` | 目标适配器和 `default_registry.py`。框架已有通用基类、片段和注册接口 | [框架接口](../tools/socgen/lib/providers/targets/) |
| `soc/software_providers.yaml`、`software/` | 软件登记、启动代码、应用、设备驱动及所选自检源码。框架提供[通用头文件](../software/socgen/include/socgen_driver.h)和[内存、寄存器与总线探测测试](../software/socgen/src/) | [软件注册与依赖](../tools/socgen/lib/catalog/software_provider_registry.py) |
| `soc/projects/<名称>.yaml` | 用户项目，可手写、复制同平台项目或在工作区用 `make soc-init` 创建 | [字段示例](../examples/first_ip/soc/projects/demo.yaml) |

选择 `baremetal_selftest` 时，外部包还需提供 `software/socgen/src/socgen_selftest_main.c` 和平台相关的设备测试，核对[自检生成规则](../tools/socgen/lib/emitters/software_emitter.py)中的中断控制器、定时器和控制台角色。`custom` 工程提供自己的应用入口和通过条件。

输入包可另外提供 `tools/cores/`、`tools/ips/` 和 `fpga/`。`soc/verilator.vlt` 会替代默认的 Verilator 规则。Kconfig 和矩阵回归的额外输入见[命令参考](../tools/socgen/README.md#可选工作流)。`locks/` 不会随工作区复制，已有锁要[显式恢复](EXTEND_SOC.md)。

### Python 插件接口

- `tools/socgen/lib/providers/targets/default_registry.py` 提供 `build()`，返回已注册的 `Registry`。适配器的 `validate(instance, context)` 检查绑定，`emit(instance, context)` 返回 `Fragment`。可直接参照[示例实现](../examples/first_ip/tools/socgen/lib/providers/targets/scratch_regs.py)与[注册代码](../examples/first_ip/tools/socgen/lib/providers/targets/default_registry.py)。
- [目标设备](../tools/socgen/lib/providers/targets/fragment.py)和[主设备](../tools/socgen/lib/providers/masters/fragment.py)的 `Fragment` 共用[字段与绑定规则](../tools/socgen/lib/providers/fragment.py)。用关键字参数传入端口、连接和 RTL 等列表。主设备还需提供 `top_suffix` 和 `master_signal`。构造后字段与嵌套列表均为只读，注册表负责绑定实例和适配器标识。适配器直接返回未绑定的对象即可。
- 平台初始化模板由 `project_template.emitter` 指向工作区内的 `.py` 文件。`module` 填写 Python 模块名，例如 `simple_soc_template`。模板导出 `build(*, root, name, profile, provider, options)`，返回符合 schema 2 的项目字典。生成器会检查返回的工程名称、平台和核是否与请求一致。
- 可选的核配置生成器和 `tools/platforms/fpga_emitter.py` 导出 `emit(ir)`，按约定返回文件名到文件内容的字典。未配置板级输出时无需提供 FPGA 插件。

只加载可信来源的输入包，工作区可能执行 Python 插件和构建脚本。不要使用符号链接或以不同内容覆盖框架的同名文件。不要将框架根目录本身设为输入包。

## 项目字段

查看[一份完整的字段示例](../examples/first_ip/soc/projects/demo.yaml)和 [schema 2 校验器](../tools/socgen/lib/project/project_schema_validator.py)。示例中的平台、核和内存是占位名称，软件引用通用测试文件。启动实际系统时请替换成目标工程的配置和固件。

| 位置 | 检查内容 |
| --- | --- |
| 顶层 | `schema: 2`、`name`、`base_profile: project_base`、`platform_profile`、`identity.chip_id` 和 `identity.soc_version` |
| `system`、`cpu` | 总线宽度、分配策略、核架构、provider、时钟和复位向量 |
| `clock_domains`、`address_pools`、`islands` | 时钟和复位端口、极性、池范围与对齐、APB 岛的协议和跨时钟策略 |
| `memories` | 一个固定地址的可执行 AXI4 启动存储器，用于邮箱的可写数据存储器，容量与实现变体 |
| `peripherals` | 至少一个实例。类型、协议、时钟域或所属岛、访问主端口、窗口和中断。实例名参与分配锁匹配 |
| `software` | `xlen`、`march`、`mabi`、启动文件、镜像地址和 `pass_mailbox`。`custom` 需要提供 `sources`，`baremetal_selftest` 由框架选择自检源码 |
| `simulation` | 可选的时钟周期和相位、复位长度、超时、种子、各主端口最小完成数与允许的错误数 |

### 仿真结果邮箱

`software.pass_mailbox.memory` 指定一块可写的 `role: data` 存储器。固件宏 `SOCGEN_PASS_MAILBOX_ADDRESS` 和仿真监视器都使用这块存储器的已分配基址加 `offset`。多块数据存储器时，通用宏 `SOCGEN_DATA_MEMORY_BASE` 仍指向按名称排序的第一块数据存储器。

邮箱占用一个 32 位字，偏移按 4 字节对齐。邮箱前的三个字依次存放实际值、期望值和测试阶段，因此 `offset` 最小为 12，最大为存储器字节数减 4。通过值和失败值须为不同的 32 位无符号整数。以下配置将邮箱放在 16 KiB 数据存储器的最后 16 字节起始处。

```yaml
  pass_mailbox: { memory: data_ram, offset: 0x3ff0, value: 1, fail_value: 2 }
```

## 核接入

在外部包 `soc/catalog/cores/<provider>.yaml` 声明架构、AXI4 端点、复位向量限制、中断输入、参数、软件 ABI 及实现清单。按[核格式](../soc/catalog/core_schema.yaml)选择适配器，核对 [AXI 主端口适配器](../tools/socgen/lib/providers/masters/axi_master.py)的信号、位宽和复位极性。核接口不同需要包装或扩展适配器。替换核后复核启动地址、编译器 ISA、邮箱、异常与中断路径，并重新运行完整工程。
