# ============================================================================
# Makefile for Verilator Lint & Exhaustive Bit-by-Bit MBIST Verification
# Usage (in Linux / WSL / LibreLane nix-shell):
#   make lint   -> Strict Verilator -Wall lint check (same check LibreLane runs!)
#   make run    -> Compile C++ (-O3) and run all 8,385 exhaustive test cases
#   make clean  -> Remove build artifacts
# ============================================================================
RTL_DIR := ../../02_MBIST_DFT/MBIST_rtl
OBJ_DIR := obj_dir
BIN     := $(OBJ_DIR)/Vmbist_controller

.PHONY: all lint build run clean

all: lint run

lint:
	verilator --lint-only -Wall --top-module mbist_controller $(RTL_DIR)/mbist_controller.v
	@echo "[OK] Verilator -Wall lint PASSED with 0 warnings!"

build:
	verilator --cc --exe --build -j 0 -Wall \
		-CFLAGS "-O3 -std=c++17" \
		--Mdir $(OBJ_DIR) \
		--top-module mbist_controller \
		$(RTL_DIR)/mbist_controller.v sim_main.cpp

run: build
	./$(BIN)

clean:
	rm -rf $(OBJ_DIR) exhaustive_report.csv
