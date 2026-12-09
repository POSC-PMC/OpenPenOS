// SPDX-License-Identifier: GPL-2.0
/*
 * Userland kexec staging, DTB patching, hardware quiesce, and module loader
 * for Youdao Dictionary Pen P5 (Stock Linux 4.19.161 -> OpenPenOS 6.1.172).
 */

#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <drm/drm.h>
#include <drm/drm_mode.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/watchdog.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/klog.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#include <libfdt.h>
#include "openpen_kexec.h"

#define ALIGN_UP(x, a) (((x) + ((a) - 1)) & ~((a) - 1))
#define PAGE_SZ        4096UL

/* Safe mid-RAM window inside 1 GiB DRAM (0x00a00000..0x3fffffff) */
#define P5_KEXEC_WIN_START 0x10000000UL
#define P5_KEXEC_WIN_END   0x16000000UL

struct arm64_image_hdr {
	uint32_t code0;
	uint32_t code1;
	uint64_t text_offset;
	uint64_t image_size;
	uint64_t flags;
	uint64_t res2;
	uint64_t res3;
	uint64_t res4;
	uint32_t magic;
	uint32_t res5;
};

static void log_msg(const char *msg)
{
	fprintf(stderr, "[p5-kexec] %s\n", msg);
	int fd = open("/dev/pmsg0", O_WRONLY | O_CLOEXEC);
	if (fd >= 0) {
		dprintf(fd, "[p5-kexec] %s\n", msg);
		close(fd);
	}
}

static int pread_full(int fd, void *buf, size_t count, off_t offset)
{
	uint8_t *p = buf;
	size_t done = 0;

	while (done < count) {
		ssize_t n = pread(fd, p + done, count - done, offset + (off_t)done);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (n == 0)
			return -1;
		done += (size_t)n;
	}
	return 0;
}

static int write_full(const char *path, const void *buf, size_t len)
{
	int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
	if (fd < 0)
		return -1;
	const uint8_t *p = buf;
	size_t done = 0;
	while (done < len) {
		ssize_t n = write(fd, p + done, len - done);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			close(fd);
			return -1;
		}
		done += (size_t)n;
	}
	close(fd);
	return 0;
}

static int copy_file_to_stage(const char *src_path, const char *dst_path, size_t *out_sz)
{
	int sfd = open(src_path, O_RDONLY | O_CLOEXEC);
	if (sfd < 0)
		return -1;
	int dfd = open(dst_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
	if (dfd < 0) {
		close(sfd);
		return -1;
	}

	uint8_t buf[65536];
	size_t total = 0;
	for (;;) {
		ssize_t r = read(sfd, buf, sizeof(buf));
		if (r < 0) {
			if (errno == EINTR)
				continue;
			close(sfd);
			close(dfd);
			return -1;
		}
		if (r == 0)
			break;
		size_t off = 0;
		while (off < (size_t)r) {
			ssize_t w = write(dfd, buf + off, (size_t)r - off);
			if (w < 0) {
				if (errno == EINTR)
					continue;
				close(sfd);
				close(dfd);
				return -1;
			}
			off += (size_t)w;
		}
		total += (size_t)r;
	}
	close(sfd);
	close(dfd);
	*out_sz = total;
	return 0;
}

static int read_whole_file(const char *path, void **out_buf, size_t *out_raw_len)
{
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		return -1;
	off_t sz = lseek(fd, 0, SEEK_END);
	if (sz <= 0) {
		close(fd);
		return -1;
	}
	void *buf = malloc((size_t)sz);
	if (!buf) {
		close(fd);
		return -1;
	}
	if (pread_full(fd, buf, (size_t)sz, 0) < 0) {
		free(buf);
		close(fd);
		return -1;
	}
	close(fd);
	*out_buf = buf;
	*out_raw_len = (size_t)sz;
	return 0;
}

static void read_device_serial(char *out, size_t out_sz)
{
	snprintf(out, out_sz, "2D11000004118617");
	int fd = open("/proc/cmdline", O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		return;
	char buf[2048] = { 0 };
	ssize_t n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0)
		return;
	const char *key = "androidboot.serialno=";
	char *p = strstr(buf, key);
	if (!p)
		return;
	p += strlen(key);
	size_t i = 0;
	while (p[i] && p[i] != ' ' && p[i] != '\n' && p[i] != '\r' && i + 1 < out_sz) {
		out[i] = p[i];
		i++;
	}
	if (i > 0)
		out[i] = '\0';
}

static int patch_p5_dtb(const void *raw_dtb, size_t raw_len,
			uint64_t initrd_start, uint64_t initrd_end,
			const char *cmdline_extra,
			void **out_dtb, size_t *out_len)
{
	size_t cap = ALIGN_UP(raw_len + 16384, PAGE_SZ);
	void *fdt = calloc(1, cap);
	if (!fdt)
		return -1;

	if (fdt_open_into(raw_dtb, fdt, (int)cap) != 0) {
		free(fdt);
		return -1;
	}

	while (fdt_num_mem_rsv(fdt) > 0)
		fdt_del_mem_rsv(fdt, 0);

	for (;;) {
		int found = -1;
		int sub;
		fdt_for_each_subnode(sub, fdt, 0) {
			const char *nm = fdt_get_name(fdt, sub, NULL);
			if (nm && (strcmp(nm, "memory") == 0 || strncmp(nm, "memory@", 7) == 0)) {
				found = sub;
				break;
			}
		}
		if (found < 0)
			break;
		fdt_del_node(fdt, found);
	}

	int mem_off = fdt_add_subnode(fdt, 0, "memory");
	if (mem_off < 0) {
		free(fdt);
		return -1;
	}
	fdt_setprop_string(fdt, mem_off, "device_type", "memory");
	fdt32_t mem_reg[4] = {
		cpu_to_fdt32(0x00000000),
		cpu_to_fdt32(0x00a00000),
		cpu_to_fdt32(0x00000000),
		cpu_to_fdt32(0x3f600000),
	};
	fdt_setprop(fdt, mem_off, "reg", mem_reg, sizeof(mem_reg));

	int its_off = fdt_path_offset(fdt, "/interrupt-controller@fd400000/interrupt-controller@fd440000");
	if (its_off >= 0)
		fdt_setprop_string(fdt, its_off, "status", "disabled");

	/* Reserve Stock 4.19 GICv3 ITS & Redistributor LPI tables active across warm kexec */
	uint64_t rsv_bases[18];
	size_t rsv_cnt = 0;
	fdt_add_mem_rsv(fdt, 0x00a20000ULL, 0x00060000ULL);
	rsv_bases[rsv_cnt++] = 0x00a20000ULL;
	fdt_add_mem_rsv(fdt, 0x3d500000ULL, 0x00180000ULL);
	rsv_bases[rsv_cnt++] = 0x3d500000ULL;

	int klog_sz = 256 * 1024;
	char *klog_buf = calloc(1, (size_t)klog_sz + 1);
	if (klog_buf) {
		int nread = klogctl(3, klog_buf, klog_sz);
		if (nread > 0) {
			klog_buf[nread] = '\0';
			char *line = klog_buf;
			while (line && *line) {
				char *nl = strchr(line, '\n');
				if (nl)
					*nl = '\0';
				if (strstr(line, "LPI ") || strstr(line, "ITS@")) {
					const char *at = strrchr(line, '@');
					if (at && at[1]) {
						uint64_t raw_pa = strtoull(at + 1, NULL, 16);
						uint64_t pa = raw_pa & ~0xffffULL;
						if (pa >= 0x00a00000ULL && pa < 0x40000000ULL &&
						    (pa + 0x20000ULL <= P5_KEXEC_WIN_START ||
						     pa >= P5_KEXEC_WIN_END)) {
							int dup = 0;
							if ((pa >= 0x00a20000ULL && pa + 0x20000ULL <= 0x00a80000ULL) ||
							    (pa >= 0x3d500000ULL && pa + 0x20000ULL <= 0x3d680000ULL))
								dup = 1;
							for (size_t i = 0; i < rsv_cnt && !dup; i++) {
								if (rsv_bases[i] == pa)
									dup = 1;
							}
							if (!dup && rsv_cnt < 18) {
								fdt_add_mem_rsv(fdt, pa, 0x20000ULL);
								rsv_bases[rsv_cnt++] = pa;
							}
						}
					}
				}
				line = nl ? (nl + 1) : NULL;
			}
		}
		free(klog_buf);
	}

	int chosen_off = fdt_path_offset(fdt, "/chosen");
	if (chosen_off < 0)
		chosen_off = fdt_add_subnode(fdt, 0, "chosen");
	if (chosen_off < 0) {
		free(fdt);
		return -1;
	}

	if (initrd_end > initrd_start) {
		fdt_setprop_u64(fdt, chosen_off, "linux,initrd-start", initrd_start);
		fdt_setprop_u64(fdt, chosen_off, "linux,initrd-end", initrd_end);
		fdt_add_mem_rsv(fdt, initrd_start, ALIGN_UP(initrd_end - initrd_start, PAGE_SZ));
	} else {
		fdt_delprop(fdt, chosen_off, "linux,initrd-start");
		fdt_delprop(fdt, chosen_off, "linux,initrd-end");
	}
	fdt_setprop(fdt, chosen_off, "linux,booted-from-kexec", NULL, 0);

	char serial[64];
	read_device_serial(serial, sizeof(serial));

	char cmdline[1024];
	snprintf(cmdline, sizeof(cmdline),
		 "earlycon=uart8250,mmio32,0xfe660000 console=ttyFIQ0 "
		 "usbcore.autosuspend=-1 printk.devkmsg=on "
		 "androidboot.slot_suffix=_b androidboot.serialno=%s rw rootwait%s%s",
		 serial,
		 (cmdline_extra && cmdline_extra[0]) ? " " : "",
		 (cmdline_extra && cmdline_extra[0]) ? cmdline_extra : "");
	if (fdt_setprop_string(fdt, chosen_off, "bootargs", cmdline) != 0) {
		free(fdt);
		return -1;
	}

	fdt_pack(fdt);
	*out_dtb = fdt;
	*out_len = (size_t)fdt_totalsize(fdt);
	return 0;
}

static void write_sysfs_str(const char *path, const char *val)
{
	int fd = open(path, O_WRONLY | O_CLOEXEC);
	if (fd >= 0) {
		ssize_t unused = write(fd, val, strlen(val));
		(void)unused;
		close(fd);
	}
}

static void stop_stock_processes(void)
{
	static const char *const targets[] = {
		"guardian_run",
		"runDictPen",
		"runCapFrame",
		"CaptureFrame",
		"miniapp",
		"weston",
		"weston-keyboard",
		"weston-desktop-shell",
		"of-agent",
		"pm-guard",
		"ResourceManager",
		"SoundPlayer",
		"SoundRecord",
		"sysconfig-manager",
		"ota_mgr",
		"input-event-daemon",
		"input_subsytem_monitor",
		"ueventmon",
		"wpa_supplicant",
		"wifi-manager",
		"bt-manager",
		"bluetoothd",
		"hciattach",
		"bluealsa",
		"mtp-server",
		"adbd",
		"yd_4gd",
		"yd_phoned",
		"yd_qqd",
		"agyd",
		"teamgramd",
		"telegramd",
		"dhcpcd",
		"syslogd",
		"klogd",
	};

	pid_t self = getpid();
	for (int pass = 0; pass < 2; pass++) {
		DIR *d = opendir("/proc");
		if (!d)
			return;
		struct dirent *de;
		while ((de = readdir(d)) != NULL) {
			if (!isdigit((unsigned char)de->d_name[0]))
				continue;
			pid_t pid = (pid_t)atoi(de->d_name);
			if (pid <= 1 || pid == self)
				continue;

			char cmd_path[64];
			snprintf(cmd_path, sizeof(cmd_path), "/proc/%d/cmdline", pid);
			int fd = open(cmd_path, O_RDONLY | O_CLOEXEC);
			if (fd < 0)
				continue;
			char cmd[512] = { 0 };
			ssize_t n = read(fd, cmd, sizeof(cmd) - 1);
			close(fd);
			if (n <= 0)
				continue;
			for (ssize_t i = 0; i < n - 1; i++) {
				if (cmd[i] == '\0')
					cmd[i] = ' ';
			}

			for (size_t t = 0; t < sizeof(targets) / sizeof(targets[0]); t++) {
				if (strstr(cmd, targets[t])) {
					kill(pid, SIGKILL);
					break;
				}
			}
		}
		closedir(d);
		usleep(150000);
	}
}

static void unbind_all_usb_gadgets(void)
{
	DIR *d = opendir("/sys/kernel/config/usb_gadget");
	if (!d)
		return;
	struct dirent *de;
	while ((de = readdir(d)) != NULL) {
		if (de->d_name[0] == '.')
			continue;
		char udc_path[512];
		snprintf(udc_path, sizeof(udc_path),
			 "/sys/kernel/config/usb_gadget/%s/UDC", de->d_name);
		write_sysfs_str(udc_path, "\n");
	}
	closedir(d);
}

static void quiesce_drm_vop2(void)
{
	for (int card = 0; card < 4; card++) {
		char path[32];
		snprintf(path, sizeof(path), "/dev/dri/card%d", card);
		int fd = open(path, O_RDWR | O_CLOEXEC);
		if (fd < 0)
			continue;

		ioctl(fd, DRM_IOCTL_SET_MASTER, 0);

		struct drm_mode_card_res res = { 0 };
		if (ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) == 0 && res.count_crtcs > 0) {
			uint32_t *crtcs = calloc(res.count_crtcs, sizeof(uint32_t));
			if (crtcs) {
				res.crtc_id_ptr = (uintptr_t)crtcs;
				res.count_fbs = 0;
				res.count_connectors = 0;
				res.count_encoders = 0;
				if (ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) == 0) {
					for (uint32_t i = 0; i < res.count_crtcs; i++) {
						struct drm_mode_crtc crtc = { .crtc_id = crtcs[i] };
						ioctl(fd, DRM_IOCTL_MODE_SETCRTC, &crtc);
					}
				}
				free(crtcs);
			}
		}

		ioctl(fd, DRM_IOCTL_DROP_MASTER, 0);
		close(fd);
	}
}

static void arm_hardware_watchdog(int timeout_sec)
{
	static const char *const devs[] = { "/dev/watchdog0", "/dev/watchdog" };
	for (size_t i = 0; i < sizeof(devs) / sizeof(devs[0]); i++) {
		int fd = open(devs[i], O_RDWR | O_CLOEXEC);
		if (fd >= 0) {
			ioctl(fd, WDIOC_SETTIMEOUT, &timeout_sec);
			ioctl(fd, WDIOC_KEEPALIVE, 0);
			/* Close without 'V' so hardware WDT stays armed for automatic recovery */
			close(fd);
			return;
		}
	}
}

static void cleanup_stage_dir(void)
{
	unlink(OPK_MANIFEST_PATH);
	unlink(OPK_STAGE_DIR "/Image");
	unlink(OPK_STAGE_DIR "/initramfs.cpio.gz");
	unlink(OPK_STAGE_DIR "/dtb");
	unlink(OPK_STAGE_DIR "/openpen_kexec.ko");
	rmdir(OPK_STAGE_DIR);
}

static int resolve_kallsyms_and_patch_ko(void *ko_buf, size_t ko_sz)
{
	FILE *fp = fopen("/proc/kallsyms", "r");
	if (!fp) {
		log_msg("ERROR: Cannot open /proc/kallsyms");
		return -1;
	}

	struct opk_syms syms;
	memset(&syms, 0, sizeof(syms));
	syms.magic = OPK_SYMS_MAGIC;

	char line[512];
	while (fgets(line, sizeof(line), fp)) {
		uint64_t addr = 0;
		char type = 0;
		char name[256] = { 0 };
		if (sscanf(line, "%lx %c %255s", &addr, &type, name) != 3)
			continue;
		if (!addr)
			continue;
		if (strcmp(name, "printk") == 0)
			syms.sym_printk = addr;
		else if (strcmp(name, "_stext") == 0)
			syms.sym_stext = addr;
		else if (strcmp(name, "__get_free_pages") == 0)
			syms.sym_get_free_pages = addr;
		else if (strcmp(name, "free_pages") == 0)
			syms.sym_free_pages = addr;
		else if (strcmp(name, "filp_open") == 0)
			syms.sym_filp_open = addr;
		else if (strcmp(name, "filp_close") == 0)
			syms.sym_filp_close = addr;
		else if (strcmp(name, "kernel_read") == 0)
			syms.sym_kernel_read = addr;
		else if (strcmp(name, "__flush_dcache_area") == 0)
			syms.sym_flush_dcache_area = addr;
		else if (strcmp(name, "device_shutdown") == 0)
			syms.sym_device_shutdown = addr;
		else if (strcmp(name, "syscore_shutdown") == 0)
			syms.sym_syscore_shutdown = addr;
		else if (strcmp(name, "smp_send_stop") == 0)
			syms.sym_smp_send_stop = addr;
		else if (strcmp(name, "__ioremap") == 0)
			syms.sym_ioremap = addr;
		else if (strcmp(name, "__iounmap") == 0)
			syms.sym_iounmap = addr;
	}
	fclose(fp);

	if (!syms.sym_printk || !syms.sym_get_free_pages || !syms.sym_free_pages ||
	    !syms.sym_filp_open || !syms.sym_filp_close || !syms.sym_kernel_read ||
	    !syms.sym_flush_dcache_area || !syms.sym_device_shutdown ||
	    !syms.sym_ioremap || !syms.sym_iounmap) {
		log_msg("ERROR: Missing required symbols in /proc/kallsyms");
		return -1;
	}

	uint8_t *p = ko_buf;
	for (size_t off = 0; off + sizeof(syms) <= ko_sz; off += 8) {
		uint64_t val;
		memcpy(&val, p + off, sizeof(val));
		if (val == OPK_SYMS_MAGIC) {
			memcpy(p + off, &syms, sizeof(syms));
			return 0;
		}
	}

	log_msg("ERROR: OPK_SYMS_MAGIC slot not found in openpen_kexec.ko");
	return -1;
}

static void usage(const char *argv0)
{
	fprintf(stderr,
		"Usage: %s [--boot-dir <dir>] [--ko <path>] [--cmdline-extra <str>] [--dry-run]\n",
		argv0);
}

int main(int argc, char **argv)
{
	const char *boot_dir = "/userdisk/.openpenos_boot";
	const char *ko_override = NULL;
	const char *cmdline_extra = "";
	int dry_run = 0;

	for (int i = 1; i < argc; i++) {
		if (strcmp(argv[i], "--boot-dir") == 0 && i + 1 < argc) {
			boot_dir = argv[++i];
		} else if (strcmp(argv[i], "--ko") == 0 && i + 1 < argc) {
			ko_override = argv[++i];
		} else if (strcmp(argv[i], "--cmdline-extra") == 0 && i + 1 < argc) {
			cmdline_extra = argv[++i];
		} else if (strcmp(argv[i], "--dry-run") == 0) {
			dry_run = 1;
		} else {
			usage(argv[0]);
			return 1;
		}
	}

	if (!dry_run) {
		signal(SIGHUP, SIG_IGN);
		signal(SIGPIPE, SIG_IGN);
		setsid();
	}

	char img_src[512], dtb_src[512], initrd_src[512], ko_src[512];
	snprintf(img_src, sizeof(img_src), "%s/Image", boot_dir);
	snprintf(dtb_src, sizeof(dtb_src), "%s/rk3566-youdao-p5.dtb", boot_dir);
	snprintf(initrd_src, sizeof(initrd_src), "%s/initramfs.cpio.gz", boot_dir);
	if (ko_override)
		snprintf(ko_src, sizeof(ko_src), "%s", ko_override);
	else
		snprintf(ko_src, sizeof(ko_src), "%s/openpen_kexec.ko", boot_dir);

	if (access(img_src, R_OK) != 0 || access(dtb_src, R_OK) != 0 || access(ko_src, R_OK) != 0) {
		log_msg("ERROR: Missing Image, rk3566-youdao-p5.dtb, or openpen_kexec.ko");
		return 1;
	}

	mkdir(OPK_STAGE_DIR, 0700);

	size_t img_sz = 0, initrd_sz = 0, ko_sz = 0;
	if (copy_file_to_stage(img_src, OPK_STAGE_DIR "/Image", &img_sz) < 0) {
		log_msg("ERROR: Failed copying Image to tmpfs stage");
		cleanup_stage_dir();
		return 1;
	}

	int fd_img = open(OPK_STAGE_DIR "/Image", O_RDONLY | O_CLOEXEC);
	struct arm64_image_hdr ih;
	if (fd_img < 0 || pread_full(fd_img, &ih, sizeof(ih), 0) < 0 || ih.magic != 0x644d5241U) {
		if (fd_img >= 0)
			close(fd_img);
		log_msg("ERROR: Invalid ARM64 Image header");
		cleanup_stage_dir();
		return 1;
	}
	close(fd_img);

	int has_initrd = 0;
	if (access(initrd_src, R_OK) == 0) {
		if (copy_file_to_stage(initrd_src, OPK_STAGE_DIR "/initramfs.cpio.gz", &initrd_sz) < 0) {
			log_msg("ERROR: Failed copying initramfs to tmpfs stage");
			cleanup_stage_dir();
			return 1;
		}
		has_initrd = (initrd_sz > 0);
	}

	uint64_t text_offset = ih.image_size ? ih.text_offset : 0x80000UL;
	uint64_t image_size = ih.image_size ? ih.image_size : ALIGN_UP(img_sz + 0x400000UL, 0x200000UL);
	uint64_t kern_phys = P5_KEXEC_WIN_START + text_offset;
	uint64_t kern_memsz = ALIGN_UP(image_size, PAGE_SZ);
	if (ALIGN_UP(img_sz, PAGE_SZ) > kern_memsz)
		kern_memsz = ALIGN_UP(img_sz, PAGE_SZ);

	uint64_t next_phys = ALIGN_UP(kern_phys + kern_memsz, 0x200000UL);
	uint64_t initrd_phys = 0;
	if (has_initrd) {
		initrd_phys = next_phys;
		next_phys = ALIGN_UP(initrd_phys + ALIGN_UP(initrd_sz, PAGE_SZ), 0x200000UL);
	}
	uint64_t dtb_phys = ALIGN_UP(next_phys, 0x200000UL);

	void *raw_dtb = NULL, *patched_dtb = NULL;
	size_t raw_dtb_sz = 0, patched_dtb_sz = 0;
	if (read_whole_file(dtb_src, &raw_dtb, &raw_dtb_sz) < 0 ||
	    patch_p5_dtb(raw_dtb, raw_dtb_sz,
			 has_initrd ? initrd_phys : 0,
			 has_initrd ? (initrd_phys + initrd_sz) : 0,
			 cmdline_extra, &patched_dtb, &patched_dtb_sz) < 0) {
		free(raw_dtb);
		log_msg("ERROR: Failed patching P5 DTB");
		cleanup_stage_dir();
		return 1;
	}
	free(raw_dtb);

	if (write_full(OPK_STAGE_DIR "/dtb", patched_dtb, patched_dtb_sz) < 0) {
		free(patched_dtb);
		log_msg("ERROR: Failed writing patched DTB to tmpfs stage");
		cleanup_stage_dir();
		return 1;
	}
	free(patched_dtb);

	uint64_t dtb_memsz = ALIGN_UP(patched_dtb_sz, PAGE_SZ);
	if (dtb_phys + dtb_memsz > P5_KEXEC_WIN_END) {
		log_msg("ERROR: Segments exceed P5 kexec target window");
		cleanup_stage_dir();
		return 1;
	}

	struct opk_manifest man;
	memset(&man, 0, sizeof(man));
	man.magic = OPK_MAGIC;
	man.version = OPK_VERSION;
	man.dry_run = dry_run ? 1U : 0U;
	man.target_win_start = P5_KEXEC_WIN_START;
	man.target_win_end = P5_KEXEC_WIN_END;
	man.entry_phys = kern_phys;
	man.dtb_phys = dtb_phys;

	uint32_t n = 0;
	snprintf(man.segs[n].path, sizeof(man.segs[n].path), "%s/Image", OPK_STAGE_DIR);
	man.segs[n].filesz = img_sz;
	man.segs[n].dst_phys = kern_phys;
	man.segs[n].memsz = kern_memsz;
	n++;

	if (has_initrd) {
		snprintf(man.segs[n].path, sizeof(man.segs[n].path), "%s/initramfs.cpio.gz", OPK_STAGE_DIR);
		man.segs[n].filesz = initrd_sz;
		man.segs[n].dst_phys = initrd_phys;
		man.segs[n].memsz = ALIGN_UP(initrd_sz, PAGE_SZ);
		n++;
	}

	snprintf(man.segs[n].path, sizeof(man.segs[n].path), "%s/dtb", OPK_STAGE_DIR);
	man.segs[n].filesz = patched_dtb_sz;
	man.segs[n].dst_phys = dtb_phys;
	man.segs[n].memsz = dtb_memsz;
	n++;
	man.nr_segs = n;

	if (write_full(OPK_MANIFEST_PATH, &man, sizeof(man)) < 0) {
		log_msg("ERROR: Failed writing manifest.bin");
		cleanup_stage_dir();
		return 1;
	}

	void *ko_buf = NULL;
	if (read_whole_file(ko_src, &ko_buf, &ko_sz) < 0) {
		log_msg("ERROR: Failed reading openpen_kexec.ko");
		cleanup_stage_dir();
		return 1;
	}
	if (resolve_kallsyms_and_patch_ko(ko_buf, ko_sz) < 0) {
		free(ko_buf);
		cleanup_stage_dir();
		return 1;
	}

	char msg[512];
	snprintf(msg, sizeof(msg),
		 "Staged P5 boot (dry_run=%d): kern=0x%lx(%zuB) initrd=0x%lx(%zuB) dtb=0x%lx(%zuB)",
		 dry_run, (unsigned long)kern_phys, img_sz,
		 (unsigned long)initrd_phys, initrd_sz,
		 (unsigned long)dtb_phys, patched_dtb_sz);
	log_msg(msg);

	if (dry_run) {
		long rc = syscall(SYS_init_module, ko_buf, ko_sz, "");
		free(ko_buf);
		if (rc != 0) {
			snprintf(msg, sizeof(msg), "ERROR: init_module failed: errno=%d (%s)",
				 errno, strerror(errno));
			log_msg(msg);
			cleanup_stage_dir();
			return 1;
		}
		syscall(SYS_delete_module, "openpen_kexec", O_NONBLOCK);
		cleanup_stage_dir();
		log_msg("Dry-run succeeded and module unloaded cleanly.");
		return 0;
	}

	log_msg("Quiescing stock services, DRM VOP2, USB, eMMC, WDT, and secondary CPUs...");
	stop_stock_processes();
	syscall(SYS_delete_module, "yd_ec20", O_NONBLOCK);
	syscall(SYS_delete_module, "bes2600", O_NONBLOCK);
	quiesce_drm_vop2();
	unbind_all_usb_gadgets();

	sync();
	mount(NULL, "/userdisk", NULL, MS_REMOUNT | MS_RDONLY, NULL);
	mount(NULL, "/userdata", NULL, MS_REMOUNT | MS_RDONLY, NULL);
	sync();

	write_sysfs_str("/proc/sys/kernel/panic", "5\n");
	arm_hardware_watchdog(25);

	write_sysfs_str("/sys/devices/system/cpu/cpu3/online", "0");
	write_sysfs_str("/sys/devices/system/cpu/cpu2/online", "0");
	write_sysfs_str("/sys/devices/system/cpu/cpu1/online", "0");
	usleep(50000);

	log_msg("Invoking openpen_kexec.ko for Linux 6.1 transition...");
	long rc = syscall(SYS_init_module, ko_buf, ko_sz, "");
	free(ko_buf);
	snprintf(msg, sizeof(msg), "ERROR: live init_module returned %ld (errno=%d: %s)",
		 rc, errno, strerror(errno));
	log_msg(msg);
	cleanup_stage_dir();
	return 1;
}
