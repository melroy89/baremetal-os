NASM    ?= nasm
LD      ?= ld
OBJCOPY ?= objcopy
QEMU    ?= qemu-system-x86_64
QEMU_ACCEL ?= auto
HOSTCC  ?= cc
CARGO   ?= cargo

BUILD   := build
KERNEL  := $(BUILD)/baremetal-os.elf
CONFIG_RESOLVER := tools/config.awk
quote = '$(subst ','"'"',$(1))'
CONFIG_FILE := $(if $(filter undefined,$(origin CONFIG)),$(wildcard .config),$(CONFIG))
MENU_CONFIG_MODE := $(if $(CONFIG_FILE),required,$(if $(filter undefined,$(origin CONFIG)),optional,defaults))

ifneq ($(strip $(filter-out clean menuconfig,$(or $(MAKECMDGOALS),all))),)
resolved_config := $(shell LC_ALL=C CONFIG_SOURCE=$(call quote,$(CONFIG_FILE)) awk -f $(CONFIG_RESOLVER) < $(call quote,$(or $(CONFIG_FILE),/dev/null)))
ifneq ($(.SHELLSTATUS),0)
$(error Could not load build configuration $(CONFIG_FILE))
endif
endif

requested_default_goals := $(filter test test-% bench-ext2 bench-network bench-workspace,$(MAKECMDGOALS))
ifneq ($(requested_default_goals),)
default_config := $(shell LC_ALL=C awk -f $(CONFIG_RESOLVER) < /dev/null)
ifneq ($(resolved_config),$(default_config))
isolated_goals := $(requested_default_goals)
endif
endif

ifneq ($(isolated_goals),)
# Tests and benchmarks expect the standard feature set.
# Build their artifacts separately from the configured kernel.
configured_goals := $(filter-out $(isolated_goals),$(MAKECMDGOALS))
.PHONY: $(isolated_goals) $(configured_goals) _build-default _build-configured
$(isolated_goals): _build-default
_build-default: $(if $(configured_goals),_build-configured)
	+$(MAKE) BUILD="$(BUILD)/default-tests" CONFIG= $(isolated_goals)
ifneq ($(configured_goals),)
$(configured_goals): _build-configured
_build-configured:
	+$(MAKE) $(configured_goals)
endif
else
setting = $(patsubst $(1)=%,%,$(filter $(1)=%,$(resolved_config)))
KERNEL_CONFIG := $(BUILD)/kernel_config.inc
KERNEL_OPTIONS := $(foreach key,DHCP_BOOT VIRTIO_NET E1000 RTL8168H I219 RTL8139 USB_ECM USB_HUB AZERTY ATA VIRTIO_BLK NVME AHCI SERIAL_ONLY USB_KEYBOARD FRAMEBUFFER_CONSOLE CPU_FREQUENCY CPU_BOOST TINY_C,CONFIG_$(key)=$(if $(filter y,$(call setting,$(key))),1,0))
IMAGE_CONFIG := $(BUILD)/image_config
ISO_STARTUP := $(if $(filter y,$(call setting,BUNDLE_STARTUP_SH)),boot/startup.sh)
ISO_APPS := $(if $(filter y,$(call setting,APP_HELLO)),hello) \
            $(if $(filter y,$(call setting,APP_HEXDUMP)),hexdump) \
            $(if $(filter y,$(call setting,APP_MANDELBROT)),mandelbrot) $(if $(filter y,$(call setting,APP_EDIT)),edit)
OBJECTS := $(addprefix $(BUILD)/,\
           $(if $(filter y,$(call setting,USB_KEYBOARD) $(call setting,USB_ECM)),xhci.o xhci_classes.o) \
           $(if $(filter y,$(call setting,USB_KEYBOARD)),xhci_hid.o) \
           $(if $(filter y,$(call setting,USB_ECM)),usb_ecm.o) \
           $(if $(filter y,$(call setting,RTL8139)),rtl8139.o) \
           acpi.o block.o boot.o cpu.o cpupm.o crc32.o disk.o drivers.o echo.o ext2.o fat32.o gpt.o ip.o jobs.o kernel.o net.o msr.o pages.o pci.o pci_cache.o ramfs.o rtc.o runtime.o scheduler.o smp.o user.o vfs.o \
           $(if $(filter y,$(call setting,ATA)),ata.o) \
           $(if $(filter y,$(call setting,NVME) $(call setting,AHCI)),native_disk.o) \
           $(if $(filter y,$(call setting,NVME)),nvme.o) \
           $(if $(filter y,$(call setting,AHCI)),ahci.o) \
           $(if $(filter y,$(call setting,VIRTIO_BLK)),virtio_blk.o) \
           $(if $(filter y,$(call setting,VIRTIO_NET)),virtio_net.o) \
           $(if $(filter y,$(call setting,VIRTIO_BLK) $(call setting,VIRTIO_NET)),virtio_pci.o))
BUILD_ID_INPUTS := Makefile $(sort $(wildcard apps/stream.asm apps/grep.asm apps/wc.asm apps/tinyc.asm apps/tinyc/*.inc src/*.asm src/*.inc src/*.ld))
SMP_FIXTURES := $(addprefix $(BUILD)/smp-fixture-,missing_map.elf one_page.elf delayed_ap.elf lost_ping.elf crc32_work.elf)
FAT_FIXTURES := $(addprefix $(BUILD)/fat32-,interrupt.elf mkdir-linked.elf fault.elf overlap.elf stamp.elf)
EXT2_FAULTS := $(addprefix $(BUILD)/ext2-fixture-,ALLOC.elf PUBLISH.elf READ.elf FINAL.elf BEFORE.elf AFTER.elf CUT4.elf CUT5.elf CUT6.elf)
RAM     ?= 64M
SMP     ?= 1
INITRAMFS ?=

.PHONY: all os os-check os-run os-iso menuconfig size-report force-config test-edit edit hello hexdump mandelbrot wc grep clean test-mandelbrot test-scheduler test-jobs test-reboot test-framebuffer \
	test-job-yield-timing test-pipe test-redirect test-virtio-blk test-virtio-blk-irq \
	test test-boot test-pages test-smp test-ramfs test-ata test-gpt test-fat32 test-storage \
	test-network test-network-e1000 test-network-virtio test-network-dhcp-e1000 \
	test-network-dhcp-virtio test-ext2 test-ext2-extended \
	test-network-irq test-console-and-storage test-source test-acpi-power test-user test-hexdump test-tftp test-tftp-e1000 test-tftp-virtio test-tftp-disk-faults

all: os $(if $(filter y,$(call setting,BUILD_ISO)),os-iso)

os: $(KERNEL)

menuconfig:
	$(CARGO) run --quiet --locked --manifest-path tools/menuconfig/Cargo.toml --target-dir "$(BUILD)/menuconfig" -- $(call quote,$(or $(CONFIG_FILE),.config)) $(MENU_CONFIG_MODE)

size-report: $(KERNEL)
	+@$(MAKE) --no-print-directory -s BUILD="$(BUILD)/default-size" CONFIG= os
	@current=$$(wc -c < "$(KERNEL)"); \
	base=$$(wc -c < "$(BUILD)/default-size/baremetal-os.elf"); \
	printf 'ELF: %s bytes (%+d bytes vs default)\n' "$$current" "$$((current - base))"; \
	if test -f "$(BUILD)/baremetal-os.iso"; then \
		printf 'ISO on disk: %s bytes\n' "$$(wc -c < "$(BUILD)/baremetal-os.iso")"; \
	fi

$(BUILD):
	mkdir -p $@

force-config:

# A changed effective configuration invalidates the stamp, even if it came
# from another file. An unchanged stamp remains up to date for make -q.
ifneq ($(strip $(file <$(KERNEL_CONFIG))),$(foreach option,$(KERNEL_OPTIONS),%define $(subst =, ,$(option))))
$(KERNEL_CONFIG): force-config
endif

$(KERNEL_CONFIG): | $(BUILD)
	@{ $(foreach option,$(KERNEL_OPTIONS),printf '%%define %s\n' '$(subst =, ,$(option))';) } > "$@.tmp"
	@mv "$@.tmp" "$@"

# Make follows symlinks for timestamps. Track the bytes to be archived even
# when a replacement target is older than the ISO. Never read a FIFO here.
ifneq ($(ISO_STARTUP),)
STARTUP_HASH := $(firstword $(shell test -f "$(ISO_STARTUP)" && sha256sum < "$(ISO_STARTUP)"))
ifeq ($(STARTUP_HASH),)
.PHONY: invalid-startup-script
$(BUILD)/baremetal-os.iso: invalid-startup-script
invalid-startup-script:
	@echo "The ISO startup script must be a readable regular file at boot/startup.sh." >&2; exit 1
else
$(BUILD)/baremetal-os.iso: $(ISO_STARTUP)
endif
endif
IMAGE_CONTENTS := $(strip $(ISO_APPS) $(ISO_STARTUP) $(STARTUP_HASH))
ifneq ($(strip $(file <$(IMAGE_CONFIG))),$(IMAGE_CONTENTS))
$(IMAGE_CONFIG): force-config
endif

$(IMAGE_CONFIG): | $(BUILD)
	@printf '%s\n' '$(IMAGE_CONTENTS)' > "$@.tmp"
	@mv "$@.tmp" "$@"

$(BUILD)/%.o: src/%.asm src/os_constants.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -I$(BUILD)/ $< -o $@

$(BUILD)/stream-%: apps/stream.asm src/user_abi.inc src/crc32_algorithm.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ -DSTREAM_$* $< -o $@

$(BUILD)/xhci.o $(BUILD)/xhci_hid.o $(BUILD)/usb_ecm.o: src/xhci.inc
$(BUILD)/xhci.o $(BUILD)/xhci_classes.o: $(KERNEL_CONFIG)
$(BUILD)/xhci.o: src/xhci_hub.inc
$(BUILD)/kernel.o: $(BUILD)/stream-echo $(BUILD)/stream-cat $(BUILD)/stream-crc32 src/shell_workspace.inc $(BUILD)/build_id.inc $(BUILD)/wc $(BUILD)/grep src/completion.inc src/completion_operand.inc src/source.inc src/user_abi.inc
$(BUILD)/cpupm.o $(BUILD)/block.o $(BUILD)/boot.o $(BUILD)/drivers.o $(BUILD)/kernel.o $(BUILD)/net.o: $(KERNEL_CONFIG)
$(BUILD)/boot.o $(BUILD)/scheduler-boot.o: src/uefi_handoff.inc src/mmio.inc
$(BUILD)/boot.o $(BUILD)/user.o: src/user_abi.inc
$(BUILD)/boot.o $(BUILD)/user.o $(BUILD)/jobs.o: src/scheduler.inc
$(BUILD)/jobs.o $(BUILD)/jobs-reuse.o: src/jobs_io.inc src/user_abi.inc
$(BUILD)/ramfs.o: src/ramfs_pages.inc
ifeq ($(call setting,TINY_C),y)
$(BUILD)/kernel.o: $(BUILD)/tinyc
endif

$(BUILD)/tinyc: apps/tinyc.asm $(wildcard apps/tinyc/*.inc) src/user_abi.inc src/tinyc_abi.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ -Iapps/ $< -o $@

$(BUILD)/user.o $(BUILD)/kernel.o $(BUILD)/jobs.o $(BUILD)/jobs-reuse.o $(BUILD)/jobs-cancel-copy.o $(BUILD)/scheduler.o $(BUILD)/scheduler-fixture-core.o $(BUILD)/scheduler-pit.o $(BUILD)/jobs-pit.o $(BUILD)/jobs-startup-retry.o: src/tinyc_abi.inc
$(BUILD)/jobs.o $(BUILD)/jobs-reuse.o $(BUILD)/jobs-cancel-copy.o: src/jobs_tinyc.inc
$(BUILD)/user.o: src/user_image.inc src/user_workers.inc src/user_terminal.inc
DRIVER_INCLUDES := src/azerty.inc src/user_abi.inc src/terminal_console.inc src/console_frame.inc src/console_wrap.inc src/console_edit.inc src/console_input.inc src/history.inc src/reboot.inc src/reboot_wait.inc
ifeq ($(call setting,FRAMEBUFFER_CONSOLE),y)
DRIVER_INCLUDES += src/framebuffer.inc src/font8x8.inc
$(BUILD)/boot.o $(BUILD)/scheduler-boot.o: src/framebuffer_mapping.inc
endif
$(BUILD)/drivers.o: $(DRIVER_INCLUDES)
$(BUILD)/virtio_pci.o $(BUILD)/virtio_blk.o $(BUILD)/virtio_net.o: src/virtio_pci.inc
$(BUILD)/native_disk.o $(BUILD)/nvme.o $(BUILD)/ahci.o: src/native_disk.inc
ifeq ($(call setting,RTL8168H),y)
$(BUILD)/net.o: src/rtl8168h.inc
endif
ifeq ($(call setting,I219),y)
$(BUILD)/net.o: src/i219.inc
endif
IP_INCLUDES := src/udp.inc src/dhcp.inc src/dns.inc src/tftp.inc src/tcp.inc src/http.inc
$(BUILD)/ip.o: $(IP_INCLUDES)
$(BUILD)/ext2.o: src/ext2_map_cache.inc src/ext2_verify.inc src/ext2_features.inc src/ext2_tree.inc src/ext2_sparse.inc src/ext2_write.inc src/ext2_stream.inc src/ext2_output.inc src/ext2_remove.inc src/ext2_move.inc src/ext2_namespace.inc
$(BUILD)/fat32.o: src/fat32_check.inc src/fat32_copy.inc src/fat32_stream.inc src/fat32_output.inc src/fat32_move.inc
$(BUILD)/fat32.o $(BUILD)/vfs.o $(BUILD)/jobs.o $(BUILD)/jobs-reuse.o: src/fat32_cursor.inc
$(BUILD)/vfs.o: src/vfs_copy.inc src/vfs_df.inc src/vfs_read.inc src/vfs_user_read.inc src/vfs_transfer.inc src/vfs_output.inc src/vfs_move.inc src/vfs_namespace.inc src/user_abi.inc
$(BUILD)/disk.o $(BUILD)/ext2.o $(BUILD)/fat32.o $(BUILD)/vfs.o: src/volume.inc

$(BUILD)/build_id.inc: $(BUILD_ID_INPUTS) $(KERNEL_CONFIG) | $(BUILD)
	@hash=$$(sha256sum $(BUILD_ID_INPUTS)) && \
	config_hash=$$(sha256sum < "$(KERNEL_CONFIG)") && \
	id=$$(printf '%s\n' "$$hash" "$$config_hash" | sha256sum | cut -c1-12) && \
	printf '%%define BUILD_ID "%s"\n' "$$id" > $@

$(BUILD)/baremetal-os.elf64: $(OBJECTS) $(KERNEL_CONFIG) src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack $(OBJECTS) -o $@

$(KERNEL): $(BUILD)/baremetal-os.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

os-check: $(KERNEL)
	grub-file --is-x86-multiboot $(KERNEL)
	readelf -l $(KERNEL)

# Start the longer suites first when running with parallel make.
test: test-i219 test-net-parser test-xhci-core test-tinyc test-http test-native-storage test-pci-mmio test-map-cache test-pci-cache test-workspace test-cpupm-config test-wrap test-uefi test-cpupm test-edit os-check test-ext2 test-storage test-network test-console-and-storage test-source test-acpi-power test-boot test-pages test-smp test-ramfs test-user test-hexdump test-tftp test-mandelbrot test-scheduler test-jobs test-pipe test-redirect test-virtio-blk test-reboot test-framebuffer

.PHONY: bench-workspace test-workspace test-pci-cache test-map-cache
test-map-cache: $(BUILD)/map-cache-test
	"$<"

$(BUILD)/map-cache-test.o: tests/ext2_map_cache.asm src/ext2_map_cache.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ $< -o $@

$(BUILD)/map-cache-test: $(BUILD)/map-cache-test.o
	$(LD) -z noexecstack $^ -o $@

test-pci-cache: $(BUILD)/pci-cache-test
	"$<"

$(BUILD)/pci-cache-test.o: tests/pci_cache.asm | $(BUILD)
	$(NASM) -f elf64 $< -o $@

$(BUILD)/pci-cache-test: $(BUILD)/pci-cache-test.o $(BUILD)/pci_cache.o
	$(LD) -z noexecstack $^ -o $@

test-workspace: $(KERNEL) $(BUILD)/hello $(BUILD)/edit $(BUILD)/hexdump $(BUILD)/mandelbrot
	bash tests/workspace_boot.sh "$(BUILD)"

bench-workspace: $(KERNEL) $(BUILD)/mandelbrot
	bash tests/workspace_bench.sh "$(BUILD)"

$(BUILD)/crc32.o: src/crc32_algorithm.inc
$(BUILD)/cpupm.o: src/cpupm.inc

$(BUILD)/cpupm-test-core.o: src/cpupm.asm src/cpupm.inc src/os_constants.inc $(KERNEL_CONFIG) | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -I$(BUILD)/ -DTEST_CPU_PM $< -o $@

$(BUILD)/cpupm-test-native.o: src/cpupm.asm src/cpupm.inc src/os_constants.inc $(KERNEL_CONFIG) | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -I$(BUILD)/ -DTEST_CPU_PM -DTEST_CPU_PM_CPUID $< -o $@

$(BUILD)/cpupm-test.o: tests/cpupm.asm src/cpupm.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ $< -o $@

$(BUILD)/cpupm-test: $(BUILD)/cpupm-test.o $(BUILD)/cpupm-test-native.o
	$(LD) -m elf_x86_64 -z noexecstack $^ -o $@

$(BUILD)/cpupm-guest.o: tests/cpupm_guest.asm src/cpupm.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ $< -o $@

$(BUILD)/cpupm-amd-guest.o: tests/cpupm_guest.asm src/cpupm.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -DTEST_CPU_PM_AMD $< -o $@

$(BUILD)/cpupm-amd-guest.elf64: $(filter-out $(BUILD)/cpupm.o,$(OBJECTS)) $(BUILD)/cpupm-test-core.o $(BUILD)/cpupm-amd-guest.o src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack --wrap=cpu_pm_init --wrap=cpu_pm_init_core --wrap=console_readline --wrap=msr_read_safe --wrap=msr_write_safe $(filter %.o,$^) -o $@

$(BUILD)/cpupm-amd-guest.elf: $(BUILD)/cpupm-amd-guest.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

$(BUILD)/cpupm-guest.elf64: $(filter-out $(BUILD)/cpupm.o,$(OBJECTS)) $(BUILD)/cpupm-test-core.o $(BUILD)/cpupm-guest.o src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack --wrap=cpu_pm_init --wrap=cpu_pm_init_core --wrap=console_readline --wrap=msr_read_safe --wrap=msr_write_safe $(filter %.o,$^) -o $@

$(BUILD)/cpupm-guest.elf: $(BUILD)/cpupm-guest.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

.PHONY: test-cpupm test-cpupm-config
test-cpupm-config:
	bash tests/cpupm_config.sh "$(BUILD)/cpupm-config"

test-cpupm: $(BUILD)/cpupm-test $(KERNEL) $(BUILD)/cpupm-guest.elf $(BUILD)/cpupm-amd-guest.elf
	$(BUILD)/cpupm-test
	bash tests/cpupm_boot.sh "$(KERNEL)" "$(BUILD)/cpupm-guest.elf" "$(BUILD)/cpupm-amd-guest.elf"

$(BUILD)/highmem-fixture.o: tests/highmem_fixture.asm src/os_constants.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ $< -o $@

$(BUILD)/highmem.elf64: $(OBJECTS) $(BUILD)/highmem-fixture.o src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack --wrap=ramfs_mount $(filter %.o,$^) -o $@

$(BUILD)/highmem.elf: $(BUILD)/highmem.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

# Opt-in: large guest address spaces are unsuitable for shared CI runners.
.PHONY: test-highmem
test-highmem: $(BUILD)/highmem.elf
	bash tests/highmem_boot.sh "$<"

$(BUILD)/reboot-wait-test.o: tests/reboot_wait.asm src/reboot_wait.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ $< -o $@

$(BUILD)/reboot-wait-test: $(BUILD)/reboot-wait-test.o
	$(LD) -m elf_x86_64 -z noexecstack $< -o $@

$(BUILD)/no-reset-drivers.o: src/drivers.asm $(KERNEL_CONFIG) src/os_constants.inc $(DRIVER_INCLUDES) | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -I$(BUILD)/ -DTEST_REBOOT_NO_RESET $< -o $@

$(BUILD)/no-reset.elf64: $(filter-out $(BUILD)/drivers.o,$(OBJECTS)) $(BUILD)/no-reset-drivers.o src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack $(filter %.o,$^) -o $@

$(BUILD)/no-reset.elf: $(BUILD)/no-reset.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

REBOOT_VARIANTS := $(addprefix $(BUILD)/reboot-,fadt kbc triple)
$(BUILD)/reboot-fadt.o: REBOOT_TEST_FLAGS := -DREBOOT_FADT_ONLY
$(BUILD)/reboot-kbc.o: REBOOT_TEST_FLAGS := -DREBOOT_SKIP_CF9
$(BUILD)/reboot-triple.o: REBOOT_TEST_FLAGS := -DREBOOT_SKIP_CF9 -DREBOOT_SKIP_8042
$(addsuffix .o,$(REBOOT_VARIANTS)): src/drivers.asm $(KERNEL_CONFIG) src/os_constants.inc $(DRIVER_INCLUDES)
	$(NASM) -f elf64 -Isrc/ -I$(BUILD)/ $(REBOOT_TEST_FLAGS) $< -o $@

$(addsuffix .elf64,$(REBOOT_VARIANTS)): %.elf64: %.o $(filter-out $(BUILD)/drivers.o,$(OBJECTS)) src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack $(filter %.o,$^) -o $@

$(addsuffix .elf,$(REBOOT_VARIANTS)): %.elf: %.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

test-reboot: $(BUILD)/reboot-wait-test $(BUILD)/no-reset.elf $(KERNEL) $(addsuffix .elf,$(REBOOT_VARIANTS))
	$(BUILD)/reboot-wait-test
	bash tests/reboot_boot.sh "$(BUILD)/no-reset.elf"
	bash tests/reboot_paths.sh "$(BUILD)"

$(BUILD)/framebuffer-fixture.o: tests/framebuffer_fixture.asm src/os_constants.inc src/framebuffer.inc src/font8x8.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ $< -o $@

$(BUILD)/framebuffer-test: tests/framebuffer.c $(BUILD)/framebuffer-fixture.o
	$(HOSTCC) -std=c11 -O2 -Wall -Wextra -Werror -Wl,-z,noexecstack $^ -o $@

$(BUILD)/framebuffer-cursor: tests/framebuffer_cursor.c | $(BUILD)
	$(HOSTCC) -std=c11 -O2 -Wall -Wextra -Werror $< -o $@

.PHONY: test-wrap
test-wrap: $(KERNEL)
	bash tests/wrap_boot.sh "$(BUILD)"

TINYC_TEST_BUILD := $(BUILD)/tinyc-tests

.PHONY: test-tinyc
test-tinyc: $(KERNEL) $(BUILD)/edit $(BUILD)/user-fixture-spin
	mkdir -p "$(TINYC_TEST_BUILD)"
	printf 'TINY_C=y\n' > "$(TINYC_TEST_BUILD)/config"
	+$(MAKE) BUILD="$(TINYC_TEST_BUILD)" CONFIG="$(TINYC_TEST_BUILD)/config" os
	bash tests/tinyc_boot.sh "$(TINYC_TEST_BUILD)" "$(BUILD)"

.PHONY: test-xhci test-xhci-core test-optional-drivers
test-optional-drivers: $(KERNEL)
	+bash tests/optional_drivers.sh "$(BUILD)"

test-xhci-core: $(BUILD)/xhci-test
	$(BUILD)/xhci-test

test-xhci: test-xhci-core $(KERNEL) $(BUILD)/baremetal-os-uefi.img
	bash tests/usb_keyboard_boot.sh "$(BUILD)" uefi

$(BUILD)/xhci-fixture.o $(BUILD)/xhci-hid-fixture.o: tests/xhci_fixture.asm src/xhci.asm src/xhci_hid.asm src/xhci.inc $(KERNEL_CONFIG) | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -I$(BUILD)/ $(XHCI_FIXTURE) $< -o $@

$(BUILD)/xhci-hid-fixture.o: XHCI_FIXTURE := -DTEST_HID

$(BUILD)/xhci-test: $(BUILD)/xhci-fixture.o $(BUILD)/xhci-hid-fixture.o $(BUILD)/xhci_classes.o tests/xhci_test.c
	$(HOSTCC) -O2 -Wall -Wextra -no-pie $^ -o $@

test-edit: $(KERNEL) $(BUILD)/edit.tar
	bash tests/edit_boot.sh "$(BUILD)"

test-framebuffer: $(BUILD)/framebuffer-test $(BUILD)/framebuffer-cursor $(BUILD)/framebuffer-test.iso
	$(BUILD)/framebuffer-test
	bash tests/framebuffer_boot.sh "$(BUILD)"

$(BUILD)/scheduler-boot.o: src/boot.asm src/os_constants.inc src/user_abi.inc src/scheduler.inc $(KERNEL_CONFIG) | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -I$(BUILD)/ -DSCHEDULER_FIXTURE $< -o $@

$(BUILD)/scheduler-smp.o: src/smp.asm src/os_constants.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -DSCHEDULER_FIXTURE $< -o $@

$(BUILD)/scheduler.o: src/scheduler.inc src/user_abi.inc src/scheduler_pipe.inc

$(BUILD)/scheduler-pit.o: SCHEDULER_TEST := -DTEST_ZERO_LAPIC_TICKS
$(BUILD)/scheduler-fixture-core.o $(BUILD)/scheduler-pit.o: src/scheduler.asm src/scheduler.inc src/os_constants.inc src/user_abi.inc src/scheduler_pipe.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -DTEST_SCHEDULER_RETIREMENT $(SCHEDULER_TEST) $< -o $@

$(BUILD)/scheduler-program.bin: tests/scheduler_program.asm src/scheduler.inc src/os_constants.inc src/user_abi.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ $< -o $@

$(BUILD)/scheduler-fixture.o: tests/scheduler_fixture.asm src/scheduler.inc src/os_constants.inc src/user_abi.inc $(BUILD)/scheduler-program.bin
	$(NASM) -f elf64 -Isrc/ -I$(BUILD)/ $< -o $@

$(BUILD)/scheduler-ap-reject-fixture.o: tests/scheduler_fixture.asm src/scheduler.inc src/os_constants.inc src/user_abi.inc $(BUILD)/scheduler-program.bin
	$(NASM) -f elf64 -Isrc/ -I$(BUILD)/ -DTEST_REJECT_AP_SETUP $< -o $@

SCHEDULER_FIXTURES := $(addprefix $(BUILD)/,scheduler-fixture.elf scheduler-pit-fixture.elf scheduler-ap-reject-fixture.elf)
$(BUILD)/scheduler-fixture.elf64: $(BUILD)/scheduler-fixture-core.o $(BUILD)/scheduler-fixture.o
$(BUILD)/scheduler-pit-fixture.elf64: $(BUILD)/scheduler-pit.o $(BUILD)/scheduler-fixture.o
$(BUILD)/scheduler-ap-reject-fixture.elf64: $(BUILD)/scheduler-fixture-core.o $(BUILD)/scheduler-ap-reject-fixture.o
$(SCHEDULER_FIXTURES:.elf=.elf64): $(filter-out $(BUILD)/boot.o $(BUILD)/smp.o $(BUILD)/scheduler.o,$(OBJECTS)) $(BUILD)/scheduler-boot.o $(BUILD)/scheduler-smp.o src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack \
		--wrap=apic_send_ipi --wrap=user_cpu_prepare $(filter %.o,$^) -o $@

$(SCHEDULER_FIXTURES): %.elf: %.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

test-scheduler: $(SCHEDULER_FIXTURES)
	bash tests/scheduler_boot.sh "$(QEMU)" $(foreach fixture,$^,"$(fixture)")

JOB_FIXTURES := $(addprefix $(BUILD)/,jobs-pit.elf jobs-reuse.elf jobs-startup-retry.elf)
$(BUILD)/jobs-pit.o: JOB_SCHEDULER_TEST := -DTEST_ZERO_LAPIC_TICKS
$(BUILD)/jobs-startup-retry.o: JOB_SCHEDULER_TEST := -DTEST_REJECT_SCHEDULER_AP_WAKE
$(BUILD)/jobs-pit.o $(BUILD)/jobs-startup-retry.o: src/scheduler.asm src/scheduler.inc src/user_abi.inc src/os_constants.inc src/scheduler_pipe.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ $(JOB_SCHEDULER_TEST) $< -o $@

$(BUILD)/jobs-reuse.o: src/jobs.asm src/scheduler.inc src/user_abi.inc src/os_constants.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -DTEST_JOB_REUSE_RACE $< -o $@

$(BUILD)/jobs-pit.elf64: $(BUILD)/jobs-pit.o $(filter-out $(BUILD)/scheduler.o,$(OBJECTS))
$(BUILD)/jobs-startup-retry.elf64: $(BUILD)/jobs-startup-retry.o $(filter-out $(BUILD)/scheduler.o,$(OBJECTS))
$(BUILD)/jobs-reuse.elf64: $(BUILD)/jobs-reuse.o $(filter-out $(BUILD)/jobs.o,$(OBJECTS))
$(JOB_FIXTURES:.elf=.elf64): src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack $(filter %.o,$^) -o $@

$(JOB_FIXTURES): %.elf: %.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

$(BUILD)/job-hold-program: tests/job_hold_program.asm src/user_abi.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ $< -o $@

test-jobs: $(KERNEL) $(JOB_FIXTURES) $(BUILD)/job-hold-program $(BUILD)/hello $(BUILD)/hexdump $(BUILD)/mandelbrot $(BUILD)/worker-fixture-overlap $(BUILD)/worker-fixture-fault
	bash tests/jobs_boot.sh "$(BUILD)"

# Opt-in wall-clock regression probe for a dedicated QEMU guest.
test-job-yield-timing: $(KERNEL) $(BUILD)/job-hold-program
	bash tests/jobs_boot.sh "$(BUILD)" yield-timing

VIRTIO_BLK_FAST_FIXTURES := $(addprefix $(BUILD)/,virtio-blk-early.elf virtio-blk-timeout.elf virtio-blk-reset-fail.elf)
VIRTIO_BLK_CANCEL_FIXTURES := $(addprefix $(BUILD)/,virtio-blk-cancel.elf virtio-blk-drop-irq.elf)
VIRTIO_BLK_FIXTURES := $(VIRTIO_BLK_FAST_FIXTURES) $(VIRTIO_BLK_CANCEL_FIXTURES)
$(BUILD)/virtio-blk-early.o: VIRTIO_BLK_TEST := -DTEST_VIRTIO_BLK_COMPLETE_EARLY
$(BUILD)/virtio-blk-drop-irq.o: VIRTIO_BLK_TEST := -DTEST_VIRTIO_BLK_DROP_IRQ
$(BUILD)/virtio-blk-timeout.o: VIRTIO_BLK_TEST := -DTEST_VIRTIO_BLK_TIMEOUT
$(BUILD)/virtio-blk-reset-fail.o: VIRTIO_BLK_TEST := -DTEST_VIRTIO_BLK_TIMEOUT -DTEST_VIRTIO_BLK_RESET_FAILURE
$(VIRTIO_BLK_FAST_FIXTURES:.elf=.o) $(BUILD)/virtio-blk-drop-irq.o: src/virtio_blk.asm src/virtio_pci.inc src/os_constants.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ $(VIRTIO_BLK_TEST) $< -o $@

$(BUILD)/jobs-cancel-copy.o: src/jobs.asm src/jobs_io.inc src/scheduler.inc src/user_abi.inc src/fat32_cursor.inc src/os_constants.inc tests/io_cancel.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -Itests/ -DTEST_IO_CANCEL $< -o $@

$(VIRTIO_BLK_FAST_FIXTURES:.elf=.elf64): %.elf64: %.o $(filter-out $(BUILD)/virtio_blk.o,$(OBJECTS))
$(BUILD)/virtio-blk-cancel.elf64: $(BUILD)/jobs-cancel-copy.o $(filter-out $(BUILD)/jobs.o,$(OBJECTS))
$(BUILD)/virtio-blk-drop-irq.elf64: $(BUILD)/jobs-cancel-copy.o $(BUILD)/virtio-blk-drop-irq.o $(filter-out $(BUILD)/jobs.o $(BUILD)/virtio_blk.o,$(OBJECTS))
$(VIRTIO_BLK_FIXTURES:.elf=.elf64): src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack $(filter %.o,$^) -o $@

$(VIRTIO_BLK_FIXTURES): %.elf: %.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

$(BUILD)/io-cancel-program: tests/io_cancel_program.asm tests/io_cancel.inc src/scheduler.inc src/user_abi.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ -Itests/ $< -o $@

test-virtio-blk: $(VIRTIO_BLK_FAST_FIXTURES)
	bash tests/virtio_blk_irq_boot.sh "$(BUILD)"

# Exercise real IRQ delivery and fallback on a throttled device.
test-virtio-blk-irq: test-virtio-blk $(VIRTIO_BLK_CANCEL_FIXTURES) $(BUILD)/mandelbrot $(BUILD)/hexdump $(BUILD)/io-cancel-program
	bash tests/virtio_blk_irq_boot.sh "$(BUILD)" throttled

hello: $(BUILD)/hello.tar

$(BUILD)/hello: apps/hello.asm src/user_abi.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ $< -o $@

$(BUILD)/hello.tar: $(BUILD)/hello
	tar --format=ustar -cf $@ -C $(BUILD) hello

edit: $(BUILD)/edit.tar

$(BUILD)/edit: apps/edit.asm $(wildcard apps/edit/*.inc) src/user_abi.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ $< -o $@

$(BUILD)/edit.tar: $(BUILD)/edit
	tar --format=ustar -cf $@ -C $(BUILD) edit

hexdump: $(BUILD)/hexdump.tar

$(BUILD)/hexdump: apps/hexdump.asm src/user_abi.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ $< -o $@

$(BUILD)/hexdump.tar: $(BUILD)/hexdump
	tar --format=ustar -cf $@ -C $(BUILD) hexdump

grep: $(BUILD)/grep

$(BUILD)/grep: apps/grep.asm src/user_abi.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ $< -o $@

wc: $(BUILD)/wc

$(BUILD)/wc: apps/wc.asm src/user_abi.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ $< -o $@

mandelbrot: $(BUILD)/mandelbrot.tar

$(BUILD)/mandelbrot: apps/mandelbrot.asm src/user_abi.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ $< -o $@

$(BUILD)/mandelbrot.tar: $(BUILD)/mandelbrot
	tar --format=ustar -cf $@ -C $(BUILD) mandelbrot

WORKER_FIXTURES := $(addprefix $(BUILD)/worker-fixture-,overlap fault spin)

$(BUILD)/worker-fixture-%: tests/worker_fixture.asm src/user_abi.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ -DTEST_$* $< -o $@

test-mandelbrot: $(KERNEL) $(BUILD)/mandelbrot.tar $(WORKER_FIXTURES) $(BUILD)/smp-fixture-stop_retry.elf
	bash tests/mandelbrot_boot.sh "$(BUILD)"

$(BUILD)/user-fixture-%: tests/user_fixture.asm src/user_abi.inc src/os_constants.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ -DTEST_$* $< -o $@

USER_FIXTURES := $(addprefix $(BUILD)/user-fixture-,status fault kernel code stack bad_sp spin long_write argv)

$(BUILD)/exec-fixture: tests/exec_fixture.asm src/user_abi.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ $< -o $@

.PHONY: test-exec
test-exec: $(KERNEL) $(BUILD)/hello $(BUILD)/exec-fixture $(BUILD)/smp-fixture-ram_fragmented.elf
	bash tests/exec_boot.sh "$(BUILD)"

test-user: test-exec $(KERNEL) $(BUILD)/hello.tar $(USER_FIXTURES)
	bash tests/user_boot.sh "$(BUILD)"

HEXDUMP_FIXTURES := $(addprefix $(BUILD)/user-fixture-,file_api file_fault file_spin)

$(BUILD)/job-handles: tests/job_handles.asm src/user_abi.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ $< -o $@

test-hexdump: $(KERNEL) $(BUILD)/hexdump.tar $(BUILD)/hello $(HEXDUMP_FIXTURES) $(BUILD)/job-handles $(BUILD)/smp-fixture-one_page.elf $(BUILD)/smp-fixture-two_pages.elf
	bash tests/hexdump_boot.sh "$(BUILD)"

.PHONY: test-http test-http-full test-tcp
test-tcp: $(KERNEL)
	bash tests/tcp_wire.sh "$(BUILD)"

test-http-full: test-tcp $(BUILD)/smp-fixture-tftp_low_memory.elf $(BUILD)/ext2-fixture-STREAM_FLUSH.elf
test-http test-http-full: $(KERNEL) $(BUILD)/http-peer
	bash tests/http_boot.sh "$(BUILD)" $(if $(filter test-http-full,$@),full,smoke)

$(BUILD)/http-peer: tests/http_peer.c | $(BUILD)
	$(HOSTCC) $(HOSTCFLAGS) -std=c11 -Wall -Wextra $< -o $@

test-tftp: test-tftp-e1000 test-tftp-virtio test-tftp-disk-faults

$(BUILD)/tftp-peer: tests/tftp_peer.c | $(BUILD)
	$(HOSTCC) $(HOSTCFLAGS) -std=c11 -Wall -Wextra $< -o $@

test-tftp-e1000: $(KERNEL) $(BUILD)/hello $(BUILD)/tftp-peer $(BUILD)/smp-fixture-tftp_low_memory.elf
	bash tests/tftp_boot.sh "$(BUILD)" e1000
	bash tests/tftp_boot.sh "$(BUILD)" e1000 low-memory
	bash tests/tftp_boot.sh "$(BUILD)" e1000 disk

test-tftp-virtio: $(KERNEL) $(BUILD)/hello $(BUILD)/tftp-peer
	bash tests/tftp_boot.sh "$(BUILD)" virtio-net-pci,disable-legacy=on
	bash tests/tftp_boot.sh "$(BUILD)" virtio-net-pci,disable-legacy=on disk

test-tftp-disk-faults: $(KERNEL) $(BUILD)/hello $(BUILD)/tftp-peer $(BUILD)/smp-fixture-tftp_disk_memory.elf $(BUILD)/ext2-fixture-STREAM_FLUSH.elf $(BUILD)/tftp-abort-fixture.elf
	bash tests/tftp_boot.sh "$(BUILD)" e1000 disk-low-memory
	bash tests/tftp_boot.sh "$(BUILD)" e1000 disk-full
	bash tests/tftp_boot.sh "$(BUILD)" e1000 disk-fault
	bash tests/tftp_boot.sh "$(BUILD)" e1000 disk-last-block
	bash tests/tftp_boot.sh "$(BUILD)" e1000 disk-server-abort

$(BUILD)/tftp-abort-fixture.o: tests/tftp_abort_fixture.asm | $(BUILD)
	$(NASM) -f elf64 $< -o $@

$(BUILD)/tftp-abort-fixture.elf64: $(BUILD)/tftp-abort-fixture.o $(OBJECTS) src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack \
		--wrap=net_rx_poll $(filter %.o,$^) -o $@

$(BUILD)/tftp-abort-fixture.elf: $(BUILD)/tftp-abort-fixture.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

test-boot: $(BUILD)/baremetal-os.iso
	bash tests/boot_smoke.sh "$(BUILD)"

$(BUILD)/test_pages.o: tests/page_allocator.asm src/os_constants.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ $< -o $@

$(BUILD)/test_pages: $(BUILD)/test_pages.o $(BUILD)/pages.o $(BUILD)/runtime.o
	$(LD) -m elf_x86_64 -z noexecstack --defsym=_kernel_start=0x100000 \
		--defsym=_kernel_end=0x102000 $^ -o $@

test-pages: $(BUILD)/test_pages
	$(BUILD)/test_pages

$(BUILD)/smp-fixture-%.o: tests/smp_boot_fixture.asm src/os_constants.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -DTEST_$* $< -o $@

$(BUILD)/smp-fixture-missing_map.elf64 $(BUILD)/smp-fixture-one_page.elf64 $(BUILD)/smp-fixture-two_pages.elf64 $(BUILD)/smp-fixture-ram_fragmented.elf64: SMP_WRAPPERS := --wrap=smp_init
$(BUILD)/smp-fixture-tftp_low_memory.elf64 $(BUILD)/smp-fixture-tftp_disk_memory.elf64 $(BUILD)/smp-fixture-pipe_low_memory.elf64: SMP_WRAPPERS := --wrap=smp_init
$(BUILD)/smp-fixture-delayed_ap.elf64: SMP_WRAPPERS := --wrap=pit_delay_us --wrap=console_readline --wrap=smp_ping_irq --wrap=apic_send_ipi
$(BUILD)/smp-fixture-lost_ping.elf64 $(BUILD)/smp-fixture-stop_retry.elf64: SMP_WRAPPERS := --wrap=apic_send_ipi
$(BUILD)/smp-fixture-crc32_work.elf64: SMP_WRAPPERS := --wrap=apic_send_ipi --wrap=console_readline --wrap=crc32_buffer

$(BUILD)/smp-fixture-%.elf64: $(BUILD)/smp-fixture-%.o $(OBJECTS) src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack \
		$(SMP_WRAPPERS) $(filter %.o,$^) -o $@

$(BUILD)/smp-fixture-%.elf: $(BUILD)/smp-fixture-%.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

test-smp: $(SMP_FIXTURES)
	bash tests/smp_boot.sh "$(BUILD)"

test-ramfs: $(KERNEL) $(BUILD)/smp-fixture-one_page.elf $(BUILD)/smp-fixture-ram_fragmented.elf
	bash tests/ramfs_boot.sh "$(BUILD)"

$(BUILD)/fat32-%.o: tests/fat32_%.asm | $(BUILD)
	$(NASM) -f elf64 $< -o $@

$(BUILD)/fat32-stamp.elf64: FAT_WRAPPERS := --wrap=rtc_read_calendar
$(BUILD)/fat32-interrupt.elf64: FAT_WRAPPERS := --wrap=block_flush
$(BUILD)/fat32-mkdir-linked.elf64: FAT_WRAPPERS := --wrap=block_flush
$(BUILD)/fat32-mkdir-linked.o: tests/fat32_interrupt.asm | $(BUILD)
	$(NASM) -f elf64 -DCUT_FLUSH=3 $< -o $@
$(BUILD)/fat32-fault.elf64: FAT_WRAPPERS := --wrap=block_write --wrap=block_flush
$(BUILD)/fat32-overlap.elf64: FAT_WRAPPERS := --wrap=gpt_partition

$(BUILD)/fat32-%.elf64: $(BUILD)/fat32-%.o $(OBJECTS) src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack \
		$(FAT_WRAPPERS) $(filter %.o,$^) -o $@

$(BUILD)/fat32-%.elf: $(BUILD)/fat32-%.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

.PHONY: test-native-storage test-native-storage-full
test-native-storage-full: $(BUILD)/baremetal-os-uefi.img
test-native-storage test-native-storage-full: $(KERNEL)
	bash tests/native_storage.sh "$(BUILD)" $(if $(filter test-native-storage-full,$@),full)

test-storage: test-rtc $(KERNEL) $(FAT_FIXTURES)
	bash tests/storage_boot.sh "$(BUILD)"
	bash tests/df_boot.sh "$(BUILD)"
	bash tests/df_boot.sh "$(BUILD)" 4096

test-ata test-gpt: test-%: $(KERNEL)
	bash tests/storage_boot.sh "$(BUILD)" "$*"

$(BUILD)/rtc-calendar-test: tests/rtc_calendar.asm src/rtc.asm | $(BUILD)
	$(NASM) -f elf64 -DRTC_TEST src/rtc.asm -o $(BUILD)/rtc-test-reader.o
	$(NASM) -f elf64 tests/rtc_calendar.asm -o $(BUILD)/rtc-test-main.o
	$(LD) -o $@ $(BUILD)/rtc-test-main.o $(BUILD)/rtc-test-reader.o

.PHONY: test-rtc
test-rtc: $(BUILD)/rtc-calendar-test
	$(BUILD)/rtc-calendar-test

test-fat32: test-rtc $(KERNEL) $(FAT_FIXTURES)
	bash tests/storage_boot.sh "$(BUILD)" fat32

test-ext2: $(KERNEL) $(EXT2_FAULTS)
	bash tests/ext2_boot.sh "$(BUILD)"
	bash tests/ext2_write.sh "$(BUILD)"
	bash tests/ext2_geometry.sh "$(BUILD)"

test-ext2-extended: test-ext2 $(addprefix $(BUILD)/ext2-fixture-,STREAM_READ.elf STREAM_WRITE.elf STREAM_FLUSH.elf)
	bash tests/ext2_recovery_extended.sh "$(BUILD)"

# Run separately while the intermittent ARP timeout on GitHub runners is investigated.
test-network-irq: $(BUILD)/net-irq.elf $(BUILD)/net-poll.elf
	bash tests/network_boot.sh "$(BUILD)" irq

test-console-and-storage: $(KERNEL) $(BUILD)/ext2-fixture-BEFORE.elf $(BUILD)/console-cancel.elf
	bash tests/console_storage_boot.sh "$(BUILD)"

test-source: $(KERNEL) $(BUILD)/source-fixture.elf $(BUILD)/hello $(BUILD)/user-fixture-spin
	bash tests/source_boot.sh "$(BUILD)"

$(BUILD)/source-fixture.o: tests/source_fixture.asm src/os_constants.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ $< -o $@

$(BUILD)/source-fixture.elf64: $(BUILD)/source-fixture.o $(OBJECTS) src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack \
		--wrap=ext_read_at --wrap=console_write_cstr --wrap=console_cancel_end $(filter %.o,$^) -o $@

$(BUILD)/source-fixture.elf: $(BUILD)/source-fixture.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

test-acpi-power: $(KERNEL) $(BUILD)/acpi-power-fixture.elf $(BUILD)/user-fixture-spin
	bash tests/acpi_power.sh "$(BUILD)"

$(BUILD)/acpi-power-fixture.o: tests/acpi_power_fixture.asm tests/block_range_fixture.inc | $(BUILD)
	$(NASM) -f elf64 $< -o $@

$(BUILD)/acpi-power-fixture.elf64: $(BUILD)/acpi-power-fixture.o $(OBJECTS) src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack \
		--wrap=block_write --wrap=block_write_range --wrap=block_flush --wrap=vfs_shutdown $(filter %.o,$^) -o $@

$(BUILD)/acpi-power-fixture.elf: $(BUILD)/acpi-power-fixture.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

$(BUILD)/console-cancel.o: tests/console_cancel.asm tests/block_range_fixture.inc | $(BUILD)
	$(NASM) -f elf64 $< -o $@

$(BUILD)/console-cancel.elf64: $(BUILD)/console-cancel.o $(OBJECTS) src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack \
		--wrap=block_read --wrap=block_read_range --wrap=block_write --wrap=block_write_range --wrap=block_flush $(filter %.o,$^) -o $@

$(BUILD)/console-cancel.elf: $(BUILD)/console-cancel.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

$(BUILD)/net-irq.o: tests/net_irq.asm | $(BUILD)
	$(NASM) -f elf64 $< -o $@

$(BUILD)/net-poll.o: tests/net_irq.asm | $(BUILD)
	$(NASM) -f elf64 -DFALLBACK $< -o $@

$(BUILD)/net-poll.elf64: NET_IRQ_WRAPPERS := --wrap=pci_config_read32
$(BUILD)/net-irq.elf64 $(BUILD)/net-poll.elf64: %.elf64: %.o $(OBJECTS) src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack \
		--wrap=net_timer $(NET_IRQ_WRAPPERS) $(filter %.o,$^) -o $@

$(BUILD)/net-irq.elf $(BUILD)/net-poll.elf: %.elf: %.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

.PHONY: test-i219 test-network-e1000e
test-i219: $(BUILD)/i219-fixture
	$(BUILD)/i219-fixture unmatched
	$(BUILD)/i219-fixture reset-timeout
	$(BUILD)/i219-fixture allocation-failure
	$(BUILD)/i219-fixture frames

$(BUILD)/i219-fixture-config/kernel_config.inc: Makefile | $(BUILD)
	mkdir -p "$(@D)"
	printf '%%define CONFIG_%s\n' 'I219 1' 'E1000 1' 'VIRTIO_NET 0' 'VIRTIO_BLK 0' 'RTL8168H 0' 'USB_ECM 0' 'RTL8139 0' > "$@"

$(BUILD)/i219-fixture.o: src/net.asm src/i219.inc src/os_constants.inc $(BUILD)/i219-fixture-config/kernel_config.inc
	$(NASM) -f elf64 -Isrc/ -I$(BUILD)/i219-fixture-config/ $< -o $@

$(BUILD)/i219-fixture: $(BUILD)/i219-fixture.o tests/i219_peer.c
	$(HOSTCC) -O2 -Wall -Wextra -no-pie -Wl,-z,noexecstack $^ -o $@

.PHONY: test-net-parser
test-net-parser: $(BUILD)/net-parser
	$(BUILD)/net-parser

$(BUILD)/net-parser-fixture.o: tests/net_parser_fixture.asm src/ip.asm $(IP_INCLUDES) src/os_constants.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ $< -o $@

$(BUILD)/net-parser: $(BUILD)/net-parser-fixture.o tests/net_parser_peer.c
	$(HOSTCC) -O2 -Wall -Wextra $^ -o $@

test-network: test-network-dhcp-e1000 test-network-dhcp-virtio test-network-e1000 test-network-e1000e test-network-virtio

# The DHCP lease timers can run alongside the I/O tests on private QEMU sockets.
test-network-dhcp-e1000 test-network-dhcp-virtio: test-network-%: $(BUILD)/network-fixture.elf
	bash tests/network_boot.sh "$(BUILD)" "$*"

test-network-e1000: $(KERNEL) $(BUILD)/dns-fault.elf
	bash tests/network_boot.sh "$(BUILD)" e1000

test-network-e1000e: $(KERNEL) $(BUILD)/i219-fixture
	$(BUILD)/i219-fixture e1000e-eeprom
	$(BUILD)/i219-fixture e1000e-eeprom-timeout
	$(BUILD)/i219-fixture e1000e-invalid-mac
	bash tests/network_boot.sh "$(BUILD)" e1000e

test-network-virtio: $(KERNEL) $(BUILD)/virtio-queue.elf $(BUILD)/virtio-retry.elf
	bash tests/network_boot.sh "$(BUILD)" virtio

os-run: $(KERNEL)
	@set -e; \
	accel=$(call quote,$(QEMU_ACCEL)); \
	if [ "$$accel" = auto ]; then \
		accel=tcg; \
		if [ "$$(uname -s):$$(uname -m)" = Linux:x86_64 ] && \
			[ -r /dev/kvm ] && [ -w /dev/kvm ] && \
			printf 'quit\n' | $(QEMU) -accel kvm -cpu host -m $(RAM) -smp $(SMP) \
				-S -nodefaults -display none -monitor stdio >/dev/null 2>&1; then \
			accel=kvm; \
		fi; \
	fi; \
	case "$$accel" in \
		kvm) cpu=host ;; \
		tcg) cpu=max ;; \
		*) printf '%s\n' "Invalid QEMU_ACCEL '$$accel'. Use auto, kvm or tcg." >&2; exit 2 ;; \
	esac; \
	exec $(QEMU) -accel "$$accel" -cpu "$$cpu" -m $(RAM) -smp $(SMP) -nic none \
		-kernel "$(KERNEL)" $(if $(INITRAMFS),-initrd "$(INITRAMFS)") \
		-display none -serial stdio -monitor none

.PHONY: test-pci-mmio test-pci-mmio-full
test-pci-mmio test-pci-mmio-full: $(BUILD)/baremetal-os-uefi.img $(BUILD)/baremetal-os.iso $(BUILD)/hello
	bash tests/pci_mmio.sh "$(BUILD)" $(if $(filter test-pci-mmio-full,$@),full)

.PHONY: test-uefi test-uefi-highmem
$(BUILD)/framebuffer-native.img: $(BUILD)/BOOTX64.EFI $(BUILD)/baremetal-os.elf64 $(BUILD)/mandelbrot.tar tools/mkuefi.sh
	bash tools/mkuefi.sh "$@" "$(BUILD)/baremetal-os.elf64" "$(BUILD)/BOOTX64.EFI" "$(BUILD)/mandelbrot.tar"

test-uefi: $(BUILD)/baremetal-os-uefi.img $(BUILD)/hello $(BUILD)/framebuffer-native.img $(BUILD)/framebuffer-cursor
	bash tests/uefi_boot.sh "$(BUILD)"
	bash tests/framebuffer_boot.sh "$(BUILD)" "$(BUILD)/framebuffer-native.img"

# Opt-in native UEFI coverage with large guest memory maps.
test-uefi-highmem: $(BUILD)/baremetal-os-uefi.img $(BUILD)/hello
	bash tests/uefi_boot.sh "$(BUILD)" highmem

.PHONY: os-uefi
os-uefi: $(BUILD)/baremetal-os-uefi.img

$(BUILD)/BOOTX64.EFI: src/uefi_loader.asm src/uefi_handoff.inc src/os_constants.inc | $(BUILD)
	$(NASM) -w+error -f bin -Isrc/ $< -o $@

# Track archive selection and bytes, including replacement with an older file.
UEFI_ARCHIVE_CONFIG := $(BUILD)/uefi_archive_config
UEFI_ARCHIVE_CONTENTS := $(strip $(INITRAMFS) $(if $(INITRAMFS),$(shell test -f $(call quote,$(INITRAMFS)) && sha256sum < $(call quote,$(INITRAMFS)))))
ifneq ($(strip $(file <$(UEFI_ARCHIVE_CONFIG))),$(UEFI_ARCHIVE_CONTENTS))
$(UEFI_ARCHIVE_CONFIG): force-config
endif
$(UEFI_ARCHIVE_CONFIG): | $(BUILD)
	@printf '%s\n' $(call quote,$(UEFI_ARCHIVE_CONTENTS)) > "$@.tmp"
	@mv "$@.tmp" "$@"

$(BUILD)/baremetal-os-uefi.img: $(BUILD)/BOOTX64.EFI $(BUILD)/baremetal-os.elf64 $(IMAGE_CONFIG) $(UEFI_ARCHIVE_CONFIG) $(addprefix $(BUILD)/,$(ISO_APPS)) $(ISO_STARTUP) $(INITRAMFS) tools/mkuefi.sh
	@set -eu; \
	stage=$$(mktemp -d "$(BUILD)/uefi.XXXXXX"); \
	trap 'rm -rf "$$stage"' EXIT; \
	archive=$(call quote,$(INITRAMFS)); \
	if test -z "$$archive" && test -n '$(strip $(ISO_APPS) $(ISO_STARTUP))'; then \
		archive="$$stage/ramfs.tar"; \
		tar --format=ustar --dereference -cf "$$archive" -C "$(BUILD)" $(ISO_APPS) $(if $(ISO_STARTUP),-C "$(abspath boot)" startup.sh); \
	fi; \
	bash tools/mkuefi.sh "$@" "$(BUILD)/baremetal-os.elf64" "$(BUILD)/BOOTX64.EFI" "$$archive"

os-iso: $(BUILD)/baremetal-os.iso

$(BUILD)/baremetal-os.iso: $(addprefix $(BUILD)/,$(ISO_APPS))
$(BUILD)/framebuffer-test.iso: private ISO_STARTUP :=
$(BUILD)/framebuffer-test.iso: private ISO_APPS := mandelbrot
$(BUILD)/framebuffer-test.iso: $(BUILD)/mandelbrot
$(BUILD)/baremetal-os.iso $(BUILD)/framebuffer-test.iso: $(KERNEL) boot/grub.cfg $(IMAGE_CONFIG)
	@set -eu; \
	stage=$$(mktemp -d "$(BUILD)/iso.XXXXXX"); \
	trap 'rm -rf "$$stage"; rm -f "$@.tmp"' EXIT; \
	mkdir -p "$$stage/boot/grub"; \
	cp "$(KERNEL)" "$$stage/boot/"; \
	if test -n '$(strip $(ISO_APPS) $(ISO_STARTUP))'; then \
		tar --format=ustar --dereference -cf "$$stage/boot/ramfs.tar" -C "$(BUILD)" $(ISO_APPS) $(if $(ISO_STARTUP),-C "$(abspath boot)" startup.sh); \
		sed '/^[[:space:]]*multiboot /a\    module /boot/ramfs.tar' boot/grub.cfg > "$$stage/boot/grub/grub.cfg"; \
	else \
		cp boot/grub.cfg "$$stage/boot/grub/"; \
	fi; \
	sed -i 's/@FRAMEBUFFER_CONSOLE@/$(call setting,FRAMEBUFFER_CONSOLE)/g' "$$stage/boot/grub/grub.cfg"; \
	grub-mkrescue -o "$@.tmp" "$$stage"; \
	mv "$@.tmp" "$@"

clean:
	rm -rf $(BUILD)

$(BUILD)/ip-fixture.o: src/ip.asm src/os_constants.inc $(IP_INCLUDES) | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -DTEST_UDP_ECHO=49152 $< -o $@

$(BUILD)/net-dma-fault.o: tests/net_dma_fault.asm | $(BUILD)
	$(NASM) -f elf64 $< -o $@

$(BUILD)/network-fixture.elf64: $(filter-out $(BUILD)/ip.o,$(OBJECTS)) $(BUILD)/ip-fixture.o $(BUILD)/net-dma-fault.o src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack --wrap=page_alloc $(filter %.o,$^) -o $@

$(BUILD)/network-fixture.elf: $(BUILD)/network-fixture.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

$(BUILD)/virtio-dma-fault.o: tests/net_dma_fault.asm | $(BUILD)
	$(NASM) -f elf64 -DTEST_VIRTIO_DMA $< -o $@

$(BUILD)/virtio-retry.elf64: $(OBJECTS) $(BUILD)/virtio-dma-fault.o src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack --wrap=page_alloc --wrap=pci_config_read32 $(filter %.o,$^) -o $@

$(BUILD)/virtio-retry.elf: $(BUILD)/virtio-retry.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

$(BUILD)/ip-dns-fault.o: src/ip.asm src/os_constants.inc $(IP_INCLUDES) | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -DTEST_UDP_ECHO=49152 -DTEST_DNS_RNG $< -o $@

$(BUILD)/dns-fault.o: tests/dns_fault.asm | $(BUILD)
	$(NASM) -f elf64 $< -o $@

$(BUILD)/dns-fault.elf64: $(filter-out $(BUILD)/ip.o,$(OBJECTS)) $(BUILD)/ip-dns-fault.o $(BUILD)/dns-fault.o src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack $(filter %.o,$^) -o $@

$(BUILD)/dns-fault.elf: $(BUILD)/dns-fault.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

.PHONY: bench-ext2
bench-ext2: $(addprefix $(BUILD)/ext2-bench-,4.elf 16.elf 64.elf)
	bash tests/ext2_bench.sh "$(BUILD)"

$(BUILD)/ext2-bench.o: tests/ext2_bench.asm | $(BUILD)
	$(NASM) -f elf64 $< -o $@

$(BUILD)/vfs-bench-%.o: src/vfs.asm src/vfs_copy.inc src/vfs_df.inc src/vfs_read.inc src/vfs_transfer.inc src/vfs_output.inc src/vfs_move.inc src/vfs_namespace.inc src/volume.inc src/os_constants.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -DEXT_RANGE_BUFFER='($* * 1024)' $< -o $@

$(BUILD)/ext2-bench-%.elf64: $(BUILD)/vfs-bench-%.o $(BUILD)/ext2-bench.o $(filter-out $(BUILD)/vfs.o,$(OBJECTS)) src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack --wrap=ext_read_at $(filter %.o,$^) -o $@

$(BUILD)/ext2-bench-%.elf: $(BUILD)/ext2-bench-%.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

.PHONY: test-network-tap
test-network-tap: $(KERNEL)
	unshare --user --map-root-user --net bash tests/network_tap.sh "$(BUILD)"


$(BUILD)/ext2-fixture-BEFORE.o: EXT2_FLAGS := -DCUT=2
$(BUILD)/ext2-fixture-AFTER.o: EXT2_FLAGS := -DCUT=3
$(BUILD)/ext2-fixture-CUT4.o: EXT2_FLAGS := -DCUT=4
$(BUILD)/ext2-fixture-CUT5.o: EXT2_FLAGS := -DCUT=5
$(BUILD)/ext2-fixture-CUT6.o: EXT2_FLAGS := -DCUT=6

$(BUILD)/ext2-fixture-%.o: tests/ext2_fault.asm tests/block_range_fixture.inc | $(BUILD)
	$(NASM) -f elf64 -D$* $(EXT2_FLAGS) $< -o $@

$(BUILD)/ext2-fixture-%.elf64: $(BUILD)/ext2-fixture-%.o $(OBJECTS) src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack \
		--wrap=block_read --wrap=block_read_range --wrap=block_write --wrap=block_write_range --wrap=block_flush $(filter %.o,$^) -o $@

$(BUILD)/ext2-fixture-%.elf: $(BUILD)/ext2-fixture-%.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

.PHONY: bench-network
bench-network: $(KERNEL)
	unshare --user --map-root-user --net bash tests/network_bench.sh "$(BUILD)"

$(BUILD)/virtio-net-test.o: src/virtio_net.asm src/os_constants.inc src/virtio_pci.inc | $(BUILD)
	$(NASM) -f elf64 -Isrc/ -DTEST_VIRTIO_TX $< -o $@

$(BUILD)/virtio-queue.o: tests/virtio_queue.asm | $(BUILD)
	$(NASM) -f elf64 $< -o $@

$(BUILD)/virtio-queue.elf64: $(filter-out $(BUILD)/virtio_net.o,$(OBJECTS)) $(BUILD)/virtio-net-test.o $(BUILD)/virtio-queue.o src/linker.ld
	$(LD) -m elf_x86_64 -T src/linker.ld -z max-page-size=0x1000 -z noexecstack \
		--wrap=console_readline $(filter %.o,$^) -o $@

$(BUILD)/virtio-queue.elf: $(BUILD)/virtio-queue.elf64
	$(OBJCOPY) --strip-all -O elf32-i386 $< $@

$(BUILD)/pipe-fixture: tests/pipe_fixture.asm src/user_abi.inc | $(BUILD)
	$(NASM) -f bin -Isrc/ $< -o $@

test-pipe: $(KERNEL) $(BUILD)/hello $(BUILD)/hexdump $(BUILD)/pipe-fixture $(BUILD)/smp-fixture-pipe_low_memory.elf
	bash tests/pipe_boot.sh "$(BUILD)"

test-redirect: $(KERNEL) $(BUILD)/hello $(BUILD)/pipe-fixture
	bash tests/redirect_boot.sh "$(BUILD)"

endif
