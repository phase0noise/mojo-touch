`timescale 1ns / 1ps
// Replays recorded windows (sim/win.hex) through touch_fast and writes one line per
// window: touched poke noise side x_dbg (decimal). Compared against tools/detmodel3.py.
module tb_touch_fast;
    reg clk = 0;
    always #10 clk = ~clk;

    reg          win_valid = 0;
    reg  [95:0]  fs = 0;
    reg  [63:0]  fn = 0;
    reg  [119:0] ro = 0;
    wire touched, therm_evt;
    wire [7:0] poke, noise;
    wire [1:0] side;
    wire signed [15:0] rate;
    wire [23:0] x_dbg;

    touch_fast dut (.clk(clk), .rst(1'b0), .win_valid(win_valid), .fs(fs), .fn(fn), .ro(ro), .heat(1'b0),
                    .touched(touched), .poke(poke), .noise(noise), .side(side),
                    .rate(rate), .therm_evt(therm_evt), .x_dbg(x_dbg));

    reg [279:0] mem [0:9999];
    integer k, n, f;
    initial begin
        for (k = 0; k < 10000; k = k + 1) mem[k] = 280'd0;
        $readmemh("win.hex", mem);
        n = 0;
        while (n < 10000 && mem[n] !== 280'd0) n = n + 1;
        f = $fopen("out.txt", "w");
        for (k = 0; k < n; k = k + 1) begin
            {ro, fn, fs} = mem[k];
            @(posedge clk); win_valid <= 1;
            @(posedge clk); win_valid <= 0;
            repeat (1500) @(posedge clk);
            $fwrite(f, "%0d %0d %0d %0d %0d\n", touched, poke, noise, side, x_dbg);
        end
        $fclose(f);
        $finish;
    end
endmodule
