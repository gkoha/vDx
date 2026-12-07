.PHONY: help submodules bootstrap-deps build-host build-guest deploy-guest \
        run-test-vm test-d3d12-smoke test-d3d12-present check

help:
	@echo "vDx targets:"
	@echo "  make submodules         - Initialize and update all host/guest Git submodules"
	@echo "  make bootstrap-deps     - Bootstrap local Linux build sysroot dependencies"
	@echo "  make build-host         - Build DXVK, vkd3d-proton, virglrenderer, and QEMU"
	@echo "  make build-guest        - Build and test-sign Win11 UMD/KMD on compile VM"
	@echo "  make deploy-guest       - Deploy signed Win11 driver to test VM and verify"
	@echo "  make run-test-vm        - Boot Win11 test VM with Neptune vGPU (VNC 127.0.0.1:5901)"
	@echo "  make test-d3d12-smoke   - Run headless D3D12 smoke test on test VM"
	@echo "  make test-d3d12-present - Run interactive D3D12 present smoke test on test VM"
	@echo "  make check              - Run shell/python syntax checks on repository scripts"

submodules:
	git submodule update --init --recursive

bootstrap-deps:
	python3 scripts/host/bootstrap-deps.py

build-host:
	scripts/host/build-host.sh

build-guest:
	scripts/guest/build-guest.sh

deploy-guest:
	scripts/guest/deploy-test.sh

run-test-vm:
	scripts/host/run-win11-vm.sh test

test-d3d12-smoke:
	tests/d3d12/run-d3d12-session1-test.sh --args '--headless'

test-d3d12-present:
	tests/d3d12/run-d3d12-session1-test.sh --args '--present --frames 30'

check:
	@for f in scripts/*.sh scripts/host/*.sh scripts/guest/*.sh tests/d3d12/*.sh; do \
		bash -n "$$f" || exit 1; \
	done
	python3 -m py_compile scripts/host/bootstrap-deps.py
	@echo "Syntax checks passed."
