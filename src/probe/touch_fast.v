// On-chip touch detector v3. Bit-exact with tools/detmodel3.py (see there for the physics).
// Every 10 ms window, on 100 ms sliding sums of the 4 pull-down pin electrodes:
//   decay time x_i, thermally corrected by the ring oscillators (xc = x + 0.3125*ppm),
//   residual vs a tracked baseline, score = mean of the two largest residuals,
//   debounced on/off thresholds, baseline creeping slowly while touched,
//   held off while (and 3 s after) the heater runs.
// Thermal LED channel: rate of the summed ring counts per 25-window bin, smoothed.
module touch_fast (
    input  wire         clk,
    input  wire         rst,
    input  wire         win_valid,      // one pulse per window, inputs valid
    input  wire [95:0]  fs,             // 4 x fall_sum u24
    input  wire [63:0]  fn,             // 4 x fall_n  u16
    input  wire [119:0] ro,             // 5 x ring counts u24
    input  wire         heat,           // any heater group on
    output reg          touched   = 1'b0,
    output reg  [7:0]   poke      = 8'd0,
    output reg  [7:0]   noise     = 8'd0,
    output reg  [1:0]   side      = 2'd0,
    output reg  signed [15:0] rate = 16'sd0,
    output reg          therm_evt = 1'b0,
    output reg  [23:0]  x_dbg     = 24'd0
);
    localparam W = 10, WARM = 300, ON_TH = 230, OFF_TH = 80, N_ON = 6, N_OFF = 6,
               MAX_ON = 3000, HEAT_HOLD = 300, BIN = 25, THERM_EVT = 45;

    // ---------------- shared divider ----------------
    reg         d_start = 1'b0;
    reg  [47:0] d_num = 0;
    reg  [33:0] d_den = 1;
    wire [47:0] d_q;
    wire        d_done;
    divu #(.NW(48), .DW(34)) u_div (.clk(clk), .start(d_start), .num(d_num), .den(d_den),
                                    .q(d_q), .done(d_done));

    // ---------------- ring buffer {x, fs, fn} per pin, 16 slots (10 used) ----------------
    reg  [63:0] ring [0:63];
    reg  [5:0]  raddr = 0, waddr = 0;
    reg         rwe = 1'b0;
    reg  [63:0] rwd = 0;
    always @(posedge clk) if (rwe) ring[waddr] <= rwd;   // lands one clock after S_PIN
    wire [63:0] rq = ring[raddr];

    // ring-oscillator sliding sum
    reg  [26:0] rro [0:15];
    reg  [31:0] rs = 0, rs0 = 0;

    // ---------------- per-pin state ----------------
    reg [27:0] sfs [0:3];
    reg [19:0] sfn [0:3];
    reg [33:0] baseq [0:3];            // baseline << 8 (non-negative)
    reg [23:0] xr [0:3];               // x this window
    reg [23:0] xo [0:3];               // x W windows ago
    reg signed [25:0] xc [0:3];        // thermally corrected
    reg signed [25:0] rr [0:3];        // residual
    integer q;
    initial begin
        for (q = 0; q < 64; q = q + 1) ring[q] = 64'd0;
        for (q = 0; q < 16; q = q + 1) rro[q] = 27'd0;
        for (q = 0; q < 4; q = q + 1) begin
            sfs[q] = 0; sfn[q] = 0; baseq[q] = 0; xr[q] = 0; xo[q] = 0; xc[q] = 0; rr[q] = 0;
        end
    end

    reg [95:0] fs_l = 0;
    reg [63:0] fn_l = 0;
    reg [26:0] ros_l = 0;

    reg [8:0]  n = 0;
    reg [3:0]  p = 0;
    reg [1:0]  i = 0;
    wire       filling = (n < W);
    wire       warm    = (n < WARM);
    reg [23:0] xi = 0;

    reg [2:0]  c_on = 0;
    reg [3:0]  c_off = 0;
    reg [11:0] t_on = 0;
    reg [8:0]  hold = 0;
    reg        gate = 1'b0;

    wire [23:0] fs_i = fs_l[24*i +: 24];
    wire [15:0] fn_i = fn_l[16*i +: 16];
    wire [26:0] ro_sum = ro[0 +: 24] + ro[24 +: 24] + ro[48 +: 24] + ro[72 +: 24] + ro[96 +: 24];

    // ppm and correction
    reg  signed [24:0] ppm = 0;
    reg                pneg = 1'b0;
    wire signed [32:0] rsd   = $signed({1'b0, rs}) - $signed({1'b0, rs0});
    wire [31:0]        rsabs = rsd[32] ? (~rsd[31:0] + 32'd1) : rsd[31:0];
    wire [11:0]        rsc   = (rs0[31:20] == 0) ? 12'd1 : rs0[31:20];
    wire signed [27:0] p5    = ppm * 5;
    wire signed [25:0] corr  = p5 >>> 4;

    // top-2 score and argmax over registered residuals
    wire signed [25:0] a0 = rr[0], a1 = rr[1], a2 = rr[2], a3 = rr[3];
    wire signed [25:0] h01 = (a0 > a1) ? a0 : a1, l01 = (a0 > a1) ? a1 : a0;
    wire signed [25:0] h23 = (a2 > a3) ? a2 : a3, l23 = (a2 > a3) ? a3 : a2;
    wire signed [25:0] top = (h01 > h23) ? h01 : h23;
    wire signed [25:0] hm  = (h01 > h23) ? h23 : h01;
    wire signed [25:0] lm  = (l01 > l23) ? l01 : l23;
    wire signed [25:0] sec = (hm > lm) ? hm : lm;
    wire signed [26:0] ssum = top + sec;
    wire [1:0] j01 = (a1 > a0) ? 2'd1 : 2'd0;
    wire signed [25:0] m01 = (a1 > a0) ? a1 : a0;
    wire [1:0] j012 = (a2 > m01) ? 2'd2 : j01;
    wire signed [25:0] m012 = (a2 > m01) ? a2 : m01;
    wire [1:0] jm = (a3 > m012) ? 2'd3 : j012;

    reg  signed [26:0] score = 0;
    // Estimate score jitter over ~320 ms. Only tighten the onset test.
    reg signed [26:0] prev_score = 0;
    reg [14:0] jitter_q5 = 0;
    wire signed [27:0] delta = score - prev_score;
    wire [27:0] magnitude = delta[27] ? -delta : delta;
    wire [9:0] step_abs = |magnitude[27:10] ? 10'd1023 : magnitude[9:0];
    wire [14:0] next_jitter = jitter_q5 - jitter_q5[14:5] + step_abs;
    wire signed [26:0] noise_floor = {1'b0, next_jitter[14:5]} * 12;
    reg  [1:0]         jr = 0;
    wire signed [26:0] pv = score - 27'sd100;
    wire signed [36:0] pm = pv * $signed(10'd435);
    wire signed [36:0] ps = pm >>> 10;
    wire [7:0] poke_n = (pv <= 0) ? 8'd0 : (ps > 255) ? 8'd255 : ps[7:0];
    wire [24:0] ddj = (xr[jr] >= xo[jr]) ? ({1'b0, xr[jr]} - {1'b0, xo[jr]}) : ({1'b0, xo[jr]} - {1'b0, xr[jr]});
    wire [7:0]  noise_n = (ddj[24:1] > 24'd255) ? 8'd255 : ddj[8:1];

    // base update for pin i
    reg  [3:0] sh = 4'd8;
    wire signed [35:0] bdf = $signed({xc[i], 8'b0}) - $signed({2'b00, baseq[i]});
    wire signed [35:0] bsh = bdf >>> sh;
    wire signed [35:0] bqn = $signed({2'b00, baseq[i]}) + bsh;

    // ---------------- thermal LED channel ----------------
    reg  [33:0] as = 0, bs = 0, sprev = 0;
    reg  [4:0]  wc = 0;
    reg         th_due = 1'b0, th_init = 1'b0;
    reg signed [31:0] rsq = 0;
    reg  [2:0]  thold = 0;
    reg         rneg = 1'b0;
    wire signed [34:0] rdiff = $signed({1'b0, bs}) - $signed({1'b0, sprev});
    wire [33:0] rabs  = rdiff[34] ? -rdiff[33:0] : rdiff[33:0];
    wire [33:0] scale = (bs[33:20] == 0) ? 34'd1 : {20'd0, bs[33:20]};

    // ---------------- sequencer ----------------
    localparam S_IDLE = 0, S_RD = 1, S_DV = 2, S_WT = 3, S_PIN = 4, S_FILL = 5, S_PPM = 6,
               S_PPMW = 7, S_COR = 8, S_SC = 9, S_DEC = 10, S_BASE = 11, S_FIN = 12,
               S_TH = 13, S_THW = 14, S_OUT = 15;
    reg [3:0] st = S_IDLE;

    always @(posedge clk) begin
        d_start <= 1'b0;
        rwe     <= 1'b0;
        if (rst) begin
            prev_score <= 0; jitter_q5 <= 0;
            st <= S_IDLE; n <= 0; p <= 0; touched <= 1'b0; c_on <= 0; c_off <= 0; t_on <= 0;
            hold <= 0; wc <= 0; as <= 0; th_due <= 1'b0; th_init <= 1'b0; rsq <= 0; thold <= 0;
        end else case (st)
            S_IDLE: if (win_valid) begin
                fs_l <= fs; fn_l <= fn; ros_l <= ro_sum;
                rs <= rs + ro_sum - rro[p];
                rro[p] <= ro_sum;
                if (wc == BIN - 1) begin bs <= as + ro_sum; as <= 0; wc <= 0; th_due <= 1'b1; end
                else begin as <= as + ro_sum; wc <= wc + 5'd1; end
                i <= 0;
                raddr <= {2'd0, p};
                st <= S_RD;
            end

            S_RD: begin
                sfs[i] <= sfs[i] + fs_i - rq[39:16];
                sfn[i] <= sfn[i] + fn_i - rq[15:0];
                xo[i]  <= rq[63:40];
                st     <= S_DV;
            end
            S_DV: begin
                if (sfn[i] == 0) begin xi <= 24'd0; st <= S_PIN; end
                else begin
                    d_num <= {4'd0, sfs[i], 16'd0}; d_den <= {14'd0, sfn[i]}; d_start <= 1'b1;
                    st <= S_WT;
                end
            end
            S_WT: if (d_done) begin
                xi <= (d_q > 48'hFFFFFF) ? 24'hFFFFFF : d_q[23:0];
                st <= S_PIN;
            end
            S_PIN: begin
                rwd <= {xi, fs_i, fn_i}; rwe <= 1'b1; waddr <= raddr;
                xr[i] <= xi;
                if (i == 2'd3) st <= filling ? S_FILL : S_PPM;
                else begin i <= i + 2'd1; raddr <= {i + 2'd1, p}; st <= S_RD; end
            end

            S_FILL: begin
                if (n == W - 1) begin
                    rs0 <= rs;
                    baseq[0] <= {2'b00, xr[0], 8'd0}; baseq[1] <= {2'b00, xr[1], 8'd0};
                    baseq[2] <= {2'b00, xr[2], 8'd0}; baseq[3] <= {2'b00, xr[3], 8'd0};
                end
                st <= S_FIN;
            end

            S_PPM: begin
                d_num <= {16'd0, rsabs}; d_den <= {22'd0, rsc}; d_start <= 1'b1;
                pneg <= rsd[32];
                st <= S_PPMW;
            end
            S_PPMW: if (d_done) begin
                ppm <= pneg ? -$signed({1'b0, d_q[23:0]}) : $signed({1'b0, d_q[23:0]});
                st <= S_COR;
            end
            S_COR: begin                          // xc and residual, all 4 pins
                xc[0] <= $signed({2'b00, xr[0]}) + corr;
                xc[1] <= $signed({2'b00, xr[1]}) + corr;
                xc[2] <= $signed({2'b00, xr[2]}) + corr;
                xc[3] <= $signed({2'b00, xr[3]}) + corr;
                rr[0] <= $signed({2'b00, xr[0]}) + corr - $signed({2'b00, baseq[0][31:8]});
                rr[1] <= $signed({2'b00, xr[1]}) + corr - $signed({2'b00, baseq[1][31:8]});
                rr[2] <= $signed({2'b00, xr[2]}) + corr - $signed({2'b00, baseq[2][31:8]});
                rr[3] <= $signed({2'b00, xr[3]}) + corr - $signed({2'b00, baseq[3][31:8]});
                st <= S_SC;
            end
            S_SC: begin
                score <= ssum >>> 1;
                jr    <= jm;
                st    <= S_DEC;
            end
            S_DEC: begin : dec
                reg g; reg t; reg [3:0] cf; reg [11:0] tn; reg [2:0] co;
                prev_score <= score; jitter_q5 <= next_jitter;
                // hold counter: heat -> HEAT_HOLD, else count down; gate = heat or hold>0 (after update)
                if (heat)          begin hold <= HEAT_HOLD; g = 1'b1; end
                else if (hold != 0) begin hold <= hold - 9'd1; g = (hold - 9'd1) != 0; end
                else                g = 1'b0;
                t = touched;
                if (g) begin
                    t = 1'b0; c_on <= 0; c_off <= 0;
                end else if (!warm) begin
                    if (!touched) begin
                        co = (score > ON_TH && score > noise_floor) ? c_on + 3'd1 : 3'd0;
                        c_on <= co;
                        if (co >= N_ON) begin t = 1'b1; c_off <= 0; t_on <= 0; end
                    end else begin
                        tn = t_on + 12'd1;
                        cf = (score < OFF_TH) ? c_off + 4'd1 : 4'd0;
                        t_on <= tn; c_off <= cf;
                        if (cf >= N_OFF || tn >= MAX_ON) begin t = 1'b0; c_on <= 0; end
                    end
                end
                touched <= t;
                gate    <= g;
                sh      <= (warm || g) ? 4'd3 : (t ? 4'd10 : 4'd8);
                side    <= jr;
                poke    <= poke_n;
                noise   <= noise_n;
                i <= 0;
                st <= S_BASE;
            end
            S_BASE: begin
                baseq[i] <= bqn[33:0];
                if (i == 2'd3) st <= S_FIN; else i <= i + 2'd1;
            end

            S_FIN: begin
                if (n != 9'h1FF) n <= n + 9'd1;
                p <= (p == W - 1) ? 4'd0 : p + 4'd1;
                x_dbg <= xr[1];
                st <= th_due ? S_TH : S_IDLE;
            end

            S_TH: begin
                th_due <= 1'b0;
                if (!th_init) begin
                    sprev <= bs; th_init <= 1'b1; st <= S_IDLE;
                end else begin
                    d_num <= {14'd0, rabs}; d_den <= scale; d_start <= 1'b1;
                    rneg  <= rdiff[34];
                    sprev <= bs;
                    st <= S_THW;
                end
            end
            S_THW: if (d_done) begin : therm
                reg signed [31:0] rr2, rn, rsm;
                rr2 = rneg ? -$signed(d_q[31:0]) : $signed(d_q[31:0]);
                rn  = rsq + (((rr2 <<< 4) - rsq) >>> 2);
                rsq <= rn;
                rsm = rn >>> 4;
                rate <= (rsm > 32767) ? 16'sd32767 : (rsm < -32768) ? -16'sd32768 : rsm[15:0];
                if (rsm > THERM_EVT) thold <= 3'd4;
                else if (thold != 0) thold <= thold - 3'd1;
                therm_evt <= (rsm > THERM_EVT) || (thold > 3'd1);
                st <= S_IDLE;
            end
            default: st <= S_IDLE;
        endcase
    end
endmodule
