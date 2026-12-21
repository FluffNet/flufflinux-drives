# Fluff Linux Drives

A Qt 6 and Kirigami disk utility for Fluff Linux, inspired by [GNOME Disks](https://apps.gnome.org/DiskUtility/). Rust owns device discovery, validation, UDisks2 calls and disk I/O. CXX-Qt generates the bindings to the QML interface.

## Build and run

On Arch install Rust, base-devel, Qt 6 Base, Qt 6 Declarative, qt6-svg, qt6-wayland, kcoreaddons, kirigami, qqc2-desktop-style, breeze-icons and udisks2. Install cryptsetup and the filesystem utilities you plan to use. See [packaging/PKGBUILD](packaging/PKGBUILD) for the package names. Run in a desktop session with a polkit agent.

```sh
make build
target/release/flufflinux-drives
```

Run as your desktop user. UDisks2 handles privileged operations through the system bus. To build a local Arch package from the checkout, run `cd packaging && makepkg`. To stage an install, use `make install DESTDIR="$PWD/staging"` after building.

## Using Drives

The list updates automatically when UDisks2 reports a drive, media, partition or mount change. Drives keeps your selection when possible. If the target of an open operation dialog disappears or changes, Drives closes the dialog so you can review the new layout.

Use the information button beside **Drives** in the sidebar header for **About Drives**, or run `flufflinux-drives --version`. Drives uses the SSD and MMC badges from fluffinstall and shares its USB artwork across USB and generic removable drives.

Select a disk on the left and a region in its volume map. The top menu acts on the whole disk. The gear beneath the map acts on the selected volume. A plus button appears for unallocated space. The selected partition uses a solid desktop highlight color. Available space appears in the details below the map.

Capacity labels and benchmark speeds use the KDE size-unit preference, with GiB and MiB by default. Creation and resize fields accept whole MiB for alignment and show the equivalent size in your preferred units. On narrow screens use the back button to return to the device list.

- **Disk images** - Use the **+** menu in the sidebar to create a sparse image (Ctrl+N) or attach a raw image (Ctrl+O). Existing images attach read-only by default. Create or restore an image of an idle disk or partition from its menu.
- **Volumes** - Create GPT or MBR partition tables, create and format partitions, edit names, types and flags, mount or unmount, manage swap, change labels and ownership, and check or repair supported filesystems.
- **Encryption** - Create LUKS2 filesystems, lock and unlock, or change the passphrase. Unlocked mappings appear as separate devices. Unmount the cleartext filesystem before locking the parent.
- **Configuration** - Edit fstab and crypttab entries through UDisks2. Multiple entries and managed key files require manual administration. Review boot settings carefully before applying changes.
- **Diagnostics** - Run direct I/O read and access-time benchmarks. The optional write test requires exclusive access and writes each sample back to its original location. Hardware-dependent controls include SMART data, self-tests, ATA configuration, standby, wake, eject and power-off.

## Data safety and limits

Back up important data before modifying a disk. Confirm the device path in destructive dialogs. Before dispatch, the backend checks the selection against a fresh device snapshot, including disk sequence, serial, partition layout and mount state. It rejects busy targets for offline operations. Unmount, deactivate swap or lock dependent volumes first. Device removal or power loss during a multi-step operation can still cause damage.

Image restore writes raw sectors and leaves any trailing space unchanged. Interrupted copies leave partial destinations. Existing backup files are never overwritten. The supported resize workflow is offline ext2/3/4 partition and filesystem resize. Shrinking reduces the filesystem before the partition. Growing extends the partition first. A failed second step can leave unused space.

This is an initial implementation. It does not cover every GNOME Disks workflow. Compressed images, automatic key-file storage and general online resizing are outside this version. The interface is in English and follows the system layout direction.

## Verification

```sh
make check
cargo clippy --release --locked --all-targets -- -D warnings
cargo test --release --locked stress_inventory -- --ignored --nocapture
LANG=he_IL.UTF-8 make ui-test
```

The normal tests use synthetic data. The ignored inventory stress test reads the live UDisks object tree 250 times. The separate ignored `loop_round_trip` test requires UDisks permissions, a new private directory supplied via `DRIVES_TEST_DIR`, loop device support and the relevant filesystem utilities. It creates its own image and checks the loop backing path before every change. Never run the GUI as root.

See [the verification notes](TESTING.md) for the tested environment and outstanding hardware checks.
