// SPDX-License-Identifier: GPL-2.0
/*
 * Freestanding ARM64 kexec kernel module for Youdao P5 (4.19.161 SMP).
 * Avoids kernel header dependencies by matching the exact 4.19.161 ELF
 * module ABI and resolving runtime symbols via kallsyms_lookup_name.
 */

#define __KERNEL_MOD__
#include "openpen_kexec.h"

#define PAGE_SIZE_4K       4096UL
#define GFP_KERNEL_ZERO_419 0x006080c0U /* GFP_KERNEL | __GFP_ZERO in Linux 4.19 */
#define ENOENT_VAL         2
#define EINVAL_VAL         22
#define ENOMEM_VAL         12
#define EIO_VAL            5
#define ERANGE_VAL         34

#define P5_DRAM_BASE          0x00a00000ULL
#define P5_DRAM_END           0x40000000ULL
#define P5_STEXT_ADDR         0xffffff8008080800ULL
#define P5_BOOT_CPU_MODE      0xffffff8008bed000ULL
#define PROT_DEVICE_NGNRE_419 0x0068000000000707ULL
#define RK3566_PMU_GRF_PHYS   0xfdc20000ULL
#define RK3566_GPIO0_PHYS     0xfdd60000ULL

extern int printk(const char *fmt, ...);

volatile struct opk_syms g_opk_syms __attribute__((section(".data"), used)) = {
	.magic = OPK_SYMS_MAGIC,
};

extern const uint8_t openpen_reloc_stub_start[];
extern const uint8_t openpen_reloc_stub_end[];

typedef unsigned long (*get_free_pages_fn)(unsigned int gfp_mask, unsigned int order);
typedef void (*free_pages_fn)(unsigned long addr, unsigned int order);
typedef void *(*filp_open_fn)(const char *filename, int flags, unsigned short mode);
typedef int (*filp_close_fn)(void *filp, void *id);
typedef ssize_t (*kernel_read_fn)(void *file, void *buf, size_t count, loff_t *pos);
typedef void (*flush_dcache_fn)(void *addr, size_t len);
typedef void (*void_fn)(void);
typedef volatile uint32_t *(*ioremap_fn)(uint64_t phys_addr, size_t size, uint64_t prot);
typedef void (*iounmap_fn)(volatile void *addr);
typedef void (*reloc_stub_fn)(uint64_t first_desc_pa, uint64_t win_start,
			      uint64_t win_end, uint64_t entry_phys,
			      uint64_t dtb_phys, uint64_t has_hyp_stub,
			      uint64_t stub_pa);

static get_free_pages_fn fn_get_free_pages;
static free_pages_fn fn_free_pages;
static filp_open_fn fn_filp_open;
static filp_close_fn fn_filp_close;
static kernel_read_fn fn_kernel_read;
static flush_dcache_fn fn_flush_dcache_area;
static void_fn fn_device_shutdown;
static void_fn fn_smp_send_stop;
static ioremap_fn fn_ioremap;
static iounmap_fn fn_iounmap;

/* Track every allocated page so dry-run and error paths leak zero memory */
struct track_node {
	void *page_va;
	struct track_node *next;
};

static struct track_node *g_alloc_list;
static void *g_parked_head;

__attribute__((optimize("no-tree-loop-distribute-patterns")))
void *memset(void *dst, int c, size_t n)
{
	volatile uint8_t *d = dst;
	for (size_t i = 0; i < n; i++)
		d[i] = (uint8_t)c;
	return dst;
}

__attribute__((optimize("no-tree-loop-distribute-patterns")))
void *memcpy(void *dst, const void *src, size_t n)
{
	volatile uint8_t *d = dst;
	const uint8_t *s = src;
	for (size_t i = 0; i < n; i++)
		d[i] = s[i];
	return dst;
}

static inline uint64_t kvirt_to_phys(const void *va)
{
	uint64_t par;
	asm volatile(
		"at s1e1r, %1\n\t"
		"isb\n\t"
		"mrs %0, par_el1\n\t"
		: "=r"(par)
		: "r"((uint64_t)va)
		: "memory");
	if (par & 1ULL)
		return 0;
	return (par & 0x0000fffffffff000ULL) | ((uint64_t)va & 0xfffULL);
}

static void free_all_tracked(void)
{
	while (g_parked_head) {
		void *cur = g_parked_head;
		g_parked_head = *(void **)cur;
		fn_free_pages((unsigned long)cur, 0);
	}
	while (g_alloc_list) {
		struct track_node *node = g_alloc_list;
		void *p = node->page_va;
		g_alloc_list = node->next;
		fn_free_pages((unsigned long)node, 0);
		if (p)
			fn_free_pages((unsigned long)p, 0);
	}
}

static int track_page(void *va)
{
	struct track_node *node = (struct track_node *)fn_get_free_pages(GFP_KERNEL_ZERO_419, 0);
	if (!node)
		return -ENOMEM_VAL;
	node->page_va = va;
	node->next = g_alloc_list;
	g_alloc_list = node;
	return 0;
}

/*
 * Allocate a zeroed 4 KiB page whose physical address lies strictly outside
 * [win_start, win_end). Any page falling inside the target window is parked
 * until cleanup/jump so it cannot be recycled by the allocator.
 */
static void *alloc_safe_page(uint64_t win_start, uint64_t win_end,
			     uint64_t *out_pa, uint64_t *parked_cnt)
{
	for (unsigned int attempt = 0; attempt < 32768U; attempt++) {
		void *va = (void *)fn_get_free_pages(GFP_KERNEL_ZERO_419, 0);
		if (!va)
			return (void *)0;

		uint64_t pa = kvirt_to_phys(va);
		if (pa < P5_DRAM_BASE || pa >= P5_DRAM_END) {
			fn_free_pages((unsigned long)va, 0);
			return (void *)0;
		}

		if (pa >= win_start && pa < win_end) {
			*(void **)va = g_parked_head;
			g_parked_head = va;
			if (parked_cnt)
				(*parked_cnt)++;
			continue;
		}

		if (track_page(va) < 0) {
			fn_free_pages((unsigned long)va, 0);
			return (void *)0;
		}

		*out_pa = pa;
		return va;
	}
	return (void *)0;
}

static int is_err_ptr(const void *ptr)
{
	return ((unsigned long)ptr >= (unsigned long)-4095UL);
}

static int resolve_symbols(void)
{
	if (g_opk_syms.magic != OPK_SYMS_MAGIC ||
	    g_opk_syms.sym_printk != (uint64_t)(uintptr_t)&printk ||
	    !g_opk_syms.sym_get_free_pages ||
	    !g_opk_syms.sym_free_pages ||
	    !g_opk_syms.sym_filp_open ||
	    !g_opk_syms.sym_filp_close ||
	    !g_opk_syms.sym_kernel_read ||
	    !g_opk_syms.sym_flush_dcache_area ||
	    !g_opk_syms.sym_device_shutdown ||
	    !g_opk_syms.sym_ioremap ||
	    !g_opk_syms.sym_iounmap) {
		printk("<3>openpen_kexec: invalid or mismatched kallsyms table (printk=%px vs 0x%llx)\n",
		       &printk, (unsigned long long)g_opk_syms.sym_printk);
		return -ENOENT_VAL;
	}

	fn_get_free_pages    = (get_free_pages_fn)(uintptr_t)g_opk_syms.sym_get_free_pages;
	fn_free_pages        = (free_pages_fn)(uintptr_t)g_opk_syms.sym_free_pages;
	fn_filp_open         = (filp_open_fn)(uintptr_t)g_opk_syms.sym_filp_open;
	fn_filp_close        = (filp_close_fn)(uintptr_t)g_opk_syms.sym_filp_close;
	fn_kernel_read       = (kernel_read_fn)(uintptr_t)g_opk_syms.sym_kernel_read;
	fn_flush_dcache_area = (flush_dcache_fn)(uintptr_t)g_opk_syms.sym_flush_dcache_area;
	fn_device_shutdown   = (void_fn)(uintptr_t)g_opk_syms.sym_device_shutdown;
	fn_smp_send_stop     = (void_fn)(uintptr_t)g_opk_syms.sym_smp_send_stop;
	fn_ioremap           = (ioremap_fn)(uintptr_t)g_opk_syms.sym_ioremap;
	fn_iounmap           = (iounmap_fn)(uintptr_t)g_opk_syms.sym_iounmap;
	return 0;
}

static void lock_tshut_gpio0_a1_high(volatile uint32_t *pmu_grf,
				     volatile uint32_t *gpio0)
{
	gpio0[0x00 / 4]   = 0x00020002U; /* GPIO_SWPORT_DR_L:  GPIO0_A1 = HIGH */
	gpio0[0x08 / 4]   = 0x00020002U; /* GPIO_SWPORT_DDR_L: GPIO0_A1 = OUTPUT */
	pmu_grf[0x20 / 4] = 0x000c0004U; /* PMU_GRF_GPIO0A_P:  GPIO0_A1 = pull-up */
	asm volatile("dsb sy" ::: "memory");
	pmu_grf[0x00 / 4] = 0x00f00000U; /* PMU_GRF_GPIO0A_IOMUX_L: GPIO0_A1 = GPIO */
	asm volatile("dsb sy" ::: "memory");
}

static uint32_t find_normal_mair_idx(void)
{
	uint64_t mair;
	asm volatile("mrs %0, mair_el1" : "=r"(mair));
	for (uint32_t i = 0; i < 8; i++) {
		uint8_t attr = (uint8_t)((mair >> (i * 8)) & 0xffU);
		if (attr == 0xffU)
			return i;
	}
	for (uint32_t i = 0; i < 8; i++) {
		uint8_t attr = (uint8_t)((mair >> (i * 8)) & 0xffU);
		if ((attr & 0xccU) == 0xccU)
			return i;
	}
	return 4U;
}

static int read_exact(void *filp, void *buf, size_t len, loff_t *pos)
{
	size_t done = 0;
	uint8_t *p = buf;
	while (done < len) {
		ssize_t n = fn_kernel_read(filp, p + done, len - done, pos);
		if (n <= 0)
			return -EIO_VAL;
		done += (size_t)n;
	}
	return 0;
}

struct desc_writer {
	struct opk_copy_desc *page_va;
	uint64_t page_pa;
	uint64_t first_pa;
	uint32_t idx;
	uint64_t win_start;
	uint64_t win_end;
	uint64_t *parked_cnt;
};

static int desc_append(struct desc_writer *dw, uint64_t dst_phys, uint64_t src_phys)
{
	if (!dw->page_va) {
		dw->page_va = alloc_safe_page(dw->win_start, dw->win_end, &dw->page_pa, dw->parked_cnt);
		if (!dw->page_va)
			return -ENOMEM_VAL;
		dw->first_pa = dw->page_pa;
		dw->idx = 0;
	}

	/* Reserve slot 255 for either OPK_DESC_END or OPK_DESC_CHAIN */
	if (dw->idx >= 255U) {
		uint64_t next_pa = 0;
		struct opk_copy_desc *next_va = alloc_safe_page(dw->win_start, dw->win_end,
								&next_pa, dw->parked_cnt);
		if (!next_va)
			return -ENOMEM_VAL;
		dw->page_va[255].dst_phys = OPK_DESC_CHAIN;
		dw->page_va[255].src_phys = next_pa;
		fn_flush_dcache_area(dw->page_va, PAGE_SIZE_4K);
		dw->page_va = next_va;
		dw->page_pa = next_pa;
		dw->idx = 0;
	}

	dw->page_va[dw->idx].dst_phys = dst_phys;
	dw->page_va[dw->idx].src_phys = src_phys;
	dw->idx++;
	return 0;
}

int init_module(void)
{
	int rc;
	struct opk_manifest *man = (void *)0;
	void *mfilp = (void *)0;
	loff_t mpos = 0;
	uint64_t parked_cnt = 0;
	uint64_t staged_pages = 0;
	uint64_t zero_pages = 0;
	uint64_t target_used_end = 0;

	rc = resolve_symbols();
	if (rc < 0)
		return rc;

	man = (struct opk_manifest *)fn_get_free_pages(GFP_KERNEL_ZERO_419, 0);
	if (!man)
		return -ENOMEM_VAL;

	mfilp = fn_filp_open(OPK_MANIFEST_PATH, 0, 0);
	if (is_err_ptr(mfilp)) {
		printk("<3>openpen_kexec: failed to open %s\n", OPK_MANIFEST_PATH);
		fn_free_pages((unsigned long)man, 0);
		return -ENOENT_VAL;
	}

	rc = read_exact(mfilp, man, sizeof(*man), &mpos);
	fn_filp_close(mfilp, (void *)0);
	if (rc < 0) {
		printk("<3>openpen_kexec: short read on manifest\n");
		fn_free_pages((unsigned long)man, 0);
		return rc;
	}

	if (man->magic != OPK_MAGIC || man->version != OPK_VERSION ||
	    man->nr_segs == 0 || man->nr_segs > OPK_MAX_SEGS ||
	    man->target_win_start < P5_DRAM_BASE ||
	    man->target_win_end > P5_DRAM_END ||
	    man->target_win_start >= man->target_win_end) {
		printk("<3>openpen_kexec: invalid manifest header\n");
		fn_free_pages((unsigned long)man, 0);
		return -EINVAL_VAL;
	}

	uint64_t cur_el = 0, tcr_el1 = 0, mair_el1 = 0, sctlr_el1 = 0;
	asm volatile("mrs %0, CurrentEL" : "=r"(cur_el));
	cur_el = (cur_el >> 2) & 3ULL;
	asm volatile("mrs %0, tcr_el1" : "=r"(tcr_el1));
	asm volatile("mrs %0, mair_el1" : "=r"(mair_el1));
	asm volatile("mrs %0, sctlr_el1" : "=r"(sctlr_el1));

	uint32_t boot_mode0 = 0, boot_mode1 = 0;
	uint64_t has_hyp_stub = 0;
	if (g_opk_syms.sym_stext == P5_STEXT_ADDR) {
		boot_mode0 = *(volatile uint32_t *)P5_BOOT_CPU_MODE;
		boot_mode1 = *(volatile uint32_t *)(P5_BOOT_CPU_MODE + 4ULL);
		if (cur_el == 1ULL && boot_mode1 == 0xe12U)
			has_hyp_stub = 1ULL;
	}

	uint32_t mair_idx = find_normal_mair_idx();
	printk("<6>openpen_kexec: EL=%llu boot_mode=[0x%x,0x%x] hyp_stub=%llu mair_idx=%u TCR=0x%llx SCTLR=0x%llx\n",
	       (unsigned long long)cur_el, boot_mode0, boot_mode1,
	       (unsigned long long)has_hyp_stub, mair_idx,
	       (unsigned long long)tcr_el1, (unsigned long long)sctlr_el1);

	struct desc_writer dw;
	memset(&dw, 0, sizeof(dw));
	dw.win_start = man->target_win_start;
	dw.win_end = man->target_win_end;
	dw.parked_cnt = &parked_cnt;
	target_used_end = man->target_win_start;

	for (uint32_t s = 0; s < man->nr_segs; s++) {
		const struct opk_seg_desc *seg = &man->segs[s];
		uint64_t filesz_aligned = (seg->filesz + PAGE_SIZE_4K - 1ULL) & ~(PAGE_SIZE_4K - 1ULL);
		uint64_t memsz_aligned = (seg->memsz + PAGE_SIZE_4K - 1ULL) & ~(PAGE_SIZE_4K - 1ULL);

		if ((seg->dst_phys & (PAGE_SIZE_4K - 1ULL)) ||
		    seg->dst_phys < man->target_win_start ||
		    seg->dst_phys + memsz_aligned > man->target_win_end) {
			printk("<3>openpen_kexec: segment %u out of target window\n", s);
			rc = -ERANGE_VAL;
			goto fail;
		}
		if (seg->dst_phys + memsz_aligned > target_used_end)
			target_used_end = seg->dst_phys + memsz_aligned;

		void *sfilp = fn_filp_open(seg->path, 0, 0);
		if (is_err_ptr(sfilp)) {
			printk("<3>openpen_kexec: cannot open seg %u: %s\n", s, seg->path);
			rc = -ENOENT_VAL;
			goto fail;
		}

		loff_t spos = 0;
		for (uint64_t off = 0; off < seg->filesz; off += PAGE_SIZE_4K) {
			uint64_t src_pa = 0;
			void *page_va = alloc_safe_page(man->target_win_start, man->target_win_end,
							&src_pa, &parked_cnt);
			if (!page_va) {
				fn_filp_close(sfilp, (void *)0);
				rc = -ENOMEM_VAL;
				goto fail;
			}
			size_t chunk = (seg->filesz - off >= PAGE_SIZE_4K) ?
				       PAGE_SIZE_4K : (size_t)(seg->filesz - off);
			if (read_exact(sfilp, page_va, chunk, &spos) < 0) {
				fn_filp_close(sfilp, (void *)0);
				rc = -EIO_VAL;
				goto fail;
			}
			fn_flush_dcache_area(page_va, PAGE_SIZE_4K);
			rc = desc_append(&dw, seg->dst_phys + off, src_pa);
			if (rc < 0) {
				fn_filp_close(sfilp, (void *)0);
				goto fail;
			}
			staged_pages++;
		}
		fn_filp_close(sfilp, (void *)0);

		for (uint64_t off = filesz_aligned; off < memsz_aligned; off += PAGE_SIZE_4K) {
			rc = desc_append(&dw, seg->dst_phys + off, 0ULL);
			if (rc < 0)
				goto fail;
			zero_pages++;
		}
	}

	rc = desc_append(&dw, OPK_DESC_END, 0ULL);
	if (rc < 0)
		goto fail;
	fn_flush_dcache_area(dw.page_va, PAGE_SIZE_4K);

	/* Allocate identity-map L1/L2 page tables & relocation stub outside target window */
	uint64_t l1_pa = 0, l2_pa = 0, stub_pa = 0;
	uint64_t *l1 = alloc_safe_page(man->target_win_start, man->target_win_end, &l1_pa, &parked_cnt);
	uint64_t *l2 = alloc_safe_page(man->target_win_start, man->target_win_end, &l2_pa, &parked_cnt);
	void *stub_va = alloc_safe_page(man->target_win_start, man->target_win_end, &stub_pa, &parked_cnt);
	if (!l1 || !l2 || !stub_va) {
		rc = -ENOMEM_VAL;
		goto fail;
	}

	size_t stub_sz = (size_t)(openpen_reloc_stub_end - openpen_reloc_stub_start);
	if (stub_sz > 2048U) {
		rc = -EINVAL_VAL;
		goto fail;
	}
	memcpy(stub_va, openpen_reloc_stub_start, stub_sz);
	fn_flush_dcache_area(stub_va, PAGE_SIZE_4K);

	/* Map ONLY 0x00a00000..0x3fffffff (L2[5..511]); keep L2[0..4] (BL31/OP-TEE) unmapped */
	l1[0] = (l2_pa & 0x0000fffffffff000ULL) | 0x3ULL;
	for (uint32_t i = 5U; i < 512U; i++) {
		l2[i] = ((uint64_t)i << 21) |
			(1ULL << 54) |                 /* UXN (EL0 execute-never, EL1/EL2 executable) */
			(1ULL << 10) |                 /* AF */
			(3ULL << 8) |                  /* Inner Shareable */
			((uint64_t)mair_idx << 2) |    /* MT_NORMAL */
			0x1ULL;                        /* 2 MiB Block */
	}
	fn_flush_dcache_area(l2, PAGE_SIZE_4K);
	fn_flush_dcache_area(l1, PAGE_SIZE_4K);

	volatile uint32_t *pmu_grf = fn_ioremap(RK3566_PMU_GRF_PHYS, PAGE_SIZE_4K,
						PROT_DEVICE_NGNRE_419);
	volatile uint32_t *gpio0 = fn_ioremap(RK3566_GPIO0_PHYS, PAGE_SIZE_4K,
					      PROT_DEVICE_NGNRE_419);
	if (!pmu_grf || !gpio0) {
		if (gpio0)
			fn_iounmap(gpio0);
		if (pmu_grf)
			fn_iounmap(pmu_grf);
		rc = -ENOMEM_VAL;
		goto fail;
	}

	printk("<6>openpen_kexec: GPIO0_A1 pre: iomux=0x%x pull=0x%x dr=0x%x ddr=0x%x\n",
	       pmu_grf[0], pmu_grf[0x20 / 4], gpio0[0], gpio0[0x08 / 4]);

	volatile uint64_t *bc_page = (volatile uint64_t *)fn_ioremap(0x001ff000ULL, PAGE_SIZE_4K,
								       PROT_DEVICE_NGNRE_419);
	if (bc_page) {
		volatile uint64_t *bc = &bc_page[0xfc0 / 8];
		printk("<6>openpen_kexec: bc@1fffc0: [0]=0x%llx [1]=0x%llx [2]=0x%llx [3]=0x%llx [4]=0x%llx [5]=0x%llx\n",
		       (unsigned long long)bc[0], (unsigned long long)bc[1],
		       (unsigned long long)bc[2], (unsigned long long)bc[3],
		       (unsigned long long)bc[4], (unsigned long long)bc[5]);
	}

	printk("<6>openpen_kexec: staged=%llu zero=%llu parked=%llu l1=0x%llx l2=0x%llx stub=0x%llx entry=0x%llx dtb=0x%llx\n",
	       (unsigned long long)staged_pages, (unsigned long long)zero_pages,
	       (unsigned long long)parked_cnt, (unsigned long long)l1_pa,
	       (unsigned long long)l2_pa, (unsigned long long)stub_pa,
	       (unsigned long long)man->entry_phys, (unsigned long long)man->dtb_phys);

	if (man->dry_run) {
		printk("<6>openpen_kexec: dry_run complete, freeing staged pages cleanly\n");
		if (bc_page)
			fn_iounmap((volatile void *)bc_page);
		fn_iounmap(gpio0);
		fn_iounmap(pmu_grf);
		fn_free_pages((unsigned long)man, 0);
		free_all_tracked();
		return 0;
	}

	uint64_t first_desc_pa = dw.first_pa;
	uint64_t win_start = man->target_win_start;
	uint64_t entry_phys = man->entry_phys;
	uint64_t dtb_phys = man->dtb_phys;
	fn_free_pages((unsigned long)man, 0);
	man = (void *)0;

	/* Lock GPIO0_A1 (active-LOW TSADC shutdown pin) OUTPUT HIGH before and after shutdown */
	lock_tshut_gpio0_a1_high(pmu_grf, gpio0);
	fn_device_shutdown();
	lock_tshut_gpio0_a1_high(pmu_grf, gpio0);
	printk("<6>openpen_kexec: shutdown done, GPIO0_A1 post: iomux=0x%x pull=0x%x dr=0x%x ddr=0x%x\n",
	       pmu_grf[0], pmu_grf[0x20 / 4], gpio0[0], gpio0[0x08 / 4]);

	if (fn_smp_send_stop)
		fn_smp_send_stop();

	asm volatile("msr daifset, #0xf\n\tisb" ::: "memory");

	uint64_t icc_sre = 0;
	asm volatile("mrs %0, s3_0_c12_c12_5" : "=r"(icc_sre));
	if (icc_sre & 1ULL) {
		asm volatile(
			"msr s3_0_c12_c12_7, xzr\n\t" /* ICC_IGRPEN1_EL1 only (Group 0 is Secure EL3) */
			"isb"
			::: "memory");
	}
	if (bc_page) {
		bc_page[0xfc0 / 8] = 0x1111111111111111ULL;
		asm volatile("dsb sy" ::: "memory");
	}

	asm volatile("mrs %0, sctlr_el1" : "=r"(sctlr_el1));
	if (sctlr_el1 & (1ULL << 19)) {
		sctlr_el1 &= ~(1ULL << 19);
		asm volatile("msr sctlr_el1, %0\n\tisb" : : "r"(sctlr_el1) : "memory");
	}

	/* Configure TTBR0_EL1 for 39-bit VA, 4K granule, WB-WA, Inner Shareable (preserve A1 bit) */
	tcr_el1 &= ~(uint64_t)0xffffULL;
	tcr_el1 |= 0x3519ULL;
	asm volatile(
		"msr ttbr0_el1, %1\n\t"
		"isb\n\t"
		"msr tcr_el1, %0\n\t"
		"dsb ish\n\t"
		"isb\n\t"
		:
		: "r"(tcr_el1), "r"(l1_pa)
		: "memory");

	if (cur_el == 2ULL) {
		asm volatile("tlbi vmalle1\n\ttlbi alle2\n\tdsb sy\n\tisb" ::: "memory");
	} else {
		asm volatile("tlbi vmalle1\n\tdsb sy\n\tisb" ::: "memory");
	}
	asm volatile("ic iallu\n\tdsb sy\n\tisb" ::: "memory");

	if (bc_page) {
		bc_page[0xfc0 / 8] = 0x2222222222222222ULL;
		asm volatile("dsb sy" ::: "memory");
	}

	((reloc_stub_fn)stub_pa)(first_desc_pa, win_start, target_used_end,
				 entry_phys, dtb_phys, has_hyp_stub, stub_pa);

	/* Unreachable */
	return 0;

fail:
	if (man)
		fn_free_pages((unsigned long)man, 0);
	free_all_tracked();
	return rc;
}

void cleanup_module(void)
{
	free_all_tracked();
}

/* Exact 0x380-byte struct module layout matching P5 Linux 4.19.161 */
struct p5_mod_abi {
	uint8_t pad0[0x18];
	char name[0x38];
	uint8_t pad1[0x188 - 0x50];
	int (*init)(void);
	uint8_t pad2[0x318 - 0x190];
	void (*exit)(void);
	uint8_t pad3[0x380 - 0x320];
};
_Static_assert(sizeof(struct p5_mod_abi) == 0x380, "struct module size must be 0x380");

__attribute__((section(".gnu.linkonce.this_module"), used, aligned(64)))
struct p5_mod_abi __this_module = {
	.name = "openpen_kexec",
	.init = init_module,
	.exit = cleanup_module,
};

__attribute__((section(".modinfo"), used, aligned(1)))
static const char modinfo_vermagic[] = "vermagic=4.19.161 SMP mod_unload aarch64";
__attribute__((section(".modinfo"), used, aligned(1)))
static const char modinfo_name[] = "name=openpen_kexec";
__attribute__((section(".modinfo"), used, aligned(1)))
static const char modinfo_intree[] = "intree=Y";
__attribute__((section(".modinfo"), used, aligned(1)))
static const char modinfo_depends[] = "depends=";
__attribute__((section(".modinfo"), used, aligned(1)))
static const char modinfo_license[] = "license=GPL";
__attribute__((section(".modinfo"), used, aligned(1)))
static const char modinfo_desc[] = "description=OpenPenOS ARM64 zero-flash kexec jumper for P5 4.19.161";

/* Exact 24-byte .note.Linux BUILD_SALT note observed in stock P5 4.19.161 modules */
__attribute__((section(".note.Linux"), used, aligned(4)))
static const uint8_t note_linux[24] = {
	0x06, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
	0x00, 0x01, 0x00, 0x00, 'L',  'i',  'n',  'u',
	'x',  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
};
