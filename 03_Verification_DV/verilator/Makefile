# ============================================================================
# Makefile for Verilator Lint & Exhaustive Bit-by-Bit MBIST Verification
# Usage (in Linux / WSL / LibreLane nix-shell):
#   make lint   -> Strict Verilator -Wall lint check (same check LibreLane runs!)
#   make run    -> Compile C++ (-O3) and run all exhaustive test cases
#   make clean  -> Remove build artifacts
# ============================================================================
RTL_DIR := ../../02_MBIST_DFT/MBIST_rtl
OBJ_DIR := obj_dir
BIN     := $(OBJ_DIR)/Vmbist_bisr_harness
SRCS    := mbist_bisr_harness.v $(RTL_DIR)/mbist_controller.v $(RTL_DIR)/sram_bisr_wrapper.v

.PHONY: all lint build run clean

all: lint run

lint:
	verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY --top-module mbist_bisr_harness $(SRCS)
	@echo "[OK] Verilator -Wall lint PASSED"

build:
	verilator --cc --exe --build -j 0 -Wall -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
		-CFLAGS "-O3 -std=c++17" \
		--Mdir $(OBJ_DIR) \
		--top-module mbist_bisr_harness \
		$(SRCS) sim_main.cpp

run: build
	./$(BIN)

clean:
	rm -rf $(OBJ_DIR) exhaustive_report.csv
