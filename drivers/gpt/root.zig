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

//! GUID Partition Table (GPT) implementation.
//! Expects a view starting at disk LBA 1 (immediately after the protective MBR).

const std = @import("std");
const shared = @import("shared");
const cli = @import("cli");

const assert = std.safety.assert;

// --- gpt/root.zig --- //

pub const GPT_SIGNATURE: [8]u8 = "EFI PART".*;
pub const GPT_REVISION: u32 = 0x0001_0000;
pub const HEADER_SIZE: u32 = 92;
pub const DEFAULT_ENTRY_COUNT: u32 = 128;
pub const MIN_ENTRIES_ARRAY_BYTES: usize = 16 * 1024;
pub const DEFAULT_ALIGN_BYTES: isize = 1024 * 1024;
pub const MAX_NAME_CODE_UNITS: usize = 36;

pub const ZERO_GUID: [16]u8 = @splat(0);

/// EFI System Partition: C12A7328-F81F-11D2-BA4B-00A0C93EC93B (UEFI mixed-endian layout).
pub const ESP_TYPE_GUID: [16]u8 = .{
    0x28, 0x73, 0x2a, 0xc1,
    0x1f, 0xf8,
    0xd2, 0x11,
    0xba, 0x4b,
    0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b,
};

pub const Header = extern struct {
    signature: [8]u8 = GPT_SIGNATURE,
    revision: u32 align(1) = GPT_REVISION,
    header_size: u32 align(1) = HEADER_SIZE,
    header_crc32: u32 align(1) = 0,
    reserved: u32 align(1) = 0,
    my_lba: u64 align(1) = 0,
    alternate_lba: u64 align(1) = 0,
    first_usable_lba: u64 align(1) = 0,
    last_usable_lba: u64 align(1) = 0,
    disk_guid: [16]u8 = ZERO_GUID,
    partition_entry_lba: u64 align(1) = 0,
    number_of_partition_entries: u32 align(1) = DEFAULT_ENTRY_COUNT,
    size_of_partition_entry: u32 align(1) = @sizeOf(PartitionEntry),
    partition_entry_array_crc32: u32 align(1) = 0,

    comptime {
        if (@offsetOf(Header, "signature") != 0) @compileError("signature wrong offset.");
        if (@offsetOf(Header, "revision") != 8) @compileError("revision wrong offset.");
        if (@offsetOf(Header, "header_size") != 12) @compileError("header_size wrong offset.");
        if (@offsetOf(Header, "header_crc32") != 16) @compileError("header_crc32 wrong offset.");
        if (@offsetOf(Header, "reserved") != 20) @compileError("reserved wrong offset.");
        if (@offsetOf(Header, "my_lba") != 24) @compileError("my_lba wrong offset.");
        if (@offsetOf(Header, "alternate_lba") != 32) @compileError("alternate_lba wrong offset.");
        if (@offsetOf(Header, "first_usable_lba") != 40) @compileError("first_usable_lba wrong offset.");
        if (@offsetOf(Header, "last_usable_lba") != 48) @compileError("last_usable_lba wrong offset.");
        if (@offsetOf(Header, "disk_guid") != 56) @compileError("disk_guid wrong offset.");
        if (@offsetOf(Header, "partition_entry_lba") != 72) @compileError("partition_entry_lba wrong offset.");
        if (@offsetOf(Header, "number_of_partition_entries") != 80) @compileError("number_of_partition_entries wrong offset.");
        if (@offsetOf(Header, "size_of_partition_entry") != 84) @compileError("size_of_partition_entry wrong offset.");
        if (@offsetOf(Header, "partition_entry_array_crc32") != 88) @compileError("partition_entry_array_crc32 wrong offset.");

        if (@sizeOf(Header) != HEADER_SIZE) @compileError("GPT Header should be 92 bytes.");
    }
};

pub const PartitionEntry = extern struct {
    partition_type_guid: [16]u8 = ZERO_GUID,
    unique_partition_guid: [16]u8 = ZERO_GUID,
    starting_lba: u64 align(1) = 0,
    ending_lba: u64 align(1) = 0,
    attributes: u64 align(1) = 0,
    partition_name: [MAX_NAME_CODE_UNITS]u16 align(1) = @splat(0),

    comptime {
        if (@offsetOf(PartitionEntry, "partition_type_guid") != 0) @compileError("partition_type_guid wrong offset.");
        if (@offsetOf(PartitionEntry, "unique_partition_guid") != 16) @compileError("unique_partition_guid wrong offset.");
        if (@offsetOf(PartitionEntry, "starting_lba") != 32) @compileError("starting_lba wrong offset.");
        if (@offsetOf(PartitionEntry, "ending_lba") != 40) @compileError("ending_lba wrong offset.");
        if (@offsetOf(PartitionEntry, "attributes") != 48) @compileError("attributes wrong offset.");
        if (@offsetOf(PartitionEntry, "partition_name") != 56) @compileError("partition_name wrong offset.");

        if (@sizeOf(PartitionEntry) != 128) @compileError("PartitionEntry should be 128 bytes.");
    }
};

const Table = struct {
    header: Header,
    lba_size: u64,
    disk_total_lbas: u64,
    entries_io_buf: []u8,
    entries_byte_len: usize,

    fn deinit(self: *Table, allocator: std.mem.Allocator) void {
        allocator.free(self.entries_io_buf);
    }

    fn readEntry(self: *const Table, index: usize) PartitionEntry {
        const entry_size: usize = self.header.size_of_partition_entry;
        const start = index * entry_size;
        var entry: PartitionEntry = undefined;
        @memcpy(std.mem.asBytes(&entry), self.entries_io_buf[start .. start + @sizeOf(PartitionEntry)]);
        return entry;
    }

    fn writeEntry(self: *Table, index: usize, entry: *const PartitionEntry) void {
        const entry_size: usize = self.header.size_of_partition_entry;
        const start = index * entry_size;
        @memcpy(self.entries_io_buf[start .. start + @sizeOf(PartitionEntry)], std.mem.asBytes(entry));
    }
};

const Range = struct {
    start: u64,
    end: u64,

    fn lessThan(_: void, a: Range, b: Range) bool {
        return a.start < b.start;
    }
};

const Layout = struct {
    lba_size: u64,
    disk_total_lbas: u64,
};

fn diskLbaToOffset(disk_lba: u64, lba_size: u64) u64 {
    assert(disk_lba >= 1);
    return (disk_lba - 1) * lba_size;
}

fn isZeroGuid(guid: [16]u8) bool {
    return std.mem.eql(u8, &guid, &ZERO_GUID);
}

fn alignUp(value: u64, alignment: u64) ?u64 {
    if (alignment <= 1) return value;
    const rem = value % alignment;
    if (rem == 0) return value;
    return std.math.add(u64, value, alignment - rem) catch null;
}

fn computeHeaderCrc32(header_bytes: []const u8) u32 {
    assert(header_bytes.len >= HEADER_SIZE);
    var crc = std.hash.Crc32.init();
    crc.update(header_bytes[0..16]);
    crc.update(&.{ 0, 0, 0, 0 });
    crc.update(header_bytes[20..]);
    return crc.final();
}

/// Parses a standard UUID string ("xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx")
/// into the UEFI/GPT mixed-endian binary representation.
pub fn parseGuid(text: []const u8) ?[16]u8 {
    if (text.len != 36) return null;
    for (text, 0..) |c, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (c != '-') return null;
        } else if (!std.ascii.isHex(c)) {
            return null;
        }
    }

    var guid: [16]u8 = undefined;
    const d1 = std.fmt.parseInt(u32, text[0..8], 16) catch return null;
    const d2 = std.fmt.parseInt(u16, text[9..13], 16) catch return null;
    const d3 = std.fmt.parseInt(u16, text[14..18], 16) catch return null;
    std.mem.writeInt(u32, guid[0..4], d1, .little);
    std.mem.writeInt(u16, guid[4..6], d2, .little);
    std.mem.writeInt(u16, guid[6..8], d3, .little);

    guid[8] = std.fmt.parseInt(u8, text[19..21], 16) catch return null;
    guid[9] = std.fmt.parseInt(u8, text[21..23], 16) catch return null;
    for (0..6) |i| {
        const start = 24 + i * 2;
        guid[10 + i] = std.fmt.parseInt(u8, text[start .. start + 2], 16) catch return null;
    }

    return guid;
}

/// Deterministic RFC 4122 v4-formatted GUID (keeps image builds reproducible).
fn deriveGuid(tag: []const u8, a: [16]u8, b: u64, c: u64, name: []const u8) [16]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(tag);
    hasher.update(&a);
    hasher.update(std.mem.asBytes(&b));
    hasher.update(std.mem.asBytes(&c));
    hasher.update(name);

    var digest: [32]u8 = undefined;
    hasher.final(&digest);

    var guid: [16]u8 = digest[0..16].*;
    // Mixed-endian UEFI layout: version nibble sits in byte 7 (high byte of u16 data3).
    guid[7] = (guid[7] & 0x0f) | 0x40;
    guid[8] = (guid[8] & 0x3f) | 0x80;
    return guid;
}

fn encodePartitionName(name: []const u8) error{ InvalidUtf8, NameTooLong }![MAX_NAME_CODE_UNITS]u16 {
    const utf16_len = std.unicode.calcUtf16LeLen(name) catch return error.InvalidUtf8;
    if (utf16_len > MAX_NAME_CODE_UNITS) return error.NameTooLong;

    var out: [MAX_NAME_CODE_UNITS]u16 = @splat(0);
    _ = std.unicode.utf8ToUtf16Le(&out, name) catch return error.InvalidUtf8;
    return out;
}

fn validateLayout(ctx: *const cli.Context, view: *const shared.View) !Layout {
    const lba_size: u64 = view.adapter.offset_alignment.toByteUnits();
    if (lba_size < 512) {
        try ctx.log.print("gpt: block length ({d} bytes) must be at least 512 bytes.\n", .{lba_size});
        return cli.DriverError.DontPrintHelp;
    }
    if (!view.adapter.offset_alignment.check(view.size_bytes)) {
        try ctx.log.print(
            "gpt: view size ({d} bytes) is not aligned to block length ({d} bytes).\n",
            .{ view.size_bytes, lba_size },
        );
        return cli.DriverError.DontPrintHelp;
    }

    const view_lbas: u64 = @as(u64, view.size_bytes) / lba_size;
    if (view_lbas < 3) {
        try ctx.log.print("gpt: image is too small to hold a GPT.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }

    return .{
        .lba_size = lba_size,
        // View offset 0 corresponds to disk LBA 1 (LBA 0 is the protective MBR).
        .disk_total_lbas = view_lbas + 1,
    };
}

fn writeTable(
    allocator: std.mem.Allocator,
    view: *const shared.View,
    lba_size: u64,
    disk_total_lbas: u64,
    base_header: Header,
    entries_io_buf: []const u8,
    entries_byte_len: usize,
) !void {
    assert(entries_io_buf.len % lba_size == 0);
    const entries_lba_count: u64 = entries_io_buf.len / lba_size;
    const backup_entries_lba: u64 = disk_total_lbas - 1 - entries_lba_count;
    const entries_crc = std.hash.Crc32.hash(entries_io_buf[0..entries_byte_len]);

    const sector_buf = try allocator.alloc(u8, @intCast(lba_size));
    defer allocator.free(sector_buf);

    // Primary and backup partition entry arrays.
    try view.write(@intCast(diskLbaToOffset(2, lba_size)), entries_io_buf);
    try view.write(@intCast(diskLbaToOffset(backup_entries_lba, lba_size)), entries_io_buf);

    // Primary GPT header (disk LBA 1 -> view offset 0).
    var primary = base_header;
    primary.header_size = HEADER_SIZE;
    primary.header_crc32 = 0;
    primary.my_lba = 1;
    primary.alternate_lba = disk_total_lbas - 1;
    primary.partition_entry_lba = 2;
    primary.partition_entry_array_crc32 = entries_crc;

    @memset(sector_buf, 0);
    @memcpy(sector_buf[0..HEADER_SIZE], std.mem.asBytes(&primary));
    primary.header_crc32 = computeHeaderCrc32(sector_buf[0..HEADER_SIZE]);
    std.mem.writeInt(u32, sector_buf[16..20], primary.header_crc32, .little);
    try view.write(@intCast(diskLbaToOffset(1, lba_size)), sector_buf);

    // Backup GPT header (last disk LBA).
    var backup = primary;
    backup.header_crc32 = 0;
    backup.my_lba = disk_total_lbas - 1;
    backup.alternate_lba = 1;
    backup.partition_entry_lba = backup_entries_lba;

    @memset(sector_buf, 0);
    @memcpy(sector_buf[0..HEADER_SIZE], std.mem.asBytes(&backup));
    backup.header_crc32 = computeHeaderCrc32(sector_buf[0..HEADER_SIZE]);
    std.mem.writeInt(u32, sector_buf[16..20], backup.header_crc32, .little);
    try view.write(@intCast(diskLbaToOffset(disk_total_lbas - 1, lba_size)), sector_buf);

    try view.flush();
}

fn loadTable(ctx: *const cli.Context, view: *const shared.View) !Table {
    const layout = try validateLayout(ctx, view);
    const lba_size = layout.lba_size;
    const disk_total_lbas = layout.disk_total_lbas;

    const sector_buf = try ctx.gpa.alloc(u8, @intCast(lba_size));
    defer ctx.gpa.free(sector_buf);

    try view.read(0, sector_buf);

    var header: Header = undefined;
    @memcpy(std.mem.asBytes(&header), sector_buf[0..HEADER_SIZE]);

    if (!std.mem.eql(u8, &header.signature, &GPT_SIGNATURE)) {
        try ctx.log.print("gpt: missing GPT signature at LBA 1. Run 'gpt format' first.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }
    if (header.header_size < HEADER_SIZE or header.header_size > lba_size) {
        try ctx.log.print("gpt: invalid GPT header size ({d} bytes).\n", .{header.header_size});
        return cli.DriverError.DontPrintHelp;
    }
    if (computeHeaderCrc32(sector_buf[0..header.header_size]) != header.header_crc32) {
        try ctx.log.print("gpt: invalid primary GPT header CRC32.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }
    if (header.size_of_partition_entry < @sizeOf(PartitionEntry) or header.number_of_partition_entries == 0) {
        try ctx.log.print("gpt: invalid partition entry geometry.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }
    if (header.my_lba != 1 or header.alternate_lba >= disk_total_lbas or header.first_usable_lba > header.last_usable_lba or header.last_usable_lba >= header.alternate_lba) {
        try ctx.log.print("gpt: GPT header LBA bounds are inconsistent with image size.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }

    const entries_byte_len = std.math.mul(usize, header.number_of_partition_entries, header.size_of_partition_entry) catch {
        try ctx.log.print("gpt: partition entry array size overflow.\n", .{});
        return cli.DriverError.DontPrintHelp;
    };
    const entries_lba_count: u64 = std.math.divCeil(u64, entries_byte_len, lba_size) catch unreachable;
    const primary_entries_end = std.math.add(u64, header.partition_entry_lba, entries_lba_count) catch {
        try ctx.log.print("gpt: partition entry array LBA overflow.\n", .{});
        return cli.DriverError.DontPrintHelp;
    };
    if (header.partition_entry_lba < 2 or primary_entries_end > header.first_usable_lba) {
        try ctx.log.print("gpt: primary partition entry array overlaps usable LBA range.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }
    if (entries_lba_count >= header.alternate_lba or header.last_usable_lba >= header.alternate_lba - entries_lba_count) {
        try ctx.log.print("gpt: backup partition entry array overlaps usable LBA range.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }

    const io_len = std.math.mul(usize, @intCast(entries_lba_count), @intCast(lba_size)) catch {
        try ctx.log.print("gpt: partition entry buffer size overflow.\n", .{});
        return cli.DriverError.DontPrintHelp;
    };
    const entries_io_buf = try ctx.gpa.alloc(u8, io_len);
    errdefer ctx.gpa.free(entries_io_buf);

    try view.read(@intCast(diskLbaToOffset(header.partition_entry_lba, lba_size)), entries_io_buf);

    const computed_entries_crc = std.hash.Crc32.hash(entries_io_buf[0..entries_byte_len]);
    if (computed_entries_crc != header.partition_entry_array_crc32) {
        try ctx.log.print("gpt: invalid partition entry array CRC32.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }

    return .{
        .header = header,
        .lba_size = lba_size,
        .disk_total_lbas = disk_total_lbas,
        .entries_io_buf = entries_io_buf,
        .entries_byte_len = entries_byte_len,
    };
}

fn resolveTypeGuid(ctx: *const cli.Context, command: *cli.parser.Command, required: bool) !?[16]u8 {
    const has_type = command.parameters.get("type") != null;
    const has_guid = command.parameters.get("guid") != null;

    if (!has_type) {
        if (has_guid) {
            try ctx.log.print("gpt: parameter 'guid' requires 'type:custom'.\n", .{});
            return cli.DriverError.DontPrintHelp;
        }
        if (required) return ESP_TYPE_GUID;
        return null;
    }

    const type_param = try command.parameters.expect(ctx, .lowered, "type", "esp");
    if (std.mem.eql(u8, type_param, "esp")) {
        if (has_guid) {
            try ctx.log.print("gpt: parameter 'guid' can only be used with 'type:custom'.\n", .{});
            return cli.DriverError.DontPrintHelp;
        }
        return ESP_TYPE_GUID;
    } else if (std.mem.eql(u8, type_param, "custom")) {
        const raw_guid = (command.parameters.get("guid") orelse {
            try ctx.log.print("gpt: missing parameter 'guid' required by 'type:custom'.\n", .{});
            return cli.DriverError.DontPrintHelp;
        });
        const parsed = parseGuid(raw_guid) orelse {
            try ctx.log.print("gpt: invalid GUID '{s}'. Expected format 'xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx'.\n", .{raw_guid});
            return cli.DriverError.DontPrintHelp;
        };
        if (isZeroGuid(parsed)) {
            try ctx.log.print("gpt: partition type GUID cannot be all zeros.\n", .{});
            return cli.DriverError.DontPrintHelp;
        }
        return parsed;
    } else {
        try ctx.log.print("gpt: unknown partition type '{s}'. Expected 'esp' or 'custom'.\n", .{type_param});
        return cli.DriverError.DontPrintHelp;
    }
}

fn handleFormat(ctx: *const cli.Context, view: *const shared.View, command: *cli.parser.Command) !void {
    if (command.arguments.len > 0) {
        try ctx.log.print("gpt: 'format' command expects 0 arguments but found {d}.\n", .{command.arguments.len});
        return cli.DriverError.DontPrintHelp;
    }

    const layout = try validateLayout(ctx, view);
    const entries_signed = try command.parameters.expect(ctx, .numeric, "entries", DEFAULT_ENTRY_COUNT);
    if (entries_signed <= 0 or entries_signed > std.math.maxInt(u32)) {
        try ctx.log.print("gpt: parameter 'entries' must be between 1 and {d}.\n", .{std.math.maxInt(u32)});
        return cli.DriverError.DontPrintHelp;
    }
    const entry_count: u32 = @intCast(entries_signed);
    const entries_byte_len = std.math.mul(usize, entry_count, @sizeOf(PartitionEntry)) catch {
        try ctx.log.print("gpt: parameter 'entries' is too large.\n", .{});
        return cli.DriverError.DontPrintHelp;
    };
    if (entries_byte_len < MIN_ENTRIES_ARRAY_BYTES) {
        try ctx.log.print("gpt: parameter 'entries' must reserve at least {d} bytes ({d} entries).\n", .{
            MIN_ENTRIES_ARRAY_BYTES,
            MIN_ENTRIES_ARRAY_BYTES / @sizeOf(PartitionEntry),
        });
        return cli.DriverError.DontPrintHelp;
    }

    const entries_lba_count: u64 = std.math.divCeil(u64, entries_byte_len, layout.lba_size) catch unreachable;
    const min_disk_lbas = 4 + 2 * entries_lba_count;
    if (layout.disk_total_lbas < min_disk_lbas) {
        try ctx.log.print(
            "gpt: image is too small ({d} LBAs). Need at least {d} LBAs ({d} bytes).\n",
            .{ layout.disk_total_lbas, min_disk_lbas, min_disk_lbas * layout.lba_size },
        );
        return cli.DriverError.DontPrintHelp;
    }

    const disk_guid = if (command.parameters.get("diskguid")) |val| blk: {
        const parsed = parseGuid(val) orelse {
            try ctx.log.print("gpt: invalid disk GUID '{s}'. Expected format 'xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx'.\n", .{val});
            return cli.DriverError.DontPrintHelp;
        };
        if (isZeroGuid(parsed)) {
            try ctx.log.print("gpt: disk GUID cannot be all zeros.\n", .{});
            return cli.DriverError.DontPrintHelp;
        }
        break :blk parsed;
    } else deriveGuid("imgutil-gpt-disk", ZERO_GUID, layout.disk_total_lbas, layout.lba_size, "");

    const io_len = @as(usize, @intCast(entries_lba_count * layout.lba_size));
    const entries_io_buf = try ctx.gpa.alloc(u8, io_len);
    defer ctx.gpa.free(entries_io_buf);
    @memset(entries_io_buf, 0);

    const header: Header = .{
        .first_usable_lba = 2 + entries_lba_count,
        .last_usable_lba = layout.disk_total_lbas - 2 - entries_lba_count,
        .disk_guid = disk_guid,
        .number_of_partition_entries = entry_count,
        .size_of_partition_entry = @sizeOf(PartitionEntry),
    };

    try writeTable(ctx.gpa, view, layout.lba_size, layout.disk_total_lbas, header, entries_io_buf, entries_byte_len);
}

fn handleCreate(ctx: *const cli.Context, view: *const shared.View, command: *cli.parser.Command) !shared.View {
    if (command.arguments.len > 0) {
        try ctx.log.print("gpt: 'create' command expects 0 arguments but found {d}.\n", .{command.arguments.len});
        return cli.DriverError.DontPrintHelp;
    }

    var table = try loadTable(ctx, view);
    defer table.deinit(ctx.gpa);

    if (table.header.alternate_lba != table.disk_total_lbas - 1) {
        try ctx.log.print(
            "gpt: image size changed (GPT expects {d} LBAs, image has {d} LBAs).\n",
            .{ table.header.alternate_lba + 1, table.disk_total_lbas },
        );
        return cli.DriverError.DontPrintHelp;
    }

    const raw_name = (command.parameters.get("name") orelse {
        try ctx.log.print("gpt: missing parameter 'name'.\n", .{});
        return cli.DriverError.DontPrintHelp;
    });
    if (raw_name.len == 0) {
        try ctx.log.print("gpt: parameter 'name' cannot be empty.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }
    const encoded_name = encodePartitionName(raw_name) catch |err| switch (err) {
        error.InvalidUtf8 => {
            try ctx.log.print("gpt: parameter 'name' is not valid UTF-8.\n", .{});
            return cli.DriverError.DontPrintHelp;
        },
        error.NameTooLong => {
            try ctx.log.print("gpt: parameter 'name' exceeds {d} UTF-16 code units.\n", .{MAX_NAME_CODE_UNITS});
            return cli.DriverError.DontPrintHelp;
        },
    };

    const type_guid = (try resolveTypeGuid(ctx, command, true)).?;

    const size_signed = try command.parameters.expect(ctx, .numeric, "size", 0);
    if (size_signed < 0) {
        try ctx.log.print("gpt: parameter 'size' must be 0 (max) or positive.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }
    const requested_bytes: u64 = @intCast(size_signed);
    if (requested_bytes != 0 and requested_bytes % table.lba_size != 0) {
        try ctx.log.print(
            "gpt: partition size ({d} bytes) is misaligned with block length ({d} bytes).\n",
            .{ requested_bytes, table.lba_size },
        );
        return cli.DriverError.DontPrintHelp;
    }
    const requested_lbas: u64 = requested_bytes / table.lba_size;

    const align_signed = try command.parameters.expect(ctx, .numeric, "align", DEFAULT_ALIGN_BYTES);
    if (align_signed < 0) {
        try ctx.log.print("gpt: parameter 'align' must be 0 or positive.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }
    const align_bytes: u64 = if (align_signed == 0) table.lba_size else @intCast(align_signed);
    if (align_bytes % table.lba_size != 0) {
        try ctx.log.print(
            "gpt: parameter 'align' ({d} bytes) must be a multiple of block length ({d} bytes).\n",
            .{ align_bytes, table.lba_size },
        );
        return cli.DriverError.DontPrintHelp;
    }
    const align_lbas: u64 = align_bytes / table.lba_size;

    const attrs_signed = try command.parameters.expect(ctx, .numeric, "attributes", 0);
    if (attrs_signed < 0) {
        try ctx.log.print("gpt: parameter 'attributes' must be non-negative.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }
    const attributes: u64 = @intCast(attrs_signed);

    var free_slot: ?usize = null;
    var used: std.ArrayList(Range) = .empty;
    defer used.deinit(ctx.gpa);

    for (0..table.header.number_of_partition_entries) |i| {
        const entry = table.readEntry(i);
        if (isZeroGuid(entry.partition_type_guid)) {
            if (free_slot == null) free_slot = i;
        } else {
            try used.append(ctx.gpa, .{ .start = entry.starting_lba, .end = entry.ending_lba });
        }
    }

    const slot = free_slot orelse {
        try ctx.log.print("gpt: partition table is full ({d} entries).\n", .{table.header.number_of_partition_entries});
        return cli.DriverError.DontPrintHelp;
    };

    std.mem.sort(Range, used.items, {}, Range.lessThan);

    var chosen: ?Range = null;
    var cursor: u64 = table.header.first_usable_lba;
    var gap_idx: usize = 0;

    while (gap_idx <= used.items.len) : (gap_idx += 1) {
        const gap_end = if (gap_idx < used.items.len)
            (if (used.items[gap_idx].start > cursor) used.items[gap_idx].start - 1 else cursor - 1)
        else
            table.header.last_usable_lba;

        if (cursor <= gap_end) {
            if (alignUp(cursor, align_lbas)) |aligned_start| {
                if (aligned_start <= gap_end) {
                    const available = gap_end - aligned_start + 1;
                    if (requested_lbas == 0) {
                        // Maximize usable size when size:0 is requested.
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

        if (gap_idx < used.items.len and used.items[gap_idx].end >= cursor) {
            if (used.items[gap_idx].end >= table.header.last_usable_lba) break;
            cursor = used.items[gap_idx].end + 1;
        }
    }

    const range = chosen orelse {
        if (requested_lbas == 0) {
            try ctx.log.print(
                "gpt: no aligned free space available (align: {d} bytes). Enlarge the image or pass 'align:0'.\n",
                .{align_bytes},
            );
        } else {
            try ctx.log.print(
                "gpt: not enough contiguous free space for {d} bytes (align: {d} bytes).\n",
                .{ requested_bytes, align_bytes },
            );
        }
        return cli.DriverError.DontPrintHelp;
    };

    const unique_guid = if (command.parameters.get("partguid")) |val| blk: {
        const parsed = parseGuid(val) orelse {
            try ctx.log.print("gpt: invalid partition GUID '{s}'. Expected format 'xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx'.\n", .{val});
            return cli.DriverError.DontPrintHelp;
        };
        if (isZeroGuid(parsed)) {
            try ctx.log.print("gpt: unique partition GUID cannot be all zeros.\n", .{});
            return cli.DriverError.DontPrintHelp;
        }
        break :blk parsed;
    } else deriveGuid("imgutil-gpt-part", table.header.disk_guid, slot, range.start, raw_name);

    const new_entry: PartitionEntry = .{
        .partition_type_guid = type_guid,
        .unique_partition_guid = unique_guid,
        .starting_lba = range.start,
        .ending_lba = range.end,
        .attributes = attributes,
        .partition_name = encoded_name,
    };
    table.writeEntry(slot, &new_entry);

    try writeTable(
        ctx.gpa,
        view,
        table.lba_size,
        table.disk_total_lbas,
        table.header,
        table.entries_io_buf,
        table.entries_byte_len,
    );

    const part_offset = diskLbaToOffset(range.start, table.lba_size);
    const part_size = (range.end - range.start + 1) * table.lba_size;
    return try view.subView(@intCast(part_offset), @intCast(part_size));
}

fn handleOpen(ctx: *const cli.Context, view: *const shared.View, command: *cli.parser.Command) !shared.View {
    if (command.arguments.len > 0) {
        try ctx.log.print("gpt: 'open' command expects 0 arguments but found {d}.\n", .{command.arguments.len});
        return cli.DriverError.DontPrintHelp;
    }

    var table = try loadTable(ctx, view);
    defer table.deinit(ctx.gpa);

    const filter_name = if (command.parameters.get("name")) |val| blk: {
        if (val.len == 0) {
            try ctx.log.print("gpt: parameter 'name' cannot be empty.\n", .{});
            return cli.DriverError.DontPrintHelp;
        }
        break :blk encodePartitionName(val) catch |err| switch (err) {
            error.InvalidUtf8 => {
                try ctx.log.print("gpt: parameter 'name' is not valid UTF-8.\n", .{});
                return cli.DriverError.DontPrintHelp;
            },
            error.NameTooLong => {
                try ctx.log.print("gpt: parameter 'name' exceeds {d} UTF-16 code units.\n", .{MAX_NAME_CODE_UNITS});
                return cli.DriverError.DontPrintHelp;
            },
        };
    } else null;

    const filter_index: ?usize = if (command.parameters.get("index") != null) blk: {
        const idx = try command.parameters.expect(ctx, .numeric, "index", null);
        if (idx < 0 or idx >= table.header.number_of_partition_entries) {
            try ctx.log.print(
                "gpt: parameter 'index' ({d}) is out of range (0..{d}).\n",
                .{ idx, table.header.number_of_partition_entries - 1 },
            );
            return cli.DriverError.DontPrintHelp;
        }
        break :blk @intCast(idx);
    } else null;

    const filter_type = try resolveTypeGuid(ctx, command, false);

    if (filter_name == null and filter_index == null and filter_type == null) {
        try ctx.log.print("gpt: 'open' requires at least one selector ('name', 'index', or 'type').\n", .{});
        return cli.DriverError.DontPrintHelp;
    }

    var matched: ?PartitionEntry = null;
    var match_count: usize = 0;

    for (0..table.header.number_of_partition_entries) |i| {
        if (filter_index) |wanted_idx| {
            if (i != wanted_idx) continue;
        }

        const entry = table.readEntry(i);
        if (isZeroGuid(entry.partition_type_guid)) continue;

        if (filter_type) |wanted_type| {
            if (!std.mem.eql(u8, &entry.partition_type_guid, &wanted_type)) continue;
        }
        if (filter_name) |wanted_name| {
            const entry_name: [MAX_NAME_CODE_UNITS]u16 = entry.partition_name;
            if (!std.mem.eql(u16, &entry_name, &wanted_name)) continue;
        }

        matched = entry;
        match_count += 1;
    }

    if (match_count == 0) {
        try ctx.log.print("gpt: no matching partition found.\n", .{});
        return cli.DriverError.DontPrintHelp;
    }
    if (match_count > 1) {
        try ctx.log.print("gpt: {d} partitions match your criteria; refine with 'index:<n>' or 'name:<name>'.\n", .{match_count});
        return cli.DriverError.DontPrintHelp;
    }

    const entry = matched.?;
    if (entry.starting_lba < table.header.first_usable_lba or entry.ending_lba > table.header.last_usable_lba or entry.starting_lba > entry.ending_lba) {
        try ctx.log.print(
            "gpt: partition LBA range ({d}..{d}) is outside usable bounds ({d}..{d}).\n",
            .{ entry.starting_lba, entry.ending_lba, table.header.first_usable_lba, table.header.last_usable_lba },
        );
        return cli.DriverError.DontPrintHelp;
    }

    const part_offset = diskLbaToOffset(entry.starting_lba, table.lba_size);
    const part_size = (entry.ending_lba - entry.starting_lba + 1) * table.lba_size;
    return try view.subView(@intCast(part_offset), @intCast(part_size));
}

// --- //

pub fn handle(ctx: *const cli.Context, view: shared.View, commands: []cli.parser.Command) anyerror!?shared.View {
    var result_view: ?shared.View = null;

    for (commands) |*command| {
        if (std.mem.eql(u8, command.name, "format")) {
            try handleFormat(ctx, &view, command);
            result_view = null;
        } else if (std.mem.eql(u8, command.name, "create")) {
            result_view = try handleCreate(ctx, &view, command);
        } else if (std.mem.eql(u8, command.name, "open")) {
            result_view = try handleOpen(ctx, &view, command);
        } else {
            try ctx.log.print("gpt: unknown command '{s}'.\n", .{command.name});
            return cli.DriverError.DontPrintHelp;
        }
    }

    return result_view;
}
