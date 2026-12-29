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

pub const GPT_BASIC_DATA_GUID = "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7";

pub const FatType = enum { fat12, fat16, fat32, exfat };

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
    custom: u8,
};

pub const GptPartitionType = union(enum) {
    esp,
    basic_data,
    custom: []const u8,
};

pub const Image = struct {
    b: *std.Build,
    dep: *std.Build.Dependency,
    options: Options,
    scheme: ?Scheme = null,

    pub const Options = struct {
        name: []const u8,
        /// `null` auto-computes the minimal aligned image size when every partition has an explicit size.
        size: ?u64 = null,
        length: ?u64 = null,
        warn: bool = true,
    };

    const Scheme = union(enum) {
        gpt: *Gpt,
        mbr: *Mbr,
    };

    pub fn init(b: *std.Build, dep: *std.Build.Dependency, options: Options) *Image {
        const self = b.allocator.create(Image) catch @panic("OOM");
        self.* = .{ .b = b, .dep = dep, .options = options };
        return self;
    }

    /// Configures a protective MBR + GPT table in one step.
    pub fn gpt(self: *Image, options: Gpt.Options) *Gpt {
        if (self.scheme != null) @panic("imgutil: partition scheme already configured.");
        const table = self.b.allocator.create(Gpt) catch @panic("OOM");
        table.* = .{ .b = self.b, .options = options };
        self.scheme = .{ .gpt = table };
        return table;
    }

    /// Configures a legacy MBR table.
    pub fn mbr(self: *Image, options: Mbr.Options) *Mbr {
        if (self.scheme != null) @panic("imgutil: partition scheme already configured.");
        const table = self.b.allocator.create(Mbr) catch @panic("OOM");
        table.* = .{ .b = self.b, .options = options };
        self.scheme = .{ .mbr = table };
        return table;
    }

    /// Emits the CLI pipeline and returns the generated image as a LazyPath.
    pub fn finish(self: *const Image) std.Build.LazyPath {
        const b = self.b;
        const block_size: u64 = self.options.length orelse 512;
        const min_size: ?u64 = if (self.scheme) |s| switch (s) {
            .gpt => |g| computeGptSize(g, block_size),
            .mbr => |m| computeMbrSize(m, block_size),
        } else null;

        const total_size: u64 = self.options.size orelse
            (min_size orelse @panic("imgutil: specify 'size' when using size = null on a partition or no scheme."));

        if (self.options.size != null and min_size != null and total_size < min_size.?) {
            @panic(b.fmt("imgutil: image '{s}' ({d} B) is smaller than required layout ({d} B).", .{
                self.options.name,
                total_size,
                min_size.?,
            }));
        }

        const run = b.addRunArtifact(self.dep.artifact("imgutil_cli"));
        const output = run.addOutputFileArg(self.options.name);

        run.addArg(b.fmt("size:{d}", .{total_size}));
        if (self.options.length) |len| run.addArg(b.fmt("length:{d}", .{len}));
        run.addArgs(&.{ "create:true", "force:true" });
        if (!self.options.warn) run.addArg("warn:false");

        if (self.scheme) |scheme| switch (scheme) {
            .gpt => |g| emitGpt(b, run, g),
            .mbr => |m| emitMbr(b, run, m),
        };

        return output;
    }
};

pub const Gpt = struct {
    b: *std.Build,
    options: Options,
    partitions: std.ArrayList(*Partition) = .empty,

    pub const Options = struct {
        disksig: ?u32 = null,
        entries: ?u32 = null,
        diskguid: ?[]const u8 = null,
    };

    pub const PartitionOptions = struct {
        name: []const u8,
        type: GptPartitionType = .esp,
        /// `null` allocates the largest contiguous free region (`size:0` in the CLI).
        size: ?u64 = null,
        alignment: ?u64 = null,
        attributes: ?u64 = null,
        partguid: ?[]const u8 = null,
    };

    pub fn create(self: *Gpt, options: PartitionOptions) *Partition {
        if (options.size) |s| {
            if (s == 0) @panic("imgutil: use size = null instead of 0 for max partition size.");
        }
        const part = self.b.allocator.create(Partition) catch @panic("OOM");
        part.* = .{ .b = self.b, .meta = .{ .gpt = options } };
        self.partitions.append(self.b.allocator, part) catch @panic("OOM");
        return part;
    }
};

pub const Mbr = struct {
    b: *std.Build,
    options: Options,
    partitions: std.ArrayList(*Partition) = .empty,

    pub const Options = struct {
        disksig: ?u32 = null,
    };

    pub const PartitionOptions = struct {
        type: MbrPartitionType,
        /// `null` allocates the largest contiguous free region (`size:0` in the CLI).
        size: ?u64 = null,
        alignment: ?u64 = null,
        bootable: bool = false,
        index: ?u2 = null,
    };

    pub fn create(self: *Mbr, options: PartitionOptions) *Partition {
        if (self.partitions.items.len >= 4) @panic("imgutil: legacy MBR supports at most 4 primary partitions.");
        if (options.size) |s| {
            if (s == 0) @panic("imgutil: use size = null instead of 0 for max partition size.");
        }
        if (options.bootable) {
            for (self.partitions.items) |existing| {
                if (existing.meta.mbr.bootable) @panic("imgutil: only one MBR partition can be bootable.");
            }
        }
        const part = self.b.allocator.create(Partition) catch @panic("OOM");
        part.* = .{ .b = self.b, .meta = .{ .mbr = options } };
        self.partitions.append(self.b.allocator, part) catch @panic("OOM");
        return part;
    }
};

pub const Partition = struct {
    b: *std.Build,
    meta: union(enum) {
        gpt: Gpt.PartitionOptions,
        mbr: Mbr.PartitionOptions,
    },
    fs: ?*Fat = null,

    pub fn fat(self: *Partition, kind: FatType, options: Fat.Options) *Fat {
        if (self.fs != null) @panic("imgutil: partition already has a filesystem configured.");
        const vol = self.b.allocator.create(Fat) catch @panic("OOM");
        vol.* = .{ .b = self.b, .kind = kind, .options = options };
        self.fs = vol;
        return vol;
    }
};

pub const Fat = struct {
    b: *std.Build,
    kind: FatType,
    options: Options,
    ops: std.ArrayList(Op) = .empty,

    pub const Options = struct {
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

    const Op = union(enum) {
        file: struct { src: std.Build.LazyPath, options: PutFileOptions },
        dir: struct { src: std.Build.LazyPath, options: PutDirOptions },
    };

    pub fn putFile(self: *Fat, src: std.Build.LazyPath, options: PutFileOptions) void {
        self.ops.append(self.b.allocator, .{ .file = .{ .src = src, .options = options } }) catch @panic("OOM");
    }

    pub fn putDir(self: *Fat, src: std.Build.LazyPath, options: PutDirOptions) void {
        self.ops.append(self.b.allocator, .{ .dir = .{ .src = src, .options = options } }) catch @panic("OOM");
    }
};

fn computeGptSize(gpt: *const Gpt, block_size: u64) ?u64 {
    const entries: u64 = gpt.options.entries orelse 128;
    const entries_lbas = std.math.divCeil(u64, entries * 128, block_size) catch unreachable;
    const header_and_entries = (1 + entries_lbas) * block_size;
    var cursor = block_size + header_and_entries;
    var max_align: u64 = block_size;

    for (gpt.partitions.items) |part| {
        const part_size = part.meta.gpt.size orelse return null;
        const raw_align = part.meta.gpt.alignment orelse (1 * MiB);
        const eff_align = if (raw_align == 0) block_size else raw_align;
        max_align = @max(max_align, eff_align);
        cursor = std.mem.alignForward(u64, cursor, eff_align) + part_size;
    }

    if (gpt.partitions.items.len == 0) cursor += block_size;
    return std.mem.alignForward(u64, cursor + header_and_entries, max_align);
}

fn computeMbrSize(mbr: *const Mbr, block_size: u64) ?u64 {
    var cursor = block_size;
    for (mbr.partitions.items) |part| {
        const part_size = part.meta.mbr.size orelse return null;
        const raw_align = part.meta.mbr.alignment orelse (1 * MiB);
        const eff_align = if (raw_align == 0) block_size else raw_align;
        cursor = std.mem.alignForward(u64, cursor, eff_align) + part_size;
    }
    if (mbr.partitions.items.len == 0) cursor += block_size;
    return cursor;
}

fn emitGpt(b: *std.Build, run: *std.Build.Step.Run, gpt: *const Gpt) void {
    run.addArgs(&.{ "::", "mbr", "format", "type:protective" });
    if (gpt.options.disksig) |sig| run.addArg(b.fmt("disksig:0x{x}", .{sig}));

    run.addArgs(&.{ "::", "gpt", "format" });
    if (gpt.options.entries) |n| run.addArg(b.fmt("entries:{d}", .{n}));
    if (gpt.options.diskguid) |g| run.addArg(b.fmt("diskguid:{s}", .{g}));

    for (gpt.partitions.items, 0..) |part, i| {
        const opts = part.meta.gpt;
        if (i == 0) {
            run.addArgs(&.{ "+", "create" });
        } else {
            run.addArgs(&.{ "-", "gpt", "create" });
        }
        run.addArg(b.fmt("name:{s}", .{opts.name}));
        switch (opts.type) {
            .esp => run.addArg("type:esp"),
            .basic_data => run.addArgs(&.{ "type:custom", "guid:" ++ GPT_BASIC_DATA_GUID }),
            .custom => |g| {
                run.addArg("type:custom");
                run.addArg(b.fmt("guid:{s}", .{g}));
            },
        }
        if (opts.size) |s| run.addArg(b.fmt("size:{d}", .{s}));
        if (opts.alignment) |a| run.addArg(b.fmt("align:{d}", .{a}));
        if (opts.attributes) |attr| run.addArg(b.fmt("attributes:{d}", .{attr}));
        if (opts.partguid) |g| run.addArg(b.fmt("partguid:{s}", .{g}));

        if (part.fs) |fs| emitFat(b, run, fs);
    }
}

fn emitMbr(b: *std.Build, run: *std.Build.Step.Run, mbr: *const Mbr) void {
    run.addArgs(&.{ "::", "mbr", "format", "type:legacy" });
    if (mbr.options.disksig) |sig| run.addArg(b.fmt("disksig:0x{x}", .{sig}));

    for (mbr.partitions.items, 0..) |part, i| {
        const opts = part.meta.mbr;
        if (i == 0) {
            run.addArgs(&.{ "+", "create" });
        } else {
            run.addArgs(&.{ "-", "mbr", "create" });
        }
        switch (opts.type) {
            .custom => |id| {
                run.addArg("type:custom");
                run.addArg(b.fmt("id:0x{x:0>2}", .{id}));
            },
            inline else => |_, tag| run.addArg("type:" ++ @tagName(tag)),
        }
        if (opts.size) |s| run.addArg(b.fmt("size:{d}", .{s}));
        if (opts.alignment) |a| run.addArg(b.fmt("align:{d}", .{a}));
        if (opts.bootable) run.addArg("bootable:true");
        if (opts.index) |idx| run.addArg(b.fmt("index:{d}", .{idx}));

        if (part.fs) |fs| emitFat(b, run, fs);
    }
}

fn emitFat(b: *std.Build, run: *std.Build.Step.Run, fs: *const Fat) void {
    run.addArgs(&.{ "::", @tagName(fs.kind), "format" });
    if (fs.options.label) |lbl| run.addArg(b.fmt("label:{s}", .{lbl}));
    if (fs.options.cluster) |c| run.addArg(b.fmt("cluster:{d}", .{c}));
    if (fs.options.alignment) |a| run.addArg(b.fmt("align:{d}", .{a}));
    if (fs.options.nfat) |n| run.addArg(b.fmt("nfat:{d}", .{n}));
    if (fs.options.nroot) |n| run.addArg(b.fmt("nroot:{d}", .{n}));

    for (fs.ops.items) |op| switch (op) {
        .file => |f| {
            run.addArgs(&.{ "+", "putfile" });
            if (f.options.force) run.addArg("force:true");
            run.addFileArg(f.src);
            if (f.options.dst) |dst| run.addArg(dst);
        },
        .dir => |d| {
            run.addArgs(&.{ "+", "putdir" });
            if (d.options.force) run.addArg("force:true");
            if (d.options.skip_junk) run.addArg("skipjunk:true");
            if (!d.options.warn) run.addArg("warn:false");
            run.addDirectoryArg(d.src);
            if (d.options.dst) |dst| run.addArg(dst);
        },
    };
}
