# Use an interpreter with PyYAML. An explicit PYTHON always takes precedence.
PYTHON ?= $(shell bash tools/env/python.sh)
PYTHON := $(PYTHON)
ifeq ($(strip $(PYTHON)),)
$(error Set PYTHON to a Python 3.10+ interpreter with PyYAML)
endif
export PYTHON
export PYTHONDONTWRITEBYTECODE := 1
SOCGEN := "$(PYTHON)" tools/socgen/socgen.py
RUNTIME := tools/socgen/runtime
SOCGEN_CONFIG ?= soc/configs/topology.yaml
SOCGEN_PROJECT ?=
SOCGEN_SIMULATOR ?= verilator
SOCGEN_INPUTS ?=
SOCGEN_WORKSPACE ?= local
SOCGEN_MATRIX ?=
SOCGEN_REGRESSION_TIER ?= quick
SOCGEN_KCONFIG ?= build/socgen/kconfig/.config
SOCGEN_DEFCONFIG ?= project
KCONFIG_FRONTEND := tools/socgen/kconfig_socgen.py
SOCGEN_RELEASE_OUT ?=
SOCGEN_RELEASE ?=
SOCGEN_ARTIFACT_TIER ?= compact
INPUT := $(if $(SOCGEN_PROJECT),$(SOCGEN_PROJECT),$(SOCGEN_CONFIG))
INPUT_REL := $(patsubst $(CURDIR)/%,%,$(abspath $(INPUT)))
INPUT_NAME := $(basename $(notdir $(INPUT_REL)))
# Keep short names for the bundled configurations and standard projects.
# Qualify other inputs by the complete relative path, including the extension.
BUNDLED := topology fabric project_base
ifneq ($(strip $(SOCGEN_PROJECT)),)
SHORT := $(and $(filter soc/projects/$(INPUT_NAME).yaml,$(INPUT_REL)),$(filter-out $(BUNDLED) by-path,$(INPUT_NAME)))
else
SHORT := $(filter $(BUNDLED:%=soc/configs/%.yaml),$(INPUT_REL))
endif
STEM := $(if $(SHORT),$(INPUT_NAME),by-path/$(INPUT_REL)/$(INPUT_NAME))
SOCGEN_OUT ?= build/socgen/generated/$(STEM)
SOCGEN_ALLOCATION_LOCK ?= build/socgen/locks/$(STEM).yaml
SOCGEN_RUN_OUT ?= build/socgen/runs/$(STEM)_$(SOCGEN_SIMULATOR)
SOCGEN_WORK ?= build/socgen/sim/$(STEM)_$(SOCGEN_SIMULATOR)
SOCGEN_SYNTH_OUT ?= build/socgen/reports/$(STEM)
SOCGEN_SEED ?=
SOCGEN_NAME ?= $(if $(SOCGEN_PROJECT),$(INPUT_NAME),my_soc)
SOCGEN_PLATFORM ?=
SOCGEN_CORE ?=
INIT_PROJECT = $(if $(SOCGEN_PROJECT),$(SOCGEN_PROJECT),soc/projects/$(SOCGEN_NAME).yaml)
OUTPUTS = "$(PYTHON)" $(RUNTIME)/output_paths.py "$(INPUT)" "$(SOCGEN_ALLOCATION_LOCK)" \
         "$(SOCGEN_OUT)" "$(SOCGEN_WORK)" "$(SOCGEN_RUN_OUT)" "$(SOCGEN_SYNTH_OUT)" \
         "$(if $(SOCGEN_PROJECT),project_spec,fabric_config)" "$(SOCGEN_SIMULATOR)"

.DEFAULT_GOAL := help
# Explicit stages run in command-line order, including with make -j.
.NOTPARALLEL:
.PHONY: soc-doctor soc-list-ip soc-init soc-validate soc-build soc-sim soc-synth soc-clean
.PHONY: help soc-workspace soc-generate soc-verify soc-run soc-fabric soc-test soc-checkers soc-cdc-por soc-regress \
	soc-menuconfig soc-defconfig soc-olddefconfig soc-kconfig-resolve soc-kconfig-check \
	soc-kconfig-generate soc-release soc-release-verify

help:
	@printf '%s\n' \
	  'OpenSoC  |  select SOCGEN_CONFIG=<config.yaml> or SOCGEN_PROJECT=<project.yaml>' \
	  '  Default: soc/configs/topology.yaml     Simulator: SOCGEN_SIMULATOR=verilator|xsim' \
	  '' \
	  '  make soc-doctor                  Inspect the tool environment' \
	  '  make soc-list-ip                 List installed target types' \
	  '  make soc-workspace SOCGEN_INPUTS=/path/to/package [SOCGEN_WORKSPACE=local]' \
	  '  make soc-init SOCGEN_NAME=my_soc [SOCGEN_PLATFORM=...] [SOCGEN_CORE=...]  (workspace only)' \
	  '' \
	  '  make soc-validate                Check YAML without writing generated files' \
	  '  make soc-generate                Generate RTL and filelists (project: update allocation lock)' \
	  '  make soc-verify                  Check existing generated files and source hashes' \
	  '  make soc-build                   Compile existing outputs without running simulation' \
	  '  make soc-sim                     Run existing build only (project: SOCGEN_SEED=42)' \
	  '  make soc-synth                   Vivado synthesis on generated project [FPGA_PART=...] [SOCGEN_CDC_POLICY=...]' \
	  '  make soc-clean                   Remove selected outputs, keep workspaces, locks and caches' \
	  '' \
	  '  make soc-run                     Generate, verify, build and simulate. Reuse with soc-sim.' \
	  '  make soc-fabric                  Run the bundled dual-clock interconnect' \
	  '  make soc-test / soc-checkers / soc-cdc-por' \
	  '  make soc-regress                 Default includes split-stage reuse and dual-clock fabric' \
	  '  make soc-regress SOCGEN_MATRIX=soc/matrices/cases.yaml [SOCGEN_REGRESSION_TIER=quick|merge|release]' \
	  '' \
	  '  Examples:' \
	  '    make soc-generate soc-verify soc-build soc-sim' \
	  '    make soc-run SOCGEN_CONFIG=soc/configs/fabric.yaml SOCGEN_SIMULATOR=xsim' \
	  '    make soc-generate soc-build soc-sim SOCGEN_PROJECT=soc/projects/my_soc.yaml' \
	  '    make soc-sim SOCGEN_PROJECT=soc/projects/my_soc.yaml SOCGEN_SEED=42' \
	  '' \
	  '  Optional workspace commands:' \
	  '  make soc-defconfig / soc-olddefconfig / soc-menuconfig / soc-kconfig-resolve / soc-kconfig-check / soc-kconfig-generate' \
	  '  make soc-release SOCGEN_PROJECT=... SOCGEN_ALLOCATION_LOCK=... / soc-release-verify SOCGEN_RELEASE=...' \
	  '' \
	  '  Selected input: $(INPUT)' \
	  '  SOCGEN_OUT=$(SOCGEN_OUT)  SOCGEN_WORK=$(SOCGEN_WORK)' \
	  '  Project only: SOCGEN_ALLOCATION_LOCK=$(SOCGEN_ALLOCATION_LOCK)' \
	  '  Project only: SOCGEN_RUN_OUT=$(SOCGEN_RUN_OUT)  SOCGEN_SYNTH_OUT=$(SOCGEN_SYNTH_OUT)'

soc-doctor:
	$(SOCGEN) doctor

soc-list-ip:
	$(SOCGEN) list-ip

soc-init:
	$(SOCGEN) init --name "$(SOCGEN_NAME)" --out "$(INIT_PROJECT)" \
		$(if $(SOCGEN_PLATFORM),--platform "$(SOCGEN_PLATFORM)") $(if $(SOCGEN_CORE),--core "$(SOCGEN_CORE)")

soc-workspace:
	$(PYTHON) tools/socgen/prepare_workspace.py "$(SOCGEN_INPUTS)" "$(SOCGEN_WORKSPACE)"

soc-fabric:
	$(MAKE) soc-run SOCGEN_PROJECT= SOCGEN_CONFIG=soc/configs/fabric.yaml SOCGEN_OUT=build/socgen/generated/fabric

soc-clean:
	@$(OUTPUTS) clean

ifeq ($(strip $(SOCGEN_PROJECT)),)
soc-validate:
	$(SOCGEN) --config "$(SOCGEN_CONFIG)" --check

soc-generate soc-run:
	@$(OUTPUTS) $(patsubst soc-%,%,$@)
	@if test -f "$(SOCGEN_OUT)/lock.yaml" && $(SOCGEN) --verify "$(SOCGEN_OUT)" >/dev/null 2>&1; then \
	  echo "SOCGEN_GENERATE_PASS out=$(SOCGEN_OUT) reused=1"; \
	else $(SOCGEN) --config "$(SOCGEN_CONFIG)" --out "$(SOCGEN_OUT)"; fi
	$(if $(filter soc-run,$@),bash $(RUNTIME)/run_topology.sh "$(SOCGEN_SIMULATOR)" "$(SOCGEN_OUT)" all "$(SOCGEN_WORK)")

soc-verify:
	@$(OUTPUTS) verify
	$(SOCGEN) --verify "$(SOCGEN_OUT)"

soc-build soc-sim:
	@$(OUTPUTS) $(if $(filter soc-build,$@),build,sim)
	bash $(RUNTIME)/run_topology.sh "$(SOCGEN_SIMULATOR)" "$(SOCGEN_OUT)" \
		$(if $(filter soc-build,$@),build,run) "$(SOCGEN_WORK)"

soc-synth:
	@echo 'soc-synth requires SOCGEN_PROJECT and a generated SoC with a design top and clock contract' >&2; exit 2

else
PROJECT_ARGS = --project "$(SOCGEN_PROJECT)" --lock "$(SOCGEN_ALLOCATION_LOCK)"

soc-validate:
	$(SOCGEN) validate $(PROJECT_ARGS)

soc-generate:
	@$(OUTPUTS) generate
	$(SOCGEN) generate $(PROJECT_ARGS) --out "$(SOCGEN_OUT)" --update-lock --replace

soc-verify:
	@$(OUTPUTS) verify
	$(SOCGEN) verify --out "$(SOCGEN_OUT)"

soc-build:
	@$(OUTPUTS) build
	bash $(RUNTIME)/run_generated_project.sh "$(SOCGEN_OUT)" "$(SOCGEN_WORK)" "$(SOCGEN_SIMULATOR)" build

soc-sim:
	@$(OUTPUTS) sim
	bash $(RUNTIME)/run_generated_project.sh "$(SOCGEN_OUT)" "$(SOCGEN_WORK)" "$(SOCGEN_SIMULATOR)" run "$(SOCGEN_SEED)"

soc-synth:
	@$(OUTPUTS) synth
	bash $(RUNTIME)/run_generated_project_cdc_vivado.sh "$(SOCGEN_OUT)" "$(SOCGEN_SYNTH_OUT)"

soc-run:
	@$(OUTPUTS) run
	bash $(RUNTIME)/run_project_boot.sh "$(SOCGEN_SIMULATOR)" \
		"$(SOCGEN_PROJECT)" "$(SOCGEN_RUN_OUT)" "$(SOCGEN_ALLOCATION_LOCK)" "$(SOCGEN_SEED)" \
		"$(SOCGEN_OUT)" "$(SOCGEN_WORK)"
endif

soc-checkers:
	bash tools/socgen/runtime/test_checkers.sh "$(SOCGEN_SIMULATOR)"

soc-cdc-por:
	bash tools/socgen/runtime/test_cdc_por.sh "$(SOCGEN_SIMULATOR)"

soc-test:
	"$(PYTHON)" -m unittest discover -s tools/socgen/tests -t tools -p 'test_*.py' -v
	@echo SOCGEN_TEST_PASS

ifeq ($(strip $(SOCGEN_MATRIX)),)
soc-regress: soc-test soc-checkers soc-cdc-por soc-run
ifeq ($(INPUT_REL),soc/configs/topology.yaml)
	@set -e; case "$(firstword $(MAKEFLAGS))" in --*) ;; *n*) exit 0;; esac; \
	  receipt="$(SOCGEN_WORK)/BUILD_PASS"; \
	  before=$$(stat -c '%i %y' "$$receipt"); \
	  $(MAKE) soc-build soc-sim; \
	  test -f "$(SOCGEN_WORK)/PASS"; \
	  if test "$(SOCGEN_COMPILE_CACHE)" != 0; then test "$$before" = "$$(stat -c '%i %y' "$$receipt")"; fi; \
	  echo "SOCGEN_SPLIT_STAGES_PASS simulator=$(SOCGEN_SIMULATOR)"
	$(MAKE) soc-fabric SOCGEN_WORK=build/socgen/sim/fabric_$(SOCGEN_SIMULATOR)
endif
else
soc-regress:
	"$(PYTHON)" tools/socgen/regression/run_project_matrix.py "$(SOCGEN_MATRIX)" \
	  "build/socgen/matrix/$(SOCGEN_SIMULATOR)/$(SOCGEN_REGRESSION_TIER)" \
	  "$(SOCGEN_REGRESSION_TIER)" "$(SOCGEN_SIMULATOR)"
endif

soc-kconfig-generate:
	$(PYTHON) $(KCONFIG_FRONTEND) --config "$(SOCGEN_KCONFIG)" generate $(if $(SOCGEN_KCONFIG_OUT),--out "$(SOCGEN_KCONFIG_OUT)",)

soc-menuconfig:
	$(PYTHON) $(KCONFIG_FRONTEND) --config "$(SOCGEN_KCONFIG)" menuconfig

soc-defconfig:
	$(PYTHON) $(KCONFIG_FRONTEND) --config "$(SOCGEN_KCONFIG)" defconfig $(SOCGEN_DEFCONFIG)

soc-olddefconfig:
	$(PYTHON) $(KCONFIG_FRONTEND) --config "$(SOCGEN_KCONFIG)" olddefconfig

soc-kconfig-resolve:
	$(PYTHON) $(KCONFIG_FRONTEND) --config "$(SOCGEN_KCONFIG)" resolve

soc-kconfig-check:
	$(PYTHON) $(KCONFIG_FRONTEND) --config "$(SOCGEN_KCONFIG)" check

soc-release:
	@test -n "$(SOCGEN_PROJECT)" || { echo "SOCGEN_PROJECT is required" >&2; exit 2; }
	@test -n "$(SOCGEN_ALLOCATION_LOCK)" || \
		{ echo "SOCGEN_ALLOCATION_LOCK is required for soc-release" >&2; exit 2; }
	tools/socgen/run_soc_release.sh --project "$(SOCGEN_PROJECT)" \
		--lock "$(SOCGEN_ALLOCATION_LOCK)" \
		--artifact-tier "$(SOCGEN_ARTIFACT_TIER)" \
		$(if $(SOCGEN_RELEASE_OUT),--out "$(SOCGEN_RELEASE_OUT)",)

soc-release-verify:
	@test -n "$(SOCGEN_RELEASE)" || \
		{ echo "SOCGEN_RELEASE is required for soc-release-verify" >&2; exit 2; }
	"$(PYTHON)" tools/socgen/verify_soc_release.py "$(SOCGEN_RELEASE)"
