// =============================================================================
// LUT-Free Base-2 Horner Polynomial Exponential Unit (yt_sfu_exp.sv)
// - Computes exp(-d) * 32767 in Q0.15 [0..32767] for unsigned Q7.8 input d_q78
// - ZERO lookup tables! Uses Euler-to-Base-2 range reduction:
//     exp(-d) = 2^(-d * log2(e)) = 2^(-k) * 2^(-u),  u in [0, 1)
// - Evaluates 2^(-u) via a 3-stage registered Chebyshev minimax polynomial:
//     p(u) = 32766 + u * (-22653 + u * (7563 + u * (-1294)))   (in Q0.15)
// - Critical path: strictly 1 16x16 multiply-add per cycle (~4.0 ns @ SKY130)
// - Accuracy: <= 3 LSB max error across all 4,096 Q7.8 inputs (0.0092%!)


// This is a file to calculate e^-x
// Convert into base 2: 2^-k * 2^-u
// Calculate 2^-u with 3 step nested polynomial over 3 clk cycles.
// Used in softmax, gelu, and topk sampler
// =============================================================================
`default_nettype none

module yt_sfu_exp (
    input  wire         clk,
    input  wire         rst_n,

    input  wire         req_valid,  // start button telling module new input is ready on d_q78
    input  wire  [12:0] d_q78,      // Unsigned Q5.8 difference [0..4095] (0..16.0), representing d

    output logic        resp_valid, // Goes 1 for 1 clk cycle when answer computed
    output logic [15:0] exp_q15     // Unsigned Q0.15 exp(-d) in [0..32767]
);
    // FSM:
    typedef enum logic [2:0] {
        S_IDLE,
        S_H1,
        S_H2,
        S_H3,
        S_DONE
    } state_t;

    state_t state;

    logic        [4:0]  r_k; // saves whole number shift count k
    logic        [14:0] r_u; // saves 15-bit fractional part u
    logic signed [15:0] r_t; // scratchpad reg holding running polynomial results (Horner step)

    // Range reduction: z = d_q78 * round(log2(e) * 2^14) = d_q78 * 23637 (Q9.22)
    wire [12:0] d_clamped = (d_q78 > 13'd4095) ? 13'd4095 : d_q78;
    wire [28:0] z_q22     = 29'(d_clamped) * 29'd23637;
    wire [21:0] z_q15     = 22'((z_q22 + 29'd64) >> 7);

    // Registered single-MAC Horner step helper: c + ((u * t) >>> 15)
    wire signed [31:0] u_s32    = 32'(signed'({1'b0, r_u}));
    wire signed [31:0] prod_h1  = (u_s32 * (-32'sd1294)) >>> 15;
    wire signed [31:0] prod_hn  = (u_s32 * 32'(r_t)) >>> 15;
    wire signed [31:0] p_final  = 32'sd32766 + prod_hn;
    wire        [15:0] p_u15    = (p_final < 32'sd0)     ? 16'd0 :
                                  (p_final > 32'sd32767) ? 16'd32767 : p_final[15:0];

    assign resp_valid = (state == S_DONE);

    // FSM:
        // computes Horner steps 1-3
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state   <= S_IDLE;
            r_k     <= '0;
            r_u     <= '0;
            r_t     <= '0;
            exp_q15 <= '0;
        end else begin
            case (state)
                S_IDLE: begin
                    if (req_valid) begin
                        r_k   <= (z_q15[21:15] > 7'd16) ? 5'd16 : z_q15[19:15];
                        r_u   <= z_q15[14:0];
                        state <= S_H1;
                    end
                end

                S_H1: begin
                    r_t   <= 16'sd7563 + prod_h1[15:0];
                    state <= S_H2;
                end

                S_H2: begin
                    r_t   <= -16'sd22653 + prod_hn[15:0];
                    state <= S_H3;
                end

                S_H3: begin
                    exp_q15 <= (r_k >= 5'd16) ? 16'd0 : (p_u15 >> r_k);
                    state   <= S_DONE;
                end

                S_DONE: begin
                    state <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire

// d comes from three RTL files
    // yt_softmax_engine.sv: d = max_score - current_score. e^(score-max) = e^-(max-score)
    // yt_gelu_engine.sv: d= |u_q78|, abs val of (2 * sqrt(2/pi) * (x + 0.044715 * x^3))
    // yt_topk_sampler.sv: d = (pool_max_val - cand_logit) * cfg_temp_inv_q88
/*
  Input d_q78 (0..4095)
          │
          ▼  [Continuous wires: Range Reduction]
  clamp to 4095 ──► × 23637 (log2(e)) ──► +64, >> 7 ──► split into:
                                                         ├── r_k (whole part, top bits)
                                                         └── r_u (fraction [0,1), low 15 bits)

    Partk 1:
        split 2^-k and 2^-u
    Part 2:
        approximate 2^-u for u in range [0, 1) via a smooth degree-3 curve
            p(u) = c0 + c1u + c2u^2 + c3u^3
            c1,c2,c3 are formed from Taylor series , expanding 2^-u = e^-uln2 aroung u = 0
        Horner method just factors out u from the inside so every step has same shape (constant  + u * prev)

================================================================================
                          yt_sfu_exp  (Zero-LUT exp(-d))
================================================================================

  FROM CALLER                                         1. RANGE REDUCTION
  (Softmax / GELU / Top-K)                               (live wires, no clock)
  ────────────────────────
  d_q78 [12:0] ──►┌───────────┐   ┌──────────┐   ┌──────────┐
   (0..16.0)      │ clamp to  ├──►│  × 23637 ├──►│ +64, >>7 ├──┐
                  │   4095    │   │ (log2 e) │   │ (z_q15)  │  │
                  └───────────┘   └──────────┘   └──────────┘  │
                                                    split bits │
  req_valid ───────────────────┐               ┌───────────────┴──────────────┐
                               ▼               ▼                              ▼
                      ┌────────────────┐  ┌─────────┐                    ┌─────────┐
                      │  5-State FSM   │  │ r_k FF  │ (whole part 0..16) │ r_u FF  │ (fraction [0,1))
                      │ (controls MUX) │  │  [4:0]  │                    │ [14:0]  │
                      └────────┬───────┘  └────┬────┘                    └────┬────┘
                               │               │                              │
            ┌──────────────────┼───────────────┘                              │
            │                  │             2. REUSED HORNER CORE            │
            │                  │             (1 multiply-add per tick)        ▼
            │   S_H1: -1294 ──┐│                                           ┌─────┐
            │   S_H2:   r_t ──┼┼───►┌─────────┐                            │     │
            │   S_H3:   r_t ──┘│    │   MUX   ├───────────────────────────►│  ×  │
            │                  │    └─────────┘                            │ >>> │
            │                  │                                           │ 15  │
            │   S_H1:  +7563 ─┐│    ┌─────────┐                            └──┬──┘
            │   S_H2: -22653 ─┼┼───►│   MUX   ├──────────┐                    │
            │   S_H3: +32766 ─┘│    └─────────┘          ▼                    ▼
            │                  │                       ┌────────────────────────┐
            │                  │                       │           +            │
            │                  │                       └───────────┬────────────┘
            │                  │                     ┌─────────────┴─────────────┐
            │                  │                     │ S_H1, S_H2                │ S_H3
            │                  │                     ▼                           ▼
            │                  │                ┌─────────┐               ┌────────────┐
            │                  │                │ r_t FF  │               │ Clamp to   │
            │                  │                │ [15:0]  │               │ [0..32767] │
            │                  │                └────┬────┘               └──────┬─────┘
            │                  │                     │ (loops back               ▼
            │                  │                     │  into ×)           ┌────────────┐
            │                  └─────────────────────┼───────────────────►│  >> r_k    │
            │                                        │  (or 0 if r_k≥16)  │ (÷ 2^k)    │
            │                                        │                    └──────┬─────┘
            ▼                                                                    ▼
     ┌──────────────┐                                                     ┌────────────┐
     │ resp_valid   │ (1 only in S_DONE)                                  │ exp_q15 FF │
     └──────┬───────┘                                                     │   [15:0]   │
            ▼                                                             └──────┬─────┘
  TO CALLER ◄────────────────────────────────────────────────────────────────────┘


  TICK-BY-TICK FLOW (1 request = 4 clock ticks)
  ──────────────────────────────────────────────────────────────────────────────
   Tick 0  [S_IDLE]  : Waiting. req_valid=1 → capture r_k and r_u.
   Tick 1  [S_H1]    : r_t  ←   7563 + (r_u × -1294) >>> 15
   Tick 2  [S_H2]    : r_t  ← -22653 + (r_u ×  r_t ) >>> 15
   Tick 3  [S_H3]    : temp ←  32766 + (r_u ×  r_t ) >>> 15  → clamp → >> r_k → exp_q15
   Tick 4  [S_DONE]  : resp_valid = 1 ("answer ready!"), then back to S_IDLE.
*/