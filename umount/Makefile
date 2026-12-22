# umount-bench: static benchmark binaries for the VM initramfs (or bare metal)
CC      ?= gcc
CFLAGS  ?= -O2 -Wall -Wextra -g
LDFLAGS ?= -static
BUILD   ?= build
PROGS    = tdbench scalebench pinbench notifybench
STRESS   =
BINS     = $(addprefix $(BUILD)/,$(PROGS) $(STRESS))

# extra mkinitrd.py arguments, e.g. INITRD_ARGS="--perf --selftests /path/to/tests"
INITRD_ARGS ?=

all: $(BINS)

$(BUILD)/%: bench/%.c bench/common.h | $(BUILD)
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<

$(BUILD)/%: stress/%.c bench/common.h | $(BUILD)
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<

$(BUILD)/notifybench: LDFLAGS += -pthread

$(BUILD):
	mkdir -p $@

# the initramfs every suite boots from
initrd: $(BUILD)/initrd.cpio

$(BUILD)/initrd.cpio: $(BINS) vm/init vm/lib.sh bin/mkinitrd.py
	python3 bin/mkinitrd.py -o $@ --bench-dir $(BUILD) $(INITRD_ARGS)

# warnings are errors, the python compiles, the shell parses
check: CFLAGS += -Werror
check: all
	python3 -m py_compile bin/*.py
	bash -n bin/*.sh
	busybox sh -n vm/init vm/lib.sh 2>/dev/null || sh -n vm/init vm/lib.sh
	@command -v shellcheck >/dev/null && shellcheck -s bash bin/*.sh && shellcheck -s sh vm/init vm/lib.sh || echo "shellcheck not installed, skipped"

clean:
	rm -rf $(BUILD)

.PHONY: all initrd check clean
