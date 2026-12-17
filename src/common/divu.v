// Unsigned restoring divider, one quotient bit per clock (NW clocks).
module divu #(
    parameter NW = 48,
    parameter DW = 34
) (
    input  wire          clk,
    input  wire          start,
    input  wire [NW-1:0] num,
    input  wire [DW-1:0] den,
    output reg  [NW-1:0] q = 0,
    output reg           done = 1'b0
);
    reg [NW-1:0] n = 0;
    reg [DW:0]   r = 0;
    reg [6:0]    k = 0;
    reg          busy = 1'b0;
    wire [DW:0]  r2 = {r[DW-1:0], n[NW-1]};

    always @(posedge clk) begin
        done <= 1'b0;
        if (start) begin
            n <= num; r <= 0; q <= 0; k <= NW; busy <= 1'b1;
        end else if (busy) begin
            n <= n << 1;
            if (r2 >= {1'b0, den}) begin r <= r2 - {1'b0, den}; q <= {q[NW-2:0], 1'b1}; end
            else                   begin r <= r2;               q <= {q[NW-2:0], 1'b0}; end
            k <= k - 7'd1;
            if (k == 7'd1) begin busy <= 1'b0; done <= 1'b1; end
        end
    end
endmodule
