/* SPDX-License-Identifier: GPL-2.0 */
#ifndef OPENPEN_KEXEC_H
#define OPENPEN_KEXEC_H

#ifdef __KERNEL_MOD__
typedef unsigned char uint8_t;
typedef unsigned short uint16_t;
typedef unsigned int uint32_t;
typedef unsigned long uint64_t;
typedef unsigned long uintptr_t;
typedef long ssize_t;
typedef long long loff_t;
typedef unsigned long size_t;
#else
#include <stdint.h>
#endif

#define OPK_MAGIC        0x4f504b5850354d31ULL /* "OPKXP5M1" */
#define OPK_SYMS_MAGIC   0x4f504b53594d5332ULL /* "OPKSYMS2" */
#define OPK_VERSION      2U
#define OPK_MAX_SEGS     4U
#define OPK_STAGE_DIR    "/tmp/.openpen_stage"
#define OPK_MANIFEST_PATH "/tmp/.openpen_stage/manifest.bin"

struct opk_syms {
	uint64_t magic;
	uint64_t sym_printk;
	uint64_t sym_stext;
	uint64_t sym_get_free_pages;
	uint64_t sym_free_pages;
	uint64_t sym_filp_open;
	uint64_t sym_filp_close;
	uint64_t sym_kernel_read;
	uint64_t sym_flush_dcache_area;
	uint64_t sym_device_shutdown;
	uint64_t sym_syscore_shutdown;
	uint64_t sym_smp_send_stop;
	uint64_t sym_ioremap;
	uint64_t sym_iounmap;
};

struct opk_seg_desc {
	char path[128];
	uint64_t filesz;
	uint64_t dst_phys;
	uint64_t memsz;
};

struct opk_manifest {
	uint64_t magic;
	uint32_t version;
	uint32_t dry_run;
	uint64_t target_win_start;
	uint64_t target_win_end;
	uint64_t entry_phys;
	uint64_t dtb_phys;
	uint32_t nr_segs;
	uint32_t reserved;
	struct opk_seg_desc segs[OPK_MAX_SEGS];
};

/*
 * Chained 4 KiB copy/zero descriptor entries (256 entries per page):
 *   dst_phys == 0 -> end of descriptor chain
 *   dst_phys == 1 -> next descriptor page at src_phys
 *   otherwise     -> if src_phys != 0 copy 4 KiB src_phys -> dst_phys;
 *                    if src_phys == 0 zero 4 KiB at dst_phys
 */
struct opk_copy_desc {
	uint64_t dst_phys;
	uint64_t src_phys;
};

#define OPK_DESC_END   0ULL
#define OPK_DESC_CHAIN 1ULL

#endif /* OPENPEN_KEXEC_H */
