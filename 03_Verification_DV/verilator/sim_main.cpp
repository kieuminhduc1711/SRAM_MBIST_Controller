// ============================================================================
// Verilator Exhaustive Bit-by-Bit Verification Harness for mbist_controller V3
//
// Sweeps:
//   1. Clean SRAM (0 faults): checks PASS + 1280R / 1280W + fail_count == 0
//   2. 100% ALL 256 addresses x ALL 8 bits = 2,048 bits x 4 single-cell faults:
//        - SA0     (2,048 cases) -> expects first_fail_type == FT_SA0_TF_UP (1)
//        - SA1     (2,048 cases) -> expects first_fail_type == FT_SA1       (2)
//        - TF_UP   (2,048 cases) -> expects first_fail_type == FT_SA0_TF_UP (1)
//        - TF_DOWN (2,048 cases) -> expects first_fail_type == FT_TF_DOWN   (3)
//   3. Coupling Faults (CFin, CFid->0, CFid->1) in BOTH directions
//      (aggr < victim and aggr > victim) across all 8 bits:
//        - Expects 100% detection + first_fail_type == FT_COUPLING (4)
//
// Outputs:
//   - Console coverage summary
//   - exhaustive_report.csv (per-fault-class pass/detect/classify stats)
// ============================================================================
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

#include "Vmbist_controller.h"
#include "verilated.h"

static constexpr int ADDR_WIDTH = 8;
static constexpr int DATA_WIDTH = 8;
static constexpr int DEPTH      = 1 << ADDR_WIDTH; // 256

enum FaultType {
    FT_CLEAN  = 0,
    FT_SA0    = 1,
    FT_SA1    = 2,
    FT_TF_UP  = 3,
    FT_TF_DN  = 4,
    FT_CF_IN  = 5,
    FT_CF_ID0 = 6,
    FT_CF_ID1 = 7
};

// Matches mbist_controller.v first_fail_type localparams
enum ClassifiedType {
    CLS_NONE      = 0,
    CLS_SA0_TF_UP = 1,
    CLS_SA1       = 2,
    CLS_TF_DOWN   = 3,
    CLS_COUPLING  = 4
};

struct FaultConfig {
    FaultType type  = FT_CLEAN;
    int       addr  = 0;
    int       bit   = 0;
    int       aggr  = 0;
};

struct RunResult {
    bool     timed_out   = false;
    bool     test_fail   = false;
    uint8_t  first_addr  = 0;
    uint8_t  first_mask  = 0;
    uint8_t  first_op    = 0;
    uint8_t  syndrome    = 0;
    uint8_t  fail_type   = 0;
    uint16_t fail_count  = 0;
    int      reads       = 0;
    int      writes      = 0;
};

static inline void tick_clock(Vmbist_controller* dut,
                              uint8_t mem[DEPTH],
                              uint8_t& dout_reg,
                              const FaultConfig& fc,
                              int& reads,
                              int& writes) {
    // Capture inputs before posedge (matching Verilog NBA semantics)
    bool    cs   = dut->mbist_cs;
    bool    we   = dut->mbist_we;
    uint8_t addr = dut->mbist_addr;
    uint8_t din  = dut->mbist_din;

    // Feed current registered dout into DUT before posedge
    dut->sram_dout = dout_reg;

    // Rising edge
    dut->clk = 1;
    dut->eval();

    // Update SRAM behavioral + fault model on posedge
    if (dut->rst_n && cs) {
        uint8_t mask = static_cast<uint8_t>(1u << fc.bit);
        if (we) {
            writes++;
            uint8_t wdata   = din;
            bool    old_bit = (mem[addr] & mask) != 0;

            if (addr == fc.addr) {
                switch (fc.type) {
                    case FT_SA0:   wdata &= ~mask; break;
                    case FT_SA1:   wdata |=  mask; break;
                    case FT_TF_UP: if (!old_bit && ((din & mask) != 0)) wdata &= ~mask; break;
                    case FT_TF_DN: if ( old_bit && ((din & mask) == 0)) wdata |=  mask; break;
                    default: break;
                }
            }
            mem[addr] = wdata;

            // Coupling: aggressor 0 -> 1 transition affects victim
            if (fc.type >= FT_CF_IN && addr == fc.aggr && !old_bit && ((wdata & mask) != 0)) {
                switch (fc.type) {
                    case FT_CF_IN:  mem[fc.addr] ^= mask;  break;
                    case FT_CF_ID0: mem[fc.addr] &= ~mask; break;
                    case FT_CF_ID1: mem[fc.addr] |=  mask; break;
                    default: break;
                }
            }
        } else {
            reads++;
            uint8_t rdata = mem[addr];
            if (addr == fc.addr) {
                if (fc.type == FT_SA0) rdata &= ~mask;
                if (fc.type == FT_SA1) rdata |=  mask;
            }
            dout_reg = rdata;
        }
    }

    // Falling edge
    dut->clk = 0;
    dut->eval();
}

static RunResult run_march_c_minus(Vmbist_controller* dut, const FaultConfig& fc) {
    uint8_t mem[DEPTH];
    std::memset(mem, 0, sizeof(mem));
    uint8_t dout_reg = 0;
    RunResult res;

    // Reset DUT
    dut->rst_n      = 0;
    dut->test_start = 0;
    dut->sram_dout  = 0;
    for (int i = 0; i < 3; ++i)
        tick_clock(dut, mem, dout_reg, fc, res.reads, res.writes);

    dut->rst_n = 1;
    tick_clock(dut, mem, dout_reg, fc, res.reads, res.writes);

    // 1-cycle start pulse
    dut->test_start = 1;
    tick_clock(dut, mem, dout_reg, fc, res.reads, res.writes);
    dut->test_start = 0;

    // Run until test_done (expected ~2562 cycles)
    const int MAX_CYCLES = 10000;
    int cyc = 0;
    while (!dut->test_done && cyc < MAX_CYCLES) {
        tick_clock(dut, mem, dout_reg, fc, res.reads, res.writes);
        cyc++;
    }

    if (!dut->test_done) {
        res.timed_out = true;
        return res;
    }

    res.test_fail  = (dut->test_fail != 0);
    res.first_addr = dut->first_fail_addr;
    res.first_mask = dut->first_fail_mask;
    res.first_op   = dut->first_fail_op;
    res.syndrome   = dut->first_fail_syndrome;
    res.fail_type  = dut->first_fail_type;
    res.fail_count = dut->fail_count;
    return res;
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    auto* dut = new Vmbist_controller;

    long long total_cases = 0;
    long long total_pass  = 0;
    long long total_err   = 0;

    std::ofstream csv("exhaustive_report.csv");
    csv << "fault_class,total_cases,detected_and_exact_loc,classified_exact,errors\n";

    std::printf("==================================================================\n");
    std::printf("  VERILATOR EXHAUSTIVE BIT-BY-BIT MBIST VERIFICATION (%dx%d)\n", DEPTH, DATA_WIDTH);
    std::printf("==================================================================\n");

    // 1. Clean SRAM
    {
        FaultConfig fc{FT_CLEAN, 0, 0, 0};
        RunResult r = run_march_c_minus(dut, fc);
        bool ok = !r.timed_out && !r.test_fail && r.fail_count == 0 &&
                  r.fail_type == CLS_NONE && r.reads == 5 * DEPTH && r.writes == 5 * DEPTH;
        total_cases++;
        if (ok) total_pass++; else total_err++;
        std::printf("[%-4s] CLEAN SRAM   : reads=%d writes=%d fail=%d count=%d\n",
                    ok ? "PASS" : "FAIL", r.reads, r.writes, r.test_fail, r.fail_count);
        csv << "CLEAN,1," << (ok ? 1 : 0) << "," << (ok ? 1 : 0) << "," << (ok ? 0 : 1) << "\n";
    }

    // 2. Exhaustive Single-Cell Sweep: ALL 256 addresses x ALL 8 bits
    struct SingleSpec {
        const char*    name;
        FaultType      ft;
        ClassifiedType expected_cls;
    };
    SingleSpec singles[] = {
        {"SA0",     FT_SA0,   CLS_SA0_TF_UP},
        {"SA1",     FT_SA1,   CLS_SA1},
        {"TF_UP",   FT_TF_UP, CLS_SA0_TF_UP},
        {"TF_DOWN", FT_TF_DN, CLS_TF_DOWN}
    };

    for (const auto& sp : singles) {
        int cases = 0, exact_loc = 0, exact_cls = 0, errs = 0;
        for (int addr = 0; addr < DEPTH; ++addr) {
            for (int bit = 0; bit < DATA_WIDTH; ++bit) {
                FaultConfig fc{sp.ft, addr, bit, 0};
                RunResult r = run_march_c_minus(dut, fc);
                cases++;
                total_cases++;
                bool loc_ok = !r.timed_out && r.test_fail &&
                              (r.first_addr == addr) &&
                              (r.first_mask == (1u << bit));
                bool cls_ok = loc_ok && (r.fail_type == sp.expected_cls);
                if (loc_ok) exact_loc++;
                if (cls_ok) { exact_cls++; total_pass++; }
                else {
                    errs++; total_err++;
                    if (errs <= 5) {
                        std::printf("  [ERR] %s addr=0x%02X bit=%d -> fail=%d got_addr=0x%02X got_mask=0x%02X syn=0x%02X cls=%d\n",
                                    sp.name, addr, bit, r.test_fail, r.first_addr, r.first_mask, r.syndrome, r.fail_type);
                    }
                }
            }
        }
        std::printf("[%-4s] %-12s : %d/%d exact addr+bit, %d/%d exact fault-class\n",
                    (errs == 0) ? "PASS" : "FAIL", sp.name, exact_loc, cases, exact_cls, cases);
        csv << sp.name << "," << cases << "," << exact_loc << "," << exact_cls << "," << errs << "\n";
    }

    // 3. Coupling Fault Sweep (both aggr < victim and aggr > victim, all 8 bits)
    struct CfSpec { const char* name; FaultType ft; };
    CfSpec cfs[] = {
        {"CF_IN",  FT_CF_IN},
        {"CF_ID0", FT_CF_ID0},
        {"CF_ID1", FT_CF_ID1}
    };
    const std::pair<int, int> pairs[] = {
        {0, 1}, {1, 0}, {5, 10}, {200, 20}, {127, 128}, {255, 254}, {0, 255}, {255, 0}
    };

    for (const auto& cf : cfs) {
        int cases = 0, exact_loc = 0, exact_cls = 0, errs = 0;
        for (const auto& pr : pairs) {
            int aggr = pr.first;
            int vict = pr.second;
            for (int bit = 0; bit < DATA_WIDTH; ++bit) {
                FaultConfig fc{cf.ft, vict, bit, aggr};
                RunResult r = run_march_c_minus(dut, fc);
                cases++;
                total_cases++;
                bool loc_ok = !r.timed_out && r.test_fail &&
                              (r.first_addr == vict) &&
                              (r.first_mask == (1u << bit));
                bool cls_ok = loc_ok && (r.fail_type == CLS_COUPLING);
                if (loc_ok) exact_loc++;
                if (cls_ok) { exact_cls++; total_pass++; }
                else {
                    errs++; total_err++;
                    if (errs <= 5) {
                        std::printf("  [ERR] %s aggr=0x%02X vict=0x%02X bit=%d -> fail=%d got_addr=0x%02X syn=0x%02X cls=%d\n",
                                    cf.name, aggr, vict, bit, r.test_fail, r.first_addr, r.syndrome, r.fail_type);
                    }
                }
            }
        }
        std::printf("[%-4s] %-12s : %d/%d exact addr+bit, %d/%d classified CF\n",
                    (errs == 0) ? "PASS" : "FAIL", cf.name, exact_loc, cases, exact_cls, cases);
        csv << cf.name << "," << cases << "," << exact_loc << "," << exact_cls << "," << errs << "\n";
    }

    csv.close();
    std::printf("==================================================================\n");
    std::printf("  TOTAL: %lld/%lld PASSED (errors = %lld) | Report: exhaustive_report.csv\n",
                total_pass, total_cases, total_err);
    std::printf("==================================================================\n");

    delete dut;
    return (total_err == 0) ? 0 : 1;
}
