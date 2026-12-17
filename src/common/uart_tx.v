// 8N1 transmitter. 50 MHz / 100 = 500 kbaud (Mojo AVR link rate).
module uart_tx #(
    parameter CLK_PER_BIT = 100
) (
    input  wire       clk,
    input  wire       rst,
    input  wire [7:0] data,
    input  wire       start,   // one-cycle pulse while !busy
    output reg        busy = 1'b0,
    output reg        tx   = 1'b1
);
    reg [7:0] ctr  = 8'd0;
    reg [3:0] bitn = 4'd0;
    reg [9:0] sh   = 10'h3FF;

    always @(posedge clk) begin
        if (rst) begin
            busy <= 1'b0;
            tx   <= 1'b1;
        end else if (!busy) begin
            tx <= 1'b1;
            if (start) begin
                sh   <= {1'b1, data, 1'b0};   // stop, data LSB-first, start
                busy <= 1'b1;
                ctr  <= 8'd0;
                bitn <= 4'd0;
            end
        end else begin
            tx <= sh[0];
            if (ctr == CLK_PER_BIT - 1) begin
                ctr <= 8'd0;
                sh  <= {1'b1, sh[9:1]};
                if (bitn == 4'd9) busy <= 1'b0;
                else              bitn <= bitn + 4'd1;
            end else begin
                ctr <= ctr + 8'd1;
            end
        end
    end
endmodule
