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
#include <map>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

#include "Vmbist_bisr_harness.h"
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
    std::vector<int> extra_sa1;   // them cac o SA1 (bit 0) de test nhieu loi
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
    std::map<int, int> fail_log;  // dia chi loi -> cac bit sai (OR lai)
    // Pass 2 (sau khi sua)
    bool     repaired_ok  = false;
    bool     unrepairable = false;
    int      spare_used   = 0;
};

static inline void tick_clock(Vmbist_bisr_harness* dut,
                              uint8_t mem[DEPTH],
                              uint8_t& dout_reg,
                              const FaultConfig& fc,
                              int& reads,
                              int& writes) {
    // Capture inputs before posedge (matching Verilog NBA semantics)
    bool    cs;
    bool    we;
    uint8_t addr;
    uint8_t din;

    // Feed current registered dout into DUT before posedge
    dut->main_dout = dout_reg;
    dut->eval();
    // SRAM chinh nhin thay cs sau khoi BISR
    cs   = dut->main_cs;
    we   = dut->main_we;
    addr = dut->main_addr;
    din  = dut->main_din;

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
            for (int a : fc.extra_sa1)
                if (addr == a) wdata |= 1u;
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
            for (int a : fc.extra_sa1)
                if (addr == a) rdata |= 1u;
            dout_reg = rdata;
        }
    }

    // Falling edge
    dut->clk = 0;
    dut->eval();
}

// Chay 1 lan March C-, ghi lai moi dia chi loi
static bool run_pass(Vmbist_bisr_harness* dut, const FaultConfig& fc,
                     uint8_t* mem, uint8_t& dout_reg, RunResult& res) {
    dut->test_start = 1;
    tick_clock(dut, mem, dout_reg, fc, res.reads, res.writes);
    dut->test_start = 0;

    const int MAX_CYCLES = 10000;
    for (int cyc = 0; cyc < MAX_CYCLES; ++cyc) {
        if (dut->fail_valid) res.fail_log[dut->fail_addr] |= dut->fail_mask;
        if (dut->test_done) return true;
        tick_clock(dut, mem, dout_reg, fc, res.reads, res.writes);
    }
    return false;
}

static RunResult run_march_c_minus(Vmbist_bisr_harness* dut, const FaultConfig& fc) {
    uint8_t mem[DEPTH];
    std::memset(mem, 0, sizeof(mem));
    uint8_t dout_reg = 0;
    RunResult res;
    int r2 = 0, w2 = 0;

    // Reset DUT
    dut->rst_n      = 0;
    dut->test_start = 0;
    dut->bira_clear = 0;
    dut->bira_en    = 1;   // pass 1: ghi nhan dia chi loi
    dut->repair_en  = 0;
    dut->main_dout  = 0;
    for (int i = 0; i < 3; ++i)
        tick_clock(dut, mem, dout_reg, fc, res.reads, res.writes);
    dut->rst_n = 1;
    tick_clock(dut, mem, dout_reg, fc, res.reads, res.writes);

    if (!run_pass(dut, fc, mem, dout_reg, res)) {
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

    // 2 nhip: ve IDLE va de BIRA nhan xung fail_valid cuoi
    tick_clock(dut, mem, dout_reg, fc, r2, w2);
    tick_clock(dut, mem, dout_reg, fc, r2, w2);

    // Pass 2: bat sua loi va test lai
    dut->bira_en   = 0;
    dut->repair_en = 1;
    RunResult second;
    bool finished     = run_pass(dut, fc, mem, dout_reg, second);
    res.repaired_ok   = finished && !dut->test_fail;
    res.unrepairable  = dut->unrepairable;
    res.spare_used    = dut->spare_used;
    return res;
}

// Vi du: in chi tiet dia chi, bit va loai loi
static void print_demo(Vmbist_bisr_harness* dut) {
    static const char* NAMES[] = {"NONE", "SA0/TF-up", "SA1", "TF-down", "COUPLING", "UNKNOWN"};
    FaultConfig fc;
    fc.type = FT_SA0; fc.addr = 0x3C; fc.bit = 5;
    fc.extra_sa1 = {0x10, 0xA0};
    RunResult r = run_march_c_minus(dut, fc);
    std::printf("--- DEMO: 3 o loi ---\n");
    for (const auto& e : r.fail_log)
        std::printf("  dia chi loi 0x%02X  bit sai 0x%02X\n", e.first, e.second);
    std::printf("  o loi dau tien: 0x%02X loai %s syndrome 0x%02X\n",
                r.first_addr, NAMES[r.fail_type], r.syndrome);
    std::printf("  BISR: dung %d/4 o du phong, test lai %s\n",
                r.spare_used, r.repaired_ok ? "PASS" : "FAIL");
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    auto* dut = new Vmbist_bisr_harness;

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
                  r.fail_type == CLS_NONE && r.reads == 5 * DEPTH && r.writes == 5 * DEPTH &&
                  r.repaired_ok && r.spare_used == 0;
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
                bool cls_ok = loc_ok && (r.fail_type == sp.expected_cls) &&
                              r.fail_log.size() == 1 && r.repaired_ok && r.spare_used == 1;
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
                bool cls_ok = loc_ok && (r.fail_type == CLS_COUPLING) &&
                              r.repaired_ok && r.spare_used == 1;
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

    // 4. Nhieu o loi: <= 4 sua duoc, 5 o thi unrepairable
    for (int n = 2; n <= 5; ++n) {
        FaultConfig fc;
        for (int i = 0; i < n; ++i) fc.extra_sa1.push_back(17 + 50 * i);
        RunResult r = run_march_c_minus(dut, fc);
        bool ok = !r.timed_out && (int)r.fail_log.size() == n &&
                  (n <= 4 ? (r.repaired_ok && !r.unrepairable)
                          : (!r.repaired_ok && r.unrepairable));
        total_cases++;
        if (ok) total_pass++; else total_err++;
        std::printf("[%-4s] MULTI %d o loi: spare=%d unrepairable=%d\n",
                    ok ? "PASS" : "FAIL", n, r.spare_used, r.unrepairable);
        csv << "MULTI_" << n << ",1," << (ok ? 1 : 0) << "," << (ok ? 1 : 0) << "," << (ok ? 0 : 1) << "\n";
    }

    print_demo(dut);

    csv.close();
    std::printf("==================================================================\n");
    std::printf("  TOTAL: %lld/%lld PASSED (errors = %lld) | Report: exhaustive_report.csv\n",
                total_pass, total_cases, total_err);
    std::printf("==================================================================\n");

    delete dut;
    return (total_err == 0) ? 0 : 1;
}
