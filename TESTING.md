# Verification notes for 2027.1-1

Test platform - Arch-based Fluff Linux x86_64 VM, Qt 6.12.1, Kirigami 6.33, UDisks2 2.12.1 and Rust 1.100.1. The application used the live system bus. The original storage tests used loop images backed by a separate virtual data disk. Additional filesystem tests used disposable loop devices and a dedicated SanDisk USB drive.

## Filesystem coverage

Run `cargo test --release --locked -p drives-encrypt sparse_stress -- --ignored` on a Linux filesystem that supports sparse files up to 128 GiB. It creates private files, checks simulated allocation damage and repeats 96 exFAT resizes, checking size, volume ID, label and filesystem consistency. It requires exfatprogs and util-linux.

On disposable Linux loop images, create an 800 MiB GPT partition for each of ext2, ext3, ext4, Btrfs, XFS, FAT32, exFAT and NTFS. Write a sample file, unmount, check, repair, recheck and compare the file with its original. Verify Microsoft basic data for the last three and Linux filesystem for the others. Repeat those three portable formats on MBR and check for type 0x0c for FAT32 and 0x07 for exFAT and NTFS. Use a disposable copy for encryption and verify the original filesystem ID and file bytes after unlocking.

For XFS, exercise a shrink within the last allocation group, regrowth and refusal to remove the entire group. For exFAT, compare the full image before and after a read-only check that detects a missing allocation bit. Run repair and confirm a subsequent check succeeds and the files still match. Use a separate image to test an occupied tail and a proposed growth too large for the available FAT space.

The exFAT resize test repeats four shrink and grow cycles (16 changes) and checks the filesystem and identifiers after each change. The unit test `exfat_reprobe_requires_original_identity_and_layout` simulates UDisks temporarily dropping the filesystem type and UUID. A changed disk sequence, partition identity or layout must still prevent the partition table write.

## Resize validation

The opt-in `storage::tests::resize_round_trip` integration test needs a Linux test machine with UDisks privileges. Set `DRIVES_TEST_DIR` to a new, empty directory and `DRIVES_TEST_FS` to `ntfs`, `vfat`, `exfat`, `ext2`, `ext3`, `ext4`, `btrfs` or `xfs`. Place the release helpers beside the test executable. For exFAT and XFS the capability check also looks for the installed `drives-encrypt` helper. Run the test with `--ignored --exact storage::tests::resize_round_trip --nocapture`. It creates and detaches its own 1540 MiB loop image. Run standalone loop tests in separate empty directories. The privileged test calls the checker directly. The installed desktop uses polkit.

The NTFS test checks the file contents after every resize, confirms that the next resize is allowed, and compares the volume ID, partition ID, flags, type, position and neighboring partition. It also schedules a check on purpose and tests a simulated hibernation file. A successful result does not certify a Windows boot. Test bootability on a disposable Windows installation with a verified backup, including the EFI and recovery partitions, before relying on a system resize.

The QML resize test clicks free space and the neighboring partition and checks that the live preview never retargets the operation.

## Passed

- Rebooted two QEMU guests with locked disposable LUKS2 images. A temporary boot unit attached each backing image. Systemd used the Drives-generated configuration to unlock and mount the inner ext4 filesystem. One guest used a virtual TPM without a prompt. The other used a test agent to answer the systemd password request. Verified new boot IDs, filesystem UUIDs, marker files and unrelated Btrfs mounts. Compared the restored configuration files byte for byte after removing the test images.

- Saved an existing QEMU Btrfs mount by filesystem UUID through Partition Settings. Verified six changes to Auto mount and two unmount and remount cycles with one authorization. The folder and flags were unchanged, and the session helper exited with the window.
- Mounted five filesystems with identical labels through three cycles and verified distinct files at each path. Formatting one partition removed only its entry. Whole-drive formatting removed the remaining test entries.
- Tested password-based in-place encryption and decryption, and started a locked partition through a generated systemd mount unit with a virtual TPM. Verified file contents and compared both configuration files against their original contents after cleanup. This test runs without a reboot.

- Verified the KDE file picker with the native Qt widget application and Plasma integration. Attach and Restore opened the KDE Open dialog. New Image, Backup and Save Recovery Key opened the KDE Save dialog. Cancelled all five using simulated devices and a dummy key.
- Confirmed the root Samsung SSD appeared first with SMART data when UDisks left the namespace's drive link empty. A read-only inventory scan omitted ZRAM and left a sleeping HDD in standby with unchanged block I/O counters.
- Rust unit tests for valid and invalid sizes and passphrases, stale selections, read-only and system targets, mounted drives and 128 partition layout cases.
- 250 live inventory scans. The initial run took about 0.61 seconds on this VM.
- GPT initialization, partition creation, confirmed filesystem label edits, read-only GPT labels and deletion checks on both GPT copies, ext4 checking and repair, growing and shrinking an ext4 volume, mounting, file I/O and unmounting.
- Rejection of delete requests with a mismatched device path and legacy raw write benchmarks, plus refusal to overwrite an existing image.
- Three eject preparation cycles on a disposable loop image with mounted ext4 and FAT partitions. An open directory blocked a normal unmount each time. Eject retried the busy filesystem with force and released both partitions while the directory was still open. This test does not issue a physical eject command.
- Run `writable_encrypted_image` in a fresh `DRIVES_TEST_DIR` with `DRIVES_TEST_FS=ext4` or `DRIVES_TEST_FS=btrfs`. It alternates detaching a mounted encrypted volume and detaching an unlocked volume after an external unmount. Each reattachment checks that the partition is locked and reads back the previous edits after unlocking.
- `compressed_loop_session` detaches a raw image with two mounted filesystems and checks its compressed clone across eight cycles, alternating manual unmounts with automatic release.
- On the same disposable image, an invalid format request left both mounts intact. Formatting the mounted ext4 partition as FAT kept the other FAT partition mounted. After remounting the first partition, an incorrect deletion confirmation left both mounts intact. Confirming the correct partition unmounted and deleted it while the second partition stayed mounted with its test file readable. Formatting the drive then replaced GPT with an empty MBR table.
- A full three-pass benchmark on a mounted Btrfs data volume. All four workloads returned read and write results and 25 samples per measured run.
- Creation and removal of a temporary partition on disposable GPT and MBR images, including cancellation during I/O. Automatic mounting and release of existing ext4 and FAT volumes.
- The image round-trip test wrote a 266,240-byte payload, imaged the volume's entire virtual disk, deleted the partition, restored the image and compared the payload byte for byte.
- LUKS2 formatting, locking, passphrase change, rejection of the old passphrase, unlocking with the new one and relocking.
- The privileged VM TPM test uses a fresh temporary loop image. It verifies two password mount cycles, a fresh password request after relocking, refusal of stale and busy unmounts, TPM 2.0 token-only mounting with PCR 7, and recovery-key mounting through UDisks. It leaves the host's boot configuration unchanged. Desktop polkit authorization and physical TPM behavior need separate testing.
- Qt tests cover selecting an encrypted tile via its passive lock indicator, the Mount action and empty password field after unmount, and discarding a delayed password request when the selection changes. The focused tests ran in English, Hebrew and Arabic.
- MBR initialization and FAT, exFAT, NTFS, Btrfs and swap formatting. Sixteen read-only loop attachment and detachment cycles.
- Qt Quick tests for device and partition selection, removal, benchmark and SMART reports, cancellation, 20 operation dialogs at minimum size, exact path and passphrase confirmation, Hebrew and English editing, cursor movement, selection, wheel input on both axes, small wheel deltas, nested scrolling, bounds and synthetic touch dragging. The suite ran with English and Hebrew locales.
- Visual review of desktop and narrow layouts, partition menu and encrypted format dialog. A virtual KWin Wayland session exercised the live drive view. The isolated compositor used software rendering.
- Rust formatting and Clippy with warnings denied. Desktop file validation. Built the x86_64 Arch package with makepkg, extracted it and observed its Wayland window with the expected desktop application ID.

## Saved mount cleanup

On an isolated VM, use two disposable disks. Put two ext4 partitions on the first disk and a control partition on the second. Back up fstab and crypttab before testing. Rebuild the test layout for each operation. Check that UDisks reports the test entries before invoking Drives.

- Repeat partition deletion, partition formatting and drive initialization for UUID, LABEL, PARTUUID, PARTLABEL, a plain device path and links under /dev/disk/by-id, by-label, by-uuid, by-partlabel, by-partuuid and by-diskseq. Include several entries for one device, a mounted filesystem and an escaped space in a mount point.
- Compare fstab against the original test input with only the expected lines removed. Check comments, spacing, offline entries, ownership and permissions. Compare crypttab and the unrelated partition checksum. For single-partition operations, check the neighboring partition checksum too.
- Repeat with duplicate filesystem labels, filesystem UUIDs, GPT names and partition UUIDs. Include both an ambiguous source and a unique path on the target. Verify each operation succeeds, the ambiguous lines remain unchanged and only the unique target lines disappear.
- Repeat with two LUKS2 partitions and a separate encrypted control disk. Test locked, unlocked and mounted states. Compare both tables against expected bytes after each operation, including multiple tracked paths, password and TPM configuration, and legacy mapper paths while unlocked. Check that a cloned LUKS UUID preserves ambiguous mount and unlock rows. A confirmed disk operation must never be retried to handle a configuration failure.
- Restore the original configuration and compare both files byte for byte before removing the disposable disks.

## XZ images and unreadable sectors

- The ignored `mounted_boot_image_round_trip` test expects a disposable GPT `system.img` in `DRIVES_TEST_DIR`, with FAT32 EFI first and ext4 or BTRFS second. The root filesystem must contain `/proof` with the text `BOOT_PROOF`. The test modifies this fixture. It checks for a warning during a concurrent write, writes a new marker, captures both a partition and the whole disk while mounted, then applies the disk archive to a new loop image. Boot only `restored.img` in a separate UEFI VM and check for `MOUNTED_BACKUP` in `/proof`.
- The 384 MiB ext4 and BTRFS Linux fixtures both booted through UEFI after restoration. Both archives matched their restored ranges byte for byte. The clean captures used quiet mounted filesystems. A running system can still change mid-copy.
- The mount configuration test rejects a destination symlink into the source filesystem for both disk and partition backups on ext4, BTRFS and LUKS-backed ext4.

- Tested transfer estimates with a simulated initial burst and a sustained slowdown. A 128 MiB copy to a disposable VM loop device with a 12 MB/s bandwidth limit finished writing in about 6.1 seconds and passed a byte comparison. Canceling a separate copy after 920 ms stopped the worker at 943 ms, with the remaining bytes unchanged. The loop device can burst above its limit. These timings do not predict hardware cancellation latency.
- Offscreen tests in English and Hebrew covered progress at multiple window sizes, delayed estimates, the waiting state, recovery from a stall, repeated progress after cancellation and finalization.
- New disk and partition backups always use XZ. The tests cover suffix handling in typed paths and the KDE picker, raw and XZ input, disabled confirmations while checking a file, oversized or invalid input and the GitHub button in About. Focused checks passed in English and Hebrew.
- Compression tests checked a byte-for-byte round trip through the system XZ decoder, cancellation, a short source, a full destination and refusal to overwrite. The compressed device-mapper backups preserved the exact two-sector and 16-sector failure counts and every neighboring byte.
- 24 round trips covered raw, compressed, renamed and concatenated images across six sizes around sector and 4 MiB buffer boundaries. Tests also rejected damaged, truncated, empty, oversized, changed and misaligned input. Cancellation, short reads and destination write failures were checked separately.
- 120 simulated error patterns covered 512, 2048 and 4096-byte logical sectors. The opt-in `kernel_sector_errors` test used a read-only 8 MiB device-mapper fixture filled with 0x5a. Each error region started at sector 2048 or 8192. Set `DRIVES_FAULT_SOURCE` to its /dev/mapper/drives-fault-* path and `DRIVES_FAULT_LENGTH` to the length of each region in 512-byte sectors. Both the one-sector and eight-sector cases passed three consecutive times. The test checks every output byte and deletes the incomplete image.
- `xz_loop_round_trip` checked corrupt and oversized archives against an untouched disposable 16 MiB UDisks loop device. Apply followed by Create preserved the payload and trailing bytes. The VM reported a sleep and shutdown inhibitor during imaging and released it afterward.
- `read_only_image_sample` read the first 64 MiB of a SanDisk Cruzer Blade twice, compared the capture with the second read and verified an XZ round trip to a temporary file. This test opens `DRIVES_SAMPLE_SOURCE` read-only. Use private temporary storage. No USB writes or deliberate physical media damage were involved.
- The KDE offscreen runs passed 85 checks and 8 focused reruns. Set `QT_QPA_PLATFORMTHEME=kde`, `XDG_CURRENT_DESKTOP=KDE`, `QT_QUICK_CONTROLS_STYLE=org.kde.desktop` and `QT_QUICK_CONTROLS_HOVER_ENABLED=1`. Without the desktop integration, three hover, icon and font wrapping checks failed. The focused English and Hebrew runs exercised the image dialogs, stale size replies, path selection, validation and both read-error decisions.

## Check and Repair

Run `storage::tests::filesystem_maintenance` against a disposable loop image with a single unmounted partition. Set `DRIVES_TEST_IMAGE` to the backing file and place both matching helpers beside the test binary. Run in the test VM as root. Compare the entire partition checksum before and after a clean check. For a damaged fixture set `DRIVES_EXPECT_REPAIR=1`, then unset it for a second check. Compare the sample files with their originals. Cases include an incorrect ext4 file link count, a scheduled NTFS check and a missing exFAT root allocation bit.

## Removing encryption

Use a disposable 200 MiB GPT data partition with ext4. Keep the original UUID and checksums of several text files on another device. Encrypt it in place, open it via UDisks, mount under `/mnt` and compare the files. Keep the test mount outside protected system paths.

The ignored `storage::tests::remove_encryption` integration test needs the test executable beside its matching `drives-encrypt` helper and root access. Set `DRIVES_TEST_LUKS_UUID` to the unique outer UUID of the disposable LUKS2 partition and `DRIVES_TEST_PASSPHRASE` to a throwaway test password. For a TPM-enrolled fixture, also set `DRIVES_TEST_USE_TPM=1`. The test rejects an invalid target and an incorrect password before attempting decryption. It **removes encryption** on the selected fixture. Exercise both the mounted and locked cases.

Verify that the mapping and temporary header are gone, the UUID is unchanged and `e2fsck -fn` succeeds. Check the filesystem block count times block size against the partition size after reclaiming the standard 32 MiB reserve. Mount read-only and compare all original checksums.

## Existing partition encryption

- A release build and staged install on the dev VM passed 33 Rust tests and 65 UI tests. Six opt-in integration tests were skipped. The new menu and confirmation tests also ran under a Hebrew locale.
- The Rust helper rejected mounted loop devices. After clean unmounts it converted ext4 and Btrfs images, verified the original filesystem UUIDs and produced identical SHA-256 checksums for the test payloads after unlocking.
- A private mount namespace with disposable fstab and crypttab files verified the mapping, nofail and on-demand options. The virtual TPM unlocked the converted ext4 image without the recovery key. This did not exercise a real startup automount.
- A synthetic GPT disk with an EFI partition and a Btrfs root used the stock Fluff Linux GRUB layout. QEMU booted the generated initramfs directly, unlocked the root, mounted it and reached a disposable Rust PID 1. Software CPU emulation exceeded the initial device timeout, so the handoff test used an extended timeout. Firmware, GRUB execution and a complete desktop boot remain untested.
- A separate image with an unfamiliar OS marker used ordinary encryption via pkexec under an administrator test session. The marker and payload retained their checksums. No conversion was run on a physical drive or the VM's own system installation.

## Partition map stress test

Run `make stress-map` with the English and Hebrew locales installed. The test uses simulated drives in an offscreen Qt window and cannot issue storage operations. It exercises 11 partition counts from 1 to 128, partition sizes from 1 MiB to 16 TiB and 12 resize steps from the font-dependent minimum size to 2560 × 1440, including a return to the minimum size. Each sequence runs at 100%, 125%, 150% and 200% in both directions.

The checks cover label and icon bounds, paths, shared edges, selection, focus after resizing, expansion and collapse. A separate long-label case checks expansion when all tiles fit. Each locale and scale also runs 40 keyboard selections during resizing and checks that switching drives clears the expanded tile. The ordinary UI suite exercises synthetic wheel and touch events. Neither test measures physical input feel.

## Drive Settings

The Rust tests check all 16 capability combinations, optical and non-rotating media, value boundaries, changes to the saved configuration and preservation of other keys. Run the separate simulated UDisks test with `dbus-run-session -- cargo test --release --locked private_bus_settings_round_trip -- --ignored`. It uses a private session bus and checks 512 configuration updates without issuing ATA commands.

The KDE tests cover the 15 nonempty combinations, all 254 selectable timer codes, preservation of existing manufacturer-defined timers, keyboard and mouse interaction, cancelling edits, Apply during a scan, external changes and removal. The settings tests passed with en_US and he_IL at 100%, 125%, 150% and 200% scale. These are synthetic checks. Actual drive firmware behavior after applying settings requires a hardware test.

## HDD wake checks

Run these tests individually with UDisks authorization on an idle, unmounted test HDD in standby. Set `DRIVES_WAKE_SERIAL` to its exact serial number. Both tests wake the selected drive. Let it return to standby between tests.

- `cargo test --release storage::power::tests::wake_selected_hdd -- --ignored --exact` exercises the regular Wake Up action.
- `cargo test --release storage::power::tests::wake_selected_hdd_fallback -- --ignored --exact` skips the initial wake command to simulate a drive that stayed asleep. It checks the read-only 4 KiB fallback and verifies the final power state.

## Drives authorization

Use a disposable VM with an interactive Polkit agent. Check the installed package as a normal user. Running the development binary directly will use the distribution's usual authorization policy.

1. Launch two instances. Check that neither has a session on startup. Opening a dialog or scanning drives must not request authorization.
2. In the first instance, attach a private read-only test image under a policy that challenges loop setup. Expand Details and verify that the Drives prompt shows `com.flufflinux.drives`. Cancel the first prompt and verify no loop device was created. Try again and approve the session. Detach and repeat after the distribution's normal authorization timeout.
3. While the first instance is approved, check the UDisks `modify-system-configuration` decision for both processes without allowing interaction. Use the `udisks2` gettext domain and the original UDisks messages for adding, editing and removing fstab and crypttab entries and for cleanup during formatting. Only the approved instance should be allowed. Verify that a missing or unknown message, another domain, generic pkexec, access to configuration secrets and secure erase keep their original policy decisions. Do not execute those operations to check permissions.
4. Verify that changing media during the prompt cancels the retry. Keep explicit destructive confirmations and LUKS key entry independent of the session.
5. Check normal shutdown and forced exit with no operation in progress. The helper should exit and the new instance should have no approval. The empty file under /run carries no authorization by itself.

A VM-only test client exercised the application's challenge and retry logic through a terminal Polkit agent and a read-only 8 MiB loop image. The test helper was bound to that client's installed path. A second attach and detach succeeded 305 seconds after the first approval without an authentication agent. A second instance had no grant, and closing the pipe revoked the first instance's grant. The encryption helper rejected an invalid operation without being given a device. This check does not exercise a real TPM or the graphical KDE prompt.

## Still needs hardware or an isolated system test

- ATA and NVMe SMART data, self-tests and configuration, power states, physical hotplug, optical eject and actual USB power-off.
- Real touchscreen, touchpad and mouse feel. Small synthesized deltas are only a proxy for touchpad input.
- Interactive KDE Polkit prompts, changing the host's boot configuration, swap activation and ownership changes. The privileged loop test bypasses interactive polkit.
- Power interruption and failing media. The tests do not establish crash recovery or backup integrity on damaged drives.


## Concurrent operations

Run the ignored tests below on a disposable Linux VM with UDisks privileges. Compare the attached loop devices before and after each run.

- `parallel_loop_writes` applies one compressed image to separate loop devices, checks cancellation and byte boundaries, rejects a second writer and checks benchmark exclusivity.
- `parallel_mixed_operations` runs inventory scans, resize, mounted partition operations and temporary benchmark partition tests together. Set `DRIVES_TEST_DIR` to a fresh empty directory per run and repeat with `DRIVES_TEST_FS=ext4` and `DRIVES_TEST_FS=btrfs`.
- `storage::tests::loop_round_trip` uses a fresh `DRIVES_TEST_DIR` and checks the complete image lifecycle, including stale file rejection and 16 read-only attach/detach cycles.
