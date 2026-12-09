CROSS_COMPILE ?= aarch64-linux-gnu-
CC := $(CROSS_COMPILE)gcc
LD := $(CROSS_COMPILE)ld

CFLAGS := -O2 -Wall -Wextra \
	-fno-pic -fno-pie -mcmodel=small \
	-mno-outline-atomics -fno-stack-protector \
	-fno-asynchronous-unwind-tables -fno-unwind-tables \
	-fno-common -ffreestanding -mgeneral-regs-only

ASFLAGS := -fno-pic -fno-pie

all: openpen_kexec.ko

openpen_kexec.o: openpen_kexec.c openpen_kexec.h
	$(CC) $(CFLAGS) -c $< -o $@

relocate_stub.o: relocate_stub.S
	$(CC) $(ASFLAGS) -c $< -o $@

openpen_kexec.ko: openpen_kexec.o relocate_stub.o module.lds
	$(LD) -r -T module.lds openpen_kexec.o relocate_stub.o -o $@

clean:
	rm -f openpen_kexec.o relocate_stub.o openpen_kexec.ko

.PHONY: all clean
