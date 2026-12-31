#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
PYTHON=$(bash "$root/tools/env/python.sh")
export PYTHON
simulator=${1:-verilator}
[[ $simulator == verilator || $simulator == xsim ]] || { echo 'expected verilator or xsim' >&2; exit 2; }
cd "$root"
mkdir -p build/socgen/tests
work=$(mktemp -d "$root/build/socgen/tests/cdc_por_${simulator}.XXXXXXXX")
echo "SOCGEN_CDC_POR_DIR=$work"
"$PYTHON" - "$work" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0,"tools")
from socgen.lib.emitters.project_top_emitter import clock_reset_normalization
from socgen.lib.support import read_yaml_file

work=Path(sys.argv[1])
domains={
    "fabric":{"clock_port":"fabric_clk","reset_port":"fabric_arst_n","reset_active":"low"},
    "cpu":{"clock_port":"cpu_clk","reset_port":"cpu_arst","reset_active":"high"},
}
rtl=clock_reset_normalization({"clock_domains":domains},core_domain="cpu")
(work/"socgen_por.svh").write_text(rtl+"\n")
manifest=read_yaml_file("soc/ip/cdc_por.yaml")
paths=[str(Path(p).resolve(strict=True)) for p in manifest["include_dirs"]+manifest["sources"]]
(work/"inputs").write_text("\n".join(paths)+"\n")
PY
sources=()
includes=("$work")
while IFS= read -r path; do
  if [[ -d $path ]]; then includes+=("$path"); else sources+=("$path"); fi
done <"$work/inputs"
sources+=("$root/sim/tb/bridges/axi/tb_ocn_axi_ingress_cdc.sv"
          "$root/sim/tb/bridges/apb/tb_ocn_axi_lite_apb4_cdc_island.sv"
          "$root/sim/tb/tests/socgen_por_test.sv")
cd "$work"
if [[ $simulator == xsim ]]; then
  args=()
  for dir in "${includes[@]}"; do args+=(-i "$dir"); done
  xvlog --sv --relax -d XSIM -d COMMON_CELLS_ASSERTS_OFF "${args[@]}" "${sources[@]}"
fi
run_test() {
  local top=$1 marker=$2
  if [[ $simulator == verilator ]]; then
    verilator --binary --timing --timescale 1ns/1ps -j 2 -Wno-fatal -DCOMMON_CELLS_ASSERTS_OFF \
      --Mdir "$top" --top-module "$top" "${includes[@]/#/-I}" "${sources[@]}" >"$top.compile.log" 2>&1 ||
      { tail -40 "$top.compile.log" >&2; return 1; }
    "$top/V$top" 2>&1 | tee "$top.run.log"
  else
    xelab --mt 2 --timescale 1ns/1ps -s "${top}_sim" "work.$top" >"$top.elab.log" 2>&1 ||
      { tail -40 "$top.elab.log" >&2; return 1; }
    xsim "${top}_sim" -runall 2>&1 | tee "$top.run.log"
  fi
  grep -q "^$marker" "$top.run.log"
}
run_test socgen_por_test SOCGEN_POR_PASS
run_test tb_ocn_axi_ingress_cdc TB_OCN_AXI_INGRESS_CDC_PASS
run_test tb_ocn_axi_lite_apb4_cdc_island TB_OCN_AXI_LITE_APB4_CDC_ISLAND_PASS
echo "SOCGEN_CDC_POR_PASS simulator=$simulator"
