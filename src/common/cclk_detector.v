// The AVR holds cclk low while it is configuring / busy and releases it high
// once it is ready to talk. Do not drive any AVR-facing line until cclk has
// been high for ~1024 clocks (Mojo rule, avoids contention).
module cclk_detector (
    input  wire clk,
    input  wire cclk,
    output reg  ready = 1'b0
);
    reg [1:0] sync = 2'b00;
    reg [9:0] cnt  = 10'd0;

    always @(posedge clk) begin
        sync <= {sync[0], cclk};
        if (!sync[1]) begin
            cnt   <= 10'd0;
            ready <= 1'b0;
        end else if (cnt != 10'h3FF) begin
            cnt <= cnt + 10'd1;
        end else begin
            ready <= 1'b1;
        end
    end
endmodule
