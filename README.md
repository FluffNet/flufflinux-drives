# Fluff Linux Drives

Drives is a disk utility for Fluff Linux. See how a drive is laid out, manage encrypted partitions, make disk images and check drive health from one window.

[User guide](docs/guide.md) | [Build and run](#build-and-run) | [Packaging](#packaging) | [Testing](TESTING.md)

![Drives showing a Samsung NVMe drive with EFI, Fluff Linux and Projects partitions](screenshots/overview.png)

Choose a drive in the sidebar to see its partition map. The menu in the upper corner acts on the **whole drive**. Select a partition to see its usage, mount point and controls below the map. Select free space to create a partition.

## Preview a resize

Open **Partition options** and choose **Resize**. Move the slider or enter an exact size to see the proposed layout before you confirm. Here, shrinking **Projects** from 418.5 GiB to 256 GiB would leave 162.5 GiB free beside it.

![Resize preview showing free space to the right of Projects](screenshots/resize.png)

Back up important files before resizing. [Check the requirements for your filesystem](docs/guide.md#resizing-partitions).

## Mount, encrypt and back up

- **[Auto mount](docs/guide.md#mounting-and-ejecting)** gives a partition a familiar path such as `/mnt/Projects`. Drives uses the filesystem UUID at startup, so two partitions can share a label and still mount in separate folders.
- **[Encryption](docs/guide.md#encryption)** keeps a LUKS2 partition and its filesystem together on the map. Choose **Mount** to unlock it with a password, recovery key or a configured TPM.
- **[Disk images](docs/guide.md#disk-and-partition-images)** save a whole drive or one partition as a verified `.img.xz` file. Drives can apply raw and XZ images directly. For a consistent system backup, boot into a recovery environment and leave the source unmounted.

## Health and performance

| [Drive Health Status](docs/guide.md#drive-health) | [Benchmark Drive](docs/guide.md#benchmark-drive) |
| --- | --- |
| [![Drive temperature, remaining endurance and SMART attributes](screenshots/health.png)](screenshots/health.png) | [![Sequential and random read and write results](screenshots/benchmark.png)](screenshots/benchmark.png) |
| Review temperature and SMART attributes, or start a self-test on supported drives. | Compare sequential and random transfers. Choose **Read only** to skip writes and temporary mounts. |

The screenshots show the running interface with simulated drives and sample measurements.

## Build and run

On Fluff Linux or Arch Linux x86_64, install `base-devel`, the build and runtime dependencies in [`.PKGINFO`](.PKGINFO) and `plasma-integration` for KDE interface checks. Run these commands from the repository root as a regular user in a Plasma session.

```sh
make build
./target/release/flufflinux-drives
```

This starts the interface from the checkout. Privileged operations require the installed helpers and polkit policy.

## Packaging

To prepare the Fluff Linux package tree, run the following as a regular user.

```sh
make fakeroot
```

This builds Drives, stages the installed files under `fakeroot/usr/` and writes the build date and installed size to `fakeroot/.PKGINFO`. It leaves the running system unchanged. Each successful build replaces the previous staging folder.

The package declares a conflict with GNOME Disks (`gnome-disk-utility`) and replaces it on installation.

## Development

Drives uses Rust and UDisks2 for storage operations, with a Qt 6 and Kirigami interface written in QML. Run `make check` for the Rust and QML tests. See the [development guide](docs/guide.md#development) for translations and the [verification notes](TESTING.md) for hardware coverage.

Inspired by [GNOME Disks](https://apps.gnome.org/DiskUtility/). Drives shares drive artwork with [fluffinstall](https://github.com/FluffNet/fluffinstall) under its [MIT license](LICENSE.fluffinstall).
