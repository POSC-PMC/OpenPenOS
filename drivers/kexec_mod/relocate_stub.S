/* SPDX-License-Identifier: GPL-2.0 */
/*
 * Position-independent ARM64 relocation stub for openpen_kexec.ko.
 * Runs in identity-mapped Normal Cacheable memory (TTBR0 VA == PA),
 * copies/zeroes staged 4 KiB pages into target physical window, flushes
 * caches to PoC, disables MMU/caches, and enters the target Linux 6.1 Image.
 */

	/* Dummy sections expected by ARM64 4.19 module-plts / dynamic ftrace loader */
	.section .plt, "aw", @nobits
	.space 1
	.section .init.plt, "aw", @nobits
	.space 1
	.section .text.ftrace_trampoline, "aw", @nobits
	.space 1

	.text
	.align 4
	.globl openpen_reloc_stub_start
	.globl openpen_reloc_stub_end

/*
 * x0: first_desc_pa
 * x1: target_win_start
 * x2: target_used_end
 * x3: entry_phys
 * x4: dtb_phys
 * x5: has_hyp_stub
 * x6: stub_pa
 */
openpen_reloc_stub_start:
	add	x7, x6, #4096
	mov	sp, x7

	mov	x19, x1		/* target_win_start */
	mov	x20, x2		/* target_used_end */
	mov	x21, x3		/* entry_phys */
	mov	x22, x4		/* dtb_phys */
	mov	x23, x5		/* has_hyp_stub */

	mov	x10, x0		/* cur_desc_pa */

.Lnext_desc:
	ldp	x11, x12, [x10], #16
	cbz	x11, .Lcopy_done
	cmp	x11, #1
	b.ne	.Ldo_page
	mov	x10, x12
	b	.Lnext_desc

.Ldo_page:
	mov	x13, #4096
	cbz	x12, .Lzero_loop

.Lcopy_loop:
	ldp	x14, x15, [x12], #16
	stp	x14, x15, [x11], #16
	subs	x13, x13, #16
	b.ne	.Lcopy_loop
	b	.Lnext_desc

.Lzero_loop:
	stp	xzr, xzr, [x11], #16
	subs	x13, x13, #16
	b.ne	.Lzero_loop
	b	.Lnext_desc

.Lcopy_done:
	/* Compute D-cache minimum line size from CTR_EL0.DminLine */
	mrs	x14, ctr_el0
	ubfx	x14, x14, #16, #4
	mov	x15, #4
	lsl	x14, x15, x14
	sub	x15, x14, #1
	bic	x11, x19, x15

.Ldcache_loop:
	cmp	x11, x20
	b.hs	.Ldcache_done
	dc	civac, x11
	add	x11, x11, x14
	b	.Ldcache_loop

.Ldcache_done:
	dsb	sy
	ic	ialluis
	dsb	sy
	isb

	mrs	x9, CurrentEL
	cmp	x9, #0x8
	b.eq	.Lel2_boot

	/* EL1: turn off MMU & caches (little-endian RES1 bits = 0x30500800) */
	mov	x10, #0x30500000
	movk	x10, #0x0800
	msr	sctlr_el1, x10
	isb
	ic	iallu
	dsb	sy
	isb

	cbz	x23, .Lel1_direct

	/* Invoke hyp-stub HVC_SOFT_RESTART (x0=1, x1=entry, x2=dtb, x3=0, x4=0) */
	mov	x0, #1
	mov	x1, x21
	mov	x2, x22
	mov	x3, xzr
	mov	x4, xzr
	hvc	#0

.Lel1_direct:
	b	.Lpost_mmu_off

.Lel2_boot:
	/* Under VHE (E2H=1), msr sctlr_el1 disables EL2&0 MMU & caches (cpu-reset.S) */
	mov	x10, #0x30500000
	movk	x10, #0x0800
	msr	sctlr_el1, x10
	isb
	ic	iallu
	dsb	sy
	isb

.Lpost_mmu_off:
	/* Re-assert GPIO0_A1 (active-LOW tshut) OUTPUT HIGH + pull-up + GPIO mux */
	mov	x9, #0xfdd60000
	movz	w10, #0x0002
	movk	w10, #0x0002, lsl #16
	str	w10, [x9, #0x00]
	str	w10, [x9, #0x08]
	mov	x9, #0xfdc20000
	movz	w10, #0x0004
	movk	w10, #0x000c, lsl #16
	str	w10, [x9, #0x20]
	dsb	sy
	movz	w10, #0x0000
	movk	w10, #0x00f0, lsl #16
	str	w10, [x9, #0x00]
	dsb	sy

	/* Record 40-byte early jump breadcrumbs in physical 0x001fffc0 */
	movz	x9, #0x001f, lsl #16
	movk	x9, #0xffc0
	movz	x10, #0x4d55
	movk	x10, #0x5f4d, lsl #16
	movk	x10, #0x5542, lsl #32
	movk	x10, #0x5354, lsl #48
	ldr	x11, [x21]
	ldr	x12, [x22]
	stp	x10, x21, [x9, #0]
	stp	x22, x11, [x9, #16]
	str	x12, [x9, #32]
	dsb	sy

	mov	x0, x22
	mov	x1, xzr
	mov	x2, xzr
	mov	x3, xzr
	br	x21

openpen_reloc_stub_end:
