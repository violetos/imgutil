# imgutil

![Zig Version](https://img.shields.io/badge/Zig-0.18.0-orange.svg?logo=zig)
![License](https://img.shields.io/badge/license-Apache--2.0-orange)

> [!IMPORTANT]
> As defined by [SemVer 2.0.0](https://semver.org/spec/v2.0.0.html), versions in the 0.x.y range are inherently unstable and may introduce breaking changes at any time.

**imgutil** is a command-line tool for creating and manipulating disk images from a single shot. The project focuses on a readable, explicit interface without reliying on external utilities.

## Requirements

This project uses [Zig](https://ziglang.org). We recommend using [zvm](https://github.com/tristanisham/zvm) to install and manage Zig versions seamlessly.

> [!NOTE]
> The required Zig version is `0.18.0-dev.2032+ce820ab09`.

No external disk tools (`dd`, `sgdisk`, `mtools`) are required; ChaN's FatFs is integrated directly for FAT and exFAT support.

## Build it yourself

```sh
zig build
```

To build and invoke the CLI directly through the Zig build system:

```sh
zig build run -- <image> [image options] [<sep> <driver> <command> [args/params]...]...
```

## CLI Usage

An invocation starts by opening (or creating) the image file, which becomes the root view on a stack. Every stage that follows runs a driver against the current view.

```sh
imgutil <image> [key:value ...] <sep> <driver> <command> [args ...] [key:value ...] ...
```

- **Parameters** use `key:value` syntax (for example `size:64mib`, `label:DATA`, `force:true`). Numeric `size:` values accept binary/decimal byte suffixes such as `mib` or `mb`.
- **Commands** are executed strictly from left to right.
- When a command returns a child view (such as creating or opening a partition), that view is pushed onto the stack and becomes the target for subsequent stages.

### Separators

| Separator | Effect on the view stack | Typical use |
| --- | --- | --- |
| `::` | Starts a new driver stage on the **current** view | Move from disk to MBR/GPT, or from a partition to FAT/exFAT |
| `+` | Chains another command within the **same** driver stage | Run `gpt format + create ...` or `fat32 format + putdir ... + putfile ...` |
| `-` | Pops **one** view off the stack before starting the next driver stage | Leave a finished partition to create or open a sibling partition |

> [!NOTE]
> Stepping up with `-` discards the view you leave. To work inside a previous partition again, reopen it from its parent table (`mbr open` / `gpt open`).

A multi-partition pipeline therefore reads like a depth-first walk over the disk:

1. Open the image file (stack: `[disk]`).
2. `:: mbr format type:protective` prepares the protective MBR (`[disk]`).
3. `:: gpt format + create name:VIOLET_OS ...` initializes GPT and pushes the first partition (`[disk, esp]`).
4. `:: fat32 format ... + putdir ...` formats and populates the active partition (`[disk, esp]`).
5. `- gpt create name:DATA ...` pops `esp`, creates the second partition, and pushes it (`[disk, data]`).
6. `:: exfat format ... + putfile ...` formats and populates the second partition (`[disk, data]`).

### Image options and safety checks

Safety checks are enabled by default so accidental overwrites or truncations fail loudly.

| Option | Default | Description |
| --- | --- | --- |
| `create` | `false` | Required to create a missing image file. Cannot be used with `size:0`. |
| `size` | `0` | Image size in bytes. `0` reuses the existing file length; resizing an existing file requires `force:true`. |
| `length` | `512` | Logical block size in bytes (must be a power of two, e.g. `512` or `4096`). |
| `force` | `false` | Permits destructive operations (overwriting an existing image with `create:true`, resizing, or replacing files via `putfile`/`putdir`). |
| `warn` | `true` | Set to `false` to silence non-fatal warnings (misaligned image sizes, skipped special entries during `putdir`). |

Inside partition drivers (`mbr`, `gpt`), passing `size:0` (or omitting `size:`) allocates the largest contiguous free region.

### Supported drivers

| Driver | Commands | Key parameters and notes |
| --- | --- | --- |
| `mbr` | `format`, `create`, `open` | `format`: `type:legacy` \| `type:protective`, `disksig`. `create`: `type`, `size`, `align`, `bootable`, `index`. `open`: `index`, `type`, `bootable`. Supports primary partitions (CHS/LBA). |
| `gpt` | `format`, `create`, `open` | `format`: `entries`, `diskguid`. `create`: `name`, `type:esp` \| `type:custom guid:<UUID>`, `size`, `align`, `attributes`, `partguid`. `open`: `name`, `index`, `type`. Maintains primary and backup tables with CRC32 and UTF-16LE names. |
| `fat12`, `fat16`, `fat32`, `exfat` | `format`, `open`, `putfile`, `putdir` | `format`: `label`, `cluster`, `align`, `nfat`, `nroot`. `putfile`/`putdir`: `<src> [<dst>]`, `force`; `putdir` also supports `skipjunk:true` (skips `.DS_Store` and `._*`) and `warn:false`. Backed by FatFs with streaming I/O and UTF-8 LFN support. |

> [!NOTE]
> FAT32 requires at least 65,525 clusters. For aligned GPT images, plan at least ~34 MiB on 512-byte sectors (64 MiB recommended for an ESP) or ~260 MiB on 4Kn (`length:4096`) sectors, plus 2 MiB overhead for alignment and the backup GPT table.

### Examples

Create a bootable UEFI ESP image (GPT + FAT32) and populate it from a directory:

```sh
imgutil violet.img size:66mib create:true \
  :: mbr format type:protective \
  :: gpt format + create name:VIOLET_OS type:esp size:64mib \
  :: fat32 format label:VIOLET_OS + putdir skipjunk:true sysroot /
```

Create a multi-partition GPT image (FAT32 ESP + exFAT Microsoft Basic Data) using `-`:

```sh
imgutil violet.img size:82mib create:true \
  :: mbr format type:protective \
  :: gpt format + create name:VIOLET_OS type:esp size:64mib \
  :: fat32 format label:VIOLET_OS + putdir skipjunk:true sysroot / \
  - gpt create name:DATA type:custom guid:EBD0A0A2-B9E5-4433-87C0-68B6B72699C7 size:16mib \
  :: exfat format label:DATA + putfile README.md /README.md
```

Create a legacy MBR image with an active FAT16 partition:

```sh
imgutil fat16.img size:17mib create:true \
  :: mbr format type:legacy + create type:fat16lba size:16mib bootable:true \
  :: fat16 format label:DATA16 + putdir skipjunk:true drivers /drivers
```

Reopen an existing image and replace a single file:

```sh
imgutil violet.img \
  :: mbr open \
  :: gpt open name:VIOLET_OS \
  :: fat32 open + putfile force:true zig-out/bin/BOOTX64.EFI /EFI/BOOT/BOOTX64.EFI
```

Create a 4Kn (`4096`-byte sector) UEFI ESP image:

```sh
imgutil violet-4kn.img length:4096 size:262mib create:true \
  :: mbr format type:protective \
  :: gpt format + create name:VIOLET_OS type:esp size:260mib \
  :: fat32 format label:VIOLET_OS
```

## Build API

Projects using `build.zig.zon` can depend on `imgutil` and construct disk images directly in Zig—no manual CLI string assembly required.

> [!IMPORTANT]
> Do **not** forward a cross-compilation `.target` when calling `b.dependency("imgutil", ...)`. `imgutil_cli` runs on the host machine during the build.

Add `imgutil` to your `build.zig.zon` dependencies, then build your image through typed handles and call `finish()` to emit the pipeline as a `std.Build.LazyPath`:

```zig
const imgutil = @import("imgutil");

const imgutil_dep = b.dependency("imgutil", .{
    .optimize = .ReleaseFast,
});

// When size is omitted and every partition has an explicit size,
// the minimal aligned image size is computed automatically.
const img = imgutil.Image.init(b, imgutil_dep, .{
    .name = "violet.img",
});

// Automatically emits a protective MBR before initializing GPT.
const gpt = img.gpt(.{});

const esp = gpt.create(.{
    .name = "VIOLET_OS",
    .type = .esp,
    .size = 64 * imgutil.MiB,
});
const esp_fs = esp.fat(.fat32, .{ .label = "VIOLET_OS" });
esp_fs.putDir(b.path("sysroot"), .{ .skip_junk = true });
esp_fs.putFile(efi_exe.getEmittedBin(), .{ .dst = "/EFI/BOOT/BOOTX64.EFI" });

const data = gpt.create(.{
    .name = "DATA",
    .type = .basic_data, // Microsoft Basic Data GUID convenience alias
    .size = 16 * imgutil.MiB,
});
data.fat(.exfat, .{ .label = "DATA" })
    .putFile(b.path("README.md"), .{ .dst = "/README.md" });

const disk_image = img.finish();
const install_img = b.addInstallFile(disk_image, "violet.img");
b.getInstallStep().dependOn(&install_img.step);
```

### API notes

- **Deferred emission (`finish()`):** operations are grouped per partition and emitted in depth-first order with valid `::`, `+`, and `-` separators, even if you append files to an earlier partition handle after creating another partition.
- **Automatic size calculation:** leaving `Image.Options.size = null` calculates the minimal aligned total size (including GPT primary/backup headers). Providing an explicit `size` validates at configure time that the layout fits. Passing `size = null` on a partition uses `size:0` (largest free region) and requires an explicit image `size`.
- **Automatic dependency tracking:** input files, directories, and the output image are wired via `addFileArg`, `addDirectoryArg`, and `addOutputFileArg`, so Zig rebuilds the image whenever any input changes.
- **Convenience helpers:** exports `KiB`, `MiB`, `GiB`, `GPT_BASIC_DATA_GUID`, and `.basic_data` for GPT partitions. `Image.mbr(.{})` creates a legacy MBR table (up to 4 primary partitions, at most 1 bootable).

## License

Distributed under the [Apache License, Version 2.0](https://www.apache.org/licenses/LICENSE-2.0). See [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md) for more information.
