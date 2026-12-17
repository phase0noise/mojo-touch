// Phase 0: prove the Mojo USB link.
//  - LED0 heartbeat, LED1 = AVR link ready
//  - LED7..2 = low 6 bits of the last byte received from the PC
//  - 100 Hz telemetry frame to the PC:
//      A5 5A | type=00 | len=11 | seq u32 | last_rx | rx_count u16 | flags | busy_seen
//            | busy_edges | busy_hi | sum      (sum = 8-bit sum of type..payload)
//    flags[0] = avr_rx_busy level now, [1] = cclk ready, [2] = ignoring busy
//  - send a byte with bit 7 set to ignore avr_rx_busy (link experiment),
//    bit 6 set for back-to-back frames (throughput test)
module link_top (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       cclk,
    output wire [7:0] led,
    input  wire       avr_tx,       // AVR -> FPGA
    output wire       avr_rx,       // FPGA -> AVR
    input  wire       avr_rx_busy
);
    // reset from the button
    reg [1:0] rst_s = 2'b11;
    always @(posedge clk) rst_s <= {rst_s[0], ~rst_n};
    wire rst = rst_s[1];

    wire ready;
    cclk_detector u_cclk (.clk(clk), .cclk(cclk), .ready(ready));

    reg [1:0] busy_s = 2'b00;
    always @(posedge clk) busy_s <= {busy_s[0], avr_rx_busy};
    wire avr_busy = busy_s[1];

    // ---- RX ----
    wire [7:0] rx_data;
    wire       rx_valid;
    uart_rx u_rx (.clk(clk), .rst(rst), .rx(avr_tx), .data(rx_data), .valid(rx_valid));

    reg [7:0]  last_rx  = 8'd0;
    reg [15:0] rx_count = 16'd0;
    always @(posedge clk) if (rx_valid) begin
        last_rx  <= rx_data;
        rx_count <= rx_count + 16'd1;
    end

    // ---- TX ----
    reg  [7:0] tx_data  = 8'd0;
    reg        tx_start = 1'b0;
    wire       tx_busy;
    wire       tx_line;
    uart_tx u_tx (.clk(clk), .rst(rst), .data(tx_data), .start(tx_start),
                  .busy(tx_busy), .tx(tx_line));
    assign avr_rx = ready ? tx_line : 1'bz;

    // 100 Hz frame tick
    reg [18:0] tick_ctr = 19'd0;
    wire tick = (tick_ctr == 19'd499_999);
    always @(posedge clk) tick_ctr <= tick ? 19'd0 : tick_ctr + 19'd1;

    reg [31:0] seq       = 32'd0;
    reg [7:0]  busy_seen = 8'd0;
    reg        sending   = 1'b0;
    reg [3:0]  idx       = 4'd0;
    reg [7:0]  sum       = 8'd0;
    reg        blk       = 1'b0;

    // avr_rx_busy characterisation, per 10 ms window
    reg        busy_prev  = 1'b0;
    reg [7:0]  busy_edges = 8'd0;
    reg [18:0] busy_hi    = 19'd0;
    wire       ignore_busy = last_rx[7];
    wire       burst       = last_rx[6];   // frames back-to-back: throughput test

    // snapshot
    reg [31:0] s_seq; reg [7:0] s_last; reg [15:0] s_cnt; reg [7:0] s_flags; reg [7:0] s_busy;
    reg [7:0]  s_edges; reg [7:0] s_hi;

    // frame: A5 5A | type | len | payload[len] | sum(type..payload)
    reg [7:0] byte_mux;
    always @(*) begin
        case (idx)
            4'd0:  byte_mux = 8'hA5;
            4'd1:  byte_mux = 8'h5A;
            4'd2:  byte_mux = 8'h00;          // type 0 = link test
            4'd3:  byte_mux = 8'd11;          // payload length
            4'd4:  byte_mux = s_seq[7:0];
            4'd5:  byte_mux = s_seq[15:8];
            4'd6:  byte_mux = s_seq[23:16];
            4'd7:  byte_mux = s_seq[31:24];
            4'd8:  byte_mux = s_last;
            4'd9:  byte_mux = s_cnt[7:0];
            4'd10: byte_mux = s_cnt[15:8];
            4'd11: byte_mux = s_flags;
            4'd12: byte_mux = s_busy;
            4'd13: byte_mux = s_edges;
            4'd14: byte_mux = s_hi;           // busy high time, units of 2048 clk (244 = 100%)
            default: byte_mux = sum;
        endcase
    end

    always @(posedge clk) begin
        busy_prev <= avr_busy;
        if (tick) begin
            s_edges    <= busy_edges;
            s_hi       <= busy_hi[18:11];
            busy_edges <= 8'd0;
            busy_hi    <= 19'd0;
        end else begin
            if (busy_prev != avr_busy && busy_edges != 8'hFF) busy_edges <= busy_edges + 8'd1;
            if (avr_busy) busy_hi <= busy_hi + 19'd1;
        end
    end

    always @(posedge clk) begin
        tx_start <= 1'b0;
        if (rst) begin
            sending <= 1'b0;
        end else if (!sending) begin
            if ((tick || burst) && ready) begin
                sending <= 1'b1;
                idx     <= 4'd0;
                sum     <= 8'd0;
                s_seq   <= seq;
                s_last  <= last_rx;
                s_cnt   <= rx_count;
                s_flags <= {5'd0, ignore_busy, ready, avr_busy};
                s_busy  <= busy_seen;
                seq     <= seq + 32'd1;
            end
        end else if (!tx_start && !tx_busy) begin
            if (avr_busy && !ignore_busy) begin
                // count each byte that had to wait for the AVR
                if (!blk && busy_seen != 8'hFF) busy_seen <= busy_seen + 8'd1;
                blk <= 1'b1;
            end else begin
                blk      <= 1'b0;
                tx_start <= 1'b1;
                tx_data  <= byte_mux;
                if (idx >= 4'd2) sum <= sum + byte_mux;
                if (idx == 4'd15) sending <= 1'b0;
                else              idx     <= idx + 4'd1;
            end
        end
    end

    // heartbeat ~1.5 Hz
    reg [24:0] hb = 25'd0;
    always @(posedge clk) hb <= hb + 25'd1;

    assign led = {last_rx[5:0], ready, hb[24]};
endmodule
