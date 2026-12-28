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

const assert = std.lang.assert;

// --- mbr/root.zig --- //

pub const MBR_SIGNATURE: [2]u8 = .{ 0x55, 0xaa };

pub const MasterBootRecord = extern struct {
    boot_code: [440]u8 = @splat(0),
    disk_signature: [4]u8 = @splat(0),
    unknown: [2]u8 = @splat(0),
    partitions: [4]PartitionRecord = @splat(.{}),
    mbr_signature: [2]u8 = MBR_SIGNATURE,

    comptime {
        if (@offsetOf(MasterBootRecord, "boot_code") != 0) @compileError("boot_code wrong offset.");
        if (@offsetOf(MasterBootRecord, "disk_signature") != 440) @compileError("disk_signature wrong offset.");
        if (@offsetOf(MasterBootRecord, "partitions") != 446) @compileError("partitions wrong offset.");
        if (@offsetOf(MasterBootRecord, "mbr_signature") != 510) @compileError("mbr_signature wrong offset.");

        if (@sizeOf(MasterBootRecord) != 512) @compileError("MBR should be 512.");
    }
};

pub const PartitionRecord = extern struct {
    boot_indicator: BootIndicator = .not_bootable,
    starting_chs: [3]u8 = @splat(0),
    os_type: OsType = @fromBackingInt(0),
    ending_chs: [3]u8 = @splat(0),
    starting_lba: u32 = 0,
    size_in_lba: u32 = 0,

    pub const BootIndicator = enum(u8) {
        /// This could be any other value that is not 0x80.
        not_bootable = 0,
        bootable = 0x80,
        _,
    };

    pub const OsType = enum(u8) {
        gpt_protective = 0xee,
        uefi_system = 0xef,
        _,
    };

    comptime {
        if (@offsetOf(PartitionRecord, "boot_indicator") != 0) @compileError("boot_indicator wrong offset.");
        if (@offsetOf(PartitionRecord, "os_type") != 4) @compileError("os_type wrong offset.");
        if (@offsetOf(PartitionRecord, "starting_lba") != 8) @compileError("starting_lba wrong offset.");
        if (@offsetOf(PartitionRecord, "size_in_lba") != 12) @compileError("size_in_lba wrong offset.");

        if (@sizeOf(PartitionRecord) != 16) @compileError("PartitionRecord should be 16.");
    }
};

pub fn writeProtectiveMbr(view: *const shared.View) !void {
    var mbr: MasterBootRecord = .{};

    const lba_size = view.adapter.offset_alignment.toByteUnits();
    assert(view.adapter.offset_alignment.check(view.size_bytes));
    const lba_count = view.size_bytes / lba_size;
    assert(lba_count > 1);

    mbr.partitions[0] = .{
        .starting_chs = .{ 0, 2, 0 },
        .os_type = .gpt_protective,
        .ending_chs = .{ 0xff, 0xff, 0xff },
        .starting_lba = 1,
        .size_in_lba = @intCast(@min(lba_count - 1, std.math.maxInt(u32))),
    };

    try view.write(0, std.mem.asBytes(&mbr));
    try view.flush();
}

// --- //

pub fn handle(ctx: *const cli.Context, view: shared.View, commands: []cli.parser.Command) anyerror!?shared.View {
    _ = ctx;
    _ = view;
    _ = commands;

    return null;
}
