// Gated LUT ring oscillator + 24-bit counter.
// Ring: NAND(en, fb) + 4 inverters = 5 inversions -> oscillates while en=1.
// Counter: 4-bit ripple prescaler (bit0 clocked by the ring) feeding a 20-bit
// synchronous counter clocked by the prescaler MSB's falling edge (= each wrap),
// so count = {hi, pre} is exact. Read only after en has been low long enough
// for everything to settle (then it is static: no CDC games needed).
// (A full 24-stage ripple needs one slice per bit: Spartan-6 slices share a clock.)
module ro_counter (
    input  wire        en,
    input  wire        clr,     // async clear, only while en=0
    output wire [23:0] count
);
    (* KEEP = "TRUE", S = "TRUE" *) wire [4:0] r;

    LUT2 #(.INIT(4'h7)) u_nand (.O(r[0]), .I0(en), .I1(r[4]));
    genvar i;
    generate
        for (i = 1; i < 5; i = i + 1) begin : inv
            LUT1 #(.INIT(2'b01)) u_inv (.O(r[i]), .I0(r[i-1]));
        end
    endgenerate

    (* KEEP = "TRUE" *) wire [3:0] pre;
    generate
        for (i = 0; i < 4; i = i + 1) begin : rip
            reg q = 1'b0;
            if (i == 0) begin : b0
                always @(posedge r[4] or posedge clr) if (clr) q <= 1'b0; else q <= ~q;
            end else begin : bn
                always @(negedge pre[i-1] or posedge clr) if (clr) q <= 1'b0; else q <= ~q;
            end
            assign pre[i] = q;
        end
    endgenerate

    reg [19:0] hi = 20'd0;
    always @(negedge pre[3] or posedge clr) if (clr) hi <= 20'd0; else hi <= hi + 20'd1;

    assign count = {hi, pre};
endmodule
