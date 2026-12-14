| SPDX-License-Identifier: MIT
| SPDX-FileCopyrightText: 2026 Andrey Sidorkin
|
| ui.s -- PUSH PULL's KPS drawn as stock's rotary switch with seven positions, so it
| looks like CPS (stock's five-position switch) beside it.
|
| Stock's switch widget SW5 draws value k with glyph table entry k + 1 (entries 1..5,
| 9:00 to 3:00 in 45-degree steps). The table holds seven glyphs, 7:30 to 4:30: entries
| 0 and 6 are the two ends SW5 never reaches. KPS position p (0..6) is glyph p:
|   p 1..5  SW5 with value p - 1, as stock draws it;
|   p 0     SW5 with value 0, its entry 1 lent glyph 0 for the call;
|   p 6     SW5 with value 4, its entry 5 lent glyph 6 for the call.
| A lent entry is given back before the widget returns (the panel draws from the UI
| task only), so the table is stock's again whenever anything else reads it.
| SW5 hands its formatter the value it was given, so it gets pp_kps_pass, which prints
| KPS's own label for the real position.
|
|   pp_kps_widget  a descriptor's widget (B) column: (x, y, idx, value, flags, fmt, canvas)
|   pp_kps_fmt     a descriptor's formatter (A) column: (buf, value) -> the kHz label
| d0/d1/a0/a1 scratch; the rest kept (C ABI). Nothing runs unless the page is drawn.

        .equ    SW5,      0x40047254    | stock 5-position switch widget
        .equ    SW_TAB,   0x400bde2a    | its glyph pointers: entry value + 1
        .equ    SPRINTF,  0x40013a08

        .global pp_kps_widget
        .global pp_kps_fmt

        .text
        .balign 2
pp_kps_widget:
        move.l  16(%sp),%d0             | position
        lea     pp_st(%pc),%a0
        move.l  %d0,(%a0)               | +0 the position the label prints
        clr.l   4(%a0)                  | +4 the entry lent (none)
        moveq   #6,%d1
        cmp.l   %d1,%d0
        bhi.s   .kw_none                | unsigned: negatives too
        subq.l  #1,%d0                  | SW5's value for positions 1..5
        bmi.s   .kw_low
        moveq   #4,%d1
        cmp.l   %d1,%d0
        bls.s   .kw_call
        lea     (SW_TAB+20).l,%a1       | position 6: entry 5 lent glyph 6
        move.l  4(%a1),%d1
        moveq   #4,%d0
        bra.s   .kw_lend
.kw_low:
        lea     (SW_TAB+4).l,%a1        | position 0: entry 1 lent glyph 0
        move.l  -4(%a1),%d1
        moveq   #0,%d0
.kw_lend:
        move.l  %a1,4(%a0)
        move.l  (%a1),8(%a0)            | +8 the entry's own glyph
        move.l  %d1,(%a1)
        bra.s   .kw_call
.kw_none:
        moveq   #-1,%d0                 | out of range: the empty cell, as stock
.kw_call:
        move.l  28(%sp),-(%sp)          | canvas
        pea     pp_kps_pass(%pc)        | the label for the real position
        move.l  28(%sp),-(%sp)          | flags
        move.l  %d0,-(%sp)              | SW5's value
        move.l  28(%sp),-(%sp)          | idx
        move.l  28(%sp),-(%sp)          | y
        move.l  28(%sp),-(%sp)          | x
        jsr     (SW5).l
        lea     28(%sp),%sp
        lea     pp_st(%pc),%a0
        move.l  4(%a0),%d0
        beq.s   1f
        movea.l %d0,%a1                 | give the lent entry back
        move.l  8(%a0),(%a1)
1:      rts

| pp_kps_pass(buf, v): the label of the position being drawn, whatever SW5 passes.
pp_kps_pass:
        lea     pp_st(%pc),%a0
        move.l  (%a0),8(%sp)
| pp_kps_fmt(buf, v): sprintf(buf, label[v]); v past the top prints the top label.
pp_kps_fmt:
        move.l  8(%sp),%d0
        moveq   #6,%d1
        cmp.l   %d1,%d0
        bls.s   1f
        move.l  %d1,%d0
1:      lea     pp_kps_tab(%pc),%a0
        move.b  (%a0,%d0.l),%d0         | offset of the label from pp_kps_tab
        andi.l  #0xff,%d0
        adda.l  %d0,%a0
        move.l  %a0,8(%sp)
        jmp     (SPRINTF).l             | sprintf(buf, label): no % in any label

pp_kps_tab:
        .byte   .k3-pp_kps_tab, .k4-pp_kps_tab, .k5-pp_kps_tab, .k8-pp_kps_tab
        .byte   .k10-pp_kps_tab, .k12-pp_kps_tab, .k16-pp_kps_tab
.k3:    .asciz  "3"
.k4:    .asciz  "4"
.k5:    .asciz  "5"
.k8:    .asciz  "8"
.k10:   .asciz  "10"
.k12:   .asciz  "12"
.k16:   .asciz  "16"

        .balign 4
pp_st:  .long   0, 0, 0                 | position, entry lent, its glyph
