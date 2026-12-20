// ============================================================================
// Module : mbist_controller (V3 - Verilator-Clean + Fault Classifier)
// Project: SRAM MBIST Controller (March C- 10N Algorithm)
// Base   : Upgraded directly from commit 781b394 (keeps full port compatibility)
//
// Upgrades:
//   1. 100% Verilator -Wall / LibreLane lint-clean (zero WIDTHEXPAND warnings)
//   2. 5-bit March Syndrome accumulator (first_fail_syndrome) & automatic
//      Fault Type Classifier (first_fail_type):
//        - FT_NONE      (3'd0): Clean
//        - FT_SA0_TF_UP (3'd1): Stuck-at-0 or TF(0->1)   [syndrome = 5'b01010]
//        - FT_SA1       (3'd2): Stuck-at-1               [syndrome = 5'b10101]
//        - FT_TF_DOWN   (3'd3): Transition Fault (1->0)  [syndrome = 5'b10100]
//        - FT_COUPLING  (3'd4): Coupling / Multi-pattern [other non-zero]
//   3. test_busy status flag for safe MUX / BISR handshaking
// ============================================================================
module mbist_controller #(
    parameter ADDR_WIDTH = 8,
    parameter DATA_WIDTH = 8,
    parameter CNT_WIDTH  = 16
)(
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  test_start,

    // SRAM 1RW interface
    output wire                  mbist_cs,
    output wire                  mbist_we,
    output wire [ADDR_WIDTH-1:0] mbist_addr,
    output wire [DATA_WIDTH-1:0] mbist_din,
    input  wire [DATA_WIDTH-1:0] sram_dout,

    // Status
    output wire                  test_busy,
    output wire                  test_done,
    output reg                   test_fail,

    // Real-time fail event bus (pulses 1 cycle for every failing read)
    output reg                   fail_valid,
    output reg  [ADDR_WIDTH-1:0] fail_addr,
    output reg  [DATA_WIDTH-1:0] fail_mask,
    output reg  [2:0]            fail_op,

    // First-fail latched diagnosis & total fail counter
    output reg  [ADDR_WIDTH-1:0] first_fail_addr,
    output reg  [DATA_WIDTH-1:0] first_fail_mask,
    output reg  [2:0]            first_fail_op,
    output reg  [4:0]            first_fail_syndrome, // {M5,M4,M3,M2,M1}
    output reg  [2:0]            first_fail_type,     // Classified fault type
    output reg  [CNT_WIDTH-1:0]  fail_count
);

    // Read operation codes (fail_op / first_fail_op)
    localparam [2:0]
        OP_M1_R0 = 3'd0,
        OP_M2_R1 = 3'd1,
        OP_M3_R0 = 3'd2,
        OP_M4_R1 = 3'd3,
        OP_M5_R0 = 3'd4;

    // Classified fault types (first_fail_type)
    localparam [2:0]
        FT_NONE      = 3'd0,
        FT_SA0_TF_UP = 3'd1,
        FT_SA1       = 3'd2,
        FT_TF_DOWN   = 3'd3,
        FT_COUPLING  = 3'd4;

    localparam [ADDR_WIDTH-1:0] A_MAX = {ADDR_WIDTH{1'b1}};
    localparam [ADDR_WIDTH-1:0] A_MIN = {ADDR_WIDTH{1'b0}};
    localparam [ADDR_WIDTH-1:0] A_ONE = {{(ADDR_WIDTH-1){1'b0}}, 1'b1};
    localparam [CNT_WIDTH-1:0]  C_MAX = {CNT_WIDTH{1'b1}};
    localparam [CNT_WIDTH-1:0]  C_ONE = {{(CNT_WIDTH-1){1'b0}}, 1'b1};
    localparam [DATA_WIDTH-1:0] D0    = {DATA_WIDTH{1'b0}};
    localparam [DATA_WIDTH-1:0] D1    = {DATA_WIDTH{1'b1}};

    localparam [3:0]
        ST_IDLE   = 4'd0,
        ST_M0_W0  = 4'd1,   // M0: up   (w0)
        ST_M1_R0  = 4'd2,   // M1: up   (r0)
        ST_M1_W1  = 4'd3,   // M1: up   (w1)
        ST_M2_R1  = 4'd4,   // M2: up   (r1)
        ST_M2_W0  = 4'd5,   // M2: up   (w0)
        ST_M3_R0  = 4'd6,   // M3: down (r0)
        ST_M3_W1  = 4'd7,   // M3: down (w1)
        ST_M4_R1  = 4'd8,   // M4: down (r1)
        ST_M4_W0  = 4'd9,   // M4: down (w0)
        ST_M5_R0  = 4'd10,  // M5: up   (r0)
        ST_M5_CHK = 4'd11,  // Wait for final M5 read comparison
        ST_DONE   = 4'd12;

    reg [3:0]            state, next_state;
    reg [ADDR_WIDTH-1:0] addr_q, addr_n;

    // 1-cycle read-compare pipeline (matches 1-cycle registered SRAM dout)
    reg                  exp_valid_q;
    reg [DATA_WIDTH-1:0] exp_data_q;
    reg [ADDR_WIDTH-1:0] addr_d1;
    reg [2:0]            op_d1;

    // ------------------------------------------------------------------------
    // State decode -> SRAM control signals
    // ------------------------------------------------------------------------
    wire st_write = (state == ST_M0_W0) || (state == ST_M1_W1) ||
                    (state == ST_M2_W0) || (state == ST_M3_W1) ||
                    (state == ST_M4_W0);

    wire st_read  = (state == ST_M1_R0) || (state == ST_M2_R1) ||
                    (state == ST_M3_R0) || (state == ST_M4_R1) ||
                    (state == ST_M5_R0);

    assign mbist_cs   = st_write | st_read;
    assign mbist_we   = st_write;
    assign mbist_addr = addr_q;
    assign mbist_din  = ((state == ST_M1_W1) || (state == ST_M3_W1)) ? D1 : D0;

    wire [DATA_WIDTH-1:0] exp_data_now =
        ((state == ST_M2_R1) || (state == ST_M4_R1)) ? D1 : D0;

    wire [2:0] op_now = (state == ST_M1_R0) ? OP_M1_R0 :
                        (state == ST_M2_R1) ? OP_M2_R1 :
                        (state == ST_M3_R0) ? OP_M3_R0 :
                        (state == ST_M4_R1) ? OP_M4_R1 : OP_M5_R0;

    assign test_done = (state == ST_DONE);
    assign test_busy = (state != ST_IDLE) && (state != ST_DONE);

    // One-hot bit for op_d1 (avoids variable shift width warnings in Verilator)
    reg [4:0] op_d1_onehot;
    always @(*) begin
        case (op_d1)
            OP_M1_R0: op_d1_onehot = 5'b00001;
            OP_M2_R1: op_d1_onehot = 5'b00010;
            OP_M3_R0: op_d1_onehot = 5'b00100;
            OP_M4_R1: op_d1_onehot = 5'b01000;
            OP_M5_R0: op_d1_onehot = 5'b10000;
            default:  op_d1_onehot = 5'b00000;
        endcase
    end

    // Fault dictionary decoder (maps 5-bit March C- syndrome -> fault class)
    always @(*) begin
        if (!test_fail) begin
            first_fail_type = FT_NONE;
        end else begin
            case (first_fail_syndrome)
                5'b01010: first_fail_type = FT_SA0_TF_UP; // M2_R1 & M4_R1
                5'b10101: first_fail_type = FT_SA1;       // M1_R0, M3_R0, M5_R0
                5'b10100: first_fail_type = FT_TF_DOWN;   // M3_R0 & M5_R0 (M1 OK)
                default:  first_fail_type = FT_COUPLING;  // Asymmetric / CF
            endcase
        end
    end

    // ------------------------------------------------------------------------
    // Next-state and next-address combinational logic
    // ------------------------------------------------------------------------
    always @(*) begin
        next_state = state;
        addr_n     = addr_q;
        case (state)
            ST_IDLE: begin
                addr_n = A_MIN;
                if (test_start)
                    next_state = ST_M0_W0;
            end

            ST_M0_W0: begin
                if (addr_q == A_MAX) begin
                    next_state = ST_M1_R0;
                    addr_n     = A_MIN;
                end else
                    addr_n = addr_q + A_ONE;
            end

            ST_M1_R0: next_state = ST_M1_W1;
            ST_M1_W1: begin
                if (addr_q == A_MAX) begin
                    next_state = ST_M2_R1;
                    addr_n     = A_MIN;
                end else begin
                    next_state = ST_M1_R0;
                    addr_n     = addr_q + A_ONE;
                end
            end

            ST_M2_R1: next_state = ST_M2_W0;
            ST_M2_W0: begin
                if (addr_q == A_MAX)
                    next_state = ST_M3_R0;
                else begin
                    next_state = ST_M2_R1;
                    addr_n     = addr_q + A_ONE;
                end
            end

            ST_M3_R0: next_state = ST_M3_W1;
            ST_M3_W1: begin
                if (addr_q == A_MIN) begin
                    next_state = ST_M4_R1;
                    addr_n     = A_MAX;
                end else begin
                    next_state = ST_M3_R0;
                    addr_n     = addr_q - A_ONE;
                end
            end

            ST_M4_R1: next_state = ST_M4_W0;
            ST_M4_W0: begin
                if (addr_q == A_MIN) begin
                    next_state = ST_M5_R0;
                    addr_n     = A_MIN;
                end else begin
                    next_state = ST_M4_R1;
                    addr_n     = addr_q - A_ONE;
                end
            end

            ST_M5_R0: begin
                if (addr_q == A_MAX)
                    next_state = ST_M5_CHK;
                else
                    addr_n = addr_q + A_ONE;
            end

            ST_M5_CHK: next_state = ST_DONE;

            ST_DONE: begin
                if (!test_start)
                    next_state = ST_IDLE;
            end

            default: next_state = ST_IDLE;
        endcase
    end

    // ------------------------------------------------------------------------
    // Sequential registers
    // ------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state               <= ST_IDLE;
            addr_q              <= A_MIN;
            exp_valid_q         <= 1'b0;
            exp_data_q          <= D0;
            addr_d1             <= A_MIN;
            op_d1               <= OP_M1_R0;
            test_fail           <= 1'b0;
            fail_valid          <= 1'b0;
            fail_addr           <= A_MIN;
            fail_mask           <= D0;
            fail_op             <= OP_M1_R0;
            first_fail_addr     <= A_MIN;
            first_fail_mask     <= D0;
            first_fail_op       <= OP_M1_R0;
            first_fail_syndrome <= 5'b00000;
            fail_count          <= {CNT_WIDTH{1'b0}};
        end else begin
            state       <= next_state;
            addr_q      <= addr_n;
            exp_valid_q <= st_read;
            exp_data_q  <= exp_data_now;
            addr_d1     <= addr_q;
            op_d1       <= op_now;

            fail_valid  <= 1'b0;

            if (state == ST_IDLE && test_start) begin
                test_fail           <= 1'b0;
                fail_count          <= {CNT_WIDTH{1'b0}};
                first_fail_addr     <= A_MIN;
                first_fail_mask     <= D0;
                first_fail_op       <= OP_M1_R0;
                first_fail_syndrome <= 5'b00000;
            end else if (exp_valid_q) begin
                if (sram_dout == exp_data_q) begin
                    // Match: do nothing
                end else begin
                    test_fail  <= 1'b1;
                    fail_valid <= 1'b1;
                    fail_addr  <= addr_d1;
                    fail_mask  <= sram_dout ^ exp_data_q;
                    fail_op    <= op_d1;

                    if (!test_fail) begin
                        first_fail_addr     <= addr_d1;
                        first_fail_mask     <= sram_dout ^ exp_data_q;
                        first_fail_op       <= op_d1;
                        first_fail_syndrome <= op_d1_onehot;
                    end else if (addr_d1 == first_fail_addr) begin
                        first_fail_syndrome <= first_fail_syndrome | op_d1_onehot;
                    end

                    if (fail_count != C_MAX)
                        fail_count <= fail_count + C_ONE;
                end
            end
        end
    end

`ifndef SYNTHESIS
`ifndef VERILATOR
    reg [79:0] state_name;
    always @(*) begin
        case (state)
            ST_IDLE   : state_name = "IDLE";
            ST_M0_W0  : state_name = "M0_w0";
            ST_M1_R0  : state_name = "M1_r0";
            ST_M1_W1  : state_name = "M1_w1";
            ST_M2_R1  : state_name = "M2_r1";
            ST_M2_W0  : state_name = "M2_w0";
            ST_M3_R0  : state_name = "M3_r0";
            ST_M3_W1  : state_name = "M3_w1";
            ST_M4_R1  : state_name = "M4_r1";
            ST_M4_W0  : state_name = "M4_w0";
            ST_M5_R0  : state_name = "M5_r0";
            ST_M5_CHK : state_name = "M5_chk";
            ST_DONE   : state_name = "DONE";
            default   : state_name = "UNKNOWN";
        endcase
    end
`endif
`endif

endmodule
