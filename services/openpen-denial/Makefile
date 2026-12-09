# SPDX-License-Identifier: MIT
CROSS_COMPILE ?= aarch64-linux-gnu-
CC      := $(CROSS_COMPILE)gcc
STRIP   := $(CROSS_COMPILE)strip
TOPDIR  := $(abspath ../..)
SYSROOT ?= $(TOPDIR)/build/bookworm-sysroot
MULTIARCH := aarch64-linux-gnu
GCC_INC := $(shell $(CC) -print-file-name=include)

CFLAGS  := -O2 -Wall -Wextra
LDFLAGS :=

ifneq ($(wildcard $(SYSROOT)/usr/include/stdio.h),)
CFLAGS  += -nostdinc -isystem $(GCC_INC) \
           -isystem $(SYSROOT)/usr/include/$(MULTIARCH) \
           -isystem $(SYSROOT)/usr/include
LDFLAGS += -B$(SYSROOT)/usr/lib/$(MULTIARCH) \
           -L$(SYSROOT)/usr/lib/$(MULTIARCH) \
           -L$(SYSROOT)/lib/$(MULTIARCH) \
           -Wl,-rpath-link,$(SYSROOT)/usr/lib/$(MULTIARCH):$(SYSROOT)/lib/$(MULTIARCH)
endif

OUT_DIR ?= $(TOPDIR)/build/openpen-denial-aarch64
BIN     := $(OUT_DIR)/openpenos-denial-session

.PHONY: all clean

all: $(BIN)

$(BIN): openpenos-denial-session.c
	@mkdir -p $(OUT_DIR)
	$(CC) $(CFLAGS) -o $@ $< $(LDFLAGS)
	$(STRIP) $@

clean:
	rm -rf $(OUT_DIR)
