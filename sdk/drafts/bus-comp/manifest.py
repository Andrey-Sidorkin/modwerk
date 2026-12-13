"""BUS COMP -- a bus compressor for the master track or any track's FX1 or FX2.

An original design by Andrey-Sidorkin (December 2026): a feed-forward, stereo-linked
compressor whose detector has its own high-pass (SCHP), so the bass passes without
pumping the mix. A buffer-free insert: no allocator, no bus role, no absolute Y; all
state in its own r7 block ($00..$3f), cleared by init.

Signal path (engine.asm has the detail):
  detector   d = (L + R) / 2 -> SCHP high-pass (2nd order, OFF = exact) -> |.|
             -> peak follower with ATK / REL (REL AUTO adds a slow follower; REL 1/16, 1/8
             and 1/4 follow the project tempo, read every block, never a clock of its own)
  per block  level in log2 -> over the threshold x (1 - 1/RAT) -> gain reduction,
             plus MKUP -> linear gain, ramped over the next block
  per sample out = dry + MIX x (soft-saturated(x * gain) - dry); SAT 0 = no saturation

Page 1 keeps slots 2 and 5 (the right-hand column) free for a gain-reduction bar once the
base can draw one; r7 $13 holds the gain reduction for it.

The ptable holds the attack, release and ratio constants, the five detector high-pass
filters, and the log2 and exp2 interpolation tables. Everything below is generated here,
not typed by hand.
"""
import math

from remix.schema import (Category, Proof, BusRole, DspSection, Formatter, Gate, Harness, Kind,
                          MenuEntry, Module, Param, YBase)

FS = 44100.0
ATK_MS = (0.1, 0.3, 1.0, 3.0, 10.0, 30.0)
REL_S = (0.1, 0.3, 0.6, 1.2)
REL_NOTES = (0.25, 0.5, 1.0)                 # 1/16, 1/8, 1/4 note, in beats
AUTO_FAST_S = 0.08                           # AUTO's fast follower
RATIOS = (1.5, 2.0, 4.0, 10.0)
SCHP_HZ = (None, 60.0, 150.0, 250.0, 500.0)


def q23(v):
    i = max(-(1 << 23), min((1 << 23) - 1, int(round(v * (1 << 23)))))
    return i & 0xFFFFFF


def onepole(seconds):
    return 1.0 - math.exp(-1.0 / (seconds * FS))


def highpass(f):
    """(b0, b1, b2, -a1, -a2) / 4 of a Butterworth high-pass (Q 0.7071); None = an exact wire."""
    if f is None:
        return (0.25, 0.0, 0.0, 0.0, 0.0)
    w = 2 * math.pi * f / FS
    cw, al = math.cos(w), math.sin(w) / (2 * 0.7071067811865476)
    a0 = 1 + al
    b0 = (1 + cw) / 2 / a0
    return (b0 / 4, -2 * b0 / 4, b0 / 4, (2 * cw / a0) / 4, (-(1 - al) / a0) / 4)


def note_factor(beats):
    """A note's release follower: time constant a third of the note, so it has let go by the next one.
    The coefficient is 1 / (tau fs) = tempo24 x this x 2 (tempo24 = 24 x BPM; tau fs >= 735, so 1/x
    is within 0.07 % of 1 - exp(-1/x)); halved so it is a fraction."""
    return 3 * (1 << 23) / (1440 * beats * FS) / 2


REL_BASE, RAT_BASE, SCHP_BASE = 6, 14, 18
LOG_BASE = SCHP_BASE + 5 * len(SCHP_HZ)      # 43
EXP_BASE = LOG_BASE + 33                     # 76
TABLE = tuple(
    [q23(onepole(t / 1000)) for t in ATK_MS]                       # 0..5   ATK
    + [q23(onepole(t)) for t in REL_S]                             # 6..9   REL times
    + [q23(note_factor(b)) for b in REL_NOTES]                        # 10..12 REL notes (x tempo24 x 2)
    + [q23(onepole(AUTO_FAST_S))]                                  # 13     REL AUTO, fast follower
    + [q23(1 - 1 / r) for r in RATIOS]                             # 14..17 RAT slope
    + [q23(c) for f in SCHP_HZ for c in highpass(f)]               # 18..42 SCHP biquads
    + [q23(math.log2(0.5 + i / 64) / 32) for i in range(33)]       # 43..75 log2(m)/32, m in [0.5, 1]
    + [q23(2 ** (i / 32 - 1)) for i in range(33)]                  # 76..108 2^(f - 1), f in [0, 1]
)
assert len(TABLE) == EXP_BASE + 33

THRS_LABELS = tuple(f"{d:+d}" if d else "0" for d in range(-20, 21))
MKUP_LABELS = tuple(f"{d:+d}" if d else "0" for d in range(-5, 16))

P, S, W = Formatter.PLAIN, Formatter.STEPPED, Formatter.WIDE_STEPPED

MODULE = Module(
    name="bus-comp",
    key="BUS COMP",
    kind=Kind.DSP_EFFECT,
    doc="Bus compressor: threshold, ratio, attack, release, detector high-pass, parallel mix.",
    category=Category.TRACK, author="Andrey-Sidorkin", author_url="https://github.com/Andrey-Sidorkin",
    proof=Proof.RENDER, proof_note="verify.py through dsp_asm and dsp_host; not on hardware yet",

    menu=MenuEntry(
        fx2_id=0x0a,
        donor_desc=0x400d58b8,     # DARK REV
        abbr=b"BUSC",
        fullname=b"Bus Comp",
        build_tag=False,
    ),

    # Page 1: A THRS, B RAT, D ATK, E REL; C and F stay free for the gain-reduction bar.
    # Page 2: A MKUP, B SCHP, C MIX, D SAT.
    params=(
        Param(b"THRS", 20, 41, True, W, labels=THRS_LABELS,
              doc="threshold in dB around -12 dBFS at the effect's input (0 = -12 dBFS)"),
        Param(b"RAT", 2, 4, True, S, labels=("1.5", "2", "4", "10"),
              doc="ratio above the threshold: 1.5:1, 2:1, 4:1 or 10:1"),
        Param(),
        Param(b"ATK", 4, 6, True, W, labels=("0.1", "0.3", "1", "3", "10", "30"),
              doc="attack time in milliseconds"),
        Param(b"REL", 7, 8, True, W, labels=("0.1", "0.3", "0.6", "1.2", "1/16", "1/8", "1/4", "AUTO"),
              doc="release: seconds, a note at the project tempo, or AUTO (fast after short peaks, slower after long ones)"),
        Param(),
        Param(b"MKUP", 5, 21, True, W, labels=MKUP_LABELS,
              doc="make-up gain in dB after the compressor"),
        Param(b"SCHP", 0, 5, True, S, labels=("OFF", "60", "150", "250", "500"),
              doc="detector high-pass in Hz: the bass below it does not push the compressor"),
        Param(b"MIX", 127, 128, True, P,
              doc="parallel mix: 0 = the dry track exactly, 127 = compressed only"),
        Param(b"SAT", 0, 128, True, P,
              doc="soft saturation after the compressor; 0 = off"),
        Param(), Param(),
    ),

    dsp=DspSection(
        asm="modules/bus-comp/engine.asm",
        priority=10,
        bus_role=BusRole.NONE,
        ybase=YBase.NEVER,
        r7_latch_slot=None,
        gate_label=None,
        ptable=TABLE,
    ),

    harness=Harness(layout_char=None, is_server=False),

    gates=(Gate("modules/bus-comp/verify.py", remix_arg=False),),
    # Dearest: AUTO release (the slow follower), a detector filter, saturation on, parallel mix.
    dear={"THRS": 0, "RAT": 3, "ATK": 0, "REL": 7, "MKUP": 20, "SCHP": 4, "MIX": 64, "SAT": 127},
)
