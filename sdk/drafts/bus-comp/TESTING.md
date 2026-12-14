# Bus Comp testing

Only what was run is recorded here, with the build and unit it ran on. Everything else says "not tested".

## On the unit

Unit: the author's Octatrack MKII, OS 1.40C. Every run was a RAM trial, rolled back afterwards; nothing was kept.

**The author's listening trials** (flashed base e05aee5b, packages built from the draft with `--cycles 212 --cycles-kind executed`, BUS COMP picked by hand on T8 FX1), 13 and 14 December 2026, as reported by the author:

- The compressor works on a full mix. SAT at 127 was too much drive in an earlier build, so its drive was halved.
- THRS on the old 0–127 scale lowered the level even at its top. It was rescaled to −40 … 0 dBFS; the author then heard the expected range.
- LCMP: on the first two builds the compressed bass came out weaker than with LCMP off. On build `fd529c4eb` the author recorded LCMP off and on through the same part and heard a more readable bass. Measured from those recordings, below 150 Hz: RMS +0.1 dB, peak −0.35 dB, peak over body 15.3 → 14.8 dB, spread between beats 14.2 → 13.8 dB, above 150 Hz −0.25 dB.
- No clicks heard while turning the controls.
- The screen: LCMP draws as stock's horizontal two-position switch; RAT (package `65268a3f`) as stock's horizontal four-position switch, with its words 1.5 / 2 / 4 / 10.
- Trial verdicts: no crash, stall, freeze or skipped track logged.

**The test procedure** (`npm run test:procedure`, package `68698f7c`, a development twin `355cfdfa` of base 0.8.6 booted to RAM), 14 December 2026:

| Step | Result |
|---|---|
| 1 Software checks | passed |
| 3 Name the build, 4 DSP cost model | passed |
| 5 Emulator rehearsal | not run (`--no-emulator`) |
| 6 Read the unit | passed (bank D, Part 1) |
| 7 Scripted unit pass | passed |
| 8 Soak | passed |
| 9 Cost on the unit | passed on bank M (see Performance); on bank D its pattern 1 was already at 98.7 % of a frame with stock alone, so one reading crossed 100 % and the run refused it |
| 10 Put back | passed |
| 11 Agent by hand, 12 Submitter's own stage | not run yet |

The first twin boot did not come back on USB (the unit played on, the computer did not see it); a power cycle and a second boot worked.

## Stock flows

Not tested: no side-by-side comparison of stock flows with and without the module has been run. Project save and reload, parameter locks and LFOs on BUS COMP's knobs: not tested.

## Sound quality

Offline, on the DSP host (`verify.py`, all gates pass on `d47ab996f`): the compression curve for every ratio, attack and release; SCHP OFF passes the detector exactly; MIX 0 is the dry track exactly; silence stays silent; SAT 127 gives 2 to 8 % distortion at −12 dBFS; a 15 + 1 frame block split compresses the same as 16 (0.001 dB); LCMP OFF and SCHP OFF are exact, a steady bass keeps its level within 1.5 dB, a decaying riff's notes come closer by at least 1 dB without losing body or level, 2 kHz passes within 0.2 dB, and a steady 40 Hz tone stays under 0.4 % distortion.

`npm run fx:audit`: not run.

## Performance

On the unit (`device:price --curve T1,T3,T6,T7`, twin `355cfdfa`, bank M, package `68698f7c`, 14 December 2026):

- At rest and in use: frame interrupt +0, CPU meter −0.1 (no ColdFire cost; the readings' spread is about a point).
- DSP: mean +0, peaks +0.6 and +0.7 points.
- Instance curve on the grid-recorded medium pattern (97 to 102 % of a frame with stock alone): first 0.1, each 0.1.
- Admission: alone on the empty pattern, longest frame 50.8 %; on the medium pattern 95.8 %; no dropped render, no stall.

Offline: 211 instructions a sample at its dearest settings (`dsp_host -meter`); declared as 212 executed cycles.

`evidence/performance.json` and `evidence/cpu-price.json`: not written yet.
