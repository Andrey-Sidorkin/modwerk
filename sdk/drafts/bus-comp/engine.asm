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
;   y    = clip(x * G * 8);  z = clip(4 y)              gain, then +12 dB into the saturator
;   w    = y + S ((z - z^3/3) / 4 - y)                   SAT blends the driven branch in
;   out  = dry + M * (w - dry)                          MIX 0 = the dry word exactly
; Per block:
;   es  += (e - es) * (rising ? 0.25 s : 1.6 s)          AUTO's slow follower
;   KREL = for a note, tempo24 x its factor x 4; AUTO its own coefficient
;   lev  = REL AUTO ? max(e, es / sqrt 2) : e
;   L32  = log2(lev) / 32                                clb, normf, table
;   gr32 = max(0, L32 - thr32) * (1 - 1 / RAT)           kept at r7 $13 for a meter
;   G    = 2^(32 (mk32 - gr32 - 3/32))                   gain / 8, exp2 table, normf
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
        nop
        rts

proc:
        move    #>$ffffff,m5
        move    #>$fab1e0,r4            ; the P table (manifest.py TABLE)
; ===========================================================================
; PER BLOCK
; ===========================================================================
; ---- ATK, slot 3: KATK = T[min(idx, 5)] -------------------------------------
        move    x:(r6+$3),a
        and     #>$7f0000,a
        asr     #$10,a,a
        move    #>$5,x0
        cmp     x0,a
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
; ---- THRS, slot 0: thr32 = i/128 * 128/192.66 - 32/192.66 -------------------
        move    x:(r6+$0),a
        and     #>$7f0000,a
        move    a1,x0
        move    #>$550a97,y1
        mpy     x0,y1,a
        add     #>$eabd5a,a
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
; SAT, slot 9 (r6+$d bits 8-15): S = w + w/128, the driven branch's share
        move    x:(r6+$d),a
        and     #>$7f00,a
        asl     #$8,a,a
        move    a1,x0
        asr     #$7,a,a
        add     x0,a
        move    x:(r7+$11),x0
        sub     x0,a
        asr     #$4,a,a
        move    a,x:(r7+$12)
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
; ---- left -----------------------------------------------------------------------
        move    x:(r0),y1
        move    x:(r7+$d),y0
        mpy     y1,y0,a
        asl     #$3,a,a
        move    a,y1                    ; y = clip(x G)
        asl     #$2,a,a
        move    a,x0                    ; z = clip(4 x G): +12 dB into the saturator
        mpy     x0,x0,b                 ; z^2
        move    b,y0
        mpy     y0,x0,b                 ; z^3
        move    b,y0
        move    #>$2aaaab,x1
        mpy     x1,y0,b                 ; z^3 / 3
        move    x0,a
        sub     b,a                     ; z - z^3/3, at most 2/3
        asr     #$2,a,a                 ; back down 12 dB: unity for small signals
        sub     y1,a
        asr     #$1,a,a
        move    a,x1                    ; (driven - y) / 2
        move    x:(r7+$11),y0
        mpy     x1,y0,a
        asl     #$1,a,a
        add     y1,a                    ; wet = y + S (driven - y)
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
        move    x:(r0+n0),y1
        move    x:(r7+$d),y0
        mpy     y1,y0,a
        asl     #$3,a,a
        move    a,y1                    ; y = clip(x G)
        asl     #$2,a,a
        move    a,x0                    ; z = clip(4 x G): +12 dB into the saturator
        mpy     x0,x0,b                 ; z^2
        move    b,y0
        mpy     y0,x0,b                 ; z^3
        move    b,y0
        move    #>$2aaaab,x1
        mpy     x1,y0,b                 ; z^3 / 3
        move    x0,a
        sub     b,a                     ; z - z^3/3, at most 2/3
        asr     #$2,a,a                 ; back down 12 dB: unity for small signals
        sub     y1,a
        asr     #$1,a,a
        move    a,x1                    ; (driven - y) / 2
        move    x:(r7+$11),y0
        mpy     x1,y0,a
        asl     #$1,a,a
        add     y1,a                    ; wet = y + S (driven - y)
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
        rts
