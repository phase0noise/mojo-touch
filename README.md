# Sensing touch through a Spartan-6 package

Tap the black Spartan-6 chip on a Mojo V3 and LED 0 lights up. The FPGA senses your finger by timing how long four unused pins take to discharge. Five ring oscillators help compensate for the chip cooling under your finger. The whole detector runs in Verilog on the FPGA, with no external sensor or PC required.

![Four peaks in the touch score, with the detector output directly underneath](docs/taps.png)


## Getting fractions of a clock out of a counter

In early measurements, a finger shifted the average discharge time on nearby pins by **100 to 160 picoseconds**. The board clock ticks once every **20 nanoseconds**. How do you see a change that small with a counter that only counts whole clocks?

[Each pin probe](src/probe/pin_probe.v) drives its pin high, switches the output to high impedance, then counts 50 MHz clocks until the input reads low. The FPGA's weak internal pull-down gives the charge a path out. I tried a second pin on each side with the pull-down disabled. Those pins stayed high through the measurement interval.

The trick is to vary **when the pin is released** relative to the sampling clock. Suppose a crossing takes two ticks on most trials and three ticks on the rest. If the fraction of three-tick trials moves from 20% to 20.5%, the mean moves from 2.200 to 2.205 ticks. That's a 100 ps shift. No individual trial needs picosecond resolution.

Each probe keeps just two numbers, a 24-bit sum of elapsed ticks and a 16-bit count of successful crossings. Every 10 ms the FPGA snapshots both. The detector adds up the last ten snapshots before dividing, so each estimate covers 100 ms and updates 100 times a second.

## Why the release circuit has 64 taps

A free-running ring oscillator sets the pace for charging and releasing the pins. At first I expected its phase to wander enough on its own. Then the readings on all four pins would jump together as the chip warmed up.

When the oscillator frequency and the board clock get close to a simple ratio, the releases keep landing at nearly the same few points in a clock cycle. Averaging more samples at those same points leaves a bias.

[The release circuit](src/probe/rel_dither.v) sends the strobe through a chain of LUTs configured as buffers. A multiplexer steps through 64 taps in order, shifting the release time a little on each trial. The tap changes after the falling edge reaches the end of the chain, when all taps are low.

I tried picking taps with a pseudorandom sequence too. It fixed the jumps, but the measured noise roughly tripled. The ordered sweep gave a quieter idle signal.

## A finger also cools the chip

Cooling shortened the measured discharge times on this board. That shift could be larger than the increase from the finger's capacitance. A finger held in one place could make the signal rise and then fade while it was still touching the package.

Five more [ring oscillators](src/common/ro_counter.v) serve as a temperature reference. The [placement constraints](src/probe/probe.ucf) put one near each corner of the die and one near the center. As the chip cooled, the rings sped up. The detector uses the change in their **combined count** to estimate how much of the pin timing shift came from cooling.

The correction in [touch_fast.v](src/probe/touch_fast.v) uses integer arithmetic. A clock tick is represented by 65,536 units, so the divider preserves the small changes in the average.

```text
mean      = (sum_of_ticks << 16) / crossings
corrected = mean + ((5 * ring_drift_ppm) >> 4)
residual  = corrected - tracked_baseline
```

The factor of 5/16 came from measurements on this board. Each pin has its own baseline, which adapts slowly during a touch so it takes longer to absorb the signal.

## From four pins to one LED

A touch usually moves several pins together. The detector averages the two largest residuals to get a score. The strongest pin gives a rough hint about which side was touched, but the same finger placement can produce a different mix of pin responses after a rebuild.

After three seconds of startup calibration, the FPGA applies two rules at the default 10 ms update interval.

- **Turn on** after six consecutive updates above both 230 and 12 times the smoothed absolute change in score.
- **Turn off** after six consecutive updates below 80, or after 30 seconds continuously on.

The dashed line in the plot marks the minimum threshold of 230. The brief spike near 12.7 seconds reaches it, but the detector stays off. The gap between the thresholds keeps the LED steady during a press. The noise check makes short, light taps easier to miss. In one older recording labeled as four pokes, the current model picked up only two.

## What depends on the Mojo

The [top level](src/probe/probe_top.v) ties the probes, oscillator counters, detector, LEDs and serial link together on a Spartan-6 XC6SLX9. The four active electrodes are P10 (left), P66 (bottom), P82 (right) and P121 (top). Their package geometry, board routing and internal pull-downs all contribute to the discharge time.

Even on the same FPGA, place and route changes the delays in the LUT chain and the frequencies of the rings. The baseline handles offsets, but it can't guarantee that the taps cover a full clock period or that the thermal correction still fits. Those are the first two things I'd measure again on another board.

## Raw sensor readings

These are the same ten seconds shown in the first plot, before smoothing or temperature correction. Each 10 ms window gives an average discharge time for each pin (teal) and a cycle count for each ring oscillator (orange). The four taps are easiest to spot on P66.

![Four pin discharge times and five ring oscillator counts from 3 to 13 seconds, with four distinct rises on P66](docs/raw-signals.png)

The [lab notes](docs/design-notes.md) cover earlier detectors, heater experiments and measurements from the bench. Some thresholds there belong to older builds. The [Mojo V3 setup guide](docs/running.md) has the ISE build commands, LED assignments and recording instructions.
