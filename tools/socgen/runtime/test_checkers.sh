#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
simulator=$1
[[ $simulator == verilator || $simulator == xsim ]] || { echo 'expected verilator or xsim' >&2; exit 2; }
mkdir -p "$root/build/socgen/tests"
work=$(mktemp -d "$root/build/socgen/tests/checkers_$simulator.XXXXXXXX")
echo "SOCGEN_CHECKER_DIR=$work"
cd "$work"
top=socgen_checker_test
sources=("$root/sim/tb/socgen/socgen_tb_master_scoreboard.sv"
         "$root/sim/tb/socgen/socgen_tb_finish_checker.sv"
         "$root/sim/tb/tests/$top.sv")
if [[ $simulator == verilator ]]; then
  verilator --binary --timing -j 2 --top-module "$top" "${sources[@]}" >compile.log 2>&1 ||
    { tail -n 40 compile.log >&2; exit 1; }
  "obj_dir/V$top" 2>&1 | tee run.log
else
  xvlog -sv "${sources[@]}"
  xelab --mt 2 --timescale 1ns/1ps -s checker_sim "work.$top"
  xsim checker_sim -runall 2>&1 | tee run.log
fi
grep -q '^SOCGEN_CHECKER_PASS ' run.log
