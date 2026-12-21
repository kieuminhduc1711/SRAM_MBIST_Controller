// ============================================================================
// Module : sram_bisr_wrapper
// Purpose: Built-In Self-Repair (BISR + BIRA) wrapper using NUM_SPARE
//          redundant spare words. Connects directly to mbist_controller's
//          fail_valid / fail_addr bus.
//
// Operation Flow:
//   Pass 1 (bira_en=1, repair_en=0): Run MBIST. Every unique fail_addr is
//           allocated into remap_addr[0..NUM_SPARE-1]. If unique faulty
//           addresses > NUM_SPARE, unrepairable asserts HIGH.
//   Pass 2 (bira_en=0, repair_en=1): Re-run MBIST (or enter Normal mode).
//           Any read/write matching a valid remap_addr[i] is redirected to
//           spare_mem[i] instead of the faulty main SRAM cell -> PASS!
// ============================================================================
module sram_bisr_wrapper #(
    parameter ADDR_WIDTH = 8,
    parameter DATA_WIDTH = 8,
    parameter NUM_SPARE  = 4      // co dinh 4 (hit_slot 2 bit)
)(
    input  wire                  clk,
    input  wire                  rst_n,

    // BIRA / BISR control
    input  wire                  bira_clear,     // Clear remap table
    input  wire                  bira_en,        // 1: capture fail_addr into table
    input  wire                  repair_en,      // 1: redirect faulty addrs to spare
    input  wire                  fail_valid,     // From mbist_controller
    input  wire [ADDR_WIDTH-1:0] fail_addr,      // From mbist_controller

    // Upstream SRAM 1RW interface (from MBIST/Normal MUX)
    input  wire                  cs,
    input  wire                  we,
    input  wire [ADDR_WIDTH-1:0] addr,
    input  wire [DATA_WIDTH-1:0] din,
    output wire [DATA_WIDTH-1:0] dout,

    // Downstream main SRAM 1RW interface
    output wire                  main_cs,
    output wire                  main_we,
    output wire [ADDR_WIDTH-1:0] main_addr,
    output wire [DATA_WIDTH-1:0] main_din,
    input  wire [DATA_WIDTH-1:0] main_dout,

    // BISR Status
    output reg  [2:0]            spare_used,
    output wire                  repairable,
    output reg                   unrepairable
);

    reg                  remap_valid [0:NUM_SPARE-1];
    reg [ADDR_WIDTH-1:0] remap_addr  [0:NUM_SPARE-1];
    reg [DATA_WIDTH-1:0] spare_mem   [0:NUM_SPARE-1];

    // Check if incoming fail_addr already exists in remap table
    reg fail_already_mapped;
    integer i_chk;
    always @(*) begin
        fail_already_mapped = 1'b0;
        for (i_chk = 0; i_chk < NUM_SPARE; i_chk = i_chk + 1) begin
            if (remap_valid[i_chk] && (remap_addr[i_chk] == fail_addr))
                fail_already_mapped = 1'b1;
        end
    end

    // Check if current access addr hits a remapped spare slot
    reg                  addr_hit;
    reg [1:0]            hit_slot;
    integer i_hit;
    always @(*) begin
        addr_hit = 1'b0;
        hit_slot = 2'd0;
        if (repair_en) begin
            for (i_hit = 0; i_hit < NUM_SPARE; i_hit = i_hit + 1) begin
                if (remap_valid[i_hit] && (remap_addr[i_hit] == addr)) begin
                    addr_hit = 1'b1;
                    hit_slot = 2'(i_hit);
                end
            end
        end
    end

    // Downstream main SRAM sees cs only when NOT redirected to spare
    assign main_cs   = cs & ~addr_hit;
    assign main_we   = we;
    assign main_addr = addr;
    assign main_din  = din;

    // 1-cycle registered spare read to match main SRAM latency
    reg                  hit_d1;
    reg [DATA_WIDTH-1:0] spare_dout;

    assign dout       = hit_d1 ? spare_dout : main_dout;
    assign repairable = (spare_used > 3'd0) && !unrepairable;

    integer i_rst;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (i_rst = 0; i_rst < NUM_SPARE; i_rst = i_rst + 1) begin
                remap_valid[i_rst] <= 1'b0;
                remap_addr[i_rst]  <= {ADDR_WIDTH{1'b0}};
                spare_mem[i_rst]   <= {DATA_WIDTH{1'b0}};
            end
            spare_used   <= 3'd0;
            unrepairable <= 1'b0;
            hit_d1       <= 1'b0;
            spare_dout   <= {DATA_WIDTH{1'b0}};
        end else begin
            // 1. BIRA capture logic
            if (bira_clear) begin
                for (i_rst = 0; i_rst < NUM_SPARE; i_rst = i_rst + 1) begin
                    remap_valid[i_rst] <= 1'b0;
                    remap_addr[i_rst]  <= {ADDR_WIDTH{1'b0}};
                end
                spare_used   <= 3'd0;
                unrepairable <= 1'b0;
            end else if (bira_en && fail_valid && !fail_already_mapped) begin
                if (spare_used < NUM_SPARE[2:0]) begin
                    remap_valid[spare_used[1:0]] <= 1'b1;
                    remap_addr[spare_used[1:0]]  <= fail_addr;
                    spare_used                   <= spare_used + 3'd1;
                end else begin
                    unrepairable <= 1'b1;
                end
            end

            // 2. Spare memory read/write & output mux pipeline
            if (cs) begin
                if (addr_hit) begin
                    if (we) begin
                        spare_mem[hit_slot] <= din;
                    end else begin
                        spare_dout <= spare_mem[hit_slot];
                        hit_d1     <= 1'b1;
                    end
                end else begin
                    if (!we)
                        hit_d1 <= 1'b0;
                end
            end
        end
    end

endmodule
