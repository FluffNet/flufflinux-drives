# Verification notes for 0.1.0

Test platform - Arch-based Fluff Linux x86_64 VM, Qt 6.12.1, Kirigami 6.33, UDisks2 2.12.1 and Rust 1.100.1. The application used the live system bus. All destructive storage tests ran against loop images backed by a separate mounted virtual data disk.

## Passed

- Rust unit tests for valid and invalid sizes and passphrases, stale selections, read-only and system targets, mounted drives and 128 partition layout cases.
- 250 live inventory scans. The initial run took about 0.61 seconds on this VM.
- GPT initialization, partition creation, label and partition name edits, ext4 checking and repair, growing and shrinking an ext4 volume, mounting, file I/O and unmounting.
- Rejection of delete and write benchmark requests while mounted, plus refusal to overwrite an existing image.
- 60 direct read samples, 50 write samples and random access measurements. The test wrote a 266,240-byte payload, imaged the volume's entire virtual disk, deleted the partition, restored the image and compared the payload byte for byte.
- LUKS2 formatting, locking, passphrase change, rejection of the old passphrase, unlocking with the new one and relocking.
- MBR initialization and FAT, exFAT, NTFS, Btrfs and swap formatting. Sixteen read-only loop attachment and detachment cycles.
- Qt Quick tests for device and partition selection, removal, benchmark and SMART reports, cancellation, 20 operation dialogs at minimum size, exact path and passphrase confirmation, Hebrew and English editing, cursor movement, selection, wheel input on both axes, small wheel deltas, nested scrolling, bounds and synthetic touch dragging. The suite ran with English and Hebrew locales.
- Visual review of desktop and narrow layouts, partition menu and encrypted format dialog. A virtual KWin Wayland session exercised the live drive view. The isolated compositor used software rendering.
- Rust formatting and Clippy with warnings denied. Desktop file validation. Built the x86_64 Arch package with makepkg, extracted it and observed its Wayland window with the expected desktop application ID.

## Still needs hardware or an isolated system test

- ATA and NVMe SMART data, self-tests and configuration, power states, physical hotplug, optical eject and actual USB power-off.
- Real touchscreen, touchpad and mouse feel. Small synthesized deltas are only a proxy for touchpad input.
- Interactive polkit prompts, changing the host's boot configuration, swap activation and ownership changes. The privileged loop test bypasses interactive polkit.
- Power interruption and failing media. The tests do not establish crash recovery or backup integrity on damaged drives.
