// =============================================================================
// 16x16 W8A16 Systolic Array (yt_systolic_array.sv)
// 256 Processing Elements: INT16 activations flow east, INT8 weights flow south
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
