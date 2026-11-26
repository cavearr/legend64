# SPDX-License-Identifier: Apache-2.0
# Directed tests for dual issue (two instructions a cycle): the edges of a pair. Self-checking,
# and plain enough that QEMU can be followed instruction by instruction (scripts/lockstep_qemu.py)
# unless built with -DFULL, which adds what QEMU does differently or at other times: misaligned
# accesses, and timer interrupts landing in and around pairs.
#
# The tests run in supervisor mode under Sv39. The machine's trap handler records each exception
# (cause, pc, value) and resumes where the test asked (tctl), or four bytes on. It owns s10 and
# s11. gp holds the number of the test under way; the exit code is that number on a failure.
#   1 compressed and uncompressed instructions in every combination and alignment
#   2 instructions and pairs across the end of a 64-byte line
#   3 a branch as the first of a pair, taken and not, with the second present; branches that
#     depend on the instruction before them, well and badly predicted
#   4 the second of a pair faults and the first completes; the first faults and the second has
#     no effect
#   5 a pair at the end of a page with nothing mapped after it: second instruction in the next
#     page, an instruction straddling the boundary
#   6 two memory accesses side by side: a store and a load of the same bytes, in the same line
#     and in different lines
#   7 a load and its use side by side; a value and the store of it
#   8 both of a pair write the same register
#   9 multiplies in pairs
#  12 compressed parcels that are no instruction, first and second of a pair
#  10 (FULL) misaligned access as the second of a pair
#  11 (FULL) timer interrupts at every distance into a loop of pairs
#define CLINT_CMP  0x02004000
#define CLINT_TIME 0x0200bff8
#define BVA        0xc0000000        /* three code pages at BVA, +0x2000, +0x4000; nothing between */
#define NOPAGE     0xc0001000

        .option norelax
.macro chk_eq r1, r2
        beq  \r1, \r2, 77f
        j    fail
77:
.endm
.macro chk_val r, v
        li   t6, \v
        chk_eq \r, t6
.endm
.macro expect_trap where            # the next exception resumes at \where
        la   t6, \where
        la   t5, tctl
        sd   t6, 0(t5)
.endm
.macro skip_trap                    # the next exception resumes four bytes after itself
        li   t6, 1
        la   t5, tctl
        sd   t6, 8(t5)
.endm
.macro chk_trap cause               # the last exception: \cause, at t3, with value t2
        la   t5, tctl
        ld   t6, 16(t5)
        li   t4, \cause
        chk_eq t6, t4
        ld   t6, 24(t5)
        chk_eq t6, t3
        ld   t6, 32(t5)
        chk_eq t6, t2
.endm

        .section .text.init
        .globl _start
_start: la   t0, mtrap
        csrw mtvec, t0
        la   t0, pt                     # root: [2] the RAM, [0] the devices, [3] the code pages
        li   t1, (0x80000 << 10) | 0xcf
        sd   t1, 16(t0)
        li   t1, 0xcf
        sd   t1, 0(t0)
        la   t1, pt1
        srli t1, t1, 2
        ori  t1, t1, 1
        sd   t1, 24(t0)
        la   t2, pt0
        srli t2, t2, 2
        ori  t2, t2, 1
        la   t1, pt1
        sd   t2, 0(t1)
        la   t1, pt0
        la   t2, bp1
        srli t2, t2, 2
        ori  t2, t2, 0x4b               # valid, readable, executable, accessed
        sd   t2, 0(t1)
        la   t2, bp2
        srli t2, t2, 2
        ori  t2, t2, 0x4b
        sd   t2, 16(t1)
        la   t2, bp3
        srli t2, t2, 2
        ori  t2, t2, 0x4b
        sd   t2, 32(t1)
        srli t0, t0, 12
        li   t1, 8 << 60
        or   t0, t0, t1
        csrw satp, t0
        li   t0, 1 << 7                 # the machine's timer interrupt: nothing until mtimecmp is written
        csrw mie, t0
        li   t0, 0x1800
        csrc mstatus, t0
        li   t0, 0x0800                 # MPP = supervisor
        csrs mstatus, t0
        la   t0, smain
        csrw mepc, t0
        mret

        # ------------------------------------------------ machine
        .align 2
mtrap:  csrr s10, mcause
        bltz s10, mirq
        la   s11, tctl
        sd   s10, 16(s11)
        csrr s10, mepc
        sd   s10, 24(s11)
        csrr s10, mtval
        sd   s10, 32(s11)
        ld   s10, 40(s11)
        addi s10, s10, 1
        sd   s10, 40(s11)
        ld   s10, 8(s11)
        bnez s10, 1f
        ld   s10, 0(s11)
        beqz s10, mfail
        sd   zero, 0(s11)
        csrw mepc, s10
        mret
1:      sd   zero, 8(s11)
        csrr s10, mepc
        addi s10, s10, 4
        csrw mepc, s10
        mret
mirq:   la   s11, tctl                  # the timer: again after a distance that walks through 0..63
        ld   s10, 48(s11)
        addi s10, s10, 37
        andi s10, s10, 63
        sd   s10, 48(s11)
        addi s10, s10, 45
        li   s11, CLINT_TIME
        ld   s11, 0(s11)
        add  s10, s10, s11
        li   s11, CLINT_CMP
        sd   s10, 0(s11)
        la   s11, tctl
        ld   s10, 56(s11)
        addi s10, s10, 1
        sd   s10, 56(s11)
        sub  s10, s1, s2                # the loop's two counters: equal, or the first one ahead
        sltiu s10, s10, 2
        beqz s10, mfail
        mret
mfail:  li   gp, 255
fail:   slli a0, gp, 1
        ori  a0, a0, 1
        la   t0, tohost
        sd   a0, 0(t0)
1:      j    1b

        .section .tohost, "aw"
        .globl tohost
        .type  tohost, @object
        .size  tohost, 8
tohost: .dword 0
        .globl fromhost
        .type  fromhost, @object
        .size  fromhost, 8
fromhost: .dword 0

        .text
        # ------------------------------------------------ 1: lengths and alignments
smain:  li   gp, 1
        li   a0, 0
        li   a1, 0
        li   a2, 0
        li   a3, 0
        li   a4, 100
        .balign 64
        .option push
        .option rvc
        c.addi a0, 1                    # 16, 16
        c.addi a1, 1
        .option norvc
        addi a2, a2, 1                  # 32, 16
        .option rvc
        c.addi a3, 1
        c.addi a0, 1                    # 16, 32
        .option norvc
        addi a1, a1, 1
        addi a2, a2, 1                  # 32, 32
        addi a3, a3, 1
        .option rvc
        c.addi a0, 1                    # 16, 32, 32, 16, 16, 32: every start on a 16-bit boundary
        .option norvc
        addi a1, a1, 1
        addi a2, a2, 1
        .option rvc
        c.addi a3, 1
        c.addi a0, 1
        .option norvc
        addi a1, a1, 1
        .option rvc
        c.add  a4, a0                   # dependent: 16 16, 16 32, 32 16, 32 32
        c.add  a4, a4
        c.addi a4, 1
        .option norvc
        add  a4, a4, a4
        addi a4, a4, 3
        .option rvc
        c.add  a4, a4
        .option norvc
        add  a4, a4, a1
        sub  a4, a4, a2
        .option pop
        chk_val a0, 4
        chk_val a1, 4
        chk_val a2, 3
        chk_val a3, 3
        chk_val a4, 843                 # ((100+4)*2+1)*2+3 = 421, *2 = 842, +4-3

        # ------------------------------------------------ 2: across the end of a line
        li   gp, 2
        li   a0, 0
        li   a1, 0
        li   a2, 0
        .option push
.macro lineend n                        # \n 16-bit instructions from a line's start, then 32-bit ones
        .balign 64
        .option rvc
        .rept \n
        c.addi a0, 1
        .endr
        .option norvc
        addi a1, a1, 1
        addi a2, a2, 1
        addi a1, a1, 1
        addi a2, a2, 1
        .option rvc
        c.addi a0, 1
        c.addi a0, 1
        c.addi a0, 1
.endm
        lineend 27
        lineend 28
        lineend 29
        lineend 30
        lineend 31
        .option pop
        chk_val a0, 160
        chk_val a1, 10
        chk_val a2, 10

        # ------------------------------------------------ 3: branches
        li   gp, 3
        li   s0, 0
        li   s1, 0
        li   s2, 0
        li   s3, 0
        li   s4, 96
        li   s5, 0xace1                 # a 16-bit shift register for outcomes with no pattern
        .option push
        .option norvc
31:     andi t0, s0, 1                  # alternating: mispredicted both ways as the counter moves
        beqz t0, 32f
        addi s1, s1, 1                  # skipped when taken
32:     addi t1, s0, -3                 # a branch that depends on the instruction before it
        bltz t1, 33f
        addi s2, s2, 1
33:     srli t2, s5, 1
        andi t3, s5, 1
        neg  t3, t3
        li   t4, 0xb400
        and  t3, t3, t4
        xor  s5, t2, t3
        andi t0, s5, 1
        add  s6, s6, t0                 # counted without a branch...
        beqz t0, 34f
        addi s3, s3, 1                  # ...and with one
        j    35f
34:     addi s7, s7, 1
35:     addi s0, s0, 1
        bne  s0, s4, 31b
        .option pop
        chk_val s1, 48
        chk_val s2, 93
        chk_eq  s3, s6
        add  t0, s3, s7
        chk_val t0, 96
        # the same with compressed branches
        li   s0, 0
        li   s1, 0
        li   s4, 40
        .option push
        .option rvc
36:     andi a5, s0, 3
        c.beqz a5, 37f
        c.addi s1, 1
37:     c.addi s0, 1
        bne  s0, s4, 36b
        .option pop
        chk_val s1, 30

        # ------------------------------------------------ 4: faults in a pair
        li   gp, 4
        la   a0, scratch
        li   a5, NOPAGE
        .option push
        .option norvc
.macro second_faults lead               # first completes, second faults: with and without an instruction before
        li   a1, 0
        li   a2, 0
        expect_trap 42f
        la   t3, 41f
        li   t2, NOPAGE + 8
        .balign 8
        .if \lead
        addi a2, a2, 1
        .endif
        addi a1, a1, 1                  # completes
41:     ld   a3, 8(a5)                  # no page: load page fault
        addi a1, a1, 100                # not reached
42:     chk_trap 13
        chk_val a1, 1
        chk_val a2, \lead
        expect_trap 44f                 # a store this time
        la   t3, 43f
        li   t2, NOPAGE + 16
        .balign 8
        .if \lead
        addi a2, a2, 1
        .endif
        sd   a1, 0(a0)                  # completes
43:     sd   a1, 16(a5)                 # store page fault
        addi a1, a1, 100
44:     chk_trap 15
        ld   t0, 0(a0)
        chk_val t0, 1
        expect_trap 46f                 # an instruction that does not exist
        la   t3, 45f
        li   t2, 0
        .balign 8
        .if \lead
        addi a2, a2, 1
        .endif
        addi a1, a1, 1
45:     .word 0
        addi a1, a1, 100
46:     chk_trap 2
        chk_val a1, 2
        expect_trap 48f                 # a call to the machine
        la   t3, 47f
        li   t2, 0
        .balign 8
        .if \lead
        addi a2, a2, 1
        .endif
        addi a1, a1, 1
47:     ecall
        addi a1, a1, 100
48:     chk_trap 9
        chk_val a1, 3
.endm
        second_faults 0
        second_faults 1
.macro first_faults lead                # first faults: the second has no effect until it runs, once
        li   a1, 0
        li   a2, 0
        sd   zero, 0(a0)
        la   t5, tctl
        ld   s8, 40(t5)                 # exceptions so far
        skip_trap
        la   t3, 41f
        li   t2, NOPAGE + 24
        .balign 8
        .if \lead
        addi a2, a2, 1
        .endif
41:     ld   a3, 24(a5)                 # faults; the handler steps over it
        addi a1, a1, 1                  # once
        sd   a1, 0(a0)
        chk_trap 13
        chk_val a1, 1
        ld   t0, 0(a0)
        chk_val t0, 1
        la   t5, tctl
        ld   t0, 40(t5)
        addi s8, s8, 1
        chk_eq t0, s8
        skip_trap                       # the second is a store
        la   t3, 43f
        li   t2, NOPAGE + 32
        .balign 8
        .if \lead
        addi a2, a2, 1
        .endif
43:     sd   a1, 32(a5)
        sd   a2, 8(a0)
        chk_trap 15
.endm
        first_faults 0
        first_faults 1
        .option pop

        # ------------------------------------------------ 5: the end of a page
        li   gp, 5
        li   a0, 0
        li   a1, 0
        li   a2, 0
        expect_trap 51f                 # two 16-bit instructions, then nothing mapped
        li   t0, BVA + 4092
        li   t3, BVA + 4096
        mv   t2, t3
        jr   t0
51:     chk_trap 12
        chk_val a0, 1
        chk_val a1, 1
        expect_trap 52f                 # 16, 16, then a 32-bit one across the boundary
        li   t0, BVA + 0x2000 + 4090
        li   t3, BVA + 0x2000 + 4094
        li   t2, BVA + 0x2000 + 4096
        jr   t0
52:     chk_trap 12
        chk_val a0, 2
        chk_val a1, 2
        chk_val a2, 0
        expect_trap 53f                 # 32, 32, then nothing mapped
        li   t0, BVA + 0x4000 + 4088
        li   t3, BVA + 0x4000 + 4096
        mv   t2, t3
        jr   t0
53:     chk_trap 12
        chk_val a0, 3
        chk_val a1, 3
        expect_trap 54f                 # entered at the last instruction of the page
        li   t0, BVA + 0x4000 + 4092
        li   t3, BVA + 0x4000 + 4096
        mv   t2, t3
        jr   t0
54:     chk_trap 12
        chk_val a0, 3
        chk_val a1, 4
        expect_trap 55f                 # entered at the straddling instruction itself
        li   t0, BVA + 0x2000 + 4094
        mv   t3, t0
        li   t2, BVA + 0x2000 + 4096
        jr   t0
55:     chk_trap 12
        chk_val a2, 0

        # ------------------------------------------------ 6: two memory accesses side by side
        li   gp, 6
        la   a0, scratch
        li   a1, 0x1122334455667788
        li   a2, 0x99aabbccddeeff00
        .option push
        .option norvc
        .balign 8
        sd   a1, 0(a0)                  # a store and a load of the same bytes
        ld   a3, 0(a0)
        chk_eq a3, a1
        .balign 8
        nop
        sd   a2, 0(a0)                  # the same, the other way round in a pair
        ld   a3, 0(a0)
        chk_eq a3, a2
        .balign 8
        sw   a1, 4(a0)                  # part of the bytes
        ld   a3, 0(a0)
        chk_val a3, 0x55667788ddeeff00
        .balign 8
        sb   a1, 1(a0)
        lhu  a3, 0(a0)
        chk_val a3, 0x8800
        .balign 8
        sh   a2, 2(a0)
        lw   a3, 0(a0)
        chk_val a3, 0xffffffffff008800
        lb   a3, 1(a0)
        lbu  a4, 3(a0)
        chk_val a3, -120
        chk_val a4, 0xff
        .balign 8
        sd   a1, 8(a0)                  # two stores, the second over part of the first
        sw   a2, 12(a0)
        ld   a3, 8(a0)
        ld   a4, 0(a0)
        chk_val a3, 0xddeeff0055667788
        chk_val a4, 0x55667788ff008800
        .balign 8
        sd   a1, 56(a0)                 # the next line
        ld   a3, 64(a0)
        sd   a2, 64(a0)
        ld   a4, 56(a0)
        ld   a5, 64(a0)
        chk_val a3, 0
        chk_eq a4, a1
        chk_eq a5, a2
        .balign 8
        sd   a1, 16(a0)                 # a load, then a store over what it read
        ld   a3, 16(a0)
        sd   a2, 16(a0)
        ld   a4, 16(a0)
        chk_eq a3, a1
        chk_eq a4, a2
        .balign 8
        sd   a0, 24(a0)                 # a load whose address comes from the load before it
        ld   a3, 24(a0)
        ld   a4, 8(a3)
        chk_val a4, 0xddeeff0055667788
        li   s0, 0                      # a run of them
        li   s1, 0
        li   s2, 50
61:     sd   s0, 32(a0)
        ld   t0, 32(a0)
        sd   t0, 40(a0)
        ld   t1, 40(a0)
        add  s1, s1, t1
        addi s0, s0, 1
        bne  s0, s2, 61b
        .option pop
        chk_val s1, 1225

        # ------------------------------------------------ 7: a load and its use; a value and its store
        li   gp, 7
        la   a0, scratch
        sd   zero, 0(a0)
        li   s0, 0
        li   s1, 0
        li   s2, 60
        li   s3, 0
        .option push
        .option norvc
71:     ld   t0, 0(a0)                  # load, use
        addi t0, t0, 1
        sd   t0, 0(a0)                  # value, store
        ld   t1, 0(a0)
        bne  t1, t0, fail7              # load, branch
        add  s1, s1, t1
        addi s0, s0, 1
        slli t2, s0, 3                  # value, store of it, in one pair
        sd   t2, 8(a0)
        ld   t3, 8(a0)
        add  s3, s3, t3
        bne  s0, s2, 71b
        .option pop
        chk_val s1, 1830
        chk_val s3, 14640
        j    8f
fail7:  j    fail

        # ------------------------------------------------ 8: both write the same register
8:      li   gp, 8
        la   a0, scratch
        li   t0, 0x5a5a
        sd   t0, 0(a0)
        .option push
        .option norvc
        .balign 8
        addi a1, zero, 5
        addi a1, zero, 7
        chk_val a1, 7
        .balign 8
        nop
        addi a1, zero, 5
        addi a1, zero, 9
        chk_val a1, 9
        .balign 8
        ld   a1, 0(a0)
        addi a1, zero, 3
        mv   a2, a1
        chk_val a2, 3
        .balign 8
        addi a1, zero, 3
        ld   a1, 0(a0)
        mv   a2, a1
        chk_val a2, 0x5a5a
        .balign 8
        addi a1, a1, 1
        addi a1, a1, 1
        addi a1, a1, 1
        chk_val a1, 0x5a5d
        .balign 8
        addi zero, a1, 1                # writes to x0 are not writes
        addi a2, zero, 1
        add  a3, zero, a2
        chk_val a3, 1
        .option pop

        # ------------------------------------------------ 9: multiplies
        li   gp, 9
        li   a1, 7
        li   a2, 9
        li   a3, 1
        .option push
        .option norvc
        .balign 8
        mul  a4, a1, a2
        addi a3, a3, 1
        mul  a5, a4, a3
        mul  a6, a5, a5
        addi a3, a3, 1
        mul  a7, a3, a3
        add  a7, a7, a6
        .option pop
        chk_val a4, 63
        chk_val a5, 126
        chk_val a7, 15885

        # ------------------------------------------------ 12: compressed parcels that are no instruction
        # Each expands, if it were expanded, to something with an effect: a write of s1 (c.addi4spn
        # and c.lui with nothing to add), a load (c.lwsp to x0), a jump to zero (c.jr x0). None may
        # have it: illegal instruction, value the parcel. As the first of a pair and as the second.
        li   gp, 12
.macro bad_parcel code, lead
        li   s1, 0x5a5a
        li   a1, 0
        expect_trap 122f
        la   t3, 121f
        li   t2, \code
        .balign 8
        .if \lead
        addi a1, a1, 1
        .endif
121:    .2byte \code
        addi a1, a1, 100
        .balign 4
122:    chk_trap 2
        chk_val s1, 0x5a5a
        chk_val a1, \lead
.endm
        .irp code, 0x0004, 0x6481, 0x4002, 0x8002, 0x0000
        bad_parcel \code, 0
        bad_parcel \code, 1
        .endr

#ifdef FULL
        # ------------------------------------------------ 10: misaligned, second of a pair
        li   gp, 10
        la   a0, scratch
        li   a1, 0
        .option push
        .option norvc
        expect_trap 102f
        la   t3, 101f
        addi t2, a0, 1
        .balign 8
        addi a1, a1, 1
101:    lw   a3, 1(a0)
        addi a1, a1, 100
102:    chk_trap 4
        chk_val a1, 1
        expect_trap 104f
        la   t3, 103f
        addi t2, a0, 3
        .balign 8
        nop
        addi a1, a1, 1
103:    sd   a3, 3(a0)
        addi a1, a1, 100
104:    chk_trap 6
        chk_val a1, 2
        .option pop

        # ------------------------------------------------ 11: interrupts in and around pairs
        li   gp, 11
        la   a0, scratch
        sd   zero, 0(a0)
        li   s1, 0
        li   s2, 0
        li   s3, 0
        li   s4, 0
        li   s5, 20000
        li   t0, CLINT_TIME
        ld   t0, 0(t0)
        addi t0, t0, 50
        li   t1, CLINT_CMP
        sd   t0, 0(t1)                  # from here the timer interrupts, at a varying distance
        .option push
        .option norvc
111:    addi s1, s1, 1
        addi s2, s2, 1
        ld   t0, 0(a0)
        addi t0, t0, 1
        sd   t0, 0(a0)
        addi s3, s3, 1
        andi t1, s3, 3
        bnez t1, 112f
        addi s4, s4, 4
112:    bne  s1, s5, 111b
        .option pop
        li   t0, -1
        li   t1, CLINT_CMP
        sd   t0, 0(t1)
        chk_eq s2, s5
        chk_eq s3, s5
        chk_eq s4, s5
        ld   t0, 0(a0)
        chk_eq t0, s5
        la   t5, tctl
        ld   t0, 56(t5)                 # there must have been many
        li   t1, 500
        bgeu t0, t1, 113f
        j    fail
113:
#endif
        li   gp, 0
        j    fail                       # the exit: code 0

        # ------------------------------------------------ the code pages mapped at BVA
        .balign 4096
bp1:    .option push
        .option rvc
        .rept 2046
        c.nop
        .endr
        c.addi a0, 1                    # 4092
        c.addi a1, 1                    # 4094; the next page is not there
        .option pop
bp2:    .option push
        .option rvc
        .rept 2045
        c.nop
        .endr
        c.addi a0, 1                    # 4090
        c.addi a1, 1                    # 4092
        .option norvc
        .2byte 0x0613                   # 4094: addi a2, a2, 1, its second half in the next page
        .2byte 0x0016
        .2byte 0x0001
        .balign 4096
        .option pop
bp3:    .option push
        .option rvc
        .rept 2044
        c.nop
        .endr
        .option norvc
        addi a0, a0, 1                  # 4088
        addi a1, a1, 1                  # 4092
        .option pop

        .data
        .balign 4096
pt:     .fill 512, 8, 0
pt1:    .fill 512, 8, 0
pt0:    .fill 512, 8, 0
tctl:   .fill 16, 8, 0                  # resume address, skip, cause, pc, value, count, timer walk, interrupts
        .balign 64
scratch: .fill 32, 8, 0
