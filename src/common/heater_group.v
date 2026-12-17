// A group of N short ring oscillators (3 inversions) each toggling a flip-flop.
// Purely to dissipate a little power in one place. obs = XOR of all toggle
// FFs so nothing gets trimmed (it is sampled into telemetry as junk).
module heater_group #(
    parameter N = 16
) (
    input  wire en,
    output wire obs
);
    wire [N-1:0] q;
    genvar i;
    generate
        for (i = 0; i < N; i = i + 1) begin : ring
            (* KEEP = "TRUE", S = "TRUE" *) wire [2:0] r;
            LUT2 #(.INIT(4'h7))  u_nand (.O(r[0]), .I0(en), .I1(r[2]));
            LUT1 #(.INIT(2'b01)) u_i1   (.O(r[1]), .I0(r[0]));
            LUT1 #(.INIT(2'b01)) u_i2   (.O(r[2]), .I0(r[1]));
            reg t = 1'b0;
            always @(posedge r[2] or negedge en) if (!en) t <= 1'b0; else t <= ~t;
            assign q[i] = t;
        end
    endgenerate
    assign obs = ^q;
endmodule
