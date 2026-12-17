// 8N1 receiver, samples mid-bit. 50 MHz / 100 = 500 kbaud.
module uart_rx #(
    parameter CLK_PER_BIT = 100
) (
    input  wire       clk,
    input  wire       rst,
    input  wire       rx,
    output reg  [7:0] data  = 8'd0,
    output reg        valid = 1'b0
);
    reg [2:0] s      = 3'b111;
    reg [7:0] ctr    = 8'd0;
    reg [3:0] bitn   = 4'd0;
    reg       active = 1'b0;

    wire [7:0] target = (bitn == 4'd0) ? (CLK_PER_BIT/2 - 1) : (CLK_PER_BIT - 1);

    always @(posedge clk) begin
        s     <= {s[1:0], rx};
        valid <= 1'b0;
        if (rst) begin
            active <= 1'b0;
        end else if (!active) begin
            if (!s[2]) begin
                active <= 1'b1;
                ctr    <= 8'd0;
                bitn   <= 4'd0;
            end
        end else if (ctr != target) begin
            ctr <= ctr + 8'd1;
        end else begin
            ctr <= 8'd0;
            if (bitn == 4'd0) begin
                if (s[2]) active <= 1'b0;          // glitch, not a start bit
                else      bitn   <= 4'd1;
            end else if (bitn <= 4'd8) begin
                data <= {s[2], data[7:1]};
                bitn <= bitn + 4'd1;
            end else begin
                valid  <= s[2];                    // good stop bit
                active <= 1'b0;
            end
        end
    end
endmodule
