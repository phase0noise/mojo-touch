// Simple synchronous byte FIFO in block RAM. dout = mem[rd_ptr], registered
// (valid one clock after rd_ptr / a write settles).
module sync_fifo #(
    parameter AW = 11
) (
    input  wire          clk,
    input  wire          rst,
    input  wire          wr,
    input  wire [7:0]    din,
    input  wire          rd,
    output reg  [7:0]    dout = 8'd0,
    output reg  [AW:0]   count = 0
);
    reg [7:0]    mem [0:(1<<AW)-1];
    reg [AW-1:0] wp = 0, rp = 0;

    always @(posedge clk) begin
        if (wr) mem[wp] <= din;
        dout <= mem[rp];
    end

    always @(posedge clk) begin
        if (rst) begin
            wp <= 0; rp <= 0; count <= 0;
        end else begin
            if (wr) wp <= wp + 1'b1;
            if (rd) rp <= rp + 1'b1;
            count <= count + (wr ? 1'b1 : 1'b0) - (rd ? 1'b1 : 1'b0);
        end
    end
endmodule
