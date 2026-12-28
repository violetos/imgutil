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

//! Master Boot Record (MBR) implementation.

const std = @import("std");
const shared = @import("shared");
const cli = @import("cli");

const assert = std.safety.assert;

// --- mbr/root.zig --- //

pub const MBR_SIZE: usize = 512;
pub const MBR_SIGNATURE: [2]u8 = .{ 0x55, 0xaa };
pub const MAX_PARTITIONS: usize = 4;

/// Standard LBA-translated CHS geometry (max representable: ~7.8 GiB).
pub const DEFAULT_HEADS: u32 = 255;
pub const DEFAULT_SECTORS_PER_TRACK: u32 = 63;
pub const MAX_CHS_LBA: u64 = (@as(u64, 1024) * DEFAULT_HEADS * DEFAULT_SECTORS_PER_TRACK) - 1;

pub const DEFAULT_ALIGN_BYTES: isize = 1024 * 1024;

pub const MasterBootRecord = extern struct {
    boot_code: [440]u8 = @splat(0),
    disk_signature: [4]u8 = @splat(0),
    reserved: [2]u8 = @splat(0),
    partitions: [MAX_PARTITIONS]PartitionRecord = @splat(.{}),
    mbr_signature: [2]u8 = MBR_SIGNATURE,

    pub fn getDiskSignature(self: *const MasterBootRecord) u32 {
        return std.mem.readInt(u32, &self.disk_signature, .little);
    }

    pub fn setDiskSignature(self: *MasterBootRecord, sig: u32) void {
        std.mem.writeInt(u32, &self.disk_signature, sig, .little);
    }

    comptime {
        if (@offsetOf(MasterBootRecord, "boot_code") != 0) @compileError("boot_code wrong offset.");
        if (@offsetOf(MasterBootRecord, "disk_signature") != 440) @compileError("disk_signature wrong offset.");
        if (@offsetOf(MasterBootRecord, "reserved") != 444) @compileError("reserved wrong offset.");
        if (@offsetOf(MasterBootRecord, "partitions") != 446) @compileError("partitions wrong offset.");
        if (@offsetOf(MasterBootRecord, "mbr_signature") != 510) @compileError("mbr_signature wrong offset.");

        if (@sizeOf(MasterBootRecord) != MBR_SIZE) @compileError("MasterBootRecord should be 512 bytes.");
    }
};

pub const PartitionRecord = extern struct {
    boot_indicator: BootIndicator = .not_bootable,
    starting_chs: [3]u8 = @splat(0),
    os_type: OsType = .empty,
    ending_chs: [3]u8 = @splat(0),
    starting_lba: u32 align(1) = 0,
    size_in_lba: u32 align(1) = 0,

    pub const BootIndicator = enum(u8) {
        not_bootable = 0x00,
        bootable = 0x80,
        _,
    };

    pub const OsType = enum(u8) {
        empty = 0x00,
        fat12 = 0x01,
        extended_chs = 0x05,
        fat16 = 0x06,
        ntfs_exfat = 0x07,
        fat32_chs = 0x0b,
        fat32_lba = 0x0c,
        fat16_lba = 0x0e,
        extended_lba = 0x0f,
        linux_swap = 0x82,
        linux = 0x83,
        linux_extended = 0x85,
        gpt_protective = 0xee,
        uefi_system = 0xef,
        _,
    };

    pub fn isEmpty(self: *const PartitionRecord) bool {
        return self.os_type == .empty;
    }

    pub fn isValidBootIndicator(self: *const PartitionRecord) bool {
        return switch (self.boot_indicator) {
            .not_bootable, .bootable => true,
            _ => false,
        };
    }

    pub fn getStartingLba(self: *const PartitionRecord) u32 {
        return std.mem.littleToNative(u32, self.starting_lba);
    }

    pub fn setStartingLba(self: *PartitionRecord, value: u32) void {
        self.starting_lba = std.mem.nativeToLittle(u32, value);
    }

    pub fn getSizeInLba(self: *const PartitionRecord) u32 {
        return std.mem.littleToNative(u32, self.size_in_lba);
    }

    pub fn setSizeInLba(self: *PartitionRecord, value: u32) void {
        self.size_in_lba = std.mem.nativeToLittle(u32, value);
    }

    comptime {
        if (@offsetOf(PartitionRecord, "boot_indicator") != 0) @compileError("boot_indicator wrong offset.");
        if (@offsetOf(PartitionRecord, "starting_chs") != 1) @compileError("starting_chs wrong offset.");
        if (@offsetOf(PartitionRecord, "os_type") != 4) @compileError("os_type wrong offset.");
        if (@offsetOf(PartitionRecord, "ending_chs") != 5) @compileError("ending_chs wrong offset.");
        if (@offsetOf(PartitionRecord, "starting_lba") != 8) @compileError("starting_lba wrong offset.");
        if (@offsetOf(PartitionRecord, "size_in_lba") != 12) @compileError("size_in_lba wrong offset.");

        if (@sizeOf(PartitionRecord) != 16) @compileError("PartitionRecord should be 16 bytes.");
    }
};

const Layout = struct {
    lba_size: u64,
    disk_total_lbas: u64,
};

const Range = struct {
    start: u64,
    end: u64,

    fn lessThan(_: void, a: Range, b: Range) bool {
        return a.start < b.start;
    }
};

const LoadedMbr = struct {
    sector_buf: []u8,
    mbr: MasterBootRecord,

    fn deinit(self: *LoadedMbr, allocator: std.mem.Allocator) void {
        allocator.free(self.sector_buf);
    }
};

const TypeAlias = struct {
    name: []const u8,
    os_type: PartitionRecord.OsType,
};

const TYPE_ALIASES = [_]TypeAlias{
    .{ .name = "esp", .os_type = .uefi_system },
    .{ .name = "efi", .os_type = .uefi_system },
    .{ .name = "fat12", .os_type = .fat12 },
    .{ .name = "fat16", .os_type = .fat16 },
    .{ .name = "fat16lba", .os_type = .fat16_lba },
    .{ .name = "fat32", .os_type = .fat32_lba },
    .{ .name = "fat32lba", .os_type = .fat32_lba },
    .{ .name = "fat32chs", .os_type = .fat32_chs },
    .{ .name = "ntfs", .os_type = .ntfs_exfat },
    .{ .name = "exfat", .os_type = .ntfs_exfat },
    .{ .name = "linux", .os_type = .linux },
    .{ .name = "swap", .os_type = .linux_swap },
    .{ .name = "linuxswap", .os_type = .linux_swap },
    .{ .name = "extended", .os_type = .extended_chs },
    .{ .name = "extendedlba", .os_type = .extended_lba },
    .{ .name = "protective", .os_type = .gpt_protective },
};

/// Encodes an LBA into the 3-byte MBR CHS tuple using standard geometry (255/63),
/// saturating to (1023, heads-1, spt) when the LBA exceeds CHS range.
pub fn lbaToChs(lba: u64, heads: u32, sectors_per_track: u32) [3]u8 {
    assert(heads >= 1 and heads <= 255);
    assert(sectors_per_track >= 1 and sectors_per_track <= 63);

    const hpc: u64 = heads;
    const spt: u64 = sectors_per_track;
    const max_lba: u64 = (@as(u64, 1024) * hpc * spt) - 1;

    if (lba >= max_lba) {
        return .{
            @intCast(heads - 1),
            @intCast(sectors_per_track | 0xc0),
            0xff,
        };
    }

    const cylinder: u32 = @intCast(lba / (hpc * spt));
    const rem: u64 = lba % (hpc * spt);
    const head: u32 = @intCast(rem / spt);
    const sector: u32 = @intCast((rem % spt) + 1);

    return .{
        @intCast(head),
        @intCast((sector & 0x3f) | ((cylinder >> 2) & 0xc0)),
        @intCast(cylinder & 0xff),
    };
}

fn alignUp(value: u64, alignment: u64) ?u64 {
    if (alignment <= 1) return value;
    const rem = value % alignment;
    if (rem == 0) return value;
    return std.math.add(u64, value, alignment - rem) catch null;
}

/// Deterministic non-zero 32-bit NT disk signature for reproducible image builds.
fn deriveDiskSignature(disk_total_lbas: u64, lba_size: u64) u32 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("imgutil-mbr-disksig");
    hasher.update(std.mem.asBytes(&disk_total_lbas));
    hasher.update(std.mem.asBytes(&lba_size));

    var digest: [32]u8 = undefined;
    hasher.final(&digest);

    const sig = std.mem.readInt(u32, digest[0..4], .little);
    return if (sig == 0) 1 else sig;
}

fn partitionSpan(entry: *const PartitionRecord, disk_total_lbas: u64) ?Range {
    const start: u64 = entry.getStartingLba();
    const count: u64 = entry.getSizeInLba();
    if (start == 0 or count == 0 or start >= disk_total_lbas) return null;

    // Per UEFI spec, disks larger than 2 TiB clamp the protective record's size_in_lba to 0xFFFFFFFF.
    if (entry.os_type == .gpt_protective and count == std.math.maxInt(u32) and disk_total_lbas - start > count) {
        return .{ .start = start, .end = disk_total_lbas - 1 };
    }

    const end = std.math.add(u64, start, count - 1) catch return null;
    if (end >= disk_total_lbas) return null;
    return .{ .start = start, .end = end };
}

fn hasProtectiveEntry(mbr: *const MasterBootRecord) bool {
    for (mbr.partitions) |entry| {
        if (entry.os_type == .gpt_protective) return true;
    }
    return false;
}

fn isPureProtectiveMbr(mbr: *const MasterBootRecord) bool {
    var used_count: usize = 0;
    var protective_count: usize = 0;
    for (mbr.partitions) |entry| {
        if (entry.isEmpty()) continue;
        used_count += 1;
        if (entry.os_type == .gpt_protective) protective_count += 1;
    }
    return used_count == 1 and protective_count == 1;
}

fn validateLayout(ctx: *const cli.Context, view: *const shared.View) !Layout {
    const lba_size: u64 = view.adapter.offset_alignment.toByteUnits();
    if (lba_size < MBR_SIZE) {
        try ctx.log.print("mbr: block length ({d} bytes) must be at least {d} bytes.\n", .{ lba_size, MBR_SIZE });
        return cli.DriverError.DontPrintHelp;
    }
    if (!view.adapter.offset_alignment.check(view.size_bytes)) {
        try ctx.log.print(
            "mbr: view size ({d} bytes) is not aligned to block length ({d} bytes).\n",
            .{ view.size_bytes, lba_size },
        );
        return cli.DriverError.DontPrintHelp;
    }

    const disk_total_lbas: u64 = @as(u64, view.size_bytes) / lba_size;
    if (disk_total_lbas < 2) {
        try ctx.log.print("mbr: image is too small ({d} LBAs). Need at least 2 LBAs.\n", .{disk_total_lbas});
        return cli.DriverError.DontPrintHelp;
    }

    return .{
        .lba_size = lba_size,
        .disk_total_lbas = disk_total_lbas,
    };
}

fn validateTable(ctx: *const cli.Context, mbr: *const MasterBootRecord, disk_total_lbas: u64) !void {
    var spans: [MAX_PARTITIONS]Range = undefined;
    var span_count: usize = 0;

    for (&mbr.partitions, 0..) |*entry, i| {
        if (entry.isEmpty()) continue;

        if (!entry.isValidBootIndicator()) {
            try ctx.log.print(
                "mbr: partition slot {d} has invalid boot indicator (0x{x:0>2}).\n",
                .{ i, @intFromEnum(entry.boot_indicator) },
            );
            return cli.DriverError.DontPrintHelp;
        }

        const span = partitionSpan(entry, disk_total_lbas) orelse {
            try ctx.log.print(
                "mbr: partition slot {d} has invalid LBA bounds (start: {d}, size: {d}, disk LBAs: {d}).\n",
                .{ i, entry.getStartingLba(), entry.getSizeInLba(), disk_total_lbas },
            );
            return cli.DriverError.DontPrintHelp;
        };

        spans[span_count] = span;
        span_count += 1;
    }

    std.mem.sort(Range, spans[0..span_count], {}, Range.lessThan);
    if (span_count > 1) {
        for (1..span_count) |i| {
            if (spans[i].start <= spans[i - 1].end) {
                try ctx.log.print("mbr: partition table contains overlapping partitions.\n", .{});
                return cli.DriverError.DontPrintHelp;
            }
        }
    }
}

fn loadMbr(ctx: *const cli.Context, view: *const shared.View, layout: Layout) !LoadedMbr {
    const sector_buf = try ctx.gpa.alloc(u8, @intCast(layout.lba_size));
    errdefer ctx.gpa.free(sector_buf);

    try view.read(0, sector_buf);

    var mbr: MasterBootRecord = undefined;
    @memcpy(std.mem.asBytes(&mbr), sector_buf[0..MBR_SIZE]);

    if (!std.mem.eql(u8, &mbr.mbr_signature, &MBR_SIGNATURE)) {
        try ctx.log.print("mbr: missing MBR signature (0x55AA) at LBA 0. Run 'mbr format' first.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }

    try validateTable(ctx, &mbr, layout.disk_total_lbas);

    return .{
        .sector_buf = sector_buf,
        .mbr = mbr,
    };
}

fn writeSector(view: *const shared.View, sector_buf: []u8, mbr: *const MasterBootRecord) !void {
    assert(sector_buf.len >= MBR_SIZE);
    @memcpy(sector_buf[0..MBR_SIZE], std.mem.asBytes(mbr));
    try view.write(0, sector_buf);
    try view.flush();
}

fn makeSubView(ctx: *const cli.Context, view: *const shared.View, span: Range, lba_size: u64) !shared.View {
    const part_offset_u64 = std.math.mul(u64, span.start, lba_size) catch {
        try ctx.log.print("mbr: partition byte offset overflow.\n", .{});
        return cli.DriverError.DontPrintHelp;
    };
    const part_size_u64 = std.math.mul(u64, span.end - span.start + 1, lba_size) catch {
        try ctx.log.print("mbr: partition byte size overflow.\n", .{});
        return cli.DriverError.DontPrintHelp;
    };

    const part_offset = std.math.cast(usize, part_offset_u64) orelse {
        try ctx.log.print("mbr: partition offset exceeds addressable size.\n", .{});
        return cli.DriverError.DontPrintHelp;
    };
    const part_size = std.math.cast(usize, part_size_u64) orelse {
        try ctx.log.print("mbr: partition size exceeds addressable size.\n", .{});
        return cli.DriverError.DontPrintHelp;
    };

    return try view.subView(part_offset, part_size);
}

fn parseDiskSignature(ctx: *const cli.Context, command: *cli.parser.Command) !?u32 {
    if (command.parameters.get("disksig") == null) return null;
    const raw = try command.parameters.expect(ctx, .numeric, "disksig", null);
    if (raw < 0 or @as(u64, @intCast(raw)) > std.math.maxInt(u32)) {
        try ctx.log.print("mbr: parameter 'disksig' must be between 0 and 0xffffffff.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }
    return @intCast(raw);
}

fn resolveOsType(ctx: *const cli.Context, command: *cli.parser.Command, allow_protective: bool) !?PartitionRecord.OsType {
    const has_type = command.parameters.get("type") != null;
    const has_id = command.parameters.get("id") != null;

    if (!has_type) {
        if (has_id) {
            try ctx.log.print("mbr: parameter 'id' requires 'type:custom'.\n", .{});
            return cli.DriverError.DontPrintHelp;
        }
        return null;
    }

    const type_param = try command.parameters.expect(ctx, .lowered, "type", null);

    if (std.mem.eql(u8, type_param, "custom")) {
        const raw_id = try command.parameters.expect(ctx, .numeric, "id", null);
        if (raw_id < 1 or @as(u64, @intCast(raw_id)) > std.math.maxInt(u8)) {
            try ctx.log.print("mbr: parameter 'id' must be between 0x01 and 0xff.\n", .{});
            return cli.DriverError.DontPrintHelp;
        }
        const os_type: PartitionRecord.OsType = @fromBackingInt(@intCast(raw_id));
        if (!allow_protective and os_type == .gpt_protective) {
            try ctx.log.print("mbr: type 0xee is reserved for protective MBRs. Use 'mbr format type:protective'.\n", .{});
            return cli.DriverError.DontPrintHelp;
        }
        return os_type;
    }

    if (has_id) {
        try ctx.log.print("mbr: parameter 'id' can only be used with 'type:custom'.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }

    for (TYPE_ALIASES) |alias| {
        if (std.mem.eql(u8, type_param, alias.name)) {
            if (!allow_protective and alias.os_type == .gpt_protective) {
                try ctx.log.print("mbr: 'type:protective' is only valid with 'mbr format' or 'mbr open'.\n", .{});
                return cli.DriverError.DontPrintHelp;
            }
            return alias.os_type;
        }
    }

    try ctx.log.print(
        "mbr: unknown partition type '{s}'. Expected 'esp', 'fat12', 'fat16', 'fat32', 'ntfs', 'exfat', 'linux', 'swap', or 'custom'.\n",
        .{type_param},
    );
    return cli.DriverError.DontPrintHelp;
}

pub fn writeProtectiveMbr(allocator: std.mem.Allocator, view: *const shared.View, layout: Layout, disk_signature: u32) !void {
    var mbr: MasterBootRecord = .{};
    mbr.setDiskSignature(disk_signature);

    const last_lba: u64 = layout.disk_total_lbas - 1;
    const ending_chs: [3]u8 = if (last_lba > MAX_CHS_LBA)
        .{ 0xff, 0xff, 0xff }
    else
        lbaToChs(last_lba, DEFAULT_HEADS, DEFAULT_SECTORS_PER_TRACK);

    var entry: PartitionRecord = .{
        .boot_indicator = .not_bootable,
        .starting_chs = .{ 0x00, 0x02, 0x00 },
        .os_type = .gpt_protective,
        .ending_chs = ending_chs,
    };
    entry.setStartingLba(1);
    entry.setSizeInLba(@intCast(@min(last_lba, std.math.maxInt(u32))));
    mbr.partitions[0] = entry;

    const sector_buf = try allocator.alloc(u8, @intCast(layout.lba_size));
    defer allocator.free(sector_buf);
    @memset(sector_buf, 0);

    try writeSector(view, sector_buf, &mbr);
}

pub fn writeLegacyMbr(allocator: std.mem.Allocator, view: *const shared.View, layout: Layout, disk_signature: u32) !void {
    var mbr: MasterBootRecord = .{};
    mbr.setDiskSignature(disk_signature);

    const sector_buf = try allocator.alloc(u8, @intCast(layout.lba_size));
    defer allocator.free(sector_buf);
    @memset(sector_buf, 0);

    try writeSector(view, sector_buf, &mbr);
}

fn handleFormat(ctx: *const cli.Context, view: *const shared.View, command: *cli.parser.Command) !?shared.View {
    if (command.arguments.len > 0) {
        try ctx.log.print("mbr: 'format' command expects 0 arguments but found {d}.\n", .{command.arguments.len});
        return cli.DriverError.DontPrintHelp;
    }

    const layout = try validateLayout(ctx, view);
    const type_param = try command.parameters.expect(ctx, .lowered, "type", "legacy");
    const explicit_sig = try parseDiskSignature(ctx, command);

    if (std.mem.eql(u8, type_param, "protective")) {
        try writeProtectiveMbr(ctx.gpa, view, layout, explicit_sig orelse 0);
        return try makeSubView(ctx, view, .{ .start = 1, .end = layout.disk_total_lbas - 1 }, layout.lba_size);
    } else if (std.mem.eql(u8, type_param, "legacy")) {
        const sig = explicit_sig orelse deriveDiskSignature(layout.disk_total_lbas, layout.lba_size);
        try writeLegacyMbr(ctx.gpa, view, layout, sig);
        return null;
    } else {
        try ctx.log.print("mbr: unknown formatting type '{s}'. Expected 'legacy' or 'protective'.\n", .{type_param});
        return cli.DriverError.DontPrintHelp;
    }
}

fn handleCreate(ctx: *const cli.Context, view: *const shared.View, command: *cli.parser.Command) !shared.View {
    if (command.arguments.len > 0) {
        try ctx.log.print("mbr: 'create' command expects 0 arguments but found {d}.\n", .{command.arguments.len});
        return cli.DriverError.DontPrintHelp;
    }

    const layout = try validateLayout(ctx, view);
    var loaded = try loadMbr(ctx, view, layout);
    defer loaded.deinit(ctx.gpa);

    if (hasProtectiveEntry(&loaded.mbr)) {
        try ctx.log.print("mbr: cannot create a legacy partition on a GPT protective MBR.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }

    const os_type = (try resolveOsType(ctx, command, false)) orelse {
        try ctx.log.print(
            "mbr: missing parameter 'type' (e.g. 'type:esp', 'type:fat32', 'type:linux', or 'type:custom id:0x83').\n",
            .{},
        );
        return cli.DriverError.DontPrintHelp;
    };

    const bootable = try command.parameters.expect(ctx, .boolean, "bootable", false);

    const requested_slot: ?usize = if (command.parameters.get("index") != null) blk: {
        const idx = try command.parameters.expect(ctx, .numeric, "index", null);
        if (idx < 0 or idx >= MAX_PARTITIONS) {
            try ctx.log.print("mbr: parameter 'index' ({d}) is out of range (0..{d}).\n", .{ idx, MAX_PARTITIONS - 1 });
            return cli.DriverError.DontPrintHelp;
        }
        break :blk @intCast(idx);
    } else null;

    const slot: usize = if (requested_slot) |idx| blk: {
        if (!loaded.mbr.partitions[idx].isEmpty()) {
            try ctx.log.print("mbr: partition slot {d} is already in use.\n", .{idx});
            return cli.DriverError.DontPrintHelp;
        }
        break :blk idx;
    } else blk: {
        for (loaded.mbr.partitions, 0..) |entry, i| {
            if (entry.isEmpty()) break :blk i;
        }
        try ctx.log.print("mbr: partition table is full ({d} primary slots).\n", .{MAX_PARTITIONS});
        return cli.DriverError.DontPrintHelp;
    };

    const size_signed = try command.parameters.expect(ctx, .numeric, "size", 0);
    if (size_signed < 0) {
        try ctx.log.print("mbr: parameter 'size' must be 0 (max) or positive.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }
    const requested_bytes: u64 = @intCast(size_signed);
    if (requested_bytes != 0 and requested_bytes % layout.lba_size != 0) {
        try ctx.log.print(
            "mbr: partition size ({d} bytes) is misaligned with block length ({d} bytes).\n",
            .{ requested_bytes, layout.lba_size },
        );
        return cli.DriverError.DontPrintHelp;
    }
    const requested_lbas: u64 = requested_bytes / layout.lba_size;
    if (requested_lbas > std.math.maxInt(u32)) {
        try ctx.log.print(
            "mbr: partition size ({d} LBAs) exceeds the 32-bit MBR limit ({d} LBAs). Use GPT for larger partitions.\n",
            .{ requested_lbas, std.math.maxInt(u32) },
        );
        return cli.DriverError.DontPrintHelp;
    }

    const align_signed = try command.parameters.expect(ctx, .numeric, "align", DEFAULT_ALIGN_BYTES);
    if (align_signed < 0) {
        try ctx.log.print("mbr: parameter 'align' must be 0 or positive.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }
    const align_bytes: u64 = if (align_signed == 0) layout.lba_size else @intCast(align_signed);
    if (align_bytes % layout.lba_size != 0) {
        try ctx.log.print(
            "mbr: parameter 'align' ({d} bytes) must be a multiple of block length ({d} bytes).\n",
            .{ align_bytes, layout.lba_size },
        );
        return cli.DriverError.DontPrintHelp;
    }
    const align_lbas: u64 = align_bytes / layout.lba_size;

    var used_ranges: [MAX_PARTITIONS]Range = undefined;
    var used_count: usize = 0;

    for (&loaded.mbr.partitions, 0..) |*entry, i| {
        if (entry.isEmpty()) continue;
        used_ranges[used_count] = partitionSpan(entry, layout.disk_total_lbas).?;
        used_count += 1;

        if (bootable and entry.boot_indicator == .bootable) {
            try ctx.log.print(
                "mbr: partition slot {d} is already marked bootable; only one active partition is allowed.\n",
                .{i},
            );
            return cli.DriverError.DontPrintHelp;
        }
    }

    std.mem.sort(Range, used_ranges[0..used_count], {}, Range.lessThan);

    const max_usable_lba: u64 = @min(layout.disk_total_lbas - 1, std.math.maxInt(u32));
    var chosen: ?Range = null;
    var cursor: u64 = 1;

    for (0..used_count + 1) |gap_idx| {
        const gap_has_limit = gap_idx < used_count;
        const next_start = if (gap_has_limit) used_ranges[gap_idx].start else max_usable_lba + 1;

        if (cursor < next_start and cursor <= max_usable_lba) {
            const gap_end = @min(next_start - 1, max_usable_lba);
            if (alignUp(cursor, align_lbas)) |aligned_start| {
                if (aligned_start <= gap_end) {
                    const available = gap_end - aligned_start + 1;
                    if (requested_lbas == 0) {
                        if (chosen == null or available > (chosen.?.end - chosen.?.start + 1)) {
                            chosen = .{ .start = aligned_start, .end = gap_end };
                        }
                    } else if (available >= requested_lbas) {
                        chosen = .{ .start = aligned_start, .end = aligned_start + requested_lbas - 1 };
                        break;
                    }
                }
            }
        }

        if (gap_has_limit and used_ranges[gap_idx].end >= cursor) {
            if (used_ranges[gap_idx].end >= max_usable_lba) break;
            cursor = used_ranges[gap_idx].end + 1;
        }
    }

    const span = chosen orelse {
        if (requested_lbas == 0) {
            try ctx.log.print(
                "mbr: no aligned free space available (align: {d} bytes). Enlarge the image or pass 'align:0'.\n",
                .{align_bytes},
            );
        } else {
            try ctx.log.print(
                "mbr: not enough contiguous free space for {d} bytes (align: {d} bytes).\n",
                .{ requested_bytes, align_bytes },
            );
        }
        return cli.DriverError.DontPrintHelp;
    };

    var new_entry: PartitionRecord = .{
        .boot_indicator = if (bootable) .bootable else .not_bootable,
        .starting_chs = lbaToChs(span.start, DEFAULT_HEADS, DEFAULT_SECTORS_PER_TRACK),
        .os_type = os_type,
        .ending_chs = lbaToChs(span.end, DEFAULT_HEADS, DEFAULT_SECTORS_PER_TRACK),
    };
    new_entry.setStartingLba(@intCast(span.start));
    new_entry.setSizeInLba(@intCast(span.end - span.start + 1));

    loaded.mbr.partitions[slot] = new_entry;
    try writeSector(view, loaded.sector_buf, &loaded.mbr);

    return try makeSubView(ctx, view, span, layout.lba_size);
}

fn handleOpen(ctx: *const cli.Context, view: *const shared.View, command: *cli.parser.Command) !shared.View {
    if (command.arguments.len > 0) {
        try ctx.log.print("mbr: 'open' command expects 0 arguments but found {d}.\n", .{command.arguments.len});
        return cli.DriverError.DontPrintHelp;
    }

    const layout = try validateLayout(ctx, view);
    var loaded = try loadMbr(ctx, view, layout);
    defer loaded.deinit(ctx.gpa);

    const filter_index: ?usize = if (command.parameters.get("index") != null) blk: {
        const idx = try command.parameters.expect(ctx, .numeric, "index", null);
        if (idx < 0 or idx >= MAX_PARTITIONS) {
            try ctx.log.print("mbr: parameter 'index' ({d}) is out of range (0..{d}).\n", .{ idx, MAX_PARTITIONS - 1 });
            return cli.DriverError.DontPrintHelp;
        }
        break :blk @intCast(idx);
    } else null;

    const filter_type = try resolveOsType(ctx, command, true);

    const filter_bootable: ?bool = if (command.parameters.get("bootable") != null)
        try command.parameters.expect(ctx, .boolean, "bootable", null)
    else
        null;

    const has_selector = filter_index != null or filter_type != null or filter_bootable != null;
    const is_protective = isPureProtectiveMbr(&loaded.mbr);

    // Allow bare `mbr open` on a protective MBR to enter the GPT region directly.
    if (!has_selector and !is_protective) {
        try ctx.log.print("mbr: 'open' requires at least one selector ('index', 'type', or 'bootable').\n", .{});
        return cli.DriverError.DontPrintHelp;
    }

    var matched_span: ?Range = null;
    var match_count: usize = 0;

    for (&loaded.mbr.partitions, 0..) |*entry, i| {
        if (entry.isEmpty()) continue;

        if (filter_index) |wanted_idx| {
            if (i != wanted_idx) continue;
        }
        if (filter_type) |wanted_type| {
            if (entry.os_type != wanted_type) continue;
        }
        if (filter_bootable) |wanted_boot| {
            if ((entry.boot_indicator == .bootable) != wanted_boot) continue;
        }

        matched_span = partitionSpan(entry, layout.disk_total_lbas).?;
        match_count += 1;
    }

    if (match_count == 0) {
        if (is_protective) {
            try ctx.log.print(
                "mbr: no matching partition found (this image uses a GPT protective MBR; use 'type:protective' or the 'gpt' driver).\n",
                .{},
            );
        } else {
            try ctx.log.print("mbr: no matching partition found.\n", .{});
        }
        return cli.DriverError.DontPrintHelp;
    }

    if (match_count > 1) {
        try ctx.log.print(
            "mbr: {d} partitions match your criteria; refine with 'index:<0-3>', 'type:<type>', or 'bootable:<bool>'.\n",
            .{match_count},
        );
        return cli.DriverError.DontPrintHelp;
    }

    return try makeSubView(ctx, view, matched_span.?, layout.lba_size);
}

// --- //

pub fn handle(ctx: *const cli.Context, view: shared.View, commands: []cli.parser.Command) anyerror!?shared.View {
    var result_view: ?shared.View = null;

    for (commands) |*command| {
        if (std.mem.eql(u8, command.name, "format")) {
            result_view = try handleFormat(ctx, &view, command);
        } else if (std.mem.eql(u8, command.name, "create")) {
            result_view = try handleCreate(ctx, &view, command);
        } else if (std.mem.eql(u8, command.name, "open")) {
            result_view = try handleOpen(ctx, &view, command);
        } else {
            try ctx.log.print("mbr: unknown command '{s}'.\n", .{command.name});
            return cli.DriverError.DontPrintHelp;
        }
    }

    return result_view;
}
