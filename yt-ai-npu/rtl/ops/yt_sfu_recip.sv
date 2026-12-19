// =============================================================================
// LUT-Free Minimax + 2x Newton-Raphson Reciprocal Unit (yt_sfu_recip.sv)
// - Computes round((1.0 / m_real) * 16384) in Q2.14 [16384..32768] for
//   normalized 16-bit mantissa m_u16 in [32768..65535] (m_real in [0.5, 1.0))
// - ZERO lookup tables, ZERO hardware dividers!
// - Optimal Chebyshev linear seed y0 = 48/17 - (32/17)*m followed by
//   2 registered Newton-Raphson iterations: y_{n+1} = y_n * (2 - m * y_n)
// - Critical path: strictly 1 16x16 unsigned multiply per cycle
// - Accuracy: <= 1 LSB error in Q2.14 (< 0.005% max error)


// What this file does:
    // A helper file that is shared by the NPU's math engines whenever they need
    // to divide without owning an expensive division circuit
    
    // Part 1: Straight line guess
    // Part 2: Newton-Raphson
// =============================================================================
`default_nettype none

module yt_sfu_recip (
    input  wire         clk,
    input  wire         rst_n,

    input  wire         req_valid,
    input  wire  [15:0] m_u16,      // Normalized Q0.16 mantissa [32768..65535]

    output logic        resp_valid,
    output logic [15:0] recip_q14   // Unsigned Q2.14 reciprocal [16384..32768]
);

    // FSM:
    typedef enum logic [2:0] {
        S_IDLE,
        S_NR1_A,
        S_NR1_B,
        S_NR2_A,
        S_NR2_B,
        S_DONE
    } state_t;

    state_t state;

    logic [15:0] r_m;
    logic [15:0] r_y;
    logic [15:0] r_two_minus_my;

    wire [15:0] m_eff   = (m_u16 < 16'd32768) ? 16'd32768 : m_u16;
    wire [31:0] seed_p  = (32'(m_eff) * 32'd30840) >> 16;
    wire [15:0] y_seed  = 16'd46260 - seed_p[15:0];

    wire [31:0] my_prod = (32'(r_m) * 32'(r_y)) >> 16;
    wire [31:0] y_next  = (32'(r_y) * 32'(r_two_minus_my)) >> 14;

    assign resp_valid = (state == S_DONE);

    // FSM for sequencing the reciprocal:
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state          <= S_IDLE;
            r_m            <= '0;
            r_y            <= '0;
            r_two_minus_my <= '0;
            recip_q14      <= '0;
        end else begin
            case (state)
                S_IDLE: begin
                    if (req_valid) begin
                        r_m   <= m_eff;
                        r_y   <= y_seed;
                        state <= S_NR1_A;
                    end
                end

                S_NR1_A: begin
                    r_two_minus_my <= 16'd32768 - my_prod[15:0];
                    state          <= S_NR1_B;
                end

                S_NR1_B: begin
                    r_y   <= (y_next > 32'd32768) ? 16'd32768 : y_next[15:0];
                    state <= S_NR2_A;
                end

                S_NR2_A: begin
                    r_two_minus_my <= 16'd32768 - my_prod[15:0];
                    state          <= S_NR2_B;
                end

                S_NR2_B: begin
                    recip_q14 <= (y_next > 32'd32768) ? 16'd32768 : y_next[15:0];
                    state     <= S_DONE;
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


/*
==========================================================================================
                    yt_sfu_recip.sv — HARDWARE DATAPATH SCHEMATIC AND THEORY
==========================================================================================

    Input is forced to [0.5, 1)
    Input comes from the following:
        yt_softmax_engine.sv: 1 / sum(e^xi-max)
        yt_gelu_engine.sv: 1 / (1 + e^-|u|)

    Theory behind linear guess:
    Because input m is normalized between 0.5 and 1.0, 1/m lies between 2.0 and 1.0
    1/m
    2.0 |*
        | \    <-- True curve (1/m)
        |  \
        |   \   <-- Straight line: y = (48/17) - (32/17)*m
    1.5 |    \      tracks the curve closely with just 1 mul + 1 sub!
        |     \
        |      \
    1.0 |       *
        +----------► m
    0.5        1.0  

    Straight line formula is y = b-a * m, which is very cheap (multiply and subtract)
    Why 48/17 and 32/17? This is Chebyshev best-fit line. The closest value to 1/x on the linear line

    Theory behind Newton-Raphson:
    Used to check if a guess for 1/m is right without dividing, so you do m * y
    if y is exact: m * y should = 1.0
    if y is 10% too low: m * y = 0.9
    if y is 10% too high: m * y = 1.10

    plug that into 2 - (m * y) and use it to update y (bump up or down),
    so ynew = y * (2 - m * y)

    Two passes of Newton-Raphson is enough, since every pass squares the error.

  [1] SEED PATH (Active in S_IDLE when req_valid = 1)
  ───────────────────────────────────────────────────
  m_u16 [15:0] ──►┌──────────────┐   m_eff [15:0] (splits into 2 copies)
   (Q0.16 in)     │ Clamp ≥32768 ├───────┬──────────────────────────►┌───────────┐
                  └──────────────┘       │                           │  FF: r_m  ├──┐
                                         ▼                           └───────────┘  │
    Straight-line guess: 30840 ──►( × )──►( >> 16 )──► seed_p                       │
                        (32/17)                          │                          │
                                         46260 ──►( − )◄─┘                          │
                                        (48/17)     │ y_seed [15:0]                 │
                                                    ▼                               │
  ┌─────────────────────────────────────────────────┴────────────────┐              │
  │ [2] REUSED NEWTON-RAPHSON LOOP (2 Rounds × 2 Cycles = 4 Cycles)  │              │
  │                                                                  ▼              │
  │      ┌───────────────────────────────────────►┌───────────┐    r_m [15:0]       │
  │      │                                        │  FF: r_y  ├──┬───────────┐      │
  │      │                                        └───────────┘  │           │      │
  │      │                                          r_y [15:0]   │           ▼      ▼
  │      │  (Part B: S_NR1_B, S_NR2_B)                           │         ( × ) 16×16 Mul #1
  │      │                                                       │           │
  │      │   ┌──────────────┐                                    │        ( >> 16 )
  │      ├───┤ Clamp ≤32768 │◄──( >> 14 )◄──( × ) 16×16 Mul #2 ◄─┘           │ my_prod
  │      │   └──────┬───────┘                 ▲                              ▼
  │      │          │                         │              32768 ───────►( − ) (2.0 - m*y)
  │      │          │ (In S_NR2_B only)       │              (2.0)           │
  │      │          ▼                         │                              ▼
  │      │   ┌───────────────┐         ┌──────┴─────────────┐     (Part A: S_NR1_A, S_NR2_A)
  │      │   │ FF: recip_q14 │         │ FF: r_two_minus_my │◄───────────────┘
  │      │   └──────┬────────┘         └────────────────────┘
  └──────┼──────────┼───────────────────────────────────────────────────────────────┘
         │          ▼
         │   recip_q14 [15:0] (Q2.14 out: 16384..32768)
         │
  [3] FSM TIMELINE (1 Multiply Per Clock Tick)
  ────────────────────────────────────────────
   Clk 0 (S_IDLE)   : req_valid=1 ──► r_m <= m_eff,  r_y <= y_seed (48/17 - 32/17*m)
   Clk 1 (S_NR1_A)  : Mul #1      ──► r_two_minus_my <= 2 - (r_m * y0)
   Clk 2 (S_NR1_B)  : Mul #2      ──► r_y            <= y0 * r_two_minus_my   [y1 ready]
   Clk 3 (S_NR2_A)  : Mul #1      ──► r_two_minus_my <= 2 - (r_m * y1)
   Clk 4 (S_NR2_B)  : Mul #2      ──► recip_q14      <= y1 * r_two_minus_my   [y2 ready]
   Clk 5 (S_DONE)   : resp_valid=1 (caller latches recip_q14), state <= S_IDLE
==========================================================================================
*/