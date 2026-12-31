# SoC 基础 RTL

[首页](../README.md) · [输入包](../docs/INPUT_PACKAGE.md) · [生成器命令](../tools/socgen/README.md)

## 默认包含的部分

| 功能 | 源码和配置 |
| --- | --- |
| AXI4 共享互连、地址译码、访问控制、QoS、错误响应和状态统计 | [core/](core/) · [互连清单](../soc/ip/fabric/ocn_generic_fabric_generated.yaml) |
| 位宽与 ID 转换、突发拆分、队列、AHB-Lite 与 APB3/4 桥 | [bridges/](bridges/) · [适配规则](../soc/ip/adapters/ocn_adapter_catalog.yaml) |
| 管理窗口和配置寄存器 | [寄存器 ABI](../soc/ip/registers/ocn_cfg_registers.yaml) · [管理端口](core/ocn_axi_management_split.sv) |
| AXI 请求和响应跨域、APB 岛跨域、请求应答和计数器同步 | [CDC/POR 清单](../soc/ip/cdc_por.yaml) · [AXI CDC](core/ocn_axi_ingress_cdc.sv) · [APB CDC](bridges/ocn_axi_lite_apb4_cdc_island.sv) |
| 各域复位与 CPU 释放 | [复位同步器](platform/system/ocn_reset_sync.sv) · [顶层生成器](../tools/socgen/lib/emitters/project_top_emitter.py#L381) |
| 仿真主端口、存储器及寄存器目标 | [仿真清单](../soc/ip/fabric/ocn_generic_fabric_generated_tb.yaml) · [寄存器模型](platform/providers/) |

完整项目以 [project_base.yaml](../soc/configs/project_base.yaml) 为基础。生成器为硬件后端加入 CDC/POR 清单，相同路径在编译清单中只出现一次。`topology_only` 保留纯接口检查。仿真模型用于验证待接入的端口，实际项目仍需提供设备实现、绑定与软件。

## 时钟与上电复位

[项目 YAML 示例](../examples/first_ip/soc/projects/demo.yaml)在 `clock_domains` 指定时钟端口、复位端口和极性。`system.default_cdc_policy` 默认为 `auto`。APB 岛可指定 `cdc: target_local`。跨域外设使用 `direct` 会在项目解析时被拒绝。实际桥接还取决于协议、端点能力和所选适配器。

外部提供 POR 信号，平台负责电源检测和输入时序。带有 CPU 的生成顶层对每个声明域异步断言复位、两级同步释放。各域就绪传回 `fabric` 后再等 4 个互连时钟周期。若 CPU 位于其他域，释放信号再同步到 CPU 时钟。

跨域 FIFO 两侧应同时断言复位，允许不同步释放。系统运行中单独复位一侧、带未完成事务的掉电恢复、物理 CDC/RDC 签核和板级电源验证均需单独评估。

## 验证

从框架根目录执行。两条命令都支持追加 `SOCGEN_SIMULATOR=xsim`。

```bash
make soc-cdc-por
make soc-fabric
```

- `soc-cdc-por` 运行 [AXI CDC](../sim/tb/bridges/axi/tb_ocn_axi_ingress_cdc.sv)、[APB4 CDC](../sim/tb/bridges/apb/tb_ocn_axi_lite_apb4_cdc_island.sv)和[双域复位](../sim/tb/tests/socgen_por_test.sv)测试。复位测试直接使用生成器输出的复位逻辑，覆盖高低有效输入、同时释放和两种先后顺序。
- `soc-fabric` 从 [fabric.yaml](../soc/configs/fabric.yaml) 生成带管理口的互连。互连和管理时钟周期分别为 10 ns 与 14 ns，管理时钟相位为 1 ns。每种释放顺序验证管理窗口、启动区保护以及 AXI 测试主机到仿真存储器的数据访问。APB4 路径在该示例中参与生成和编译，独立访问测试由 `soc-cdc-por` 覆盖。
- `build/socgen/generated/fabric/` 中的 `design.f` 列出设计文件，`verilator.f`、`vivado.f` 包含仿真输入。运行目录见终端打印的 `SOCGEN_RUN_DIR` 或 `SOCGEN_CDC_POR_DIR`。这些检查不需要处理器和交叉工具链。

## 开源依赖

[依赖清单](../soc/ip/dependencies/ocn_pulp_dependencies.yaml)列出所用的 PULP 源码。各包保留许可证和源文件中的版权声明。

| 包 | 上游提交 | 许可证 |
| --- | --- | --- |
| common_cells | `9ca8a7655f741e7dd5736669a20a301325194c28` | [Solderpad 0.51](third_party/pulp/common_cells/LICENSE) |
| pulp_axi | `e55ae2a7ee606ee3cfd4257f63982a971b704407` | [Solderpad 0.51](third_party/pulp/pulp_axi/LICENSE) |
| pulp_apb | `4821618d652cb2b219483f037395b902771a44dd` | [Solderpad 0.51](third_party/pulp/pulp_apb/LICENSE) |

[sources.sha256](third_party/pulp/sources.sha256) 记录提供的源码、头文件和许可。在仓库根目录可用 `sha256sum -c rtl/third_party/pulp/sources.sha256` 核对。[upstream.sha256](third_party/pulp/upstream.sha256) 保留有本地可移植性调整的文件对应的上游原始摘要。
