PYTHON ?= python3
SOCGEN := ruby tools/socgen/socgen.rb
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
STEM := $(basename $(notdir $(if $(SOCGEN_PROJECT),$(SOCGEN_PROJECT),$(SOCGEN_CONFIG))))
SOCGEN_OUT ?= build/socgen/generated/$(STEM)
SOCGEN_ALLOCATION_LOCK ?= build/socgen/locks/$(STEM).yaml
SOCGEN_RUN_OUT ?= build/socgen/runs/$(STEM)_$(SOCGEN_SIMULATOR)

.DEFAULT_GOAL := help
.PHONY: help soc-workspace soc-generate soc-verify soc-run soc-fabric soc-test soc-checkers soc-cdc-por soc-regress \
	soc-menuconfig soc-defconfig soc-olddefconfig soc-kconfig-resolve soc-kconfig-check \
	soc-kconfig-generate soc-release soc-release-verify

help:
	@printf '%s\n' \
	  'make soc-generate | soc-verify | soc-run [SOCGEN_CONFIG=soc/configs/topology.yaml]' \
	  'make soc-fabric [SOCGEN_SIMULATOR=verilator|xsim]  # bundled two-clock fabric test' \
	  'make soc-test | soc-cdc-por | soc-regress [SOCGEN_SIMULATOR=verilator|xsim]' \
	  'make soc-workspace SOCGEN_INPUTS=/path/to/package [SOCGEN_WORKSPACE=local]' \
	  'In a populated workspace:' \
	  'make soc-run SOCGEN_PROJECT=soc/projects/project.yaml [SOCGEN_SIMULATOR=verilator|xsim]' \
	  'make soc-regress SOCGEN_MATRIX=soc/matrices/cases.yaml [SOCGEN_REGRESSION_TIER=quick|merge|release]' \
	  'make soc-defconfig soc-kconfig-generate | soc-menuconfig | soc-kconfig-check' \
	  'make soc-release SOCGEN_PROJECT=... SOCGEN_ALLOCATION_LOCK=...'

soc-workspace:
	$(PYTHON) tools/socgen/prepare_workspace.py "$(SOCGEN_INPUTS)" "$(SOCGEN_WORKSPACE)"

soc-fabric:
	$(MAKE) soc-run SOCGEN_PROJECT= SOCGEN_CONFIG=soc/configs/fabric.yaml SOCGEN_OUT=build/socgen/generated/fabric

ifeq ($(strip $(SOCGEN_PROJECT)),)
soc-generate:
	$(SOCGEN) --config "$(SOCGEN_CONFIG)" --out "$(SOCGEN_OUT)"

soc-verify:
	$(SOCGEN) --verify "$(SOCGEN_OUT)"

soc-run: soc-generate
	$(SOCGEN) --verify "$(SOCGEN_OUT)"
	bash tools/socgen/runtime/run_topology.sh "$(SOCGEN_SIMULATOR)" "$(SOCGEN_OUT)"
else
soc-generate:
	$(SOCGEN) lock --project "$(SOCGEN_PROJECT)" --lock "$(SOCGEN_ALLOCATION_LOCK)"
	$(SOCGEN) generate --project "$(SOCGEN_PROJECT)" --lock "$(SOCGEN_ALLOCATION_LOCK)" --out "$(SOCGEN_OUT)"

soc-verify:
	$(SOCGEN) verify --out "$(SOCGEN_OUT)"

soc-run:
	bash tools/socgen/runtime/run_project_boot.sh "$(SOCGEN_SIMULATOR)" \
		"$(SOCGEN_PROJECT)" "$(SOCGEN_RUN_OUT)" "$(SOCGEN_ALLOCATION_LOCK)"
endif

soc-checkers:
	bash tools/socgen/runtime/test_checkers.sh "$(SOCGEN_SIMULATOR)"

soc-cdc-por:
	bash tools/socgen/runtime/test_cdc_por.sh "$(SOCGEN_SIMULATOR)"

soc-test:
	@set -e; count=0; for test in tools/socgen/tests/*/test_*.rb; do \
	  ruby "$$test"; count=$$((count+1)); \
	done; echo "SOCGEN_TEST_PASS files=$$count"

ifeq ($(strip $(SOCGEN_MATRIX)),)
soc-regress: soc-test soc-checkers soc-cdc-por soc-run
else
soc-regress:
	ruby tools/socgen/regression/run_project_matrix.rb "$(SOCGEN_MATRIX)" \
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
	ruby tools/socgen/verify_soc_release.rb "$(SOCGEN_RELEASE)"
