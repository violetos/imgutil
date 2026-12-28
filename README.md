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

To build and invoke `imgutil` directly through the Zig build system:

```sh
zig build run -- <file> [<params>] [<sep> <stage>]...
```

## Usage

Commands are evaluated left to right as a stack of views over the image file:

- `::` descends into the view returned by the previous stage (for example, from disk to partition).
- `+` chains multiple commands within the same stage.
- `-` ascends back to the parent view.

Safety checks are explicit by default:

- `create:true` is required to create a missing image file.
- `force:true` is required for destructive actions (overwriting an existing image, resizing, or replacing a file inside a volume).
- `warn:false` bypasses non-fatal checks (such as unaligned image sizes or skipped special entries during `putdir`).
- Numeric `size:` values accept byte suffixes such as `mib` or `mb`; within partition drivers, `size:0` allocates the largest contiguous free region.

### Supported drivers

| Driver | Commands | Notes |
| --- | --- | --- |
| `mbr` | `format`, `create`, `open` | Protective GPT MBR and legacy MBR (primary partitions, CHS/LBA) |
| `gpt` | `format`, `create`, `open` | Primary and backup tables with CRC32, `type:esp` and `type:custom` GUIDs, UTF-16LE names |
| `fat12`, `fat16`, `fat32`, `exfat` | `format`, `open`, `putfile`, `putdir` | Powered by FatFs with streaming I/O, UTF-8 LFN support, and recursive directory copy |

### Examples

Create a bootable UEFI ESP image (GPT + FAT32) and copy a directory recursively:

```sh
imgutil violet.img size:66mib create:true \
  :: mbr format type:protective \
  :: gpt format + create name:VIOLET_OS type:esp size:64mib \
  :: fat32 format label:VIOLET_OS + putdir skipjunk:true sysroot /
```

Create a GPT data partition (Microsoft Basic Data) formatted as exFAT:

```sh
imgutil data.img size:66mib create:true \
  :: mbr format type:protective \
  :: gpt format + create name:DATA type:custom guid:EBD0A0A2-B9E5-4433-87C0-68B6B72699C7 size:64mib \
  :: exfat format label:DATA + putfile README.md /README.md
```

Create a legacy MBR image with an active FAT16 partition:

```sh
imgutil fat16.img size:17mib create:true \
  :: mbr format type:legacy + create type:fat16lba size:16mib bootable:true \
  :: fat16 format label:DATA16 + putdir skipjunk:true drivers /drivers
```

Reopen an existing image to overwrite a single file:

```sh
imgutil violet.img \
  :: mbr open \
  :: gpt open name:VIOLET_OS \
  :: fat32 open + putfile force:true zig-out/bin/BOOTX64.EFI /EFI/BOOT/BOOTX64.EFI
```

## License

Distributed under the [Apache License, Version 2.0](https://www.apache.org/licenses/LICENSE-2.0). See [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md) for more information.
