// Probe v2: thermal ring oscillators + stochastic bare-pin electrodes + spatial heater.
//
// Telemetry frame (type 0x02), one per window (default 10 ms):
//   A5 5A | 02 | len=70 | payload | crc16 (CCITT-FALSE, big-endian, over type..payload)
//   payload (LE):
//     0  seq u16
//     2  status: [3:0] heater mask, [4] pin mode, [5] led override
//     3  drops u8 (frames lost to a full FIFO, saturating)
//     4  window_ms u8
//     5  [1:0] release divider select, [7:4] heater obs junk
//     6  ro[0..4] u24 counts per window   (TL, TR, BL, BR, centre)
//    21  pin[0..7] x { fall_sum u24, fall_n u16 }
//    61  detector: flags ([0] touch, [1] thermal event, [3:2] side), poke u8,
//        noise u8, rate s16 (ppm/bin, smoothed), x(P66B) u24 Q16 clocks
//
// Commands PC -> FPGA: [0x80|cmd] [arg 0..127]
//   01 window_ms (1..50)        02 heater mask (4 bits, 60 s watchdog)
//   03 led[7:1] override value  04 led override enable (0/1)
//   05 pin mode (0 relax, 1 passive)
//   06 release divider (0..3: release osc / 2^(7..10))
//   08 inter-byte gap, us       09 flush FIFO + clear drops
module probe_top (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       cclk,
    output wire [7:0] led,
    input  wire       avr_tx,
    output wire       avr_rx,
    input  wire       avr_rx_busy,
    inout  wire [7:0] pad
);
    localparam NRO = 5, NPIN = 8, PLEN = 70, FLEN = PLEN + 6;

    reg [1:0] rst_s = 2'b11;
    always @(posedge clk) rst_s <= {rst_s[0], ~rst_n};
    wire rst = rst_s[1];

    wire ready;
    cclk_detector u_cclk (.clk(clk), .cclk(cclk), .ready(ready));
    reg [1:0] busy_s = 2'b11;
    always @(posedge clk) busy_s <= {busy_s[0], avr_rx_busy};
    wire avr_busy = busy_s[1];

    // ---------------- commands ----------------
    wire [7:0] rx_data; wire rx_valid;
    uart_rx u_rx (.clk(clk), .rst(rst), .rx(avr_tx), .data(rx_data), .valid(rx_valid));

    reg [6:0]  cmd = 0;  reg have_cmd = 1'b0;
    reg [5:0]  window_ms = 6'd10;
    reg [3:0]  heat_mask = 4'd0;
    reg [6:0]  led_ovr = 7'd0;  reg led_ovr_en = 1'b0;
    reg        pin_mode = 1'b0;
    reg [1:0]  rel_sel = 2'd0;
    reg [6:0]  gap_us = 7'd30;
    reg        flush_req = 1'b0;
    reg [15:0] ms_ctr = 0;  reg [15:0] heat_wd = 0;

    wire ms_tick = (ms_ctr == 16'd49_999);
    always @(posedge clk) ms_ctr <= ms_tick ? 16'd0 : ms_ctr + 16'd1;

    wire flush_now;
    always @(posedge clk) begin
        if (rst) begin
            heat_mask <= 0; have_cmd <= 0; led_ovr_en <= 0; flush_req <= 0;
        end else begin
            if (flush_now) flush_req <= 1'b0;
            if (ms_tick) begin
                if (heat_wd != 0) heat_wd <= heat_wd - 16'd1;
                else              heat_mask <= 4'd0;          // watchdog: heater off
            end
            if (rx_valid) begin
                if (rx_data[7]) begin
                    cmd <= rx_data[6:0]; have_cmd <= 1'b1;
                end else if (have_cmd) begin
                    have_cmd <= 1'b0;
                    case (cmd)
                        7'd1: if (rx_data >= 1 && rx_data <= 50) window_ms <= rx_data[5:0];
                        7'd2: begin heat_mask <= rx_data[3:0]; heat_wd <= 16'd60_000; end
                        7'd3: led_ovr <= rx_data[6:0];
                        7'd4: led_ovr_en <= rx_data[0];
                        7'd5: pin_mode <= rx_data[0];
                        7'd6: rel_sel <= rx_data[1:0];
                        7'd8: gap_us <= rx_data[6:0];
                        7'd9: flush_req <= 1'b1;
                        default: ;
                    endcase
                end
            end
        end
    end

    // ---------------- window sequencer ----------------
    reg [21:0] w = 0;
    reg [21:0] wlen = 22'd500_000;
    always @(posedge clk) wlen <= window_ms * 22'd50_000;
    wire w_end = (w >= wlen - 1);
    always @(posedge clk) w <= w_end ? 22'd0 : w + 22'd1;

    reg ro_en = 1'b0, ro_clr = 1'b1, ro_latch = 1'b0, snap = 1'b0;
    always @(posedge clk) begin
        ro_clr   <= (w < 22'd3) || w_end;
        ro_en    <= (w >= 22'd4) && (w < wlen - 16);
        ro_latch <= (w == wlen - 3);
        snap     <= (w == wlen - 2);
    end

    // ---------------- ring oscillators (placed, see probe.ucf) ----------------
    wire [24*NRO-1:0] ro_cnt;
    ro_counter ro0 (.en(ro_en), .clr(ro_clr), .count(ro_cnt[ 0 +: 24]));  // top-left
    ro_counter ro1 (.en(ro_en), .clr(ro_clr), .count(ro_cnt[24 +: 24]));  // top-right
    ro_counter ro2 (.en(ro_en), .clr(ro_clr), .count(ro_cnt[48 +: 24]));  // bottom-left
    ro_counter ro3 (.en(ro_en), .clr(ro_clr), .count(ro_cnt[72 +: 24]));  // bottom-right
    ro_counter ro4 (.en(ro_en), .clr(ro_clr), .count(ro_cnt[96 +: 24]));  // centre
    reg [24*NRO-1:0] ro_snap = 0;
    always @(posedge clk) if (ro_latch) ro_snap <= ro_cnt;

    // free-running release oscillator: async timebase for the pin electrodes
    wire [23:0] rel_cnt;
    ro_counter rorel (.en(1'b1), .clr(1'b0), .count(rel_cnt));
    wire rel_r = rel_cnt[6 + rel_sel];
    wire lvl_a = rel_cnt[7 + rel_sel];
    // smear the release phase over a whole clock period (see rel_dither.v)
    wire rel_a;
    rel_dither u_rdith (.rel_a(rel_r), .rel_d(rel_a));

    // ---------------- heater ----------------
    wire [3:0] heat_obs;
    heater_group #(.N(16)) h0 (.en(heat_mask[0]), .obs(heat_obs[0]));   // upper-left quadrant
    heater_group #(.N(16)) h1 (.en(heat_mask[1]), .obs(heat_obs[1]));   // upper-right
    heater_group #(.N(16)) h2 (.en(heat_mask[2]), .obs(heat_obs[2]));   // lower-left
    heater_group #(.N(16)) h3 (.en(heat_mask[3]), .obs(heat_obs[3]));   // lower-right
    reg [3:0] heat_obs_s = 0;
    always @(posedge clk) heat_obs_s <= heat_obs;

    // ---------------- pin electrodes ----------------
    wire [24*NPIN-1:0] p_fs, p_rs;
    wire [16*NPIN-1:0] p_fn, p_rn;
    genvar g;
    generate
        for (g = 0; g < NPIN; g = g + 1) begin : pin
            wire po, pt, pi;
            IOBUF #(.DRIVE(2), .IOSTANDARD("LVCMOS33"), .SLEW("SLOW"))
                u_io (.O(pi), .IO(pad[g]), .I(po), .T(pt));
            pin_probe u (.clk(clk), .rst(rst), .mode(pin_mode), .snap(snap),
                         .rel_a(rel_a), .lvl_a(lvl_a),
                         .pad_o(po), .pad_t(pt), .pad_i(pi),
                         .fall_sum(p_fs[24*g +: 24]), .fall_n(p_fn[16*g +: 16]),
                         .rise_sum(p_rs[24*g +: 24]), .rise_n(p_rn[16*g +: 16]));
        end
    endgenerate

    // ---------------- on-chip touch detector (fast: decides every 10 ms) ----------------
    reg snap_d = 1'b0;
    always @(posedge clk) snap_d <= snap;           // pin snapshots valid now
    wire        det_touch, det_evt;
    wire [7:0]  det_poke, det_noise;
    wire [1:0]  det_side;
    wire signed [15:0] det_rate;
    wire [23:0] det_x;
    touch_fast u_det (
        .clk(clk), .rst(rst), .win_valid(snap_d),
        .fs({p_fs[24*6 +: 24], p_fs[24*4 +: 24], p_fs[24*2 +: 24], p_fs[0 +: 24]}),
        .fn({p_fn[16*6 +: 16], p_fn[16*4 +: 16], p_fn[16*2 +: 16], p_fn[0 +: 16]}),
        .ro(ro_snap), .heat(heat_mask != 4'd0),
        .touched(det_touch), .poke(det_poke), .noise(det_noise), .side(det_side),
        .rate(det_rate), .therm_evt(det_evt), .x_dbg(det_x));

    // ---------------- frame assembly ----------------
    reg [15:0] seq = 0;
    reg [71:0] hdr_det = 0;
    reg [7:0]  drops = 0;
    reg [7:0]  hdr_status = 0, hdr_win = 0, hdr_junk = 0;
    reg [15:0] hdr_seq = 0;

    wire [8*PLEN-1:0] payload;
    assign payload[15:0]  = hdr_seq;
    assign payload[23:16] = hdr_status;
    assign payload[31:24] = drops;
    assign payload[39:32] = hdr_win;
    assign payload[47:40] = hdr_junk;
    assign payload[48 +: 24*NRO] = ro_snap;
    generate
        for (g = 0; g < NPIN; g = g + 1) begin : pl
            assign payload[168 + 40*g +: 40] = {p_fn[16*g +: 16], p_fs[24*g +: 24]};
        end
    endgenerate
    assign payload[488 +: 72] = hdr_det;

    function [15:0] crc16;
        input [15:0] c; input [7:0] d;
        integer k; reg [15:0] x;
        begin
            x = c ^ {d, 8'h00};
            for (k = 0; k < 8; k = k + 1) x = x[15] ? ({x[14:0], 1'b0} ^ 16'h1021) : {x[14:0], 1'b0};
            crc16 = x;
        end
    endfunction

    wire [11:0] fifo_count;
    reg         ser = 1'b0;
    reg  [7:0]  idx = 0;
    reg  [15:0] crc = 16'hFFFF;
    reg  [7:0]  fbyte;
    reg         f_wr = 1'b0;
    reg  [7:0]  f_din = 0;

    always @(*) begin
        if      (idx == 0) fbyte = 8'hA5;
        else if (idx == 1) fbyte = 8'h5A;
        else if (idx == 2) fbyte = 8'h02;
        else if (idx == 3) fbyte = PLEN;
        else if (idx < 4 + PLEN) fbyte = payload[8*(idx - 4) +: 8];
        else if (idx == 4 + PLEN) fbyte = crc[15:8];
        else fbyte = crc[7:0];
    end

    reg [1:0] dr = 0;   // drain state, declared early for flush_now
    assign flush_now = flush_req && !ser && dr == 2'd0;

    always @(posedge clk) begin
        f_wr <= 1'b0;
        if (rst) begin
            ser <= 1'b0;
        end else begin
            if (flush_now) drops <= 8'd0;
            if (snap) begin
                seq <= seq + 16'd1;
                if (!ser && !flush_req && ready && fifo_count <= (12'd2048 - FLEN)) begin
                    ser        <= 1'b1;
                    idx        <= 0;
                    crc        <= 16'hFFFF;
                    hdr_seq    <= seq;
                    hdr_status <= {2'b00, led_ovr_en, pin_mode, heat_mask};
                    hdr_win    <= {2'b00, window_ms};
                    hdr_junk   <= {heat_obs_s, 2'b00, rel_sel};
                // det: flags | poke | noise | rate s16 | x(P66B) u24
                hdr_det    <= {det_x, det_rate, det_noise, det_poke,
                               4'd0, det_side, det_evt, det_touch};
                end else if (drops != 8'hFF)
                    drops <= drops + 8'd1;
            end else if (ser) begin
                f_wr  <= 1'b1;
                f_din <= fbyte;
                if (idx >= 2 && idx < 4 + PLEN) crc <= crc16(crc, fbyte);
                if (idx == FLEN - 1) ser <= 1'b0;
                idx <= idx + 8'd1;
            end
        end
    end

    // ---------------- FIFO -> UART (paced) ----------------
    wire [7:0] f_dout;
    reg        f_rd = 1'b0;
    sync_fifo #(.AW(11)) u_fifo (.clk(clk), .rst(rst | flush_now), .wr(f_wr), .din(f_din),
                                 .rd(f_rd), .dout(f_dout), .count(fifo_count));

    reg  [7:0] tx_data = 0;  reg tx_start = 1'b0;  wire tx_busy, tx_line;
    uart_tx u_tx (.clk(clk), .rst(rst), .data(tx_data), .start(tx_start), .busy(tx_busy), .tx(tx_line));
    assign avr_rx = ready ? tx_line : 1'bz;

    // The AVR drops bytes (UART overrun while it services USB) if a frame is
    // sent as one burst; space the bytes out by gap_us.
    reg [12:0] gap_ctr = 0;
    always @(posedge clk) begin
        f_rd <= 1'b0; tx_start <= 1'b0;
        if (rst) dr <= 0;
        else case (dr)
            2'd0: if (fifo_count != 0 && ready && !avr_busy && !tx_busy && !flush_req) dr <= 2'd1;
            2'd1: begin tx_data <= f_dout; tx_start <= 1'b1; f_rd <= 1'b1; dr <= 2'd2; end
            2'd2: if (!tx_start && !tx_busy) begin dr <= 2'd3; gap_ctr <= gap_us * 13'd50; end
            2'd3: if (gap_ctr == 0) dr <= 2'd0; else gap_ctr <= gap_ctr - 13'd1;
        endcase
    end

    // ---------------- LEDs: every one is a sensor readout, ALL dark when untouched ----------------
    // 0 TOUCH (capacitive, debounced in the detector, 10 ms decisions)
    // 1 pressure (PWM ~ step strength)          2 firm press (strength >= 150)
    // 3 cooling rate (PWM, finger cooling die)  4 thermal touch event (ring oscillators)
    // 5 raw measurement noise (PWM flicker)     7:6 where: bottom=01 right=10 top=11 left=blink
    reg [24:0] hb = 0;
    always @(posedge clk) hb <= hb + 25'd1;
    wire [7:0] pwm = hb[15:8];                       // ~760 Hz PWM
    function [7:0] gam; input [7:0] b; reg [15:0] s; begin s = b * b; gam = s[15:8]; end endfunction

    wire [9:0] rate_b = (det_rate <= 0) ? 10'd0 : (det_rate > 63) ? 10'd255 : {det_rate[7:0], 2'b00};
    wire [1:0] where  = (det_side == 2'd1)  ? 2'b01 :      // bottom
                        (det_side == 2'd2)  ? 2'b10 :      // right
                        (det_side == 2'd3)  ? 2'b11 :      // top
                                              {2{hb[21]}}; // left: blink ~12 Hz
    wire [6:0] sense = {7{det_touch}} & {
        where,
        pwm < gam(det_noise),
        det_evt,
        pwm < gam(rate_b[7:0]),
        det_poke >= 8'd150,
        pwm < gam(det_poke)
    };
    assign led = {led_ovr_en ? led_ovr : sense, det_touch};
endmodule
