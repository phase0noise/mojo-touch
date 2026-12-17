# Running the Mojo V3 experiment

Use a Mojo V3 with an XC6SLX9 and a USB data cable. Leave the eight [sensing pins](../src/probe/probe.ucf) disconnected. The pin assignments and timing are specific to this board.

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
