; ---------------------------------------------------------------------------
; BUS COMP -- a stereo-linked bus compressor, an Octamod DSP insert.
; Original design (Andrey-Sidorkin, December 2026). manifest.py has the
; overview and generates every table constant.
;
; Insert contract: frames in place at x:(r0)/x:(r0+n0), knobs from r6, state
; in this instance's r7 block ($00..$3f, cleared by init). No buffer.
;
; Per sample:
;   d    = (L + R) / 2
;   hp   = SCHP biquad(d)  (direct form I, coefficients /4; OFF is an exact wire)
;   e   += (|hp| - e) * (rising ? KATK : KREL)          the peak follower
;   G, M, S ramp towards their per-block targets (no block-rate steps)
;   y    = clip(x * G * 8)                              gain
;   w    = y + S ((z - z^3/3) / 4 - h), z = clip(4 h)    SAT drives only h = y - lo, lo = one-pole(y)
;                                                        at 150 Hz: the low end passes clean
;   w    = lo + m (h + S (driven - h))                 SAT's make-up, on the band SAT drives
;   out  = dry + M * (w - dry)                          MIX 0 = the dry word exactly
;   LCMP: lo = low-pass(x) at the SCHP frequency, per channel; x' = x + K lo before
;   the gain (K = gL - 1, so the high band passes and the low band is at gL; K 0 is
;   the input word exactly). el follows |lo of (L + R)/2| (5 ms / 250 ms).
; Per block:
;   es  += (e - es) * (rising ? 0.25 s : 1.6 s)          AUTO's slow follower
;   KREL = for a note, tempo24 x its factor x 4; AUTO its own coefficient
;   lev  = REL AUTO ? max(e, es / sqrt 2) : e
;   L32  = log2(lev) / 32                                clb, normf, table
;   gr32 = max(0, L32 - thr32) * (1 - 1 / RAT)           kept at r7 $13 for a meter
;   G    = 2^(32 (mk32 - gr32 - 3/32))                   gain / 8, exp2 table, normf
;   m    = 1 + u + u^2 + u^3 (~ 1 / (1 - u)), u = S d(Lh), Lh = the last block's peak |h| (left), the
;          level into the saturator, d = 1 - its RMS out / in at that peak (T[SC_BASE], 3 dB steps,
;          interpolated); kept / 2 at $30 and eased towards over 50 ms, so the level stays
;   LCMP: av follows log2(el)/32 (2 s, held while el is 12 dB or more under it);
;   gL = 2^(32 (m - gr)): gr 3:1 from av - 3 dB, at most 3 dB, m its running level; K = 0 when
;   LCMP is OFF or SCHP is OFF; K ramps, its last 16 LSB snapped.
;
; Levels and gains are in log2 / 32, so -32..0 octaves fit a fraction. The
; gain is kept / 8 (18 dB of headroom for MKUP) and restored by asl #3.
;
; r7 map:
;   $00 e        $01 es       $02 d1   $03 d2   $04 y1   $05 y2
;   $06 b0/4     $07 b1/4     $08 b2/4 $09 -a1/4 $0a -a2/4
;   $0b KATK     $0c KREL
;   $0d G (run)  $0e dG       $0f M (run) $10 dM   $11 S (run) $12 dS
;   $13 gr32 (the gain reduction, >= 0, for a meter)
;   $14 REL index (6 = AUTO)  $15 slope  $16 scratch count
;   $17 thr32    $18 mk32 - 3/32
;   $19 el       $1a K (run)  $1b dK
;   $1c..$20 low-pass b0/4 b1/4 b2/4 -a1/4 -a2/4
;   $21 L x1  $22 L x2  $23 L lo (y1)  $24 L y2
;   $25 R x1  $26 R x2  $27 R lo (y1)  $28 R y2
;   $29 av (starts at -18 dBFS)  $2a SCHP index  $2b Ll32  $2c el attack  $2d el release
;   $2e av's coefficient this block  $2f m, the make-up (gr's running level)
;   $30 SAT's make-up / 2 (starts at 1/2: unity)  $31 free
;   $32 L lo, $33 R lo (SAT's 150 Hz split)  $34 L h, $35 R h (scratch)  $36 the block's peak |h| (L)
; The meter: gr32 >> 7 goes out every call through the stream (the slot record's word 2).
;
; Every mpy and mac is x0,y1 / x1,y0 / y1,y0 / x0,x0 (the signed encodings).
; Every Tcc reads the compare directly above it, with only moves between.
; The per-block part has no branches; the sample loop calls nothing.
; ---------------------------------------------------------------------------

init:
        clr     a
        move    r7,r5
        move    #>$ffffff,m5
        do      #>64,>bc_zeroend
        move    a,x:(r5)+
bc_zeroend:
        move    #>$f40a83,x0            ; -18 dBFS in log2 / 32 (manifest.py LC_START)
        move    x0,x:(r7+$29)
        move    #>$400000,x0            ; SAT's make-up starts at unity
        move    x0,x:(r7+$30)
        rts

proc:
        move    #>$ffffff,m5
        move    #>$fab1e0,r4            ; the P table (manifest.py TABLE)
; ===========================================================================
; PER BLOCK
; ===========================================================================
; ---- ATK, slot 3: KATK = T[idx] for 0..5, T[ATK7 159] for 6 (100 ms) and over --
        move    x:(r6+$3),a
        and     #>$7f0000,a
        asr     #$10,a,a
        move    #>$5,x0
        cmp     x0,a
        move    #>$9f,x0
        tgt     x0,a
        move    a1,n5
        move    r4,r5
        nop
        move    (r5)+n5
        nop
        move    p:(r5),x0
        move    x0,x:(r7+$b)
; ---- REL, slot 4: T[6 + min(idx, 6)]. 0..5 (1/32 .. a bar) are a factor:
; coefficient = tempo24 x factor x 4, from the project tempo every block (no
; clock of our own); 6 (AUTO) is the coefficient itself.
        move    x:(r6+$4),a
        and     #>$7f0000,a
        asr     #$10,a,a
        move    #>$6,x0
        cmp     x0,a
        tgt     x0,a
        move    a1,x:(r7+$14)
        add     #>$000006,a
        move    a1,n5
        move    r4,r5
        nop
        move    (r5)+n5
        nop
        move    p:(r5),x1               ; the note's factor, or AUTO's coefficient
; tempo24, clean: none or under 30 BPM is 120, over 300 is 300
        move    x:(r6+$13),b
        asr     #$8,b,b
        move    b1,x0
        move    x0,b
        move    #>$2d0,x0
        cmp     x0,b
        move    #>$b40,x0
        tlt     x0,b
        move    #>$1c20,x0
        cmp     x0,b
        tgt     x0,b
        move    b1,x0
        move    x1,y1
        mpy     x0,y1,b
        asl     #$2,b,b                 ; tempo24 x factor x 4
        move    x:(r7+$14),a
        move    #>$5,x0
        cmp     x0,a
        tgt     x1,b                    ; 6: AUTO
        move    b1,x:(r7+$c)
; ---- RAT, slot 6 (r6+$c bits 16-23): slope = T[13 + min(idx, 3)] ------------------------------
        move    x:(r6+$c),a
        and     #>$7f0000,a
        asr     #$10,a,a
        move    #>$3,x0
        cmp     x0,a
        tgt     x0,a
        add     #>$00000d,a
        move    a1,n5
        move    r4,r5
        nop
        move    (r5)+n5
        nop
        move    p:(r5),x0
        move    x0,x:(r7+$15)
; ---- SCHP, slot 7 (r6+$c bits 8-15): five coefficients at T[17 + 5 idx] ----
        move    x:(r6+$c),a
        and     #>$7f00,a
        asr     #$8,a,a
        move    #>$4,x0
        cmp     x0,a
        tgt     x0,a
        move    a1,x:(r7+$2a)
        move    a1,x0
        asl     #$2,a,a
        add     x0,a
        add     #>$000011,a
        move    a1,n5
        move    r4,r5
        nop
        move    (r5)+n5
        nop
        move    p:(r5)+,x0
        move    x0,x:(r7+$6)
        move    p:(r5)+,x0
        move    x0,x:(r7+$7)
        move    p:(r5)+,x0
        move    x0,x:(r7+$8)
        move    p:(r5)+,x0
        move    x0,x:(r7+$9)
        move    p:(r5),x0
        move    x0,x:(r7+$a)
; ---- THRS, slot 0: thr32 = (i - 40) dBFS = i/128 * 128/192.66 - 40/192.66 -----
        move    x:(r6+$0),a
        and     #>$7f0000,a
        move    a1,x0
        move    #>$550a97,y1
        mpy     x0,y1,a
        add     #>$e56cb1,a
        move    a,x:(r7+$17)
; ---- MKUP, slot 1: mk32 - 3/32 ---------------------------------------------
        move    x:(r6+$1),a
        and     #>$7f0000,a
        move    a1,x0
        move    #>$550a97,y1
        mpy     x0,y1,a
        add     #>$f0ad96,a
        move    a,x:(r7+$18)
; ---- AUTO's slow follower, at the block rate --------------------------------
        move    x:(r7+$1),y1            ; es
        move    x:(r7+$0),a             ; e
        sub     y1,a                    ; e - es: negative falls
        move    a,x1
        move    #>$002f85,b             ; 0.25 s
        move    #>$00076e,y0            ; 1.6 s
        tmi     y0,b
        move    b,y0
        move    y1,a
        mac     x1,y0,a
        move    a,x:(r7+$1)
; ---- the level: AUTO max(e, es / sqrt 2), otherwise e; floored at 2^-20 ----
        move    a,x0
        move    #>$5a827a,y1
        mpy     x0,y1,a
        move    a,x0
        move    x:(r7+$0),b
        cmp     x0,b
        tlt     x0,b
        move    x:(r7+$14),a
        move    #>$6,x0
        cmp     x0,a
        move    x:(r7+$0),x0
        tne     x0,b
        move    #>$000008,x0
        cmp     x0,b
        tlt     x0,b
; ---- L32 = (c + log2 m) / 32, lev = m 2^c, m in [0.5, 1) -------------------
        clb     b,a
        normf   a1,b
        move    a1,x:(r7+$16)           ; c, 0 .. -19
        move    b,a
        move    #>$400000,x0
        sub     x0,a                    ; m - 1/2, 22 bits
        move    a1,x1
        asr     #$11,a,a                ; idx 0..31
        add     #>$00002a,a             ; LOG_BASE 42
        move    a1,n5
        move    x1,a
        and     #>$1ffff,a
        asl     #$6,a,a                 ; frac
        move    r4,r5
        move    a,x0
        move    (r5)+n5
        nop
        move    p:(r5)+,y0
        move    p:(r5),b
        move    y0,a
        sub     a,b
        move    b,y1
        mpy     x0,y1,a
        add     y0,a                    ; log2(m) / 32
        move    x:(r7+$16),b
        asl     #$12,b,b                ; c / 32
        add     b,a                     ; L32
; ---- gr32 = max(0, L32 - thr32) * slope ------------------------------------
        move    x:(r7+$17),x0
        sub     x0,a
        move    #>$000000,x0
        tlt     x0,a
        move    a,x0
        move    x:(r7+$15),y1
        mpy     x0,y1,a
        move    a,x:(r7+$13)
; ---- g32 = mk32 - 3/32 - gr32, at least -1/2 (-96 dB) -----------------------
        move    a,x0
        move    x:(r7+$18),a
        sub     x0,a
        move    #>$c00000,x0
        cmp     x0,a
        tlt     x0,a
; ---- G = 2^(32 g32) = 2^(f - 1) >> (15 - n), v = g32 + 1/2 = (n + f) / 32 --
        move    #>$400000,x0
        add     x0,a
        move    a,x1                    ; v in [0, 1/2)
        move    x1,a
        asr     #$12,a,a
        move    a1,x:(r7+$16)           ; n, 0..15
        move    x1,a
        and     #>$3ffff,a
        asl     #$5,a,a                 ; f
        move    a1,x1
        move    x1,a
        asr     #$12,a,a                ; idx 0..31
        add     #>$00004b,a             ; EXP_BASE 75
        move    a1,n5
        move    x1,a
        and     #>$3ffff,a
        asl     #$5,a,a                 ; the fraction between entries
        move    r4,r5
        move    a,x0
        move    (r5)+n5
        nop
        move    p:(r5)+,y0
        move    p:(r5),b
        move    y0,a
        sub     a,b
        move    b,y1
        mpy     x0,y1,a
        add     y0,a                    ; 2^(f - 1) in [0.5, 1]
        move    x:(r7+$16),b
        neg     b
        add     #>$00000f,b             ; 15 - n >= 0: a right shift
        normf   b1,a
; ---- the three ramps: d = (target - run) / 16 -------------------------------
        move    x:(r7+$d),x0
        sub     x0,a
        asr     #$4,a,a
        move    a,x:(r7+$e)
; MIX, slot 8 (r6+$d bits 16-23): M = w + w/128, so 127 is within 2^-14 of 1
        move    x:(r6+$d),a
        and     #>$7f0000,a
        move    a1,x0
        asr     #$7,a,a
        add     x0,a
        move    x:(r7+$f),x0
        sub     x0,a
        asr     #$4,a,a
        move    a,x:(r7+$10)
; SAT, slot 9 (r6+$d bits 8-15): S = (w + w/128) / 2, the driven branch's share
; (at most half: the full branch at 127 was too much drive)
        move    x:(r6+$d),a
        and     #>$7f00,a
        asl     #$8,a,a
        move    a1,x0
        asr     #$7,a,a
        add     x0,a
        asr     #$1,a,a
        move    x:(r7+$11),x0
        sub     x0,a
        asr     #$4,a,a
        move    a,x:(r7+$12)
; ---- SAT's make-up, per block: m / 2 = (1 + u + u^2 + u^3) / 2, u = S d(Ly) -----
; Lh = log2(the last block's peak |h|) / 32, measured where SAT drives (whatever SCHP does to the
; detector); v = Lh + 8/32 in [0, 18/64): d = T[SC_BASE 140 + 64 v], interpolated
        move    x:(r7+$36),b
        move    #>$000000,x0
        move    x0,x:(r7+$36)           ; a new block's peak
        move    #>$000008,x0
        cmp     x0,b
        tlt     x0,b                    ; floored at 2^-20
        clb     b,a
        normf   a1,b
        move    a1,x:(r7+$16)           ; c
        move    b,a
        move    #>$400000,x0
        sub     x0,a
        move    a1,x1
        asr     #$11,a,a
        add     #>$00002a,a             ; LOG_BASE 42
        move    a1,n5
        move    x1,a
        and     #>$1ffff,a
        asl     #$6,a,a
        move    r4,r5
        move    a,x0
        move    (r5)+n5
        nop
        move    p:(r5)+,y0
        move    p:(r5),b
        move    y0,a
        sub     a,b
        move    b,y1
        mpy     x0,y1,a
        add     y0,a                    ; log2(m) / 32
        move    x:(r7+$16),b
        asl     #$12,b,b
        add     b,a                     ; Lh
        add     #>$200000,a             ; + 8/32
        move    #>$000000,x0
        cmp     x0,a
        tlt     x0,a
        move    #>$23ffff,x0
        cmp     x0,a
        tgt     x0,a
        move    a1,x1
        asr     #$11,a,a                ; idx 0..17, 3 dB a step from -48 dB
        add     #>$00008c,a             ; SC_BASE 140
        move    a1,n5
        move    x1,a
        and     #>$1ffff,a
        asl     #$6,a,a                 ; frac
        move    r4,r5
        move    a,x0
        move    (r5)+n5
        nop
        move    p:(r5)+,y0
        move    p:(r5),b
        move    y0,a
        sub     a,b
        move    b,y1
        mpy     x0,y1,a
        add     y0,a                    ; d
        move    a,x0
        move    x:(r7+$11),y1           ; S
        mpy     x0,y1,a                 ; u = S d
        move    a,x0
        move    a,y1
        mpy     x0,x0,b                 ; u^2
        add     b,a
        move    b,y0
        mpy     y1,y0,b                 ; u^3
        add     b,a
        asr     #$1,a,a
        add     #>$400000,a             ; target m / 2
        move    x:(r7+$30),x0
        sub     x0,a
        move    a,x1
        move    #>$00ece9,y0            ; 50 ms at the block rate (manifest.py SC_EASE)
        move    x0,a
        mac     x1,y0,a
        move    a,x:(r7+$30)
; ---- LCMP, per block ----------------------------------------------------------
; the low-pass at the SCHP frequency, T[LP_BASE 108 + 5 idx]
        move    x:(r7+$2a),a
        move    a1,x0
        asl     #$2,a,a
        add     x0,a
        add     #>$00006c,a
        move    a1,n5
        move    r4,r5
        nop
        move    (r5)+n5
        nop
        move    p:(r5)+,x0
        move    x0,x:(r7+$1c)
        move    p:(r5)+,x0
        move    x0,x:(r7+$1d)
        move    p:(r5)+,x0
        move    x0,x:(r7+$1e)
        move    p:(r5)+,x0
        move    x0,x:(r7+$1f)
        move    p:(r5),x0
        move    x0,x:(r7+$20)
; el's attack and release, T[LC_BASE 133], T[134]
        move    #>$000085,n5
        move    r4,r5
        nop
        move    (r5)+n5
        nop
        move    p:(r5)+,x0
        move    x0,x:(r7+$2c)
        move    p:(r5),x0
        move    x0,x:(r7+$2d)
; Ll32 = log2(el) / 32, el floored at 2^-20
        move    x:(r7+$19),b
        move    #>$000008,x0
        cmp     x0,b
        tlt     x0,b
        clb     b,a
        normf   a1,b
        move    a1,x:(r7+$16)
        move    b,a
        move    #>$400000,x0
        sub     x0,a
        move    a1,x1
        asr     #$11,a,a
        add     #>$00002a,a             ; LOG_BASE 42
        move    a1,n5
        move    x1,a
        and     #>$1ffff,a
        asl     #$6,a,a
        move    r4,r5
        move    a,x0
        move    (r5)+n5
        nop
        move    p:(r5)+,y0
        move    p:(r5),b
        move    y0,a
        sub     a,b
        move    b,y1
        mpy     x0,y1,a
        add     y0,a
        move    x:(r7+$16),b
        asl     #$12,b,b
        add     b,a                     ; Ll32
        move    a,x:(r7+$2b)
; av += (Ll32 - av) * (rising ? T[135] : T[136]); held while Ll32 - av < T[137] (-12 dB)
        move    #>$000087,n5
        move    r4,r5
        nop
        move    (r5)+n5
        nop
        move    x:(r7+$29),y1
        sub     y1,a
        move    a,x1
        move    p:(r5)+,b
        move    p:(r5)+,y0
        tmi     y0,b
        move    p:(r5)+,x0
        cmp     x0,a
        move    #>$000000,y0
        tlt     y0,b
        move    b,y0
        move    y1,a
        mac     x1,y0,a
        move    a,x:(r7+$29)
; the low band's gain v (log2 / 32), d = Ll32 - av:
;   gr = clamp((d - T[138]) * 2/3, 0, T[139])     3:1 from 3 dB under av, at most 3 dB, at once
;   m += (gr - m) * av's coefficient               the make-up: gr's running level (2 s, held with av)
;   v  = m - gr                                    so the bass keeps its level, and a note never
;                                                  starts on a boost (m moves slowly)
        move    y0,x:(r7+$2e)           ; this block's coefficient, 0 while av holds
        move    a,x0
        move    x:(r7+$2b),a
        sub     x0,a
        move    p:(r5)+,x0
        sub     x0,a
        move    #>$000000,x0
        tlt     x0,a
        move    a,x0
        move    #>$555555,y1
        mpy     x0,y1,a
        move    p:(r5),x0
        cmp     x0,a
        tgt     x0,a                    ; gr
        move    a,y1
        move    x:(r7+$2f),x0           ; m
        sub     x0,a
        move    a,x1
        move    x:(r7+$2e),y0
        move    x0,a
        mac     x1,y0,a
        move    a,x:(r7+$2f)
        move    a,x0
        move    #>$600000,y0            ; 3/4: the make-up is 1.5 m, since the loud notes carry the level
        mpy     x0,y0,a
        asl     #$1,a,a
        sub     y1,a                    ; v = 1.5 m - gr
        move    p:(r5),x0
        cmp     x0,a
        tgt     x0,a                    ; at most +3 dB
; gL = 2^(32 v): 2^(f - 1) at f = 32 v + 1/2 from the exp2 table is gL / sqrt 2
        asl     #$5,a,a
        move    #>$400000,x0
        add     x0,a
        move    a1,x1
        move    x1,a
        asr     #$12,a,a
        add     #>$00004b,a             ; EXP_BASE 75
        move    a1,n5
        move    x1,a
        and     #>$3ffff,a
        asl     #$5,a,a
        move    r4,r5
        move    a,x0
        move    (r5)+n5
        nop
        move    p:(r5)+,y0
        move    p:(r5),b
        move    y0,a
        sub     a,b
        move    b,y1
        mpy     x0,y1,a
        add     y0,a                    ; gL / sqrt 2
        move    a,x0
        move    #>$5a827a,y1
        mpy     x0,y1,a                 ; gL / 2
        move    #>$400000,x0
        sub     x0,a
        asl     #$1,a,a                 ; K = gL - 1, -0.29 .. +0.41
; K = 0 with SCHP OFF or LCMP OFF (slot 10, r6+$e bits 16-23)
        move    x:(r7+$2a),b
        tst     b
        move    #>$000000,x0
        teq     x0,a
        move    x:(r6+$e),b
        and     #>$7f0000,b
        tst     b
        teq     x0,a
; dK = (K - run) / 16; under 16 LSB the run takes K at once, so OFF lands exactly on 0
        move    a,y1
        move    x:(r7+$1a),x0
        sub     x0,a
        tfr     a,b
        abs     b
        move    #>$000010,x0
        move    #>$000000,x1
        cmp     x0,b
        tlt     x1,a
        move    y1,b
        sub     a,b
        move    b,x:(r7+$1a)
        asr     #$4,a,a
        move    a,x:(r7+$1b)
; ===========================================================================
; PER SAMPLE
; ===========================================================================
        move    #>$1,n0
        do      n7,>bc_end
; ---- detector: d = (L + R) / 2 through the SCHP biquad -----------------------
        move    x:(r0),x0
        move    x:(r0+n0),a
        add     x0,a
        asr     #$1,a,a
        move    a,x1                    ; d
        move    x:(r7+$6),y0
        mpy     x1,y0,a                 ; b0 d
        move    x:(r7+$3),y1
        move    x:(r7+$8),y0
        mac     y1,y0,a                 ; + b2 d2
        move    x:(r7+$2),y1
        move    x:(r7+$7),y0
        mac     y1,y0,a                 ; + b1 d1
        move    y1,x:(r7+$3)
        move    x1,x:(r7+$2)
        move    x:(r7+$5),y1
        move    x:(r7+$a),y0
        mac     y1,y0,a                 ; - a2 y2
        move    x:(r7+$4),y1
        move    x:(r7+$9),y0
        mac     y1,y0,a                 ; - a1 y1
        move    y1,x:(r7+$5)
        asl     #$2,a,a
        move    a,x:(r7+$4)
        abs     a
        move    a,x1                    ; |hp|
; ---- the peak follower --------------------------------------------------------
        move    x:(r7+$0),y1            ; e
        move    x1,a
        sub     y1,a                    ; |hp| - e: negative falls
        move    a,x1
        move    x:(r7+$b),b
        move    x:(r7+$c),y0
        tmi     y0,b
        move    b,y0
        move    y1,a
        mac     x1,y0,a
        move    a,x:(r7+$0)
; ---- ramps --------------------------------------------------------------------
        move    x:(r7+$d),a
        move    x:(r7+$e),x0
        add     x0,a
        move    a,x:(r7+$d)
        move    x:(r7+$f),a
        move    x:(r7+$10),x0
        add     x0,a
        move    a,x:(r7+$f)
        move    x:(r7+$11),a
        move    x:(r7+$12),x0
        add     x0,a
        move    a,x:(r7+$11)
; ---- LCMP's low band per channel (low-pass an octave above SCHP), and el ------------------------------------
        move    x:(r0),x1
        move    x:(r7+$1c),y0
        mpy     x1,y0,a
        move    x:(r7+$22),y1
        move    x:(r7+$1e),y0
        mac     y1,y0,a
        move    x:(r7+$21),y1
        move    x:(r7+$1d),y0
        mac     y1,y0,a
        move    y1,x:(r7+$22)
        move    x1,x:(r7+$21)
        move    x:(r7+$24),y1
        move    x:(r7+$20),y0
        mac     y1,y0,a
        move    x:(r7+$23),y1
        move    x:(r7+$1f),y0
        mac     y1,y0,a
        move    y1,x:(r7+$24)
        asl     #$2,a,a
        rnd     a
        move    a,x:(r7+$23)
        move    x:(r0+n0),x1
        move    x:(r7+$1c),y0
        mpy     x1,y0,a
        move    x:(r7+$26),y1
        move    x:(r7+$1e),y0
        mac     y1,y0,a
        move    x:(r7+$25),y1
        move    x:(r7+$1d),y0
        mac     y1,y0,a
        move    y1,x:(r7+$26)
        move    x1,x:(r7+$25)
        move    x:(r7+$28),y1
        move    x:(r7+$20),y0
        mac     y1,y0,a
        move    x:(r7+$27),y1
        move    x:(r7+$1f),y0
        mac     y1,y0,a
        move    y1,x:(r7+$28)
        asl     #$2,a,a
        rnd     a
        move    a,x:(r7+$27)
        move    x:(r7+$23),a
        move    x:(r7+$27),x0
        add     x0,a
        asr     #$1,a,a
        abs     a
        move    x:(r7+$19),y1
        sub     y1,a
        move    a,x1
        move    x:(r7+$2c),b
        move    x:(r7+$2d),y0
        tmi     y0,b
        move    b,y0
        move    y1,a
        mac     x1,y0,a
        move    a,x:(r7+$19)
        move    x:(r7+$1a),a
        move    x:(r7+$1b),x0
        add     x0,a
        move    a,x:(r7+$1a)
; ---- left -----------------------------------------------------------------------
        move    x:(r7+$23),y1
        move    x:(r7+$1a),y0
        mpy     y1,y0,a
        move    x:(r0),x0
        add     x0,a                    ; x' = x + K lo
        move    a,y1
        move    x:(r7+$d),y0
        mpy     y1,y0,a
        asl     #$3,a,a
        move    a,y1                    ; y = clip(x G)
        move    x:(r7+$32),b           ; SAT leaves the low end alone: lo = one-pole(y) at 150 Hz
        sub     b,a                     ; h = y - lo, the part SAT drives
        move    a,x1
        move    x1,x:(r7+$34)
        move    #>$02b4de,y0            ; 150 Hz (manifest.py SAT_SPLIT)
        mac     x1,y0,b                 ; lo += K (y - lo)
        move    b,x:(r7+$32)
        move    x1,b
        abs     b
        move    x:(r7+$36),x0
        cmp     x0,b
        tlt     x0,b
        move    b,x:(r7+$36)            ; the block's peak |h| (left), for SAT's make-up
        asl     #$2,a,a
        move    a,x0                    ; z = clip(4 h): +12 dB into the saturator
        mpy     x0,x0,b                 ; z^2
        move    b,y0
        mpy     y0,x0,b                 ; z^3
        move    b,y0
        move    #>$2aaaab,x1
        mpy     x1,y0,b                 ; z^3 / 3
        move    x0,a
        sub     b,a                     ; z - z^3/3, at most 2/3
        asr     #$2,a,a                 ; back down 12 dB: unity for small signals
        move    x:(r7+$34),x1
        sub     x1,a                    ; driven(h) - h
        asr     #$1,a,a
        move    a,x1                    ; (driven - h) / 2
        move    x:(r7+$11),y0
        mpy     x1,y0,a
        asl     #$1,a,a
        move    x:(r7+$34),x1
        add     x1,a                    ; hw = h + S (driven(h) - h)
        move    a,x1
        move    x:(r7+$30),y0
        mpy     x1,y0,a
        asl     #$1,a,a                 ; hw x m: SAT's make-up, on the band it drives
        add     y1,a
        move    x:(r7+$34),x1
        sub     x1,a                    ; wet = lo + m hw (lo = y - h, untouched)
        move    x:(r0),b                ; dry
        sub     b,a
        asr     #$1,a,a
        move    a,y1
        move    x:(r7+$f),y0
        mpy     y1,y0,a
        asl     #$1,a,a
        add     b,a
        move    a,x:(r0)
; ---- right ----------------------------------------------------------------------
        move    x:(r7+$27),y1
        move    x:(r7+$1a),y0
        mpy     y1,y0,a
        move    x:(r0+n0),x0
        add     x0,a                    ; x' = x + K lo
        move    a,y1
        move    x:(r7+$d),y0
        mpy     y1,y0,a
        asl     #$3,a,a
        move    a,y1                    ; y = clip(x G)
        move    x:(r7+$33),b           ; SAT leaves the low end alone: lo = one-pole(y) at 150 Hz
        sub     b,a                     ; h = y - lo, the part SAT drives
        move    a,x1
        move    x1,x:(r7+$35)
        move    #>$02b4de,y0            ; 150 Hz (manifest.py SAT_SPLIT)
        mac     x1,y0,b                 ; lo += K (y - lo)
        move    b,x:(r7+$33)
        asl     #$2,a,a
        move    a,x0                    ; z = clip(4 h): +12 dB into the saturator
        mpy     x0,x0,b                 ; z^2
        move    b,y0
        mpy     y0,x0,b                 ; z^3
        move    b,y0
        move    #>$2aaaab,x1
        mpy     x1,y0,b                 ; z^3 / 3
        move    x0,a
        sub     b,a                     ; z - z^3/3, at most 2/3
        asr     #$2,a,a                 ; back down 12 dB: unity for small signals
        move    x:(r7+$35),x1
        sub     x1,a                    ; driven(h) - h
        asr     #$1,a,a
        move    a,x1                    ; (driven - h) / 2
        move    x:(r7+$11),y0
        mpy     x1,y0,a
        asl     #$1,a,a
        move    x:(r7+$35),x1
        add     x1,a                    ; hw = h + S (driven(h) - h)
        move    a,x1
        move    x:(r7+$30),y0
        mpy     x1,y0,a
        asl     #$1,a,a                 ; hw x m: SAT's make-up, on the band it drives
        add     y1,a
        move    x:(r7+$35),x1
        sub     x1,a                    ; wet = lo + m hw (lo = y - h, untouched)
        move    x:(r0+n0),b                ; dry
        sub     b,a
        asr     #$1,a,a
        move    a,y1
        move    x:(r7+$f),y0
        mpy     y1,y0,a
        asl     #$1,a,a
        add     b,a
        move    a,x:(r0+n0)

        move    #>$2,n0
        move    (r0)+n0
        move    #>$1,n0
bc_end:
; ---- the meter: gr32 out to the ColdFire through the base's stream ----------
; (ot_dsp_effects, bc_meter.c). Word 2 of the slot's record, X:$7fb0 + 4 ((r7 >> 8) & 15), is
; its out-block's offset in this frame's host bank (X:$207), 0 without a lane; one halfword,
; gr32 >> 7 (bits 0-15: 0.003 dB a step, up to 96 dB).
        move    r7,a
        lsr     #8,a
        and     #>$f,a
        lsl     #2,a
        add     #>$7fb2,a
        move    a1,r4
        nop
        move    x:(r4),a
        tst     a
        beq     bcnolane
        move    x:>$207,x0
        add     x0,a
        move    a1,r4
        move    x:(r7+$13),a
        asr     #7,a,a
        move    a1,x:(r4)
bcnolane:
        rts
