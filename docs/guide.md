# Drives user guide

[Back to Drives](../README.md) | [Verification notes](../TESTING.md)

## Find a drive or partition

The list updates automatically when UDisks2 reports a drive, media, partition or mount change. Drives keeps your selection when possible. If the target of an open operation dialog disappears or changes, Drives closes the dialog so you can review the new layout.

Use the information button beside **Drives** in the sidebar header for **About Drives**, or run `flufflinux-drives --version`. **GitHub Page** opens the Drives repository in your browser. Drives uses the SSD and MMC badges from fluffinstall and shares its USB artwork across USB and generic removable drives.

Select a drive in the sidebar, then choose a partition under **Drive overview**. The top menu acts on the entire drive. **Partition options** beneath the map applies to the selected partition. A plus button appears for unallocated space. The selected partition uses the desktop highlight color.

On crowded maps, click a partition to widen its tile. Click it again to collapse it, or select another partition to move the extra space. If all partitions fit but a label is shortened, clicking it uses available space from the other tiles. This changes only the display. Scroll horizontally to reach partitions outside the view.

The padlock shows whether an encrypted partition is locked. Choose **Mount** to unlock and mount it in one step. Drives tries the TPM when configured on this computer and otherwise asks for a password or recovery key. **Unmount** locks the partition again. Close open files if it is busy. Drives does not save your password. Encrypted swap stays inactive until you choose **Activate Swap** and locks again when deactivated.

For a mounted partition, the **Size** row uses the capacity shown in the drive overview. Used space includes bytes outside the filesystem's data area, such as FAT tables and encryption headers. Free space is the amount the filesystem makes available to the user. Reserved blocks can make used and available space add up to less than the total. If a filesystem spans more space than the selected partition, the bar uses the filesystem's total. When usage is unavailable, the row shows only the partition size. Drives does not mount partitions to collect usage data.

Capacity labels use the KDE size-unit preference, with GiB and MiB by default. Creation and resize fields accept whole MiB for alignment and show the equivalent size in your preferred units. The drive list stays beside the details pane. Drives opens at its minimum size of at least 842 × 666 logical pixels, excluding window decorations. The sidebar expands for larger desktop fonts. The root drive appears first, and Advanced Settings manages ZRAM separately.

## Mounting and ejecting

- **Mount** - Press the play button to mount the selected filesystem directly. KDE handles authentication if required by the system. Automatic benchmark mounts never request interactive authorization.
- **Auto mount** - Drives selects this by default when creating an internal ext4 or BTRFS partition. It mounts the new filesystem immediately and configures it for startup. The folder name comes from the filesystem label, then the manufacturer, model or filesystem UUID, in that order. Password-encrypted partitions can prompt at startup. Uncheck **Auto mount** to skip both steps.
- **Unmount Partition** - Select a mounted partition and press the stop button. Check the device and mount path, then choose **Unmount**. If the partition is busy, close files or apps using it and try again. Encrypted partitions unmount and lock in one step.
- **Mount settings** - In **Partition Settings**, open **Mount** and enable **Auto mount**. Choose a folder such as `/mnt/Projects`, `/mnt/sandisk` or `/mnt/cruzerblade`. Drives saves the filesystem UUID in `fstab` for every folder choice. For encrypted partitions, the LUKS UUID in `crypttab` identifies the device to unlock first. Existing entries keep their saved identifiers until edited. Turning off auto mount disables startup mounting without unmounting the current filesystem.
- **Mount flags** - New partitions use the default flags. To customize them, open **Partition Settings** > **Mount** and expand **Mount flags** with **Auto mount** enabled. Edit the comma-separated defaults or the flags saved for that mount point. Clearing the field uses `defaults`. Collapsing the editor keeps your edits. Changes to an existing mount take effect the next time it mounts. Drives preserves its own tracking options separately.
- **Duplicate labels** - Two filesystems named `Projects` can mount at `/mnt/Projects` and `/mnt/Projects2`. Each has its own UUID. Drives reserves existing folders, including empty ones. When saving auto mount settings, Drives requires a unique filesystem UUID and a clear owner for any entry it changes. Passive scans leave system files alone.
- **Multiple mount points** - Choose a path under **Saved Mount** to edit that entry. Apply changes before switching to another path. Each entry keeps its own startup setting. If several entries point to the exact same directory, Drives blocks edits to that directory. Before renaming a filesystem with multiple label-based entries, save each entry by UUID.
- **Btrfs mounts** - Drives requests `compress=zstd:3,noatime` and adds `nossd` on mechanical drives. The same defaults apply to temporary benchmark mounts and new custom mount settings. Existing fstab entries take precedence. For a directly unlocked LUKS partition, Drives checks the physical drive's rotation information.
- **Eject** - Drives unmounts filesystems, deactivates swap and locks encrypted partitions on the selected media. It ejects the media, then powers off the same drive when supported. External disks that only support power-off go straight to that step. Optical drives, SD/MMC readers and devices sharing power with another drive stay connected. Reconnect a powered-off USB drive to use it again. Save open files before ejecting. If a filesystem is busy, Drives checks that it still has the same device and mount points, then retries with a forced unmount.

- **Configuration** - When deleting or formatting a partition, Drives removes mount and unlock entries it can identify in `fstab` and `crypttab`. Formatting an entire drive includes all its partitions. If an entry could belong to another partition, Drives leaves that entry in place and proceeds with the confirmed operation. Older mounts inside a locked container may lack the parent identifier needed for cleanup. Existing mount folders stay in place. Multiple unlock entries and managed key files require manual administration.

## Creating and formatting partitions

- **Partitions** - Create GPT or MBR partition tables, create and format partitions, edit types and flags, mount or unmount, manage swap, change labels and ownership, and check or repair supported filesystems.

Back up important data before modifying a disk. **Format Drive** lets you choose GPT, MBR or no partition table. Review the model, capacity and device path, then select **Yes** and click **Format**. This affects every partition on the drive. Changing the partition table selection or overwrite option resets the answer to **No**.

**Partition Settings** groups the available tools into Partition, Filesystem, Mount and Encryption tabs. Select a tool to edit one setting or run one operation. Switching tools discards unsaved input and clears confirmations. If a tool requires an unmounted partition, the dialog explains why it is unavailable.

**Format Partition** shows the current partition, preselects a filesystem and keeps the current label editable. Select **Yes** and then **Format** to proceed. Editing any format option resets the answer to **No**.

- Internal SSDs and HDDs default to Btrfs when available and large enough. Create Partition and Format Partition use `--data=single --metadata=dup` on rotating drives, including USB and removable HDDs. Drives checks the kernel rotation flag and UDisks RPM independently of the displayed icon. Btrfs selects its SSD optimizations at mount time. Both metadata copies live on the same drive.
- External drives and SD cards default to FAT32 for partitions up to and including 32 GiB and exFAT for larger partitions. You can still choose FAT32 up to 4,294,967,295 logical sectors per partition. On very small partitions the FAT tool selects a suitable FAT variant. FAT32 limits individual files to less than 4 GiB.
- You can change the selection. Drives only offers installed formatters and falls back to another available filesystem if necessary.

The partition details show **GPT Label** only when one is present. When the filesystem has no label, the editor shows the existing GPT name in gray. Editing the filesystem label also updates an existing GPT name, including on an unlocked encrypted partition. Drives leaves unnamed GPT entries unnamed. Mount Options saves changes with **Apply**. When an automatic mount folder follows the filesystem label, Drives previews the new path before you confirm a rename. It adds a number if the name is taken. The saved mount uses the filesystem UUID. An active mount keeps its current path until the next mount.

### Deleting partitions and replacing partition tables

**Delete Partition** opens with **No** selected. Check the filesystem label, size, filesystem, device path and parent drive before selecting **Yes** and clicking **Delete**. Drives requests a forced unmount of the selected partition and releases its dependencies first. If that fails or the drive layout changes, deletion stops.

After you confirm formatting, Drives requests forced unmounts, deactivates swap and locks encrypted partitions on the target. **Format Drive** affects the entire drive. **Format Partition** releases only the selected partition and its dependencies. Save any open files first. If a partition cannot be released, formatting stops and previously released partitions may remain offline.

Before dispatch, the backend checks the selection against a fresh device snapshot, including disk sequence, serial, partition layout and mount state. Other offline operations such as resizing still require an idle target. Device removal or power loss during a multi-step operation can cause damage.

## Resizing partitions

Select a partition and choose **Resize** in its options menu. The preview tracks the new size and adjacent free space. Confirm the size before applying it. Back up important files first.

Drives checks UDisks capabilities and the current mount state. Supported cases include unmounted ext2/3/4, FAT32, exFAT, XFS and NTFS, mounted single-device Btrfs, and online growth for supported ext and XFS filesystems. Only whole-MiB aligned partitions are eligible. Growth requires contiguous free space immediately after the partition. The filesystem tools can reject a shrink if the remaining space is insufficient. System, encrypted, read-only, extended and logical partitions are excluded.

For exFAT, Drives validates both boot regions, the allocation bitmap and its cluster chain. The resize tool supports clean, single-FAT layouts with a contiguous bitmap up to 64 MiB. It keeps the start of the data area fixed. Shrinking requires an unused tail. Growth requires room for the enlarged FAT and bitmap. If the requested size would move user data, choose a smaller change.

Shrinking XFS is experimental. Drives uses the system XFS tools in a private mount, checks that the new size fits inside the last allocation group and verifies the result before reducing the partition. Unsupported kernels or layouts can reject the request. The same restriction applies when making room for encryption.

Before resizing NTFS, fully shut down Windows and unmount the partition. Drives uses ntfs-3g to check for hibernation and pending Windows checks. It verifies the volume serial and both boot sectors, keeps the start offset fixed, and runs UDisks repair after a successful resize. If Windows needs to check the filesystem, run `chkdsk /f` from Windows before retrying. Linux checks cannot guarantee that Windows will boot.

Drives shrinks the filesystem before reducing its partition and expands the partition before growing the filesystem. A failed second step can leave unused space.

## Checking and repairing filesystems

Unmount the partition yourself before using **Check and Repair**. Drives leaves mounted filesystems alone. If it finds errors on an unmounted filesystem, it attempts a repair and checks again. Repairs can change or remove damaged files. Read-only partitions offer **Check** only. On eligible exFAT partitions Drives additionally checks the allocation bits for the root directory and bitmap. Back up important data first. Linux repair tools cannot fix every kind of damage.

On NTFS partitions, Drives also checks for the dirty flag and an unclean unmount. If needed, **Check and Repair** requests a repair through UDisks (`ntfsfix -d`), then checks that the flag has cleared. Repair can reset the NTFS journal. If Windows is hibernated, resume Windows and shut it down fully before trying again.

## Encryption

- **Encryption** - In **Format Partition** or **Create Partition**, open **Encryption** to configure LUKS2. Encryption starts off. After you enable it, internal drives default to TPM 2.0 where available. Portable drives default to a password. **Apply** stages the choice until you confirm formatting or creation. **Cancel** keeps your previous choice.
- **Encrypt Partition** - Add LUKS2 to a single-device Btrfs, ext2/3/4, XFS, FAT32, exFAT or NTFS partition. The minimum is 128 MiB for ext2/3/4 and exFAT, and 320 MiB for the other filesystems. The filesystem must have room to shrink. XFS may need at least 332 MiB. Back up your files and keep the computer on external power. Close open files, choose **Drive encryption**, save the recovery key separately if using TPM, then choose **Yes** and **Encrypt**. Drives unmounts cleanly, checks the filesystem, reserves 32 MiB at its end and uses cryptsetup in place. The filesystem UUID stays the same. If interrupted, preserve the key and check the LUKS2 conversion state before attempting recovery. Never format the interrupted partition.
- **Decrypt Partition** - In **Partition Settings** open **Encryption** and choose **Decrypt** for a LUKS2 data partition. Back up your files first. Drives verifies TPM access again or asks for the password or recovery key before unmounting. Close open files first. Decryption cannot be cancelled from Drives. It preserves the filesystem UUID and reclaims the standard 32 MiB reserve on clean, MiB-aligned ext2/3/4 partitions. Other filesystems keep their inner size. If interrupted, keep the recovery header in `/var/lib/flufflinux-drives` and your unlock key. Running system mounts, custom key files and multiple unlock entries are excluded.

TPM mode requires a saved recovery key. Store it separately from the partition being formatted. Drives uses the same TPM policy as fluffinstall (PCR 7), then asks UDisks to configure automatic unlock at startup in `/etc/crypttab`. This does not mount the filesystem. For manual mounts the desktop app recognizes the `tpm2-device` option in that configuration. System policy may require authorization to open the mapping. If TPM unlock is unavailable, use the recovery key.

### Startup and in-place encryption

Install the package on the system running Drives. The desktop app uses polkit to launch the packaged Rust helper at `/usr/lib/flufflinux-drives/drives-encrypt`. It needs cryptsetup, util-linux and the filesystem's own tools. The secret travels through standard input. Mounted partitions must unmount without force. For a single recognized fstab entry, Drives keeps the mount point and options and configures a matching crypttab mapping. On-demand mounts keep their on-demand behavior. Password mode may prompt during startup or first access.

FAT32, exFAT and NTFS conversion is for data partitions. Drives checks for EFI, Windows boot and recovery files before converting. Windows and macOS need additional software to unlock LUKS2. Keep a separate backup and test it before converting.

To encrypt the root partition, restart the computer in a recovery environment or a Fluff Linux Live session. Leave the installed system's EFI partition unmounted. Select the root partition and use **Encrypt Partition** as usual. Only the selected partition is encrypted. Separate swap, EFI and other filesystems remain unchanged.

Drives recognizes the stock Fluff Linux systemd and mkinitcpio layout with GRUB, a UUID-based root and a separate FAT EFI partition mounted at /boot on the same drive. It uses the installed kernel and modules with the mkinitcpio tools in your recovery environment or Fluff Linux Live session, prepares the boot image, adds the early unlock configuration and saves the original image as `initramfs-linux.img.before-drives`. Make sure you can return to the recovery environment or Fluff Linux Live session if needed. If automatic boot setup is unavailable, ordinary encryption still runs and the installed system may need manual early unlock configuration before it can start. Read the completion message before rebooting.

## Disk and partition images

Use the **+** menu in the sidebar to work with an image as a drive.

- **New Disk Image** (Ctrl+N) creates and attaches a writable `.img` file. The size slider uses the free space in the destination folder. The file is sparse, so it grows as you write to it. You can create encrypted partitions inside it. Changes go directly to the same file, which stays in place when you detach it. Use **Clone Disk Image** to save a separate compressed copy.
- **Attach Disk Image** (Ctrl+O) opens raw and XZ-compressed images. Raw images open read-only by default. Clear **Attach read-only** to allow changes to a raw file. An XZ archive always opens read-only. Drives decompresses it into temporary storage in your cache before attaching it. Large images can take time and need up to their expanded size in free space. Detaching releases that storage. Use **Mount** and **Unmount** in the drive overview for partitions inside the image. Their Partition Settings omit the **Mount** tab for startup configuration.
- **Detach Disk Image** - Save open files, then select the eject icon and choose **Detach**. Drives unmounts the image’s partitions, stops active swap and locks unlocked partitions before detaching the image. An unlocked partition that is already unmounted only needs to be locked. Detach uses the same busy filesystem retry as Eject. If a program still holds an encrypted device open and prevents locking, close it and try again.

Use **Clone Disk Image** on an attached image to save a separate compressed copy of its contents.

**Create Disk Image** saves a mounted or unmounted drive, including the running system drive, as an XZ-compressed backup (`.img.xz`). **Apply Disk Image** accepts raw and XZ-compressed images. For a single partition, choose **Create Partition Image** or **Apply Partition Image** directly above **Format Partition** in the partition menu.

**Create** reads the source without unmounting it and streams all sectors into an XZ file. Drives then decodes the saved image to check the XZ checksums and original byte count. Neither step needs an uncompressed temporary file. Encrypted or already compressed content may take up about as much space as the original.

**System backups** - Choose **Create Disk Image** for the whole drive, including its partition table and any EFI partition on that drive. Save the image on another physical drive. If your system spans multiple drives, back up each separately. Keep images private because they can include swap and deleted files.

For a consistent backup, start your computer in a recovery environment or a Fluff Linux Live session. Leave the source partitions unmounted with swap inactive. During a live backup Drives requests a flush of accessible mounted filesystems and checks for writes and discards during capture. A running system can still change mid-copy. Even if the XZ check passes, a live image may contain inconsistent files or fail to boot. If Drives detects changes, repeat the backup offline. **Apply** still requires an idle, writable target outside the running system.

Drives retries failed reads down to the logical sector size. Unreadable sectors become zeros at their original offsets. The final warning reports the affected sector count, bytes and percentage. You can keep or delete the incomplete image. Other errors and cancellation stop the copy and trigger cleanup of the new file. Existing backup files are never overwritten.

### Applying an image

To write the same image to several drives, start **Apply Disk Image** on each destination and confirm each one separately. The writes run in parallel. Select a drive to see its progress or cancel just that write. Keep the source image available until all writes finish.

Drives runs one operation at a time per physical drive, including all its partitions and unlocked volumes. Operations on separate drives can overlap. Benchmarks run one at a time across all drives. Changes to shared startup mount settings may also wait for each other.

**Apply** keeps **Yes**, **No** and **Apply** disabled until the selected image passes the size and alignment checks. If it is too large, the dialog shows how much it exceeds the capacity. Selecting a different file resets confirmation. For XZ files, Drives uses the size after decompression. It verifies the entire XZ stream before opening the target for writing, then streams the image directly to the device. This takes two passes and requires no extracted temporary file. Decoder memory is limited to 512 MiB. Images must end on a logical sector boundary. Applying an image replaces the first image-sized region and leaves trailing bytes unchanged.

Image progress shows the percentage, recent speed and estimated time left for the current phase. Apply counts writes after Linux flushes each batch of up to 4 MiB. If progress stalls, the estimate disappears until data starts moving again. **Cancel** requests a stop after any write already in progress. Wait for the operation to end before removing the drive. Canceling after writing starts leaves an incomplete image on the destination.

## Drive health

- **Drive Health Status** - Open the drive menu or select **Check Drive Health** beside a warning. On SSDs, **Tolerance** shows the estimated percentage of rated endurance left. Wear alone gives a warning at 20% and becomes critical at 10%. SMART faults and temperature alerts can raise the severity independently. On HDDs, **Bad sectors** appears with the drive details and includes remapped sectors. Pending, uncorrectable or unclassified bad sectors trigger warnings. The report uses cached UDisks data and only shows measurements the hardware exposes.
- **Bad sectors** - A positive total also appears above the individual SMART attributes. The total highlights unresolved sectors and alerts on the contributing attributes. Other warnings, such as a failed self-test, leave the count unchanged.
- **SMART self-tests** - In **Drive Health Status**, choose **Short** or **Extended** and select **Start Test**. While the test runs, you can stop it and see progress if the drive reports it. Drives saves the observation date locally when it sees a test finish on an identifiable drive. UDisks does not provide a calendar date for older tests, and a success status can also mean no test has run. Drives does not schedule tests.
- **Diagnostics** - Choose **Benchmark Drive** from the drive menu to measure read and write performance. Hardware-dependent controls include SMART data, ATA configuration, standby, wake, eject and power-off.

## Benchmark Drive

Select a drive and click **Start Benchmark**. The default test follows the [CrystalDiskMark 9 workloads](https://crystalmark.info/en/software/crystaldiskmark/crystaldiskmark-main-menu/) using Linux direct asynchronous I/O. It measures 1 MiB sequential transfers at queue depths 8 and 1, then 4 KiB random transfers at depths 32 and 1, using one thread. It runs reads before writes. Scores can differ from Windows DiskSpd.

Each test uses a 1 GiB file by default, one unscored warm-up, three 5-second passes and a 5-second interval between tests. The table shows the highest throughput and IOPS or the lowest mean latency. MB/s and GB/s are decimal. Open the graph beside a row to see all measured runs with a vertical line at each start. Select one run to inspect it separately, or hover over the graph to read individual 200 ms samples. The settings menu includes NVMe and flash presets, performance profiles and optional mixed I/O.

Drives tries suitable writable mounts on the selected disk first. It can temporarily mount eligible filesystems through UDisks2, including a single saved data mount under `/mnt`, `/media` or `/run/media`. It needs direct I/O support, room for the file plus 64 MiB and a writable directory on that filesystem. For root-owned filesystems, a private writable `.flufflinux-drives` directory at the mount root works. The file has no directory entry during the test. On completion, cancellation or error, Drives closes the file and requests a forced unmount only for a mount it created and can still identify. Existing mounts stay open.

If no existing filesystem works, Drives can create a temporary ext4 partition in one contiguous unallocated region on an idle, non-system GPT or MBR drive. This requires e2fsprogs and UDisks permission. It checks the partition layout against the kernel before creation and verifies the temporary partition's identity before deleting it. A crash, disconnect or failed authorization can leave a partition labeled `Drives` followed by eight hex digits. Inspect it before taking any action. Drives never initializes a disk, resizes a partition or asks to unlock an encrypted partition for a benchmark. Without a writable test area, the default benchmark falls back to direct reads only. Choosing **Read only** skips mounting, test-file and partition creation.

## Limitations

This version does not cover every GNOME Disks workflow. Direct attachment of compressed images, automatic key-file storage and general online resizing are outside this version.

## Administrator approval

The packaged application first asks UDisks to perform an operation as the desktop user without prompting. When Drives needs administrator approval, it requests the Polkit action `com.flufflinux.drives`. Approval covers all drives in the window, including newly attached ones. Close Drives to revoke the approval. Minimizing the window keeps it active. Confirmations and encrypted partition keys are still required where applicable.

The installed session helper holds a kernel lock while the original process and its private pipe are alive. It cannot execute commands. The packaged Polkit rule covers specific storage actions, including adding, changing and removing mount and unlock entries in fstab and crypttab, and cleaning up those settings during formatting. It does not authorize reading configuration secrets, generic pkexec, sudo, other applications or other Drives instances. Unrecognized requests and development builds outside /usr/bin use normal system policy.

### Btrfs mount policy

The package installs `80-flufflinux-drives-btrfs.rules`. Stock UDisks 2.12.1 omits `nossd` from its Btrfs allowlist. The rule permits this option for rotating media and dm-crypt mappings, including requests from other UDisks clients. It does not set mount defaults or change authorization. It skips systems with `/etc/udisks2/mount_options.conf` and devices with an existing Btrfs allowlist override. If UDisks rejects the option, Drives retries with `compress=zstd:3,noatime` and leaves rotation detection to Btrfs.

## Development

A Qt 6 and Kirigami disk utility for Fluff Linux, inspired by [GNOME Disks](https://apps.gnome.org/DiskUtility/). Rust owns device discovery, validation, UDisks2 calls and disk I/O. CXX-Qt generates the bindings to the QML interface.

### Build and run

On Arch install Rust, base-devel, Qt 6 Base, Qt 6 Declarative, qt6-tools, qt6-svg, qt6-wayland, kcoreaddons, kirigami, qqc2-desktop-style, breeze-icons, udisks2 and xz. The Arch package requires cryptsetup, libblockdev-fs and the native tools for all eight filesystem choices. See [packaging/PKGBUILD](../packaging/PKGBUILD) for the package names. Run in a desktop session with a polkit agent.

```sh
make build
target/release/flufflinux-drives
```

Run as your desktop user. UDisks2 handles privileged operations through the system bus. Run `make fakeroot` from the repository root to [stage the package](../README.md#packaging) with its metadata.

### Translations

Drives follows the desktop language. The 96 language and script choices and 172 regional locales are listed in [the locale list](../data/i18n/locales.txt). English uses the source text. Swiss German and Brazilian Portuguese have regional catalogs. Update each interface catalog with `/usr/lib/qt6/bin/lupdate qml -locations none -ts data/i18n/drives_CODE.ts`, replacing CODE with the catalog name. Keep storage messages and SMART names in `storage_*.ts`. The build combines each pair. External utility diagnostics and manufacturer-specific identifiers can retain their original language.

Run `make check-languages` to test every translated catalog with simulated drives. Run `make check-locales` for German, Hebrew and Japanese at four scale factors. Install the corresponding fonts and UTF-8 locales for rendering tests. New machine-assisted translations need native-speaker review, particularly for storage warnings and recovery instructions.

### Verification

```sh
make check
cargo clippy --release --locked --all-targets -- -D warnings
cargo test --release --locked stress_inventory -- --ignored --nocapture
LANG=he_IL.UTF-8 make ui-test
```

The normal tests use synthetic data. The ignored inventory stress test reads the live UDisks object tree 250 times. The separate ignored `loop_round_trip` test requires UDisks permissions, a new private directory supplied via `DRIVES_TEST_DIR`, loop device support and the relevant filesystem utilities. It creates its own image and checks the loop backing path before every change. The ignored `benchmark_temporary_partition` test uses the same setup to exercise partition cleanup and automatic mounting. The ignored `timed_scratch` test runs a full benchmark using an existing writable filesystem on the non-system drive named by `DRIVES_TEST_DEVICE`. Never run the GUI as root.

See [the verification notes](../TESTING.md) for the tested environment and outstanding hardware checks.
