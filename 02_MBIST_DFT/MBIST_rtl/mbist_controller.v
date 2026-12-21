// ============================================================================
// Module : mbist_controller
// Project: SRAM MBIST Controller (March C- Algorithm)
// Spec   : SRAM-SPEC-001 (1RW Synchronous SRAM 256x8)
// ============================================================================


module mbist_controller #(
    parameter ADDR_WIDTH = 8,
    parameter DATA_WIDTH = 8,
    parameter CNT_WIDTH  = 16      // do rong bo dem so lan doc sai
)(
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  test_start,

    // Giao tiep voi SRAM
    output wire                  mbist_cs,
    output wire                  mbist_we,
    output wire [ADDR_WIDTH-1:0] mbist_addr,
    output wire [DATA_WIDTH-1:0] mbist_din,
    input  wire [DATA_WIDTH-1:0] sram_dout,

    // Trang thai
    output wire                  test_done,
    output reg                   test_fail,

    // ---- Thong tin loi (moi) ----
    // Bus su kien loi: fail_valid = 1 xung 1 chu ky cho MOI lan doc sai
    //   (tre 1 chu ky so voi luc so sanh, cac tin hieu duoi day hop le cung luc)
    output reg                   fail_valid,
    output reg  [ADDR_WIDTH-1:0] fail_addr,      // dia chi o nho doc sai
    output reg  [DATA_WIDTH-1:0] fail_mask,      // bit = 1 la bit do sai
    output reg  [2:0]            fail_op,        // phep doc nao sai (OP_*)

    // Thong tin chot lai cua lan sai DAU TIEN va tong so lan sai
    output reg  [ADDR_WIDTH-1:0] first_fail_addr,
    output reg  [DATA_WIDTH-1:0] first_fail_mask,
    output reg  [2:0]            first_fail_op,
    output reg  [CNT_WIDTH-1:0]  fail_count,     // bao hoa o gia tri max

    // ---- Chan doan loi (cho o loi DAU TIEN, hop le khi test_done = 1) ----
    //   syndrome[0..4] = phep doc M1..M5 co sai hay khong (bit chan doan)
    output reg  [4:0]            first_fail_syndrome,
    //   0: khong loi, 1: SA0 hoac TF-up, 2: SA1, 3: TF-down,
    //   4: coupling,  5: khong xac dinh
    output reg  [2:0]            first_fail_type
);

    // Ma phep doc (fail_op / first_fail_op)
    localparam [2:0]
        OP_M1_R0 = 3'd0,
        OP_M2_R1 = 3'd1,
        OP_M3_R0 = 3'd2,
        OP_M4_R1 = 3'd3,
        OP_M5_R0 = 3'd4;

    localparam [ADDR_WIDTH-1:0] A_MAX = {ADDR_WIDTH{1'b1}};
    localparam [ADDR_WIDTH-1:0] A_MIN = {ADDR_WIDTH{1'b0}};
    localparam [DATA_WIDTH-1:0] D0    = {DATA_WIDTH{1'b0}};
    localparam [DATA_WIDTH-1:0] D1    = {DATA_WIDTH{1'b1}};

    localparam [3:0]
        ST_IDLE   = 4'd0,
        ST_M0_W0  = 4'd1,   // M0: any  (w0)
        ST_M1_R0  = 4'd2,   // M1: up   (r0)
        ST_M1_W1  = 4'd3,   // M1: up   (w1)
        ST_M2_R1  = 4'd4,   // M2: up   (r1)
        ST_M2_W0  = 4'd5,   // M2: up   (w0)
        ST_M3_R0  = 4'd6,   // M3: down (r0)
        ST_M3_W1  = 4'd7,   // M3: down (w1)
        ST_M4_R1  = 4'd8,   // M4: down (r1)
        ST_M4_W0  = 4'd9,   // M4: down (w0)
        ST_M5_R0  = 4'd10,  // M5: any  (r0)
        ST_M5_CHK = 4'd11,  // cho so sanh lan doc cuoi
        ST_DONE   = 4'd12;

    // Ma loai loi (first_fail_type)
    localparam [2:0]
        FT_NONE     = 3'd0,
        FT_SA0_TFUP = 3'd1,
        FT_SA1      = 3'd2,
        FT_TF_DOWN  = 3'd3,
        FT_COUPLING = 3'd4,
        FT_UNKNOWN  = 3'd5;

    reg [3:0]            state, next_state;
    reg [ADDR_WIDTH-1:0] addr_q, addr_n;

    // Thanh ghi kiem tra tre 1 chu ky (khop read latency cua SRAM)
    reg                  exp_valid_q;
    reg [DATA_WIDTH-1:0] exp_data_q;
    reg [ADDR_WIDTH-1:0] addr_d1;       // dia chi cua phep doc dang cho so sanh
    reg [2:0]            op_d1;         // ma phep doc dang cho so sanh

    // ------------------------------------------------------------------------
    // Giai ma trang thai -> tin hieu dieu khien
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

    // Gia tri ky vong cua phep doc dang phat ra
    wire [DATA_WIDTH-1:0] exp_data_now =
        ((state == ST_M2_R1) || (state == ST_M4_R1)) ? D1 : D0;

    // Ma phep doc dang phat ra
    wire [2:0] op_now = (state == ST_M1_R0) ? OP_M1_R0 :
                        (state == ST_M2_R1) ? OP_M2_R1 :
                        (state == ST_M3_R0) ? OP_M3_R0 :
                        (state == ST_M4_R1) ? OP_M4_R1 : OP_M5_R0;

    assign test_done = (state == ST_DONE);

    // ------------------------------------------------------------------------
    // Chan doan: bit duoc theo doi = bit sai thap nhat cua lan sai dau tien
    // ------------------------------------------------------------------------
    wire [DATA_WIDTH-1:0] diff_now  = sram_dout ^ exp_data_q;
    wire [DATA_WIDTH-1:0] diag_bit  = first_fail_mask & (~first_fail_mask + 1'b1);
    wire                  diag_hit  = (addr_d1 == first_fail_addr) &&
                                      ((diff_now & diag_bit) != D0);

    // Giai ma syndrome {M5,M4,M3,M2,M1} -> loai loi
    always @(*) begin
        case (first_fail_syndrome)
            5'b00000: first_fail_type = test_fail ? FT_UNKNOWN : FT_NONE;
            5'b01010: first_fail_type = FT_SA0_TFUP;
            5'b10101: first_fail_type = FT_SA1;
            5'b10100: first_fail_type = FT_TF_DOWN;
            5'b01001,                       // CFin,  aggressor < victim
            5'b01000,                       // CFid0, aggressor < victim
            5'b00001,                       // CFid1, aggressor < victim
            5'b00110,                       // CFin,  aggressor > victim
            5'b00010,                       // CFid0, aggressor > victim
            5'b00100: first_fail_type = FT_COUPLING; // CFid1, aggr > victim
            default:  first_fail_type = FT_UNKNOWN;
        endcase
    end

    // ------------------------------------------------------------------------
    // Next-state va next-address (to hop)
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

            // M0: ghi 0 tu 0 -> max
            ST_M0_W0: begin
                if (addr_q == A_MAX) begin
                    next_state = ST_M1_R0;
                    addr_n     = A_MIN;
                end else
                    addr_n = addr_q + 1'b1;
            end

            // M1: tang dan (r0, w1)
            ST_M1_R0: next_state = ST_M1_W1;
            ST_M1_W1: begin
                if (addr_q == A_MAX) begin
                    next_state = ST_M2_R1;
                    addr_n     = A_MIN;
                end else begin
                    next_state = ST_M1_R0;
                    addr_n     = addr_q + 1'b1;
                end
            end

            // M2: tang dan (r1, w0)
            ST_M2_R1: next_state = ST_M2_W0;
            ST_M2_W0: begin
                if (addr_q == A_MAX)
                    next_state = ST_M3_R0;      // giu addr = max, bat dau giam
                else begin
                    next_state = ST_M2_R1;
                    addr_n     = addr_q + 1'b1;
                end
            end

            // M3: giam dan (r0, w1)
            ST_M3_R0: next_state = ST_M3_W1;
            ST_M3_W1: begin
                if (addr_q == A_MIN) begin
                    next_state = ST_M4_R1;
                    addr_n     = A_MAX;         // M4 cung giam, bat dau tu max
                end else begin
                    next_state = ST_M3_R0;
                    addr_n     = addr_q - 1'b1;
                end
            end

            // M4: giam dan (r1, w0)
            ST_M4_R1: next_state = ST_M4_W0;
            ST_M4_W0: begin
                if (addr_q == A_MIN) begin
                    next_state = ST_M5_R0;
                    addr_n     = A_MIN;         // M5 tang tu 0
                end else begin
                    next_state = ST_M4_R1;
                    addr_n     = addr_q - 1'b1;
                end
            end

            // M5: doc 0 toan bo, tang dan
            ST_M5_R0: begin
                if (addr_q == A_MAX)
                    next_state = ST_M5_CHK;
                else
                    addr_n = addr_q + 1'b1;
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
    // Thanh ghi: state, dia chi, pipeline ky vong, thong tin loi
    // ------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state           <= ST_IDLE;
            addr_q          <= A_MIN;
            exp_valid_q     <= 1'b0;
            exp_data_q      <= D0;
            addr_d1         <= A_MIN;
            op_d1           <= OP_M1_R0;
            test_fail       <= 1'b0;
            fail_valid      <= 1'b0;
            fail_addr       <= A_MIN;
            fail_mask       <= D0;
            fail_op         <= OP_M1_R0;
            first_fail_addr <= A_MIN;
            first_fail_mask <= D0;
            first_fail_op   <= OP_M1_R0;
            fail_count      <= {CNT_WIDTH{1'b0}};
            first_fail_syndrome <= 5'd0;
        end else begin
            state       <= next_state;
            addr_q      <= addr_n;
            exp_valid_q <= st_read;
            exp_data_q  <= exp_data_now;
            addr_d1     <= addr_q;      // di cung nhip voi exp_valid_q
            op_d1       <= op_now;

            fail_valid  <= 1'b0;        // mac dinh: khong co loi o chu ky nay

            if (state == ST_IDLE && test_start) begin
                // bat dau dot test moi: xoa het ket qua cu
                test_fail       <= 1'b0;
                fail_count      <= {CNT_WIDTH{1'b0}};
                first_fail_addr <= A_MIN;
                first_fail_mask <= D0;
                first_fail_op   <= OP_M1_R0;
                first_fail_syndrome <= 5'd0;
            end else if (exp_valid_q) begin
                // Giu dang if-match-else de neu sram_dout la X thi van tinh la FAIL
                if (sram_dout == exp_data_q) begin
                    // dung, khong lam gi
                end else begin
                    test_fail  <= 1'b1;             // sticky
                    fail_valid <= 1'b1;
                    fail_addr  <= addr_d1;
                    fail_mask  <= sram_dout ^ exp_data_q;
                    fail_op    <= op_d1;

                    if (!test_fail) begin           // lan sai dau tien
                        first_fail_addr <= addr_d1;
                        first_fail_mask <= sram_dout ^ exp_data_q;
                        first_fail_op   <= op_d1;
                        first_fail_syndrome[op_d1] <= 1'b1;
                    end else if (diag_hit) begin    // cung o, cung bit
                        first_fail_syndrome[op_d1] <= 1'b1;
                    end
                    if (fail_count != {CNT_WIDTH{1'b1}})
                        fail_count <= fail_count + 1'b1;
                end
            end
        end
    end

`ifndef SYNTHESIS
    // Hien thi ten trang thai tren waveform
    /* verilator lint_off UNUSEDSIGNAL */
    reg [79:0] state_name;
    /* verilator lint_on UNUSEDSIGNAL */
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

endmodule
