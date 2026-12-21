// Harness cho Verilator: MBIST + BISR, SRAM chinh (co chen loi) nam o C++
module mbist_bisr_harness (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       test_start,
    input  wire       bira_clear,
    input  wire       bira_en,
    input  wire       repair_en,

    output wire       main_cs,
    output wire       main_we,
    output wire [7:0] main_addr,
    output wire [7:0] main_din,
    input  wire [7:0] main_dout,

    output wire       test_done,
    output wire       test_fail,
    output wire       fail_valid,
    output wire [7:0] fail_addr,
    output wire [7:0] fail_mask,
    output wire [2:0] fail_op,
    output wire [7:0] first_fail_addr,
    output wire [7:0] first_fail_mask,
    output wire [2:0] first_fail_op,
    output wire [15:0] fail_count,
    output wire [4:0] first_fail_syndrome,
    output wire [2:0] first_fail_type,
    output wire [2:0] spare_used,
    output wire       unrepairable
);
    wire       cs, we;
    wire [7:0] addr, din, dout;

    mbist_controller u_mbist (
        .clk(clk), .rst_n(rst_n), .test_start(test_start),
        .mbist_cs(cs), .mbist_we(we), .mbist_addr(addr), .mbist_din(din),
        .sram_dout(dout), .test_done(test_done), .test_fail(test_fail),
        .fail_valid(fail_valid), .fail_addr(fail_addr),
        .fail_mask(fail_mask), .fail_op(fail_op),
        .first_fail_addr(first_fail_addr), .first_fail_mask(first_fail_mask),
        .first_fail_op(first_fail_op), .fail_count(fail_count),
        .first_fail_syndrome(first_fail_syndrome),
        .first_fail_type(first_fail_type)
    );

    sram_bisr_wrapper u_bisr (
        .clk(clk), .rst_n(rst_n),
        .bira_clear(bira_clear), .bira_en(bira_en), .repair_en(repair_en),
        .fail_valid(fail_valid), .fail_addr(fail_addr),
        .cs(cs), .we(we), .addr(addr), .din(din), .dout(dout),
        .main_cs(main_cs), .main_we(main_we), .main_addr(main_addr),
        .main_din(main_din), .main_dout(main_dout),
        .spare_used(spare_used), .repairable(), .unrepairable(unrepairable)
    );
endmodule
