# Mojo V3 touch sensor

Tap the black Spartan-6 package and LED 0 lights up. The FPGA measures changes in the discharge time of unused I/O pins. Five ring oscillators help compensate for temperature drift. The detector runs entirely in Verilog, so the board can show touches without a PC doing the processing.

![Four peaks in the touch score and the corresponding on/off decisions](docs/taps.png)

I replayed ten seconds of board data through the [Python detector](tools/detmodel3.py). The dashed line marks the minimum trigger score of 230. Near 12.7 seconds the signal briefly reaches that line, but the detector stays off.

## Try it

Use a Mojo V3 with an XC6SLX9 and a USB data cable. Leave the eight [sensing pins](src/probe/probe.ucf) disconnected. The pin assignments and timing are specific to this board.

From PowerShell at the project root, install the Python dependencies and build with Xilinx ISE 14.7. If ISE is installed elsewhere, change the path below. Both the build and the simulator read `ISE_SETTINGS`.

```powershell
$env:ISE_SETTINGS = "C:\Xilinx\14.7\ISE_DS\settings64.bat"
py -m pip install -r requirements.txt
.\build.ps1 probe
py tools/mojo.py load build/probe/probe_top.bin
```

The loader uses FPGA RAM by default. Power cycling restores the design in flash.

1. Leave the chip untouched for the first three seconds while the baseline settles.
2. Place the pad of a finger on the center of the package for about half a second.
3. Lift your finger. Look for one continuous flash on LED 0 and a dark board between touches.

## Read the LEDs

| LED | Meaning |
| --- | --- |
| 0 | Debounced touch decision |
| 1, 2 | Signal strength and strong-signal flag |
| 3, 4 | Cooling rate and thermal event |
| 5 | Measurement noise |
| 7 and 6 | Approximate side. Bottom 01, right 10, top 11, left blinks |

LEDs 1–7 show diagnostics during a touch. Use LED 0 to judge repeated triggers. Strength is an electrical measurement and varies with contact area.

## Record a test

```powershell
py tools/probe.py watch --events --secs 30
py tools/probe.py rec data/idle.npz --secs 60
py tools/probe.py rec data/taps.npz --secs 30
py tools/detmodel3.py data/idle.npz data/taps.npz
py tools/sim_touch.py data/taps.npz 3000 --prime
```

Keep the board untouched for the idle recording. For the tap recording, leave the first second quiet, then count your taps independently. Compare that count with the recorded transitions. Check for extra flashes both between taps and after the final release.

The ISim replay compares Verilog with the Python model. The optional `--prime` repeats the first 40 samples to approximate an already calibrated board. Omit it to test startup. USB frame gaps and unknown starting conditions can change the replay result.

## Inside the detector

Every 10 ms, [touch_fast.v](src/probe/touch_fast.v) updates a 100 ms rolling average for four pull-down pins. It corrects for oscillator drift, subtracts a tracked baseline and averages the two largest deviations. A moving estimate of score variation raises the activation threshold during noisy periods.

The score must exceed both 230 and 12 times the smoothed absolute score change for six consecutive windows. Six windows below 80 release the touch. These timings assume the default measurement interval. Short taps and small contact areas can be missed, especially during noise bursts.

## Project map

| Path | Contents |
| --- | --- |
| [src/probe](src/probe) | Main design, sensing logic and placement constraints |
| [src/common](src/common) | Ring counters, UART, FIFO and arithmetic |
| [src/link](src/link) | Standalone USB communication test |
| [constraints](constraints) | Mojo V3 board pins and clock |
| [sim](sim) | Verilog testbench |
| [tools](tools) | Loader, telemetry, detector model and simulation driver |
| [docs/design-notes.md](docs/design-notes.md) | Early experiments and proposed extensions |

Generated binaries and reports live in `build/`. Local recordings live in `data/`. Both directories are excluded from version control.
