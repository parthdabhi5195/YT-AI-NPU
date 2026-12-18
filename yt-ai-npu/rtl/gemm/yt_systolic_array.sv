// =============================================================================
// 16x16 W8A16 Systolic Array (yt_systolic_array.sv)
// 256 Processing Elements: INT16 activations flow east, INT8 weights flow south


// This file just connects adjacent cells and makes the GEMM grid.
// =============================================================================
`default_nettype none

module yt_systolic_array #(
    parameter int M     = 16,
    parameter int N     = 16, 
    parameter int ACT_W = 16,
    parameter int WGT_W = 8,
    parameter int ACC_W = 32
)(
    input  wire                       clk,
    input  wire                       rst_n,
    input  wire                       clear_acc,
    input  wire                       en,
    input  wire  signed [ACT_W-1:0]   a_col   [M], // 16 signed 16-bit activations
    input  wire  signed [WGT_W-1:0]   b_row   [N], // 16 signed 8-bit weights
    output logic signed [ACC_W-1:0]   acc_out [M][N]
);

    // internal copper traces connecting adjacent cells
    logic signed [ACT_W-1:0] a_wire [M][N+1]; // N + 1. 16 cells need 17 fence post connections
    logic signed [WGT_W-1:0] b_wire [M+1][N];

    genvar gi, gj;
    generate
        for (gi = 0; gi < M; gi++) begin : gen_a_in
            // plugs 16 left-edge inputs into col 0 from input a_col
            assign a_wire[gi][0] = a_col[gi];
        end
        for (gj = 0; gj < N; gj++) begin : gen_b_in
            // plugs the 16 top-edge inputs into row 0 from input b_row
            assign b_wire[0][gj] = b_row[gj];
        end

        // two nested generate loops creates 16x16 = 256 yt_pe blocks name u_pe
        // each u_pe at [gi][gj] reads from a_wire[gi][gj] and b_wire[gi][gj]
        // multiplies them and forwards inputs one steps east and one step
        // south on the next clock tick.
        // after we process each input in a and b, we will have all accumulators in the 256 PEs
        for (gi = 0; gi < M; gi++) begin : gen_row
            for (gj = 0; gj < N; gj++) begin : gen_col
                yt_pe #(
                    .ACT_W (ACT_W),
                    .WGT_W (WGT_W),
                    .ACC_W (ACC_W)
                ) u_pe (
                    .clk       (clk),
                    .rst_n     (rst_n),
                    .clear_acc (clear_acc),
                    .en        (en),
                    .a_in      (a_wire[gi][gj]),
                    .b_in      (b_wire[gi][gj]),
                    .a_out     (a_wire[gi][gj+1]),
                    .b_out     (b_wire[gi+1][gj]),
                    .acc_out   (acc_out[gi][gj])
                );
            end
        end
    endgenerate

endmodule

`default_nettype wire

/*

  Global Controls (broadcast to all 256 PEs):  clk, rst_n, clear_acc, en

                        NORTH EDGE: 16 x INT8 Weights (b_row[0..15])
                     b_row[0]          b_row[1]                  b_row[15]
                        | (b_wire[0][0])  | (b_wire[0][1])          | (b_wire[0][15])
                        v                 v                         v
  WEST EDGE:       +---------+       +---------+               +---------+
  16 x INT16       | PE[0,0] | a_w   | PE[0,1] |  a_w          |PE[0,15] | a_wire[0][16]
  a_col[0] ------> | acc_out |-----> | acc_out |-----> ... --> | acc_out |----> (unused)
  (a_wire[0][0])   |  [0][0] | [0,1] |  [0][1] |  [0,2]        | [0][15] |
                   +---------+       +---------+               +---------+
                        | b_wire[1][0]    | b_wire[1][1]            | b_wire[1][15]
                        v                 v                         v
                   +---------+       +---------+               +---------+
  a_col[1] ------> | PE[1,0] |-----> | PE[1,1] |-----> ... --> |PE[1,15] |----> (unused)
  (a_wire[1][0])   |  [1][0] |       |  [1][1] |               | [1][15] |
                   +---------+       +---------+               +---------+
                        |                 |                         |
                        v                 v                         v
                       ...               ...                       ...
                        |                 |                         |
                        v                 v                         v
                   +---------+       +---------+               +---------+
  a_col[15] -----> |PE[15,0] |-----> |PE[15,1] |-----> ... --> |PE[15,15]|----> (unused)
  (a_wire[15][0])  | [15][0] |       | [15][1] |               |[15][15] |
                   +---------+       +---------+               +---------+
                        |                 |                         |
                        v                 v                         v
                    (unused)          (unused)                  (unused)
                 b_wire[16][0]     b_wire[16][1]             b_wire[16][15]

  OUTPUT BUS:  acc_out[0..15][0..15]  (all 256 x 32-bit stationary sums -> yt_gemm_engine)


                       b_in (8-bit weight from PE above)
                         |
                         +--------------+
                         v              |
  a_in (16-bit act) ---> (*) ---> (+)   |  (1-cycle delay reg)
    |                   24b prod  ^ |   v
    |                             | |  b_out (8-bit -> PE below)
    +---> [1-cycle delay reg]     | v
    |        |                   [acc_out[gi][gj]] (32-bit stationary register)
    |        v
    |      a_out (16-bit -> PE right)
    |
    +--- (Note: a_in*b_in stays local; only raw a_in & b_in are forwarded!)

*/