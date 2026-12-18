// =============================================================================
// Unified W8A16 GEMM / GEMV Engine (yt_gemm_engine.sv)
// - Full M/N/K hardware tiling (12-bit tile counters: supports dimensions up to
//   65,535 including YT-AI's 512 hidden, 2048 FFN, and 50,257 tied LM-head!)
// - 128-bit wide WGT_SRAM fetch (loads 16 INT8 weights in 1 clock cycle when
//   16-byte aligned, 32x faster than byte-serial loading!)
// - Built-in INT32 bias addition from PARAM_SRAM (FLAG_BIAS_EN)
// - Built-in Q7.8 requantization, Attention Score (>>>6), Context (>>>10),
//   and Output Accumulation (FLAG_ACCUMULATE for 4x512 fused MLP slices)


// Sits at Engine Slot 0 and performs every linear projection (Q/K/V WO, WFC, WPROJ)
// attention score/context multiply, and 50257 vocab LM_HEAD tile in the NPU
// Below the code is a complete visualization to help with understanding the code.
// =============================================================================
`default_nettype none

module yt_gemm_engine
    import yt_npu_pkg::*;
    import yt_isa_pkg::*;
#(
    parameter int M_ARR = ARRAY_M,
    parameter int N_ARR = ARRAY_N
)(
    input  wire                       clk,
    input  wire                       rst_n,

    // Physical wires sticking out of this module
    // Tell engine matrix sizes (M,N,K), where data lives in memory, what options (cmd_flags) to enable
    input  wire                       cmd_valid,
    input  wire  [15:0]               cmd_src0,   // ACT_SRAM word base (A[M, K])
    input  wire  [15:0]               cmd_src1,   // PARAM_SRAM bias base (when FLAG_BIAS_EN) or WGT byte offset
    input  wire  [15:0]               cmd_dst,    // ACT_SRAM word base (C[M, N])
    input  wire  [15:0]               cmd_M,      // Rows M (1..512)
    input  wire  [15:0]               cmd_N,      // Cols N (1..2048)
    input  wire  [15:0]               cmd_K,      // Inner dim K (1..2048)
    input  wire  [7:0]                cmd_flags,  // TRANSPOSE_B, BIAS_EN, REQUANT, ACCUMULATE, PINGPONG_B, ATTN_*
    input  wire  [15:0]               cmd_imm,    // {shift[7:0], mult_u8[7:0]}

    // ACT_SRAM Read Port (16-bit Q7.8 elements, 1-cycle latency)
    // outputs a request to SRAM to recieve data back in
    // sends enable and addr to SRAM, and recieves data back next cycle.
    output logic                      act_rd_en, // tells memory I want to read
    output logic [ACT_ADDR_W-1:0]     act_rd_addr, // this is the address I want to look at
    input  wire  signed [15:0]        act_rd_data, // after one clk tick, memory inputs these wires to engine

    // ACT_SRAM Write Port (16-bit Q7.8 elements)
    // to write to memory, all three signals leave the engine.
    output logic                      act_wr_en,
    output logic [ACT_ADDR_W-1:0]     act_wr_addr,
    output logic signed [15:0]        act_wr_data,

    // WGT_SRAM Read Port (128-bit = 16 x INT8 per cycle, 1-cycle latency)
    // during decoding, Activations (A) is only 1 row, while weights (B) is (64x512)
    // this is why act_rd_data is 16 bits, while this is 128 bits
    output logic                      wgt_rd_en,
    output logic [10:0]               wgt_rd_beat_addr,
    input  wire  [127:0]              wgt_rd_data,

    // PARAM_SRAM Read Port (32-bit INT32 bias, 1-cycle latency)
    output logic                      param_rd_en,
    output logic [PARAM_ADDR_W-1:0]   param_rd_addr,
    input  wire  signed [31:0]        param_rd_data,

    // Status
    output logic                      busy,
    output logic                      done
);

    typedef enum logic [3:0] {
        ST_IDLE,
        ST_SETUP,
        ST_TILE_SETUP,
        ST_LOAD_A,
        ST_LOAD_B_FAST,
        ST_LOAD_B_SCALAR,
        ST_CLEAR_SA,
        ST_STREAM_SA,
        ST_STORE,
        ST_TILE_NEXT,
        ST_DONE
    } state_t;

    state_t state, state_nxt;

    // Command registers
    logic [15:0] r_src0, r_src1, r_dst;
    logic [15:0] r_M, r_N, r_K;
    logic        r_trans_b, r_bias_en, r_requant, r_accum_dst, r_bank_sel;
    logic        r_attn_score, r_attn_ctx;
    logic [7:0]  r_mult;
    logic [4:0]  r_shift;

    // 12-bit tile indices & counts (supports dimensions up to 65,535!)
    logic [11:0] m_tile, n_tile, k_tile;
    logic [11:0] m_tiles, n_tiles, k_tiles;
    logic [4:0]  m_eff, n_eff, k_eff;
    logic        fast_b_aligned; // True when B rows are 16-byte aligned for 1-cycle/vec 128b fetch

    // Base addresses for current tile
    logic [31:0] a_tile_base;
    logic [31:0] b_tile_byte_base;
    logic [31:0] c_tile_base;

    // Local 16x16 tile buffers
    logic signed [15:0] buf_a [16][16];
    logic signed [7:0]  buf_b [16][16];

    // Counters
    logic [4:0]  ld_r, ld_c;
    logic        ld_phase;
    logic [5:0]  stream_cnt, stream_max;
    logic [4:0]  st_r, st_c;
    logic [1:0]  st_phase; // 0: issue ACC/Bias/Dst reads, 1: wait/latch, 2: write

    // Systolic array & ACC SRAM wires
    logic               sa_clear, sa_en;
    logic signed [15:0] sa_a_col [16];
    logic signed [7:0]  sa_b_row [16];
    logic signed [31:0] sa_acc   [16][16];

    logic               acc_rd_en, acc_wr_en;
    logic [7:0]         acc_rd_addr, acc_wr_addr;
    logic signed [31:0] acc_rd_data, acc_wr_data;

    wire multi_k      = (k_tiles > 12'd1);
    wire first_k_tile = (k_tile == 12'd0);
    wire last_k_tile  = (k_tile == k_tiles - 12'd1);

    // Instantiate 16x16 W8A16 Systolic Array
    yt_systolic_array #(
        .M     (16),
        .N     (16),
        .ACT_W (16),
        .WGT_W (8),
        .ACC_W (32)
    ) u_systolic (
        .clk       (clk),
        .rst_n     (rst_n),
        .clear_acc (sa_clear),
        .en        (sa_en),
        .a_col     (sa_a_col),
        .b_row     (sa_b_row),
        .acc_out   (sa_acc)
    );

    // Instantiate 256x32-bit K-Tile Partial Sum SRAM
    yt_sram_1r1w #(
        .DEPTH (256),
        .WIDTH (32)
    ) u_acc_sram (
        .clk     (clk),
        .rd_en   (acc_rd_en),
        .rd_addr (acc_rd_addr),
        .rd_data (acc_rd_data),
        .wr_en   (acc_wr_en),
        .wr_addr (acc_wr_addr),
        .wr_data (acc_wr_data)
    );

    // Next-state logic
    always_comb begin
        state_nxt = state;
        case (state)
            ST_IDLE:         if (cmd_valid) state_nxt = ST_SETUP;
            ST_SETUP:        state_nxt = ST_TILE_SETUP;
            ST_TILE_SETUP:   state_nxt = ST_LOAD_A;
            ST_LOAD_A: begin
                if (ld_phase && (ld_r == m_eff - 5'd1) && (ld_c == k_eff - 5'd1))
                    state_nxt = fast_b_aligned ? ST_LOAD_B_FAST : ST_LOAD_B_SCALAR;
            end
            ST_LOAD_B_FAST: begin
                // Reads 16 INT8 weights per 128-bit beat!
                if (ld_phase && (ld_r == (r_trans_b ? (n_eff - 5'd1) : (k_eff - 5'd1))))
                    state_nxt = ST_CLEAR_SA;
            end
            ST_LOAD_B_SCALAR: begin
                if (ld_phase && (ld_r == k_eff - 5'd1) && (ld_c == n_eff - 5'd1))
                    state_nxt = ST_CLEAR_SA;
            end
            ST_CLEAR_SA:     state_nxt = ST_STREAM_SA;
            ST_STREAM_SA:    if (stream_cnt == stream_max) state_nxt = ST_STORE;
            ST_STORE: begin
                if (multi_k && first_k_tile) begin
                    if ((st_r == m_eff - 5'd1) && (st_c == n_eff - 5'd1))
                        state_nxt = ST_TILE_NEXT;
                end else begin
                    if ((st_phase == 2'd1) && (st_r == m_eff - 5'd1) && (st_c == n_eff - 5'd1))
                        state_nxt = ST_TILE_NEXT;
                end
            end
            ST_TILE_NEXT: begin
                if ((k_tile < k_tiles - 12'd1) || (n_tile < n_tiles - 12'd1) || (m_tile < m_tiles - 12'd1))
                    state_nxt = ST_TILE_SETUP;
                else
                    state_nxt = ST_DONE;
            end
            ST_DONE:         state_nxt = ST_IDLE;
            default:         state_nxt = ST_IDLE;
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) state <= ST_IDLE;
        else        state <= state_nxt;
    end

    // Address calculations & Output Comb Logic
    logic [31:0] cur_b_byte_addr;
    logic [7:0]  acc_flat_idx;
    assign acc_flat_idx = {st_r[3:0], st_c[3:0]};

    logic signed [31:0] final_acc_sum;
    logic signed [31:0] bias_val;
    logic signed [15:0] post_val_q78;
    logic signed [16:0] accum_dst_sum;

    always_comb begin
        act_rd_en        = 1'b0;
        act_rd_addr      = '0;
        act_wr_en        = 1'b0;
        act_wr_addr      = '0;
        act_wr_data      = '0;
        wgt_rd_en        = 1'b0;
        wgt_rd_beat_addr = '0;
        param_rd_en      = 1'b0;
        param_rd_addr    = '0;
        acc_rd_en        = 1'b0;
        acc_rd_addr      = '0;
        acc_wr_en        = 1'b0;
        acc_wr_addr      = '0;
        acc_wr_data      = '0;
        sa_clear         = 1'b0;
        sa_en            = 1'b0;
        cur_b_byte_addr  = '0;

        for (int i = 0; i < 16; i++) sa_a_col[i] = '0;
        for (int j = 0; j < 16; j++) sa_b_row[j] = '0;

        // Post-processing combinational datapath
        final_acc_sum = (!multi_k || first_k_tile) ? sa_acc[st_r[3:0]][st_c[3:0]]
                                                   : (acc_rd_data + sa_acc[st_r[3:0]][st_c[3:0]]);
        bias_val      = r_bias_en ? param_rd_data : 32'sd0;

        if (r_attn_score) begin
            post_val_q78 = saturate_i16((final_acc_sum + bias_val + 32'sd32) >>> 6);
        end else if (r_attn_ctx) begin
            post_val_q78 = saturate_i16((final_acc_sum + bias_val + 32'sd512) >>> 10);
        end else if (r_requant) begin
            post_val_q78 = requantize_q78(final_acc_sum, bias_val, r_mult, r_shift);
        end else begin
            post_val_q78 = saturate_i16(final_acc_sum + bias_val);
        end

        accum_dst_sum = 17'(post_val_q78) + 17'(act_rd_data);

        case (state)
            ST_LOAD_A: begin
                if (!ld_phase) begin
                    act_rd_en   = 1'b1;
                    act_rd_addr = ACT_ADDR_W'(a_tile_base + 32'(ld_r) * 32'(r_K) + 32'(ld_c));
                end
            end

            ST_LOAD_B_FAST: begin
                if (!ld_phase) begin
                    wgt_rd_en = 1'b1;
                    if (r_trans_b)
                        cur_b_byte_addr = b_tile_byte_base + 32'(ld_r) * 32'(r_K);
                    else
                        cur_b_byte_addr = b_tile_byte_base + 32'(ld_r) * 32'(r_N);
                    wgt_rd_beat_addr = {r_bank_sel ^ cur_b_byte_addr[14], cur_b_byte_addr[13:4]};
                end
            end

            ST_LOAD_B_SCALAR: begin
                if (!ld_phase) begin
                    wgt_rd_en = 1'b1;
                    if (r_trans_b)
                        cur_b_byte_addr = b_tile_byte_base + 32'(ld_c) * 32'(r_K) + 32'(ld_r);
                    else
                        cur_b_byte_addr = b_tile_byte_base + 32'(ld_r) * 32'(r_N) + 32'(ld_c);
                    wgt_rd_beat_addr = {r_bank_sel ^ cur_b_byte_addr[14], cur_b_byte_addr[13:4]};
                end
            end

            ST_CLEAR_SA: begin
                sa_clear = 1'b1;
            end

            ST_STREAM_SA: begin
                sa_en = 1'b1;
                for (int i = 0; i < 16; i++) begin
                    automatic int ka = int'(stream_cnt) - i;
                    if (ka >= 0 && ka < int'(k_eff) && i < int'(m_eff))
                        sa_a_col[i] = buf_a[i][ka[3:0]];
                    else
                        sa_a_col[i] = 16'sd0;
                end
                for (int j = 0; j < 16; j++) begin
                    automatic int kb = int'(stream_cnt) - j;
                    if (kb >= 0 && kb < int'(k_eff) && j < int'(n_eff))
                        sa_b_row[j] = buf_b[kb[3:0]][j];
                    else
                        sa_b_row[j] = 8'sd0;
                end
            end

            ST_STORE: begin
                if (multi_k && first_k_tile) begin
                    acc_wr_en   = 1'b1;
                    acc_wr_addr = acc_flat_idx;
                    acc_wr_data = sa_acc[st_r[3:0]][st_c[3:0]];
                end else if (st_phase == 2'd0) begin
                    // Phase 0: simultaneously issue ACC read, Bias read, and Dst read (if accumulate)
                    if (multi_k) begin
                        acc_rd_en   = 1'b1;
                        acc_rd_addr = acc_flat_idx;
                    end
                    if (last_k_tile && r_bias_en) begin
                        param_rd_en   = 1'b1;
                        param_rd_addr = PARAM_ADDR_W'(32'(r_src1) + 32'(n_tile) * 32'd16 + 32'(st_c));
                    end
                    if (last_k_tile && r_accum_dst) begin
                        act_rd_en   = 1'b1;
                        act_rd_addr = ACT_ADDR_W'(c_tile_base + 32'(st_r) * 32'(r_N) + 32'(st_c));
                    end
                end else begin
                    // Phase 1: data valid from synchronous SRAMs -> write result!
                    if (!last_k_tile) begin
                        acc_wr_en   = 1'b1;
                        acc_wr_addr = acc_flat_idx;
                        acc_wr_data = final_acc_sum;
                    end else begin
                        act_wr_en   = 1'b1;
                        act_wr_addr = ACT_ADDR_W'(c_tile_base + 32'(st_r) * 32'(r_N) + 32'(st_c));
                        if (r_accum_dst) begin
                            if (accum_dst_sum > 17'sd32767)       act_wr_data = 16'sd32767;
                            else if (accum_dst_sum < -17'sd32768) act_wr_data = -16'sd32768;
                            else                                  act_wr_data = accum_dst_sum[15:0];
                        end else begin
                            act_wr_data = post_val_q78;
                        end
                    end
                end
            end

            default: ;
        endcase
    end

    assign busy = (state != ST_IDLE);
    assign done = (state == ST_DONE);

    // Sequential control & buffer loading
    logic [3:0] saved_byte_lane;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            r_src0 <= '0; r_src1 <= '0; r_dst <= '0;
            r_M <= '0; r_N <= '0; r_K <= '0;
            r_trans_b <= 1'b0; r_bias_en <= 1'b0; r_requant <= 1'b0;
            r_accum_dst <= 1'b0; r_bank_sel <= 1'b0;
            r_attn_score <= 1'b0; r_attn_ctx <= 1'b0;
            r_mult <= '0; r_shift <= '0;
            m_tile <= '0; n_tile <= '0; k_tile <= '0;
            m_tiles <= '0; n_tiles <= '0; k_tiles <= '0;
            m_eff <= '0; n_eff <= '0; k_eff <= '0;
            fast_b_aligned <= 1'b0;
            a_tile_base <= '0; b_tile_byte_base <= '0; c_tile_base <= '0;
            ld_r <= '0; ld_c <= '0; ld_phase <= 1'b0;
            stream_cnt <= '0; stream_max <= '0;
            st_r <= '0; st_c <= '0; st_phase <= '0;
            saved_byte_lane <= '0;
            for (int i = 0; i < 16; i++) begin
                for (int j = 0; j < 16; j++) begin
                    buf_a[i][j] <= '0;
                    buf_b[i][j] <= '0;
                end
            end
        end else begin
            case (state)
                ST_IDLE: begin
                    if (cmd_valid) begin
                        r_src0       <= cmd_src0;
                        r_src1       <= cmd_src1;
                        r_dst        <= cmd_dst;
                        r_M          <= cmd_M;
                        r_N          <= cmd_N;
                        r_K          <= cmd_K;
                        r_trans_b    <= cmd_flags[FLAG_TRANSPOSE_B];
                        r_bias_en    <= cmd_flags[FLAG_BIAS_EN];
                        r_requant    <= cmd_flags[FLAG_REQUANT];
                        r_accum_dst  <= cmd_flags[FLAG_ACCUMULATE];
                        r_bank_sel   <= cmd_flags[FLAG_PINGPONG_B];
                        r_attn_score <= cmd_flags[FLAG_ATTN_SCORE];
                        r_attn_ctx   <= cmd_flags[FLAG_ATTN_CTX];
                        r_mult       <= cmd_imm[7:0];
                        r_shift      <= cmd_imm[12:8];
                    end
                end

                ST_SETUP: begin
                    m_tiles <= 12'((32'(r_M) + 32'd15) >> 4);
                    n_tiles <= 12'((32'(r_N) + 32'd15) >> 4);
                    k_tiles <= 12'((32'(r_K) + 32'd15) >> 4);
                    m_tile  <= 12'd0;
                    n_tile  <= 12'd0;
                    k_tile  <= 12'd0;
                end

                ST_TILE_SETUP: begin
                    automatic logic [15:0] m_rem = r_M - (16'(m_tile) << 4);
                    automatic logic [15:0] n_rem = r_N - (16'(n_tile) << 4);
                    automatic logic [15:0] k_rem = r_K - (16'(k_tile) << 4);
                    automatic logic [4:0]  me = (m_rem < 16'd16) ? m_rem[4:0] : 5'd16;
                    automatic logic [4:0]  ne = (n_rem < 16'd16) ? n_rem[4:0] : 5'd16;
                    automatic logic [4:0]  ke = (k_rem < 16'd16) ? k_rem[4:0] : 5'd16;

                    m_eff <= me;
                    n_eff <= ne;
                    k_eff <= ke;

                    // Enable 128-bit 1-beat-per-vector fast load whenever inner stride is multiple of 16
                    if (r_trans_b)
                        fast_b_aligned <= (r_K[3:0] == 4'b0000) && (ke == 5'd16);
                    else
                        fast_b_aligned <= (r_N[3:0] == 4'b0000) && (ne == 5'd16);

                    a_tile_base <= 32'(r_src0) + (32'(m_tile) << 4) * 32'(r_K) + (32'(k_tile) << 4);
                    if (r_trans_b)
                        b_tile_byte_base <= (32'(n_tile) << 4) * 32'(r_K) + (32'(k_tile) << 4);
                    else
                        b_tile_byte_base <= (32'(k_tile) << 4) * 32'(r_N) + (32'(n_tile) << 4);

                    c_tile_base <= 32'(r_dst) + (32'(m_tile) << 4) * 32'(r_N) + (32'(n_tile) << 4);

                    ld_r <= 5'd0;
                    ld_c <= 5'd0;
                    ld_phase <= 1'b0;
                    st_r <= 5'd0;
                    st_c <= 5'd0;
                    st_phase <= 2'd0;
                end

                ST_LOAD_A: begin
                    if (!ld_phase) begin
                        ld_phase <= 1'b1;
                    end else begin
                        buf_a[ld_r[3:0]][ld_c[3:0]] <= act_rd_data;
                        ld_phase <= 1'b0;
                        if (ld_c == k_eff - 5'd1) begin
                            ld_c <= 5'd0;
                            if (ld_r == m_eff - 5'd1)
                                ld_r <= 5'd0;
                            else
                                ld_r <= ld_r + 5'd1;
                        end else begin
                            ld_c <= ld_c + 5'd1;
                        end
                    end
                end

                ST_LOAD_B_FAST: begin
                    if (!ld_phase) begin
                        ld_phase <= 1'b1;
                    end else begin
                        // Unpack 16 INT8 weights simultaneously from 128-bit beat!
                        for (int lane = 0; lane < 16; lane++) begin
                            if (r_trans_b)
                                buf_b[lane][ld_r[3:0]] <= signed'(wgt_rd_data[lane*8 +: 8]);
                            else
                                buf_b[ld_r[3:0]][lane] <= signed'(wgt_rd_data[lane*8 +: 8]);
                        end
                        ld_phase <= 1'b0;
                        if (ld_r == (r_trans_b ? (n_eff - 5'd1) : (k_eff - 5'd1)))
                            ld_r <= 5'd0;
                        else
                            ld_r <= ld_r + 5'd1;
                    end
                end

                ST_LOAD_B_SCALAR: begin
                    if (!ld_phase) begin
                        saved_byte_lane <= cur_b_byte_addr[3:0];
                        ld_phase <= 1'b1;
                    end else begin
                        buf_b[ld_r[3:0]][ld_c[3:0]] <= signed'(wgt_rd_data[saved_byte_lane*8 +: 8]);
                        ld_phase <= 1'b0;
                        if (ld_c == n_eff - 5'd1) begin
                            ld_c <= 5'd0;
                            if (ld_r == k_eff - 5'd1)
                                ld_r <= 5'd0;
                            else
                                ld_r <= ld_r + 5'd1;
                        end else begin
                            ld_c <= ld_c + 5'd1;
                        end
                    end
                end

                ST_CLEAR_SA: begin
                    stream_cnt <= 6'd0;
                    stream_max <= 6'(k_eff) + 6'(m_eff) + 6'(n_eff) - 6'd1;
                end

                ST_STREAM_SA: begin
                    stream_cnt <= stream_cnt + 6'd1;
                end

                ST_STORE: begin
                    if (multi_k && first_k_tile) begin
                        if (st_c == n_eff - 5'd1) begin
                            st_c <= 5'd0;
                            st_r <= st_r + 5'd1;
                        end else begin
                            st_c <= st_c + 5'd1;
                        end
                    end else if (st_phase == 2'd0) begin
                        st_phase <= 2'd1;
                    end else begin
                        st_phase <= 2'd0;
                        if (st_c == n_eff - 5'd1) begin
                            st_c <= 5'd0;
                            st_r <= st_r + 5'd1;
                        end else begin
                            st_c <= st_c + 5'd1;
                        end
                    end
                end

                ST_TILE_NEXT: begin
                    if (k_tile < k_tiles - 12'd1) begin
                        k_tile <= k_tile + 12'd1;
                    end else begin
                        k_tile <= 12'd0;
                        if (n_tile < n_tiles - 12'd1) begin
                            n_tile <= n_tile + 12'd1;
                        end else begin
                            n_tile <= 12'd0;
                            if (m_tile < m_tiles - 12'd1)
                                m_tile <= m_tile + 12'd1;
                        end
                    end
                end

                default: ;
            endcase
        end
    end

endmodule

`default_nettype wire

// Complete visualization of this file

/*
What is happening in the file:

quick notes: 
* buf a is just directly filled from matrix a, while buf b is filled from the ping pong sram, 
where ping is what buf b reads and pong is what loads the next batch

  cmd_valid, cmd_src0/1/dst, cmd_M/N/K, cmd_flags, cmd_imm (from yt_ucode_decode)
                                    │
                                    ▼
┌────────────────────── yt_gemm_engine (Slot 0: ENG_GEMM) ───────────────────────┐
│                                                                                 │
│  ┌───────────────────────────────────────────────────────────────────────────┐  │
│  │ FSM Controller & Counters (r_*, m/n/k_tile[11:0], ld_phase, st_phase)     │──┼──► busy, done
│  └───────────────────────────────────────────────────────────────────────────┘  │
│                                                                                 │
│   ACT_SRAM (32 KB)           WGT_SRAM (32 KB, 2x16 KB Ping-Pong)                │
│   act_rd_addr[13:0] ──►      wgt_rd_beat_addr[10:0] ──►                         │
│   act_rd_data[15:0] ◄──      wgt_rd_data[127:0] (16x INT8/beat) ◄──             │
│           │                                  │                                  │
│           ▼ (1 elem / 2 cyc)                 ▼ (FAST: 16 B / 2 cyc,             │
│   ┌───────────────┐                  ┌───────┴───────┐   SCALAR: 1 B / 2 cyc)   │
│   │ buf_a[16][16] │                  │ buf_b[16][16] │                          │
│   │  INT16 (Q7.8) │                  │     INT8      │                          │
│   └───────┬───────┘                  └───────┬───────┘                          │
│           │ sa_a_col[i]                      │ sa_b_row[j]                      │
│           │ = buf_a[i][cnt - i]              │ = buf_b[cnt - j][j]              │
│           ▼ (diagonal skew)                  ▼ (diagonal skew)                  │
│   ┌───────────────────────────────────────────────────────────┐                 │
│   │ u_systolic : yt_systolic_array (16x16 = 256 yt_pe cells)  │                 │
│   │   • Activations flow EAST (→), Weights flow SOUTH (↓)     │                 │
│   │   • Each PE accumulates INT32 locally (acc_out[16][16])   │                 │
│   └────────────────────────────┬──────────────────────────────┘                 │
│                                │ sa_acc[st_r][st_c] (INT32)                     │
│                                ▼                                                │
│  ┌──────────────────┐       ┌─────┐                                             │
│  │ u_acc_sram (1KB) │◄─────►│  +  │  (only adds u_acc_sram when multi_k         │
│  │ 256 x 32b INT32  │       └──┬──┘   and !first_k_tile)                        │
│  └──────────────────┘          │ final_acc_sum (INT32)                          │
│                                ▼                                                │
│  PARAM_SRAM (8 KB) ────────►┌─────┐  (adds param_rd_data if r_bias_en)          │
│  param_rd_data[31:0]        │  +  │                                             │
│                             └──┬──┘                                             │
│                                ▼                                                │
│                      ┌───────────────────┐                                      │
│                      │ Scale / Requant   │                                      │
│                      │  • ATTN_SCORE >>>6│                                      │
│                      │  • ATTN_CTX  >>>10│                                      │
│                      │  • requantize_q78 │                                      │
│                      │  • saturate_i16   │                                      │
│                      └─────────┬─────────┘                                      │
│                                ▼ post_val_q78 (INT16)                           │
│   ACT_SRAM[dst] ────────────►┌───┐  (adds old dst if FLAG_ACCUMULATE)           │
│   (act_rd_data[15:0])        │ + │  + clamp [-32768..32767]                     │
│                              └─┬─┘                                              │
│                                ▼                                                │
│                    act_wr_en, act_wr_addr[13:0], act_wr_data[15:0]              │
└────────────────────────────────┼────────────────────────────────────────────────┘
                                 ▼
                         ACT_SRAM (32 KB)


The FSM:
 basically it manages splitting into 16x16 chunks, then when to do matrix multiplication 
 of buf_a and buf_b, when to clear the accumulators, when to add the bias, when to requantize
  ST_IDLE ──(cmd_valid)──► ST_SETUP ──► ST_TILE_SETUP ◄──────────────────────┐
                                              │                              │
                                              ▼                              │
                                          ST_LOAD_A                          │
                                         (ld_phase 0↔1)                      │
                                         /            \                      │
                         fast_b_aligned=1              fast_b_aligned=0      │
                                       /                \                    │
                                      ▼                  ▼                   │
                              ST_LOAD_B_FAST      ST_LOAD_B_SCALAR           │
                               (16 B/beat)          (1 B/beat)               │
                                       \                /                    │
                                        ▼              ▼                     │
                                          ST_CLEAR_SA                        │
                                              │                              │
                                              ▼                              │
                                         ST_STREAM_SA                        │
                                    (cnt = 0 .. stream_max)                  │
                                              │                              │
                                              ▼                              │
                                           ST_STORE                          │
                       ┌──────────────────────┼──────────────────────┐       │
                       ▼                      ▼                      ▼       │
               multi_k & first_k      multi_k & middle_k        last_k_tile  │
               write u_acc_sram       rd u_acc → + → wr u_acc   rd opt →     │
                 (1 cyc/elem)            (2 cyc/elem)           scale/bias → │
                       │                      │                 wr ACT_SRAM  │
                       └──────────────────────┼──────────────────────┘       │
                                              ▼                              │
                                         ST_TILE_NEXT ────(more tiles)───────┘
                                  loop: k_tile → n_tile → m_tile
                                              │
                                       (all tiles done)
                                              ▼
                                           ST_DONE ──(done=1)──► ST_IDLE

What diagonal matrix multiplication looks like:
Cycle (cnt)   Fed on West (a_col)    Fed on North (b_row)    What each PE multiplies & adds this cycle
───────────   ───────────────────    ────────────────────    ─────────────────────────────────────────
  cnt = 0     row0: a00              col0: b00               PE[0][0] += a00 * b00
              row1:  0               col1:  0

  cnt = 1     row0: a01              col0: b10               PE[0][0] += a01 * b10   (done!)
              row1: a10              col1: b01               PE[0][1] += a00 * b01   (a00 shifted east)
                                                             PE[1][0] += a10 * b00   (b00 shifted south)

  cnt = 2     row0:  0               col0:  0                PE[0][1] += a01 * b11   (done!)
              row1: a11              col1: b11               PE[1][0] += a11 * b10   (done!)
                                                             PE[1][1] += a10 * b01   (both shifted!)

  cnt = 3     row0:  0               col0:  0                PE[1][1] += a11 * b11   (done!)
              row1:  0               col1:  0

  How matrices are split and then mulitplied:
  Splitting your matrices into 16x16 squares
  each are stored as buf_a and buf_b. 
  we are using the systolic array to matrix multiply each buf a and buf b, 
  meaning it will output a 16x16 matrix that will be used for accumulation 
  until all elements of the columns of B are exhaused (multiplied)

  Matrix A (32x32)       Matrix B (32x32)       Output C (32x32)
  ┌─────┬─────┐          ┌─────┬─────┐          ┌─────┬─────┐
  │ A00 │ A01 │  (row 0) │ B00 │ B01 │          │ C00 │ C01 │   where C00 = A00·B00 + A01·B10
  ├─────┼─────┤          ├─────┼─────┤          ├─────┼─────┤         C01 = A00·B01 + A01·B11
  │ A10 │ A11 │  (row 1) │ B10 │ B11 │          │ C10 │ C11 │         C10 = A10·B00 + A11·B10
  └─────┴─────┘          └─────┴─────┘          └─────┴─────┘         C11 = A10·B01 + A11·B11
   k=0   k=1              n=0   n=1
   
  What matrix multiplication looks like with larger arrays:
  A is just the activations from the input, that why it is 1x512
  A = ACT_NORM [1 x 512] (INT16)         B = WQ[h] [512 x 64] (INT8, 32 KB)
  ┌───┬───┬───┬─────┬───┐                ┌─────┬─────┬─────┬─────┐
  │A0 │A1 │A2 │ ... │A31│  (each 1x16)   │B0,0 │B0,1 │B0,2 │B0,3 │ k=0  (each 16x16)
  └───┴───┴───┴─────┴───┘                ├─────┼─────┼─────┼─────┤
   k=0 k=1 k=2       k=31                │B1,0 │B1,1 │B1,2 │B1,3 │ k=1
                                         ├─────┼─────┼─────┼─────┤
                                         │ ... │ ... │ ... │ ... │ ...
                                         ├─────┼─────┼─────┼─────┤
                                         │B31,0│B31,1│B31,2│B31,3│ k=31
                                         └─────┴─────┴─────┴─────┘
                                          n=0   n=1   n=2   n=3

  Output C = Q_h [1 x 64] (INT16, ACT_SRAM[0x2000])
  ┌─────┬─────┬─────┬─────┐
  │ C0  │ C1  │ C2  │ C3  │   (each 1x16 -> total 1 x 64 = 128 bytes)
  └─────┴─────┴─────┴─────┘
   0..15 16..31 32..47 48..63
   */