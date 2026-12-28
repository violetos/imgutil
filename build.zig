// Copyright (c) 2024-2026 YiraSan
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

const std = @import("std");
const zon = @import("build.zig.zon");
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // --- Modules --- //

    const allow_write = b.option(bool, "allow_write", "If disabled any write attempt will result in unreachable.") orelse true;

    const build_options = b.addOptions();
    build_options.addOption(bool, "allow_write", allow_write);
    build_options.addOption([]const u8, "version", zon.version);
    const build_options_mod = build_options.createModule();

    const shared = b.addModule("shared", .{
        .root_source_file = b.path("shared/root.zig"),
        .imports = &.{
            .{ .name = "build_options", .module = build_options_mod },
        },
    });

    shared.addImport("shared", shared);

    const gpt = b.addModule("gpt", .{
        .root_source_file = b.path("drivers/gpt/root.zig"),
        .imports = &.{
            .{ .name = "shared", .module = shared },
        },
    });

    const mbr = b.addModule("mbr", .{
        .root_source_file = b.path("drivers/mbr/root.zig"),
        .imports = &.{
            .{ .name = "shared", .module = shared },
        },
    });

    const fatfs_dep = b.dependency("fatfs", .{});
    const fatfs_src = b.addWriteFiles();
    _ = fatfs_src.addCopyFile(b.path("drivers/fat/ffconf.h"), "ffconf.h");
    _ = fatfs_src.addCopyFile(b.path("drivers/fat/fatfs.h"), "fatfs.h");
    _ = fatfs_src.addCopyFile(fatfs_dep.path("source/ff.c"), "ff.c");
    _ = fatfs_src.addCopyFile(fatfs_dep.path("source/ff.h"), "ff.h");
    _ = fatfs_src.addCopyFile(fatfs_dep.path("source/diskio.h"), "diskio.h");
    _ = fatfs_src.addCopyFile(fatfs_dep.path("source/ffunicode.c"), "ffunicode.c");

    const fatfs_dir = fatfs_src.getDirectory();

    const translate_c = b.dependency("translate_c", .{});
    const t: Translator = .init(b, translate_c, .{
        .c_source_file = fatfs_dir.path(b, "fatfs.h"),
        .target = target,
        .optimize = optimize,
    });

    const fat = b.addModule("fat", .{
        .root_source_file = b.path("drivers/fat/root.zig"),
        .imports = &.{
            .{ .name = "c", .module = t.mod },
            .{ .name = "shared", .module = shared },
        },
    });

    fat.addCSourceFiles(.{
        .root = fatfs_dir,
        .files = &.{ "ff.c", "ffunicode.c" },
        .flags = &.{},
    });

    fat.addIncludePath(fatfs_dir);

    const sac = b.addModule("sac", .{
        .root_source_file = b.path("drivers/sac/root.zig"),
        .imports = &.{
            .{ .name = "shared", .module = shared },
        },
    });

    // --- Command Line Interface --- //

    const exe = b.addExecutable(.{
        .name = "imgutil_cli",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "shared", .module = shared },
                .{ .name = "build_options", .module = build_options_mod },
                .{ .name = "gpt", .module = gpt },
                .{ .name = "mbr", .module = mbr },
                .{ .name = "fat", .module = fat },
                .{ .name = "sac", .module = sac },
            },
        }),
    });

    gpt.addImport("cli", exe.root_module);
    mbr.addImport("cli", exe.root_module);
    fat.addImport("cli", exe.root_module);
    sac.addImport("cli", exe.root_module);

    b.installArtifact(exe);

    // --- Run Step --- //

    const run_step = b.step("run", "Run the cli");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
}

// --- Build API --- //

pub const KiB: u64 = 1024;
pub const MiB: u64 = 1024 * KiB;
pub const GiB: u64 = 1024 * MiB;

/// Standard GUID for a Microsoft Basic Data partition (FAT32 / exFAT).
pub const GPT_BASIC_DATA_GUID = "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7";

pub const MbrFormatType = enum { legacy, protective };

pub const MbrPartitionType = union(enum) {
    esp,
    fat12,
    fat16,
    fat16lba,
    fat32,
    fat32lba,
    fat32chs,
    ntfs,
    exfat,
    linux,
    swap,
    extended,
    extendedlba,
    protective, // valid for mbrOpen only
    custom: u8,
};

pub const GptPartitionType = union(enum) {
    esp,
    custom: []const u8,
};

pub const FatType = enum {
    fat12,
    fat16,
    fat32,
    exfat,

    fn toDriver(self: FatType) Image.Driver {
        return switch (self) {
            .fat12 => .fat12,
            .fat16 => .fat16,
            .fat32 => .fat32,
            .exfat => .exfat,
        };
    }
};

pub const Image = struct {
    b: *std.Build,
    run: *std.Build.Step.Run,
    output: std.Build.LazyPath,
    current_driver: ?Driver = null,
    pending_sep: Separator = .descend,

    const Driver = enum { mbr, gpt, fat12, fat16, fat32, exfat };
    const Separator = enum { descend, ascend };

    pub const Options = struct {
        /// Output filename inside the build cache (e.g. "violet.img").
        name: []const u8,
        /// Total image size in bytes (e.g. `66 * imgutil.MiB`).
        size: u64,
        /// Logical block size in bytes (e.g. 512 or 4096). Uses imgutil's default if null.
        length: ?u64 = null,
        /// Set to false to bypass non-fatal checks such as alignment warnings.
        warn: bool = true,
    };

    pub const MbrFormatOptions = struct {
        type: MbrFormatType = .legacy,
        disksig: ?u32 = null,
    };

    pub const MbrCreateOptions = struct {
        type: MbrPartitionType,
        /// Size in bytes (`0` allocates the largest contiguous free region).
        size: u64 = 0,
        /// Alignment in bytes (`0` aligns to the logical block size).
        alignment: ?u64 = null,
        bootable: bool = false,
        index: ?u2 = null,
    };

    pub const MbrOpenOptions = struct {
        index: ?u2 = null,
        type: ?MbrPartitionType = null,
        bootable: ?bool = null,
    };

    pub const GptFormatOptions = struct {
        entries: ?u32 = null,
        diskguid: ?[]const u8 = null,
    };

    pub const GptCreateOptions = struct {
        name: []const u8,
        type: GptPartitionType = .esp,
        /// Size in bytes (`0` allocates the largest contiguous free region).
        size: u64 = 0,
        /// Alignment in bytes (`0` aligns to the logical block size).
        alignment: ?u64 = null,
        attributes: ?u64 = null,
        partguid: ?[]const u8 = null,
    };

    pub const GptOpenOptions = struct {
        name: ?[]const u8 = null,
        index: ?u32 = null,
        type: ?GptPartitionType = null,
    };

    pub const FatFormatOptions = struct {
        label: ?[]const u8 = null,
        cluster: ?u64 = null,
        alignment: ?u64 = null,
        nfat: ?u8 = null,
        nroot: ?u16 = null,
    };

    pub const PutFileOptions = struct {
        dst: ?[]const u8 = null,
        force: bool = false,
    };

    pub const PutDirOptions = struct {
        dst: ?[]const u8 = null,
        force: bool = false,
        skip_junk: bool = false,
        warn: bool = true,
    };

    pub fn init(b: *std.Build, dep: *std.Build.Dependency, options: Options) *Image {
        const self = b.allocator.create(Image) catch @panic("OOM");
        const run = b.addRunArtifact(dep.artifact("imgutil_cli"));
        const output = run.addOutputFileArg(options.name);

        run.addArg(b.fmt("size:{d}", .{options.size}));
        if (options.length) |len| run.addArg(b.fmt("length:{d}", .{len}));
        // create:true + force:true keeps cached rebuilds idempotent when inputs change.
        run.addArgs(&.{ "create:true", "force:true" });
        if (!options.warn) run.addArg("warn:false");

        self.* = .{
            .b = b,
            .run = run,
            .output = output,
        };
        return self;
    }

    /// Emits `=` before the next command to ascend back to the parent view.
    pub fn ascend(self: *Image) void {
        self.pending_sep = .ascend;
        self.current_driver = null;
    }

    // --- MBR --- //

    pub fn mbrFormat(self: *Image, options: MbrFormatOptions) void {
        self.beginCommand(.mbr, "format");
        self.run.addArg(self.b.fmt("type:{s}", .{@tagName(options.type)}));
        if (options.disksig) |sig| self.run.addArg(self.b.fmt("disksig:0x{x}", .{sig}));
    }

    pub fn mbrCreate(self: *Image, options: MbrCreateOptions) void {
        self.beginCommand(.mbr, "create");
        self.addMbrType(options.type);
        if (options.size != 0) self.run.addArg(self.b.fmt("size:{d}", .{options.size}));
        if (options.alignment) |a| self.run.addArg(self.b.fmt("align:{d}", .{a}));
        if (options.bootable) self.run.addArg("bootable:true");
        if (options.index) |idx| self.run.addArg(self.b.fmt("index:{d}", .{idx}));
    }

    pub fn mbrOpen(self: *Image, options: MbrOpenOptions) void {
        self.beginCommand(.mbr, "open");
        if (options.index) |idx| self.run.addArg(self.b.fmt("index:{d}", .{idx}));
        if (options.type) |t| self.addMbrType(t);
        if (options.bootable) |val| self.run.addArg(if (val) "bootable:true" else "bootable:false");
    }

    // --- GPT --- //

    pub fn gptFormat(self: *Image, options: GptFormatOptions) void {
        self.beginCommand(.gpt, "format");
        if (options.entries) |n| self.run.addArg(self.b.fmt("entries:{d}", .{n}));
        if (options.diskguid) |guid| self.run.addArg(self.b.fmt("diskguid:{s}", .{guid}));
    }

    pub fn gptCreate(self: *Image, options: GptCreateOptions) void {
        self.beginCommand(.gpt, "create");
        self.run.addArg(self.b.fmt("name:{s}", .{options.name}));
        self.addGptType(options.type);
        if (options.size != 0) self.run.addArg(self.b.fmt("size:{d}", .{options.size}));
        if (options.alignment) |a| self.run.addArg(self.b.fmt("align:{d}", .{a}));
        if (options.attributes) |attr| self.run.addArg(self.b.fmt("attributes:{d}", .{attr}));
        if (options.partguid) |guid| self.run.addArg(self.b.fmt("partguid:{s}", .{guid}));
    }

    pub fn gptOpen(self: *Image, options: GptOpenOptions) void {
        self.beginCommand(.gpt, "open");
        if (options.name) |name| self.run.addArg(self.b.fmt("name:{s}", .{name}));
        if (options.index) |idx| self.run.addArg(self.b.fmt("index:{d}", .{idx}));
        if (options.type) |t| self.addGptType(t);
    }

    // --- FAT / exFAT --- //

    pub fn fatFormat(self: *Image, fs: FatType, options: FatFormatOptions) void {
        self.beginCommand(fs.toDriver(), "format");
        if (options.label) |lbl| self.run.addArg(self.b.fmt("label:{s}", .{lbl}));
        if (options.cluster) |c| self.run.addArg(self.b.fmt("cluster:{d}", .{c}));
        if (options.alignment) |a| self.run.addArg(self.b.fmt("align:{d}", .{a}));
        if (options.nfat) |n| self.run.addArg(self.b.fmt("nfat:{d}", .{n}));
        if (options.nroot) |n| self.run.addArg(self.b.fmt("nroot:{d}", .{n}));
    }

    pub fn fatOpen(self: *Image, fs: FatType) void {
        self.beginCommand(fs.toDriver(), "open");
    }

    pub fn fatPutFile(self: *Image, fs: FatType, src: std.Build.LazyPath, options: PutFileOptions) void {
        self.beginCommand(fs.toDriver(), "putfile");
        if (options.force) self.run.addArg("force:true");
        self.run.addFileArg(src);
        if (options.dst) |dst| self.run.addArg(dst);
    }

    pub fn fatPutDir(self: *Image, fs: FatType, src: std.Build.LazyPath, options: PutDirOptions) void {
        self.beginCommand(fs.toDriver(), "putdir");
        if (options.force) self.run.addArg("force:true");
        if (options.skip_junk) self.run.addArg("skipjunk:true");
        if (!options.warn) self.run.addArg("warn:false");
        self.run.addDirectoryArg(src);
        if (options.dst) |dst| self.run.addArg(dst);
    }

    // --- Helpers --- //

    fn beginCommand(self: *Image, driver: Driver, cmd: []const u8) void {
        if (self.current_driver == driver and self.pending_sep == .descend) {
            self.run.addArg("+");
        } else {
            self.run.addArg(switch (self.pending_sep) {
                .descend => "::",
                .ascend => "=",
            });
            self.run.addArg(@tagName(driver));
            self.current_driver = driver;
            self.pending_sep = .descend;
        }
        self.run.addArg(cmd);
    }

    fn addMbrType(self: *Image, part_type: MbrPartitionType) void {
        switch (part_type) {
            .custom => |id| {
                self.run.addArg("type:custom");
                self.run.addArg(self.b.fmt("id:0x{x:0>2}", .{id}));
            },
            inline else => |_, tag| {
                self.run.addArg("type:" ++ @tagName(tag));
            },
        }
    }

    fn addGptType(self: *Image, part_type: GptPartitionType) void {
        switch (part_type) {
            .esp => self.run.addArg("type:esp"),
            .custom => |guid| {
                self.run.addArg("type:custom");
                self.run.addArg(self.b.fmt("guid:{s}", .{guid}));
            },
        }
    }
};

