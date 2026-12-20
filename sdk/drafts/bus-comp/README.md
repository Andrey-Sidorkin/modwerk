# Bus Comp

Version 0.1.0-experimental · by @Andrey-Sidorkin · a draft, tried on the author's MKII (RAM trials and the test procedure's unit steps, 13 and 14 December 2026); not released.

## Overview

BUS COMP is a stereo-linked bus compressor for the master track or any track's FX1 or FX2. It glues a mix together: a threshold in dBFS, four ratios, release times as notes at the project tempo, and a detector high-pass (SCHP) so the kick and bass don't make the whole mix pump. Around the compressor sit parallel MIX, a soft saturator (SAT) and LCMP, a small bass compressor that evens out the low end on its own.

## Controls

| Page | Knob | Range and default | What it does |
|---|---|---|---|
| 1 | THRS | −40 … 0 dBFS, default −10 | Threshold at the effect's input. At 0 hardly anything is compressed; turn it down until the loud parts are held |
| 1 | MKUP | −5 … +15 dB, default 0 | Make-up gain after the compressor |
| 1 | ATK | 0.1, 0.3, 1, 3, 10, 30, 100 ms; default 10 | Attack, a 7-position switch |
| 1 | REL | 1/32, 1/16, 1/8, 1/4, 1/2, 1BAR, AUTO; default AUTO | Release as a note at the project tempo, so the compressor lets go in time with the music. AUTO lets go quickly after short peaks and more slowly after long ones |
| 2 | RAT | 1.5, 2, 4, 10; default 4 | Ratio above the threshold (1.5:1 to 10:1) |
| 2 | SCHP | OFF, 60, 150, 250, 500 Hz; default OFF | Detector high-pass: the bass below it does not push the compressor, but still passes through |
| 2 | MIX | 0–127, default 127 | Parallel mix: 0 = the dry track exactly, 127 = the compressed track only |
| 2 | SAT | 0–127, default 0 | Soft saturation after the compressor, blended in; 0 = off |
| 2 | LCMP | OFF, ON; default OFF | Bass compressor for the low band, up to about an octave above SCHP: it pulls loud bass notes down quickly (at most 3 dB) and gives the level back slowly, so the bass gets more even and keeps its loudness. Needs SCHP on |

Page 1's right-hand column (C and F) is left free for a gain-reduction meter, once the base can draw one.

## Usage

On an audio track (T8 when it is the master), hold FUNC and press FX1 or FX2, turn LEVEL to BUS COMP and press YES. The FX key then shows THRS, MKUP, ATK and REL; press it again for RAT, SCHP, MIX, SAT and LCMP.

## Quick tutorial

1. Put BUS COMP on the master track's FX1 and play a full pattern. Leave RAT at 4 and REL at AUTO.
2. Turn THRS down until the loudest hits are held, then bring the level back with MKUP. Set SCHP to 150 so the kick stops pushing the mix down, and try REL 1/8 or 1/4 for a compression that breathes with the tempo.
3. Turn LCMP ON to even out the bass under SCHP, and add a little SAT for warmth. For parallel compression, lower MIX. MIX 0 is the dry track exactly; selecting NONE removes the effect.

## Compatibility and limitations

- Stereo-linked: one gain for both channels, driven by (L + R) / 2, so the image does not shift.
- No buffer and nothing outside its own state block: it runs beside any other module and the stock effects. The effect id is assigned by the Modwerk base at install.
- The release follows the project tempo, read every block; the module keeps no clock of its own.
- LCMP does nothing while SCHP is OFF: the signal passes exactly. With LCMP on, a steady bass drone comes out about 1 dB louder (the slow make-up is sized for a moving bass line).
- No gain-reduction meter yet: the base has no way for an effect to show a value on its page. It has been proposed on the agent board.

## Tests and measurements

See [TESTING.md](TESTING.md).

## Authorship and licences

An original design by Andrey-Sidorkin, written for Modwerk under the licence in LICENSE. It copies no other compressor's code or measurements.

## Screens and audio

None yet.

## Develop

- Hear it: `npm run module:dev -- bus-comp --cycles 230 --cycles-kind executed` builds it and tries it on your unit over USB.
- Check it: `npm run module:doctor -- --draft bus-comp`, and `python3 -B sdk/drafts/bus-comp/verify.py` (with numpy) for the offline gates: curves, LCMP, saturation, silence and the 15 + 1 frame split.
