// =============================================================================
// W8A16 Multiply-Accumulate Unit (yt_mac_w8a16.sv)
// Signed INT16 Activation (Q7.8 / Q0.15) x Signed INT8 Weight/KV -> Signed INT32
// Pure standard-cell friendly (zero FP, zero DSP hard-macro dependency for SKY130)


// Multiplies 16-bit activation (made from token and position embedding) 
// by 8-bit signed weights and adds to 32 bit running
// total on each enabled clock tick.
// =============================================================================
`default_nettype none

module yt_mac_w8a16 #(
    parameter int ACT_W = 16,
    parameter int WGT_W = 8,
    parameter int ACC_W = 32
)(
    input  wire                       clk, 
    input  wire                       rst_n, // wipe memory active low (used when powering on or rebooting NPU)
    input  wire                       clear_acc, // start fresh dot product
    input  wire                       en, // only accumlate when 1
    input  wire  signed [ACT_W-1:0]   a_in, // signed 16bit activations
    input  wire  signed [WGT_W-1:0]   b_in, // signed 8bit weights
    output logic signed [ACC_W-1:0]   acc_out // signed 32bit accumulation
);

    logic signed [ACT_W+WGT_W-1:0] prod; // 24-bit exact product
    logic signed [ACC_W:0]         sum_ext;

    // 16 * 8 = 24 bits, and recalculate continuously as inputs change
    // widen both to 33 bits before adding for safety margin.
    assign prod    = a_in * b_in;
    assign sum_ext = 33'(acc_out) + 33'(prod);

    // a flip-flop that only updates acc_out on a rising clock edge or when rst_n drops to 0
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            acc_out <= '0;
        end else if (clear_acc) begin
            acc_out <= '0;
        end else if (en) begin
            // Saturating INT32 accumulation
            if (sum_ext > 33'sd2147483647)
                acc_out <= 32'sd2147483647;
            else if (sum_ext < -33'sd2147483648)
                acc_out <= -32'sd2147483648;
            else
                acc_out <= sum_ext[31:0];
        end
    end

endmodule

`default_nettype wire

//  a_in [15:0] ──┐
//                ├──►( × )──► prod [23:0] ──(33b)──┐
//  b_in  [7:0] ──┘                                 ├──►( + )──► sum_ext [32:0]
//                                       ┌───(33b)──┘                │
//                                       │                           ▼
//                                       │                  ┌─────────────────┐
//                                       │                  │  Clamp / Sat    │
//                                       │                  │  [-2^31..2^31-1]│
//                                       │                  └────────┬────────┘
//                                       │                           │
//                                       │   '0 ──►┌─────┐           │
//                                       │         │ MUX │◄──────────┘
//                                       │         └──┬──┘  ▲ clear_acc
//                                       │            │
//                                       │            ▼
//                                       │      ┌───────────┐
//                                      └──────┤ 32-bit FF │──► acc_out [31:0]
//                                  en ────────►│ (acc_out) │
//                                 clk ────────►│           │
//                               rst_n ────────►└───────────┘
