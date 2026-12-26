# Virtual machine setup

## Run with libvirt

To create the guest, run these commands beside `baremetal-os.elf`. You need `virt-install`, access to `qemu:///system`, and an active file-based pool named `default`.

```sh
virsh -c qemu:///system vol-create-as default baremetal-os-kernel.elf \
  "$(stat -c %s baremetal-os.elf)" --format raw
virsh -c qemu:///system vol-upload --pool default baremetal-os-kernel.elf baremetal-os.elf
kernel_path=$(virsh -c qemu:///system vol-path --pool default baremetal-os-kernel.elf)
virt-install --connect qemu:///system --name baremetal-os --import \
  --virt-type kvm --machine pc --memory 64 --vcpus 1 --cpu host-passthrough \
  --osinfo generic --disk none --network none --memballoon model=none \
  --graphics spice,listen=none --video vga --serial pty \
  --boot "kernel=$kernel_path" --noautoconsole
```

Open the guest in Virtual Machine Manager or connect with `virsh -c qemu:///system console baremetal-os`. Press Enter for the prompt and `Ctrl+]` to detach. To start and connect in one step, use `virsh -c qemu:///system start baremetal-os --console`.

On QEMU i440fx or Q35 with SeaBIOS, use the ACPI power button for a clean shutdown or restart. The guest finishes the current command and flushes its disks before powering off. Libvirt restarts the guest after a reboot request.

```sh
virsh -c qemu:///system shutdown baremetal-os --mode acpi
virsh -c qemu:///system reboot baremetal-os --mode acpi
```

In raw QEMU, send `system_powerdown` through QMP or the monitor. To restart through QMP, launch with `-no-shutdown`, wait for the guest-initiated `SHUTDOWN` event, then send `system_reset` and `cont`. Force-off and immediate reset bypass disk cleanup. On OVMF, use the guest's `halt` and `reboot` commands.

### Update the kernel

Power off the guest. Check the kernel path in its saved configuration before replacing the ELF.

```sh
virsh -c qemu:///system dumpxml --inactive baremetal-os | grep '<kernel>'
```

From the directory containing the new `baremetal-os.elf`, create a volume sized for this build. The filename includes the first 16 characters of the SHA-256 checksum.

```sh
volume="baremetal-os-kernel-$(sha256sum baremetal-os.elf | cut -c1-16).elf"
virsh -c qemu:///system vol-create-as default "$volume" "$(stat -c %s baremetal-os.elf)" --format raw &&
  virsh -c qemu:///system vol-upload --pool default "$volume" baremetal-os.elf &&
  virsh -c qemu:///system vol-path --pool default "$volume"
```

Run `virsh -c qemu:///system edit baremetal-os` and replace only the path inside `<kernel>` with the printed path. After booting, run `version` in the guest. For a local build, compare the build ID with `build/build_id.inc` on the host.

## Boot the ISO in Proxmox VE

1. Upload `baremetal-os.iso` to storage that accepts **ISO Images**.
2. Create a VM with one vCPU and 64 MiB of RAM for SeaBIOS or 128 MiB for OVMF. Set its CD/DVD drive to boot the ISO first.
3. Open the VM console. **SeaBIOS** uses VGA. **OVMF** uses the framebuffer when GRUB supplies a supported mode.

For **OVMF**, disable Secure Boot and leave **Pre-Enroll keys** unchecked if you add an EFI disk. Use a socket-backed serial port and connect with `qm terminal VMID` if the display or PS/2 keyboard is unavailable. [Proxmox VM configuration](https://pve.proxmox.com/pve-docs/chapter-qm.html)

## PCI devices under UEFI

Both the ISO and the native loader support firmware-assigned PCI register
addresses above 4 GiB. The kernel uses uncached mappings for device registers
and keeps DMA buffers in low memory. Use modern VirtIO devices with
`disable-legacy=on` when configuring QEMU explicitly.

`make test-pci-mmio` transfers an application to a disposable VirtIO disk,
remounts the disk and runs the application. `make test-pci-mmio-full` runs
the same check on PC and Q35 with both network adapters across direct,
BIOS ISO, UEFI ISO and native UEFI boots.
