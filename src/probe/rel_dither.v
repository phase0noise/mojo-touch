// Random sub-cycle dither for the pin-electrode release strobe.
//
// rel_a comes from a free-running ring oscillator. Its phase against the 50 MHz
// sampling clock is only "random" while the oscillator/clock ratio is irrational
// enough; as the die temperature sweeps (finger on/off), the ratio passes through
// low-order rationals and every pin's averaged decay time jumps (measured: up to
// +-1500 Q16 units). Here the strobe goes through a 64-stage LUT delay line
// (~0.3-0.6 ns per stage, >= one clock period in total) and the tap advances by one
// for every release, so the release phase is smeared over the whole clock period
// regardless of the ratio.
//
// The tap select advances on the falling edge of the LAST stage,
// i.e. after a falling edge has left the whole chain: all taps are low then, so
// changing the select cannot create a glitch.
module rel_dither (
    input  wire rel_a,
    output wire rel_d
);
    (* KEEP = "TRUE", S = "TRUE" *) wire [63:0] c;
    assign c[0] = rel_a;
    genvar k;
    generate
        for (k = 1; k < 64; k = k + 1) begin : dly
            LUT1 #(.INIT(2'b10)) u_buf (.O(c[k]), .I0(c[k-1]));
        end
    endgenerate

    // Taps are swept IN ORDER, not randomly: the ring-oscillator phase sequence is
    // quasi-periodic (low discrepancy -> averages converge ~1/N, ~3x less noise than
    // random dithering, measured), and an ordered sweep keeps that property while
    // filling the gaps when the oscillator/clock ratio sits on a simple fraction.
    // (A random LFSR order was tried: resonances gone but noise x3.)
    reg [5:0] tap = 6'd0;
    always @(negedge c[63]) tap <= tap + 6'd1;

    assign rel_d = c[tap];
endmodule
