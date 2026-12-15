/* SPDX-License-Identifier: MIT
 * Copyright (C) 2026 Andrey-Sidorkin
 *
 * BUS COMP's gain-reduction meter (a personal build). The DSP engine keeps its gain reduction
 * at r7 $13, but nothing carries a DSP word to the ColdFire, so this estimates it from what the
 * ColdFire can read: the track's post-FX, pre-fader audio in the read-back arena (what USB Audio
 * streams), the knob values in the track's live record, and the tempo.
 *
 * The estimate runs the engine's own detector on the input it reconstructs: the output divided by
 * the gain the meter itself believes was applied, (1 - MIX) + MIX x MKUP x G. Without SAT that is
 * exact up to the arithmetic (offline against the engine in dsp_host: within 0.1 dB at the 95th
 * percentile on drums, bass and two of the author's patterns, MIX 25-100 %, every RAT, ATK, REL,
 * SCHP). SAT is not modelled (it reads up to 0.5 dB low on those patterns, more on a bass driven
 * hard into it); clipped output reads low.
 *
 * Shown only while BUS COMP's page 1 is on screen: FX2, or FX1 with FX2 NONE (an effect after it
 * would change the output the meter reads; then the bar's outline is dotted and empty).
 *
 * Fixed point: audio Q15 (16 bits are all the arena gives), levels Q23, logs log2 x 65536.
 * The frame handler runs every 16-sample block in the frame interrupt (ev_usb_frame); the tick
 * decides when it runs and reads the knobs; the draw paints the bar.
 *
 * BCM_HOST builds the estimator alone for the host gate (meter_gate.py).
 */
#include <stdint.h>

/* ==== the estimator ========================================================================= */
#define LOG_ONE 65536                   /* one octave */
#define DB_LOG  10886                   /* one dB in log2 x 65536 (65536 / 6.0206) */

static const int32_t log_tab[33] = {    /* log2(1 + i / 32) x 65536 */
    0, 2909, 5732, 8473, 11136, 13727, 16248, 18704, 21098, 23433, 25711, 27936, 30109, 32234, 34312, 36346, 38336, 40286, 42196, 44068, 45904, 47705, 49472, 51207, 52911, 54584, 56229, 57845, 59434, 60997, 62534, 64047, 65536 };
static const uint32_t exp_tab[33] = {   /* 2^(i / 32) x 2^30 */
    1073741824u, 1097253708u, 1121280436u, 1145833280u, 1170923762u, 1196563654u, 1222764986u, 1249540052u, 1276901417u, 1304861917u, 1333434672u, 1362633090u, 1392470869u, 1422962010u, 1454120821u, 1485961921u, 1518500250u, 1551751076u, 1585730000u, 1620452965u, 1655936265u, 1692196547u, 1729250827u, 1767116489u, 1805811301u, 1845353420u, 1885761398u, 1927054196u, 1969251188u, 2012372174u, 2056437387u, 2101467502u, 2147483647u };

/* log2(x / 2^q) x 65536, x > 0 */
static int32_t log2q(uint32_t x, int q)
{
    int n = 31;
    while (!(x & 0x80000000u)) { x <<= 1; --n; }           /* x = 1.f x 2^n, top bit now set */
    uint32_t f = (x >> 15) & 0xffffu;                       /* the 16 bits after the leading one */
    int i = (int)(f >> 11), r = (int)(f & 0x7ff);           /* 32 segments of 2048 */
    int32_t frac = log_tab[i] + (((log_tab[i + 1] - log_tab[i]) * r) >> 11);
    return (int32_t)(n - q) * LOG_ONE + frac;
}

/* 2^(l / 65536) x 2^q, saturating at 2^31 - 1 */
static uint32_t exp2q(int32_t l, int q)
{
    int32_t i = l >> 16, f = l & 0xffff;
    int k = f >> 11, r = f & 0x7ff;
    uint32_t m = exp_tab[k] + (uint32_t)((((exp_tab[k + 1] - exp_tab[k]) >> 11) * (uint32_t)r));
    int s = (int)i + q - 30;                                /* m is 1.x x 2^30 */
    if (s >= 1) return 0x7fffffffu;
    if (s <= -31) return 0;
    return s >= 0 ? m : m >> -s;
}

static const int16_t atk_q15[6] = { 6648, 2386, 735, 247, 74, 25 };       /* onepole(0.1 .. 30 ms) */
/* REL per sample, Q23: k = tempo24 / (480 x beats x 44100) (manifest note_factor), here x 2^12 per tempo24,
 * 1/32 .. a bar; AUTO's fast follower fixed */
static const int32_t rel_per_t24[6] = { 12986, 6493, 3246, 1623, 812, 406 };
#define REL_AUTO 2377                  /* onepole(80 ms), Q23 */
static const int32_t slope_q15[4] = { 10923, 16384, 24576, 29491 };        /* 1 - 1/RAT */
static const int16_t svf_f[5] = { 0, 560, 1401, 2334, 4668 };              /* 2 sin(pi f / fs), Q16 */
#define SVF_Q 46341                     /* sqrt 2, Q15: Butterworth */
#define ES_UP   95                      /* AUTO's slow follower per block, Q16: 0.25 s up */
#define ES_DOWN 15                      /* 1.6 s down */

struct bcm_knobs { uint8_t thrs, mkup, atk, rel, rat, schp, mix, sat; uint32_t tempo24; };

static struct {
    struct bcm_knobs k;
    int32_t ka, rel, slope, thr, mk, mix;   /* rel: the release per sample, Q23 */
    int16_t f;
    int32_t e;                          /* the peak follower, output-referred, Q23 */
    int32_t es;                         /* AUTO's slow follower, input-referred, Q23 */
    int32_t lp, bp;                     /* the SCHP filter, Q23 */
    int32_t linv;                       /* -log2 of the gain this block: output -> input */
    int32_t gr;                         /* the gain reduction, log2 x 65536 */
} bcm = { 0 };

static void bcm_set(const struct bcm_knobs *k)
{
    bcm.k = *k;
    bcm.ka = atk_q15[k->atk > 5 ? 5 : k->atk];
    bcm.rel = k->rel >= 6 ? REL_AUTO : (int32_t)((rel_per_t24[k->rel] * (int32_t)k->tempo24) >> 12);
    bcm.slope = slope_q15[k->rat > 3 ? 3 : k->rat];
    bcm.thr = ((int32_t)k->thrs - 40) * DB_LOG;
    bcm.mk = ((int32_t)k->mkup - 5) * DB_LOG;
    bcm.mix = k->mix > 127 ? 127 : k->mix;
    bcm.f = svf_f[k->schp > 4 ? 4 : k->schp];
}

static void bcm_reset(void)
{
    bcm.e = bcm.es = bcm.lp = bcm.bp = 0;
    bcm.linv = 0;
    bcm.gr = 0;
}

/* one 16-frame block of the arena: L, R words, 24 bits left-justified */
static void bcm_block(const volatile int32_t *lr)
{
    int32_t e = bcm.e, lp = bcm.lp, bp = bcm.bp, f = bcm.f, ka = bcm.ka, kr = bcm.rel;
    for (int i = 0; i < 16; ++i) {
        int32_t d = ((lr[2 * i] >> 16) + (lr[2 * i + 1] >> 16)) >> 1;   /* Q15 */
        if (f) {
            int32_t hp = (d << 8) - lp - ((SVF_Q * (bp >> 8)) >> 7);
            bp += (f * (hp >> 8)) >> 8;
            lp += (f * (bp >> 8)) >> 8;
            d = hp >> 8;
        }
        int32_t a = (d < 0 ? -d : d) << 8;                      /* Q23 */
        if (a > e)                                              /* e += (|hp| - e) x (rising ? ATK : REL) */
            e += (((a - e) >> 8) * ka) >> 7;
        else
            e += (((a - e) >> 8) * kr) >> 15;
    }
    bcm.lp = lp; bcm.bp = bp;
    /* to the input: the block's level, the slow follower, the curve */
    int32_t lin_e = e > 0 ? log2q((uint32_t)e, 23) + bcm.linv : -32 * LOG_ONE;
    if (lin_e > 0) lin_e = 0;                                   /* the input is never over 0 dBFS */
    int32_t ein = (int32_t)exp2q(lin_e, 23);
    int32_t es = bcm.es;
    es += (((ein - es) >> 8) * (ein > es ? ES_UP : ES_DOWN)) >> 8;
    bcm.es = es;
    int32_t lev = ein;
    if (bcm.k.rel >= 6) {
        int32_t s = ((es >> 8) * 46341) >> 8;                   /* es / sqrt 2 */
        if (s > lev) lev = s;
    }
    int32_t over = (lev > 0 ? log2q((uint32_t)lev, 23) : -32 * LOG_ONE) - bcm.thr;
    int32_t gr = over > 0 ? ((over >> 4) * bcm.slope) >> 11 : 0;
    bcm.gr = gr;
    /* the gain the next block gets, and what turns its output back into input */
    uint32_t wet = exp2q(bcm.mk - gr, 16);                      /* MKUP x G, Q16 */
    uint32_t lin = (uint32_t)(((127 - bcm.mix) << 16) + bcm.mix * wet) / 127u;
    if (lin < 64) lin = 64;
    int32_t linv = -log2q(lin, 16);
    bcm.e = (int32_t)exp2q(lin_e - linv, 23);                   /* the follower, output-referred again */
    bcm.linv = linv;
}

/* the gain reduction in tenths of a dB */
static int bcm_gr_tenths(void)
{
    return (int)((bcm.gr * 10 + DB_LOG / 2) / DB_LOG);
}

#ifndef BCM_HOST
/* ==== the unit (OS 1.40C addresses) ========================================================== */
#define M8(a)   (*(volatile uint8_t *)(uintptr_t)(a))
#define M16(a)  (*(volatile uint16_t *)(uintptr_t)(a))
#define M32(a)  (*(volatile uint32_t *)(uintptr_t)(a))
#define ACTIVE      M8(0x80000000u)         /* the current audio track, 0-7 */
#define MIDI_MODE   M32(0x80000012u)
#define PAGE        M8(0x460d1687u)         /* 3 FX1, 4 FX2 */
#define WINDOW      M32(0x460d175cu)        /* a window open: non-zero (SETUP is page 2) */
#define PING        M32(0x800000e0u)        /* the engine's record buffer being built */
#define TEMPO24     M32(0x8000181cu)        /* the project tempo x 24 */
#define RB_BASE     0x80003190u             /* the read-back arena: bank x 1024 + track x 128 */
#define RB_PREV     M32(0x800000e4u)        /* the bank the frame just finished */
#define SCRDIRTY    M32(0x46c7c72cu)        /* the screen refresh request */
#define fw_page_desc ((uint32_t (*)(int32_t, int32_t))0x40031da4u)

/* the track's live record (what the DSP gets, scenes, locks and LFOs included):
 * page 1 a halfword a knob (value in the high byte) at +12 (FX1) / +24 (FX2),
 * page 2 a byte a knob at +36 / +48, the effect ids at +54 / +56 */
static uint32_t record(int t)
{
    return 0x80000110u + (((PING & 1u) ^ 1u) << 9) + 64u * (uint32_t)t;
}

static volatile uint8_t armed = 0, arm_slot = 0, arm_track = 0, valid = 0;
static volatile uint8_t pend_new = 0, want_reset = 0;
static struct bcm_knobs pend = { 0 }, shown = { 0 };
static volatile int16_t peak = 0;         /* the most gain reduction since the last tick, tenths of a dB */
static int16_t disp = 0;                  /* what the bar shows */
static uint8_t ticks = 0;

/* ev_usb_frame: every 16-sample block, in the frame interrupt */
unsigned bc_frame(void)
{
    if (!armed) return 0;
    if (want_reset) { bcm_reset(); want_reset = 0; }
    if (pend_new) { bcm_set(&pend); pend_new = 0; }
    bcm_block((const volatile int32_t *)(uintptr_t)(RB_BASE + (RB_PREV & 1u) * 1024u + (uint32_t)arm_track * 128u));
    int g = bcm_gr_tenths();
    if (g > peak) peak = (int16_t)g;
    return 0;
}

static int named(uint32_t p, int s, const char *n)  /* the descriptor's 6-byte name for slot s */
{
    for (int i = 0; i < 4; ++i)
        if (M8(p + 0x16u + 6u * (uint32_t)s + (uint32_t)i) != (uint8_t)n[i]) return 0;
    return 1;
}

void bc_tick(void *api)
{
    (void)api;
    int t = ACTIVE, page = PAGE, on = 0;
    if (!MIDI_MODE && t < 8 && (page == 3 || page == 4) && !WINDOW) {
        uint32_t p = fw_page_desc(t, page);
        on = p && named(p, 0, "THRS") && named(p, 1, "MKUP");
    }
    if (!on) { armed = 0; return; }
    int slot = page - 3;
    uint32_t r = record(t), p1 = r + 12u + 12u * (uint32_t)slot, p2 = r + 36u + 12u * (uint32_t)slot;
    struct bcm_knobs k = { M8(p1), M8(p1 + 2u), M8(p1 + 6u), M8(p1 + 8u),
                           M8(p2), M8(p2 + 1u), M8(p2 + 2u), M8(p2 + 3u), TEMPO24 };
    valid = slot == 1 || M16(r + 56u) == 0;
    if (!armed || t != arm_track || slot != arm_slot) {
        arm_track = (uint8_t)t; arm_slot = (uint8_t)slot;
        pend = k; shown = k;
        pend_new = 1; want_reset = 1; peak = 0; disp = 0;
        armed = 1;
    } else if (!pend_new && (k.thrs != shown.thrs || k.mkup != shown.mkup || k.atk != shown.atk ||
               k.rel != shown.rel || k.rat != shown.rat || k.schp != shown.schp || k.mix != shown.mix ||
               k.tempo24 != shown.tempo24)) {
        pend = k; shown = k; pend_new = 1;
    }
    int g = peak; peak = 0;
    disp = (int16_t)(g > disp ? g : (disp - g > 6 ? disp - 6 : g));     /* falls at most 0.6 dB a tick */
    if (++ticks >= 3) { ticks = 0; SCRDIRTY = 1; }                      /* 20 redraws a second */
}

/* ---- the bar: column C/F of page 1, which BUS COMP leaves empty ---- */
static void put(uint8_t *f, int x, int y, int on)
{
    if (x < 0 || x > 127 || y < 0 || y > 63) return;
    uint8_t *b = &f[x * 8 + 7 - (y >> 3)], m = (uint8_t)(1 << (y & 7));
    if (on) *b |= m; else *b &= (uint8_t)~m;
}

static int px(const uint8_t *f, int x, int y)
{
    return f[x * 8 + 7 - (y >> 3)] & (1 << (y & 7));
}

static int on_param_page(const uint8_t *f)     /* stock's dotted dividers at x 79 and 99, y 28 */
{
    for (int y = 2; y <= 8; y += 2)
        if (!px(f, 79, y) || !px(f, 99, y) || px(f, 79, y + 1) || px(f, 99, y + 1)) return 0;
    for (int x = 63; x <= 75; x += 2)
        if (!px(f, x, 28) || px(f, x + 1, 28)) return 0;
    return 1;
}

static const uint8_t glyph[13][5] = {   /* 3 x 5, bit 2 = left: 0-9, '.', F, X */
    {7,5,5,5,7},{2,6,2,2,7},{7,1,7,4,7},{7,1,3,1,7},{5,5,7,1,1},{7,4,7,1,7},{7,4,7,5,7},
    {7,1,1,2,2},{7,5,7,5,7},{7,5,7,1,7},{0,0,0,0,2},{7,4,6,4,4},{5,5,2,5,5} };

static int text(uint8_t *f, int x, int y, const uint8_t *g, int n)
{
    for (int i = 0; i < n; ++i) {
        int w = g[i] == 10 ? 1 : 3;
        for (int r = 0; r < 5; ++r)
            for (int c = 0; c < 3; ++c)
                if (glyph[g[i]][r] >> (2 - c) & 1) put(f, x + c - (w == 1), y + r, 1);
        x += w + 1;
    }
    return x;
}

#define BAR_X0 105
#define BAR_X1 113
#define BAR_Y0 9                        /* 0 dB */
#define BAR_DB 2                        /* pixels a dB: 0..22 dB down to y 53 */
#define BAR_Y1 (BAR_Y0 + 22 * BAR_DB)

void bc_draw(uint8_t *frame)
{
    if (!armed || PAGE != arm_slot + 3 || !on_param_page(frame)) return;
    for (int x = 100; x <= 118; ++x)
        for (int y = 0; y <= 55; ++y)
            put(frame, x, y, 0);
    for (int y = BAR_Y0; y <= BAR_Y1; ++y) {           /* the outline, dotted when the reading is off */
        int on = valid || !(y & 1);
        put(frame, BAR_X0, y, on); put(frame, BAR_X1, y, on);
    }
    for (int x = BAR_X0; x <= BAR_X1; ++x) {
        int on = valid || !(x & 1);
        put(frame, x, BAR_Y0, on); put(frame, x, BAR_Y1, on);
    }
    for (int db = 6; db < 22; db += 6) {               /* ticks at 6, 12 and 18 dB */
        put(frame, BAR_X1 + 2, BAR_Y0 + db * BAR_DB, 1);
        put(frame, BAR_X1 + 3, BAR_Y0 + db * BAR_DB, 1);
    }
    uint8_t g[4];
    if (!valid) {                                      /* an effect after it: the reading would be wrong */
        g[0] = 11; g[1] = 12; g[2] = 2;
        text(frame, 104, 2, g, 3);
        return;
    }
    int v = disp, h = (v * BAR_DB + 5) / 10;
    if (h > 22 * BAR_DB) h = 22 * BAR_DB;
    for (int y = BAR_Y0 + 1; y < BAR_Y0 + h; ++y)      /* gain reduction grows down from 0 dB */
        for (int x = BAR_X0 + 2; x <= BAR_X1 - 2; ++x)
            put(frame, x, y, 1);
    int n = 0;                                         /* the reading: 0.0 .. 9.9, then whole dB */
    if (v < 100) { g[n++] = (uint8_t)(v / 10); g[n++] = 10; g[n++] = (uint8_t)(v % 10); }
    else { if (v >= 1000) v = 999; g[n++] = (uint8_t)(v / 100); g[n++] = (uint8_t)(v / 10 % 10); }
    text(frame, n == 3 ? 104 : 105, 2, g, n);
}
#endif

#ifdef BCM_HOST
/* host gate: knobs on the command line, the output on stdin as L, R int32 pairs (24 bits
 * left-justified), one gain reduction a block (tenths of a dB) on stdout */
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv)
{
    if (argc < 10) { fprintf(stderr, "thrs mkup atk rel rat schp mix sat tempo24\n"); return 2; }
    struct bcm_knobs k = { (uint8_t)atoi(argv[1]), (uint8_t)atoi(argv[2]), (uint8_t)atoi(argv[3]),
                           (uint8_t)atoi(argv[4]), (uint8_t)atoi(argv[5]), (uint8_t)atoi(argv[6]),
                           (uint8_t)atoi(argv[7]), (uint8_t)atoi(argv[8]), (uint32_t)atoi(argv[9]) };
    bcm_reset();
    bcm_set(&k);
    int32_t blk[32];
    while (fread(blk, sizeof blk, 1, stdin) == 1) {
        bcm_block(blk);
        printf("%d\n", bcm_gr_tenths());
    }
    return 0;
}
#endif
