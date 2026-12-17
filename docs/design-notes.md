# Mojo V3 lab notes

These notes cover the early experiments and some unbuilt ideas. See the [README](../README.md) for the current detector and the [setup guide](running.md) for build instructions.

## Physics: what a fingertip on the package changes

| Channel | Mechanism | Speed |
|---|---|---|
| Thermal | Finger (~32 °C) changes the package's temperature and heat flow, so oscillator delays shift (~0.05–0.1 %/°C) | 0.3–5 s |
| Thermal impedance | Finger adds heat-sinking mass to the package top, so heat injected on-die decays differently | 0.1–2 s |
| Mains EMI | Body acts as a 50/60 Hz antenna and couples into bond wires, lead frame and supply, causing tiny periodic delay modulation | instant |
| Supply/ground noise | Body-to-ground path shifts local noise, which changes jitter, metastability and chaos statistics | instant |

A ~200 MHz oscillator counted for 5 ms gives about 1 M counts, which is
roughly 500–1000 counts/°C against a few counts of noise. Thermal sensing
is therefore a solid backbone. The instant channels are the experimental part.

## The fabric

A grid of identical **pixels** spread across the die (start 6×6, LOC'd into
SLICE regions; the exact grid is set by the LX9 slice map, checked with `xdl`/`fpga_editor`).
Each pixel holds a few different kinds of unstable logic:

1. **RO-L**: LUT-only ring oscillator (5 stages).
2. **RO-C**: ring through a CARRY4 MUXCY chain. Its temperature and
   voltage coefficients differ from RO-L, so the **pair can be solved for
   local T and V separately** (2×2 calibration). That separates "finger
   heat" from "supply wobble".
3. **Chaos cell**: a small autonomous Boolean network (3–5 unclocked
   XOR/XNOR nodes with feedback). It's deterministic chaos, so tiny
   perturbations push its trajectory somewhere else. Count its transitions
   and take bit statistics (density, burst lengths, entropy).
4. **Pulse-survival ring**: inject one pulse into an unclocked inverter ring.
   Rise/fall asymmetry shrinks or grows it every lap, so measure **how many
   laps it survives**. That lifetime is very sensitive to V/T.

Shared resources (one copy each, not per pixel):
- **TDC**: 64–128-tap CARRY4 delay line sampling a reference RO every clk,
  giving jitter and phase drift at ~20 ps/tap.
- **Heater block**: a bank of extra ROs that can be switched on in a
  corner or the centre for **active thermal probing**. Fire a heat pulse,
  watch the wave cross the pixel grid, and measure the rise and decay time
  constants. A finger on the package changes the decay, which acts as a
  thermal-impedance touch sensor.

### Temporal scanning
A sequencer enables **one row of pixels at a time** (few oscillators live
at once, so low self-heating and power). It counts every sensor over a gate
window, then moves on. Frame = all pixels, giving ~10–20 frames/s of a die
"image" per sensor type. A separate **fast mode** points the whole sequencer
at one pixel with 100 µs windows (10 kHz sample rate) and runs Goertzel
filters at 50/60 Hz to look for body-coupled hum in the delays.

## Analysis

Per pixel and sensor:
- Slow EWMA baseline, delta = frame − baseline.
- **Common mode** (frame mean) gives the global channel. **Spatial residual**
  (frame − mean) gives the gradient/pattern channel.
- T/V split from the RO-L/RO-C pair.
- Temporal derivative and CUSUM change detection. The baseline freezes while touched.
- Stochastic features from the chaos and pulse cells: variance, entropy,
  and run-length distribution shifts.
- Heater-probe features: rise/decay τ, wavefront arrival time per pixel.

Fusion is a weighted score with hysteresis and debounce, driving **LED0**.
LEDs 1–7 show a bar graph of the score. Weights and thresholds come from
recorded, labelled sessions.

Feedback caveat: LEDs and USB traffic load the supply, so LED-on is itself a
disturbance. Measure it and compensate (or the PC side can null it).

## Mojo USB link

- **Programming**: our own `tools/mojo.py` (pyserial) speaks the Mojo V3 AVR
  loader protocol and loads a `.bin` (bitgen `-g Binary:Yes`) to RAM by
  default (fast, no flash wear) or to flash.
- **Telemetry**: FPGA `avr_rx` (P59) → AVR → USB CDC at 500 kbaud. It respects
  the Mojo rules: stay tri-stated until `cclk` (P70) shows the AVR is ready,
  and honour `avr_rx_busy` (P39).
- **Commands**: PC → `avr_tx` (P55) → FPGA register writes for scan rate,
  heater on/off and pattern, sensor enables, fast mode and pixel select.
  Experiments then don't need rebuilds.
- PC tools: `tools/view.py` shows a live die heatmap per sensor plus channel
  traces and the score. `tools/record.py` saves labelled sessions, compressed.

### Link: measured on the board (phase 0, done)

- The Mojo shows up as COM6, USB `29DD:8001`. `tools/mojo.py load` loads FPGA RAM in
  ~6.5 s (~180–200 KB compressed `.bin`). Flash is untouched unless `--flash`.
- `avr_rx_busy` is a **level** flow-control signal: it pulses about 6 µs per
  received byte, and stays **high while no PC has the port open**, so the
  FPGA stalls until someone listens.
- Throughput ceiling with flow control respected is **~13.5 KB/s with 100%
  delivery**. Ignoring busy overflows the AVR (only ~19 KB/s gets through, the rest is dropped).
- The PC must keep reading (large chunked reads). If it lags, data is
  dropped rather than back-pressured.
- Busy can stall for >10 ms at low data rates, so the sensor designs **must
  buffer telemetry in a FIFO**, not send on a tick (otherwise samples
  get skipped: a 100 Hz tick only got ~78–87 frames/s out).
- Frame format: `A5 5A | type | len | payload | sum`. An 8-bit sum let one
  corrupt frame through, so the sensor frames switch to CRC-8 + seq.
- Budget: fabric frames ≈ 36 px × 4 sensors × 2 B × 20 fps ≈ 6 KB/s, which fits.
  The fast/hum mode has to decimate or run its Goertzel on-chip.

## Results so far (2026-12-10)

**Working: an on-chip touch detector on the bare package** (`src/probe`, `tools/probe.py watch`).

- **Capacitive channel:** unused pins with pull-downs (P10 L, P66 B, P82 R,
  P121 T) act as electrodes. A free-running ring oscillator times the
  drive/release cycles, and stochastic dithering averages the decay time to
  ~0.5 mclk (~10 ps) per 0.25 s.
  - A fingertip raises the decay time of the nearest pin(s) by ~5–8 mclk
    (~100–160 ps) within <0.25 s, and it stays raised while held.
  - Which pin responds most tracks where the finger is (B / R / T seen).
  - The floating (no-pull) pins never cross threshold: useless as configured.
- **Thermal channel:** the 5 placed ring oscillators run faster when a
  finger cools the package: +50…+1000 ppm within ~0.5–1 s, then a slow drift.
  The smoothed rate (~1 s) has σ≈11 ppm/bin, and the event threshold is 45.
- **Heater:** each quadrant group mostly moves its nearest oscillators
  (−1200…−3400 ppm step from supply droop, plus ~−300 ppm of real heating
  ≈0.5 °C). This is spatially resolved.
- **On-chip detector** (`touch_detector.v`, bit-exact with `tools/detmodel.py`):
  - Step detector with a fast baseline that freezes while touched.
  - Touch when the step > ~4σ and > 2.5 mclk; release when every pin is < ~2σ.
  - The varying-intensity test caught 7/7 pokes with no false touches at idle.
- **Physics learned the hard way:**
  - **The pin electrodes are strong thermometers.** A fingertip cools the die by
    several °C (ring oscillators up to +2300 ppm). That drags every pin's decay
    time by hundreds to thousands of Q16 units, more than the capacitive touch
    signal itself. Each pin has a different thermal gain.
  - **A touch raises several pins at once.** The coupling is mostly common, with
    smaller local differences, and the mix changes from build to build.
  - **Dither resonance:** the release-phase "randomness" from a free-running ring
    oscillator is quasi-periodic. Good: averages converge ~1/N, ~3× less noise
    than random. Bad: when the die temperature sweeps (re-warming after a touch),
    the ring/clock ratio crosses simple fractions and every pin jumps by
    ±1000–1600. That caused the phantom re-triggers after release.
  - **Fix (`rel_dither.v`):** a 64-stage LUT delay line on the release strobe,
    with the tap **swept in order** for each release. Ordered keeps the low noise
    and fills the resonance gaps. A random LFSR order removed the resonances but
    tripled the noise, which made the LEDs blink at idle.
- **Detector v3** (`touch_fast.v`, bit-exact with `tools/detmodel3.py`, verified
  in ISim by `tools/sim_touch.py`: 4000 windows, 0 mismatches):
  - Decides every 10 ms on 100 ms sliding sums.
  - Thermal cancellation: xc = x + 0.3125·(ring-oscillator ppm).
  - Score = mean of the 2 largest residuals vs a tracked baseline; the baseline
    creeps slowly (~10 s) while touched, so it can't stick on.
  - Debounced on/off (score > 200 for 20 ms, < 80 for 100 ms), 30 s maximum on.
  - Held off while the heater runs and for 3 s after.
  - Final calibration (2026-12-10): 2 presses detected, each matched by a thermal
    bump, then 34 s with 0 false triggers.
  - **Written to the Mojo's SPI flash** on 2026-12-10 (`mojo.py load ... --verify`,
    verify OK), so it boots on power-up. `build/probe/probe_top.bin` is that image.
    Plain `mojo.py load` (RAM) can still be used for experiments; a power cycle
    returns to the flashed design.
- Earlier detectors kept for reference: `tools/detmodel.py` (0.25 s bins) and
  `tools/detmodel2.py` (first fast one; flickered because of the thermal and
  dither effects above).
- **LEDs** (all dark unless touched):
  - 0: TOUCH
  - 1: pressure (PWM)
  - 2: firm press (≥ 150)
  - 3: cooling rate (PWM)
  - 4: thermal touch event
  - 5: raw noise (PWM)
  - 7:6: where you press (bottom = 6, right = 7, top = both, left = both blinking)
  - The PC LED override (cues) only covers LEDs 7:1; LED0 always shows touch.
  - Don't touch for the first ~3 s after loading: the detector is learning the
    baseline.
- **Known issues:**
  - Frames are now 76 bytes (dead rise fields dropped), but ~1.8% still fail
    their CRC; still to be found.
  - Idle pokeness reaches ~133, so only MIN_ON stops false triggers.
  - Each rebuild changes the routing, so absolute decay times shift
    (the detector is relative, so this is fine).

## Getting the weird logic through ISE

- Hand-instantiated `LUT1/LUT2/LUT6`, `CARRY4` and `FDRE` primitives with
  `KEEP`/`S`/`DONT_TOUCH` attributes. Placed with `LOC`/`RLOC`/`AREA_GROUP`
  in the UCF. `TIG` on async nets. Combinational-loop warnings are expected.
- RO counters are asynchronous (Gray code + 2-FF sync snapshot).
- Parametrised generators (`gen_ucf.py`) emit the pixel placement constraints,
  so grid size and position can be swept quickly.
- Placement is checked after PAR with `xdl -ncd2xdl` (opt-in, deleted after use).

## Safety

- Every oscillator is enable-gated and off at reset. The sequencer limits
  how many run at once, and so does the heater (start at about 64 ROs, raise
  carefully). The heater has an on-chip watchdog timeout.
- No pins driven except LEDs and `avr_rx` (only once `cclk` says ready).
  Unused pins are left at bitgen's default pull. No contention.
- Hands are on the plastic package only, not the pins. Ground yourself
  before touching.

## Phases

0. ~~**Link**~~ **done**: `build.ps1`, `tools/mojo.py` (load/mon/send),
   cclk-safe 500 kbaud UART TX/RX in `src/common`, `src/link/link_top.v`.
1. **One pixel**: RO-L/RO-C counts streamed while you touch the chip. Gives the first thermal curve.
2. **Fabric**: 6×6 pixel grid + row scanner + live heatmap viewer.
3. **Heater probing**: heat pulses, wavefront and τ, touch vs no touch.
4. **Chaos, pulse rings, TDC, fast/hum mode**: the instant channels.
5. **On-chip fusion**: LED0 lights on touch.
6. **Play**: grid sweeps, cell variants, coupled-oscillator lattices, and so on.
