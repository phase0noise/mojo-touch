// Bare, unconnected FPGA pin used as an electrode: stochastic decay timing.
//
// The drive/release timing does NOT come from clk: rel_a / lvl_a come from a
// free-running ring oscillator (divided), so every release lands at a random
// phase of clk. Each shot is quantized to whole clocks, but because the phase
// is uniformly random the *mean* over many shots resolves the true decay time
// far below one clock (20 ns / sqrt(12 * shots)).
//
// relax (mode 0): pad driven to lvl_a while rel_a=0, released while rel_a=1.
//   After each release, count clocks until the pad reads !lvl (a crossing).
//   fall_* : crossings after driving high,  rise_* : after driving low.
//   Releases with no crossing are simply not counted.
// passive (mode 1): pad never driven. fall_sum = clocks it read 1,
//   fall_n = transitions seen.
module pin_probe (
    input  wire        clk,
    input  wire        rst,
    input  wire        mode,
    input  wire        snap,
    input  wire        rel_a,
    input  wire        lvl_a,
    output wire        pad_o,
    output wire        pad_t,
    input  wire        pad_i,
    output reg  [23:0] fall_sum = 0,
    output reg  [15:0] fall_n   = 0,
    output reg  [23:0] rise_sum = 0,
    output reg  [15:0] rise_n   = 0
);
    assign pad_t = mode | rel_a;
    assign pad_o = lvl_a;

    // identical 2-FF synchronizers for the release strobe and the pad
    reg [2:0] rs = 0, ps = 0;
    reg [1:0] ls = 0;
    always @(posedge clk) begin
        rs <= {rs[1:0], rel_a};
        ps <= {ps[1:0], pad_i};
        ls <= {ls[0],   lvl_a};
    end
    wire r      = rs[1];
    wire r_rise = rs[1] & ~rs[2];
    wire p      = ps[1];
    wire pp     = ps[2];

    reg       active = 1'b0, L = 1'b0;
    reg [7:0] cnt = 0;

    reg       ev_f, ev_r;
    always @(*) begin
        ev_f = 1'b0; ev_r = 1'b0;
        if (mode)                          ev_f = 1'b1;
        else if (active && r && (p != L)) begin ev_f = L; ev_r = ~L; end
    end

    always @(posedge clk) begin
        if (rst || mode) begin
            active <= 1'b0;
        end else if (r_rise) begin
            active <= 1'b1; cnt <= 8'd0; L <= ls[1];
        end else if (active) begin
            if (!r || ev_f || ev_r) active <= 1'b0;
            else if (cnt != 8'hFF)  cnt <= cnt + 8'd1;
        end
    end

    wire [23:0] add_fs = mode ? {23'd0, p}       : {16'd0, cnt};
    wire [15:0] add_fn = mode ? {15'd0, p != pp} : 16'd1;

    // Only the fall (drive-high, decay-low) direction is accumulated: pull-down
    // pins never rise on their own and floating pins never cross at all
    // (measured), and carry chains are the scarce resource on the LX9.
    // The event (if any) in the snapshot cycle itself is dropped: negligible.
    reg [23:0] a_fs = 0;
    reg [15:0] a_fn = 0;
    always @(posedge clk) begin
        rise_sum <= 24'd0;
        rise_n   <= 16'd0;
        if (snap) begin
            fall_sum <= a_fs;
            fall_n   <= a_fn;
            a_fs <= 0; a_fn <= 0;
        end else if (ev_f) begin
            a_fs <= a_fs + add_fs; a_fn <= a_fn + add_fn;
        end
    end
endmodule
