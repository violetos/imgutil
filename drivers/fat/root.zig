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

//! FAT12 / FAT16 / FAT32 / exFAT driver backed by ChaN's FatFs.

const std = @import("std");
const shared = @import("shared");
const cli = @import("cli");
const c = @import("c");

const assert = std.safety.assert;

// --- fat/root.zig --- //

pub const IO_CHUNK_SIZE: usize = 64 * 1024;
pub const MKFS_WORK_SIZE: usize = 64 * 1024;

pub const MAX_FAT12_CLUSTERS: u64 = 4084;
pub const MIN_FAT16_CLUSTERS: u64 = 4085;
pub const MAX_FAT16_CLUSTERS: u64 = 65524;
pub const MIN_FAT32_CLUSTERS: u64 = 65525;

pub const FsKind = enum {
    fat12,
    fat16,
    fat32,
    exfat,

    pub fn name(self: FsKind) []const u8 {
        return switch (self) {
            .fat12 => "fat12",
            .fat16 => "fat16",
            .fat32 => "fat32",
            .exfat => "exfat",
        };
    }

    pub fn fsType(self: FsKind) c.BYTE {
        return switch (self) {
            .fat12 => c.FS_FAT12,
            .fat16 => c.FS_FAT16,
            .fat32 => c.FS_FAT32,
            .exfat => c.FS_EXFAT,
        };
    }

    pub fn mkfsFmt(self: FsKind) c.BYTE {
        return switch (self) {
            .fat12, .fat16 => c.FM_FAT | c.FM_SFD,
            .fat32 => c.FM_FAT32 | c.FM_SFD,
            .exfat => c.FM_EXFAT | c.FM_SFD,
        };
    }
};

const ActiveVolume = struct {
    view: *const shared.View,
    sector_size: u64,
    sector_count: u64,
    io: std.Io,
    last_error: ?anyerror = null,
};

var active_volume: ?ActiveVolume = null;

// --- FatFs diskio.h bridge --- //

export fn disk_status(pdrv: c.BYTE) c.DSTATUS {
    if (pdrv != 0 or active_volume == null) return c.STA_NOINIT;
    return 0;
}

export fn disk_initialize(pdrv: c.BYTE) c.DSTATUS {
    if (pdrv != 0 or active_volume == null) return c.STA_NOINIT;
    return 0;
}

export fn disk_read(pdrv: c.BYTE, buff: ?[*]c.BYTE, sector: c.LBA_t, count: c.UINT) c.DRESULT {
    if (pdrv != 0 or count == 0) return c.RES_PARERR;
    const state = &(active_volume orelse return c.RES_NOTRDY);
    const dst_ptr = buff orelse return c.RES_PARERR;

    const start_lba: u64 = @intCast(sector);
    const sec_count: u64 = count;
    const end_lba = std.math.add(u64, start_lba, sec_count) catch return c.RES_PARERR;
    if (end_lba > state.sector_count) return c.RES_PARERR;

    const byte_offset_u64 = std.math.mul(u64, start_lba, state.sector_size) catch return c.RES_PARERR;
    const byte_len_u64 = std.math.mul(u64, sec_count, state.sector_size) catch return c.RES_PARERR;
    const byte_offset = std.math.cast(usize, byte_offset_u64) orelse return c.RES_PARERR;
    const byte_len = std.math.cast(usize, byte_len_u64) orelse return c.RES_PARERR;

    state.view.read(byte_offset, dst_ptr[0..byte_len]) catch |err| {
        state.last_error = err;
        return c.RES_ERROR;
    };
    return c.RES_OK;
}

export fn disk_write(pdrv: c.BYTE, buff: ?[*]const c.BYTE, sector: c.LBA_t, count: c.UINT) c.DRESULT {
    if (pdrv != 0 or count == 0) return c.RES_PARERR;
    const state = &(active_volume orelse return c.RES_NOTRDY);
    const src_ptr = buff orelse return c.RES_PARERR;

    const start_lba: u64 = @intCast(sector);
    const sec_count: u64 = count;
    const end_lba = std.math.add(u64, start_lba, sec_count) catch return c.RES_PARERR;
    if (end_lba > state.sector_count) return c.RES_PARERR;

    const byte_offset_u64 = std.math.mul(u64, start_lba, state.sector_size) catch return c.RES_PARERR;
    const byte_len_u64 = std.math.mul(u64, sec_count, state.sector_size) catch return c.RES_PARERR;
    const byte_offset = std.math.cast(usize, byte_offset_u64) orelse return c.RES_PARERR;
    const byte_len = std.math.cast(usize, byte_len_u64) orelse return c.RES_PARERR;

    state.view.write(byte_offset, src_ptr[0..byte_len]) catch |err| {
        state.last_error = err;
        return c.RES_ERROR;
    };
    return c.RES_OK;
}

export fn disk_ioctl(pdrv: c.BYTE, cmd: c.BYTE, buff: ?*anyopaque) c.DRESULT {
    if (pdrv != 0) return c.RES_PARERR;
    const state = &(active_volume orelse return c.RES_NOTRDY);

    switch (cmd) {
        c.CTRL_SYNC => {
            state.view.flush() catch |err| {
                state.last_error = err;
                return c.RES_ERROR;
            };
            return c.RES_OK;
        },
        c.GET_SECTOR_COUNT => {
            const out_ptr = buff orelse return c.RES_PARERR;
            const value: c.LBA_t = std.math.cast(c.LBA_t, state.sector_count) orelse return c.RES_PARERR;
            @memcpy(@as([*]u8, @ptrCast(out_ptr))[0..@sizeOf(c.LBA_t)], std.mem.asBytes(&value));
            return c.RES_OK;
        },
        c.GET_SECTOR_SIZE => {
            const out_ptr = buff orelse return c.RES_PARERR;
            const value: c.WORD = @intCast(state.sector_size);
            @memcpy(@as([*]u8, @ptrCast(out_ptr))[0..@sizeOf(c.WORD)], std.mem.asBytes(&value));
            return c.RES_OK;
        },
        c.GET_BLOCK_SIZE => {
            const out_ptr = buff orelse return c.RES_PARERR;
            const value: c.DWORD = 1;
            @memcpy(@as([*]u8, @ptrCast(out_ptr))[0..@sizeOf(c.DWORD)], std.mem.asBytes(&value));
            return c.RES_OK;
        },
        else => return c.RES_PARERR,
    }
}

export fn get_fattime() c.DWORD {
    const fallback: c.DWORD = ((@as(c.DWORD, 2026 - 1980)) << 25) | (1 << 21) | (1 << 16);
    const state = active_volume orelse return fallback;

    const now_secs: i64 = std.Io.Clock.real.now(state.io).toSeconds();
    if (now_secs < 315_532_800) return fallback; // 1980-01-01 00:00:00 UTC

    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(now_secs) };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = es.getDaySeconds();

    const year: u32 = @min(@max(year_day.year, 1980), 2107) - 1980;
    const month: u32 = month_day.month.numeric();
    const day: u32 = @as(u32, month_day.day_index) + 1;
    const hour: u32 = day_secs.getHoursIntoDay();
    const minute: u32 = day_secs.getMinutesIntoHour();
    const sec_half: u32 = day_secs.getSecondsIntoMinute() / 2;

    return (year << 25) | (month << 21) | (day << 16) | (hour << 11) | (minute << 5) | sec_half;
}

comptime {
    _ = disk_status;
    _ = disk_initialize;
    _ = disk_read;
    _ = disk_write;
    _ = disk_ioctl;
    _ = get_fattime;
}

// --- Helpers --- //

fn fsTypeName(fs_type: c.BYTE) []const u8 {
    return switch (fs_type) {
        c.FS_FAT12 => "FAT12",
        c.FS_FAT16 => "FAT16",
        c.FS_FAT32 => "FAT32",
        c.FS_EXFAT => "exFAT",
        else => "unknown",
    };
}

fn frMessage(fr: c.FRESULT) []const u8 {
    return switch (fr) {
        c.FR_OK => "ok",
        c.FR_DISK_ERR => "low-level disk I/O error",
        c.FR_INT_ERR => "internal FatFs assertion failed",
        c.FR_NOT_READY => "volume not ready",
        c.FR_NO_FILE => "file not found",
        c.FR_NO_PATH => "directory path not found",
        c.FR_INVALID_NAME => "invalid path or label name",
        c.FR_DENIED => "access denied or directory full",
        c.FR_EXIST => "destination already exists",
        c.FR_INVALID_OBJECT => "invalid file/directory object",
        c.FR_WRITE_PROTECTED => "volume is write-protected",
        c.FR_INVALID_DRIVE => "invalid drive number",
        c.FR_NOT_ENABLED => "volume is not mounted",
        c.FR_NO_FILESYSTEM => "no valid FAT/exFAT filesystem found",
        c.FR_MKFS_ABORTED => "format aborted (volume size or parameters are invalid)",
        c.FR_TIMEOUT => "operation timed out",
        c.FR_LOCKED => "file locked",
        c.FR_NOT_ENOUGH_CORE => "out of memory for FatFs LFN buffer",
        c.FR_TOO_MANY_OPEN_FILES => "too many open files",
        c.FR_INVALID_PARAMETER => "invalid parameter",
        else => "unknown FatFs error",
    };
}

fn reportFatError(ctx: *const cli.Context, kind: FsKind, op: []const u8, fr: c.FRESULT) anyerror {
    if (fr == c.FR_DISK_ERR) {
        if (active_volume) |*state| {
            if (state.last_error) |io_err| {
                state.last_error = null;
                try ctx.log.print("{s}: {s} failed: disk I/O error ({s}).\n", .{ kind.name(), op, @errorName(io_err) });
                return cli.DriverError.DontPrintHelp;
            }
        }
    }
    try ctx.log.print("{s}: {s} failed: {s}.\n", .{ kind.name(), op, frMessage(fr) });
    return cli.DriverError.DontPrintHelp;
}

fn clearLastIoError() void {
    if (active_volume) |*state| state.last_error = null;
}

fn validateLayout(ctx: *const cli.Context, kind: FsKind, view: *const shared.View) !struct { sector_size: u64, sector_count: u64 } {
    const sector_size: u64 = view.adapter.offset_alignment.toByteUnits();
    if (!std.math.isPowerOfTwo(sector_size)) {
        try ctx.log.print("{s}: block length ({d} bytes) must be a power of two.\n", .{ kind.name(), sector_size });
        return cli.DriverError.DontPrintHelp;
    }
    if (sector_size < c.FF_MIN_SS or sector_size > c.FF_MAX_SS) {
        try ctx.log.print(
            "{s}: block length ({d} bytes) is unsupported by current FatFs config (FF_MIN_SS={d}, FF_MAX_SS={d}). Update ffconf.h to match.\n",
            .{ kind.name(), sector_size, c.FF_MIN_SS, c.FF_MAX_SS },
        );
        return cli.DriverError.DontPrintHelp;
    }
    if (!view.adapter.offset_alignment.check(view.size_bytes)) {
        try ctx.log.print(
            "{s}: view size ({d} bytes) is not aligned to block length ({d} bytes).\n",
            .{ kind.name(), view.size_bytes, sector_size },
        );
        return cli.DriverError.DontPrintHelp;
    }

    const sector_count: u64 = @as(u64, view.size_bytes) / sector_size;
    if (sector_count == 0) {
        try ctx.log.print("{s}: view is empty.\n", .{kind.name()});
        return cli.DriverError.DontPrintHelp;
    }
    return .{ .sector_size = sector_size, .sector_count = sector_count };
}

fn estimateFatClusters(
    total_sectors: u64,
    sector_size: u64,
    spc: u64,
    n_root: u64,
    n_fat: u64,
    kind: FsKind,
) u64 {
    const reserved: u64 = if (kind == .fat32) 32 else 1;
    const eff_root: u64 = if (n_root == 0) 512 else n_root;
    const root_sectors: u64 = if (kind == .fat32)
        0
    else
        std.math.divCeil(u64, eff_root * 32, sector_size) catch return 0;

    if (total_sectors <= reserved + root_sectors) return 0;
    var clusters = (total_sectors - reserved - root_sectors) / spc;
    if (clusters == 0) return 0;

    for (0..2) |_| {
        const entries = std.math.add(u64, clusters, 2) catch return 0;
        const fat_bytes: u64 = switch (kind) {
            .fat12 => std.math.divCeil(u64, std.math.mul(u64, entries, 3) catch return 0, 2) catch return 0,
            .fat16 => std.math.mul(u64, entries, 2) catch return 0,
            .fat32 => std.math.mul(u64, entries, 4) catch return 0,
            .exfat => return 0,
        };
        const fat_sectors = std.math.divCeil(u64, fat_bytes, sector_size) catch return 0;
        const fat_total = std.math.mul(u64, n_fat, fat_sectors) catch return 0;
        const overhead = std.math.add(u64, reserved + root_sectors, fat_total) catch return 0;
        if (total_sectors <= overhead) return 0;
        clusters = (total_sectors - overhead) / spc;
    }

    return clusters;
}

fn selectAutoClusterSize(total_sectors: u64, sector_size: u64, n_root: u64, n_fat: u64, kind: FsKind) ?u32 {
    const eff_nfat: u64 = if (n_fat == 0) 2 else n_fat;
    var spc: u64 = 1;
    while (spc <= 128 and spc * sector_size <= 64 * 1024) : (spc *= 2) {
        const clusters = estimateFatClusters(total_sectors, sector_size, spc, n_root, eff_nfat, kind);
        switch (kind) {
            .fat12 => if (clusters >= 1 and clusters <= MAX_FAT12_CLUSTERS) return @intCast(spc * sector_size),
            .fat16 => if (clusters >= MIN_FAT16_CLUSTERS and clusters <= MAX_FAT16_CLUSTERS) return @intCast(spc * sector_size),
            else => return null,
        }
    }
    return null;
}

fn normalizeGuestPath(allocator: std.mem.Allocator, raw: []const u8) error{ InvalidPath, OutOfMemory }![:0]u8 {
    if (raw.len == 0) return error.InvalidPath;

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    try buf.append(allocator, '/');

    var it = std.mem.splitScalar(u8, raw, '/');
    var first = true;
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return error.InvalidPath;

        if (!first) try buf.append(allocator, '/');
        try buf.appendSlice(allocator, seg);
        first = false;
    }

    return try buf.toOwnedSliceSentinel(allocator, 0);
}

fn joinGuestPath(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) ![:0]u8 {
    if (std.mem.eql(u8, dir, "/")) {
        return try std.fmt.allocPrintSentinel(allocator, "/{s}", .{name}, 0);
    }
    return try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir, name }, 0);
}

fn ensureDir(ctx: *const cli.Context, kind: FsKind, guest_dir: [:0]const u8) !void {
    if (std.mem.eql(u8, guest_dir, "/")) return;

    const scratch = try ctx.gpa.dupeSentinel(u8, guest_dir, 0);
    defer ctx.gpa.free(scratch);

    var i: usize = 1;
    while (i <= scratch.len) : (i += 1) {
        if (i < scratch.len and scratch[i] != '/') continue;

        const saved = scratch[i];
        scratch[i] = 0;
        defer scratch[i] = saved;

        var fno: c.FILINFO = undefined;
        clearLastIoError();
        const st = c.f_stat(scratch.ptr, &fno);
        switch (st) {
            c.FR_OK => {
                if ((fno.fattrib & c.AM_DIR) == 0) {
                    try ctx.log.print("{s}: path '{s}' already exists as a file.\n", .{ kind.name(), scratch[0..i] });
                    return cli.DriverError.DontPrintHelp;
                }
            },
            c.FR_NO_FILE, c.FR_NO_PATH => {
                clearLastIoError();
                const mk = c.f_mkdir(scratch.ptr);
                if (mk != c.FR_OK and mk != c.FR_EXIST) {
                    return reportFatError(ctx, kind, "mkdir", mk);
                }
            },
            else => return reportFatError(ctx, kind, "stat", st),
        }
    }
}

fn ensureParentDirs(ctx: *const cli.Context, kind: FsKind, guest_path: [:0]const u8) !void {
    const last_slash = std.mem.lastIndexOfScalar(u8, guest_path, '/') orelse return;
    if (last_slash == 0) return;

    const parent = try ctx.gpa.dupeSentinel(u8, guest_path[0..last_slash], 0);
    defer ctx.gpa.free(parent);
    try ensureDir(ctx, kind, parent);
}

fn writeAllFat(
    ctx: *const cli.Context,
    kind: FsKind,
    dst_file: *c.FIL,
    guest_path: []const u8,
    data: []const u8,
) !void {
    var remaining = data;
    while (remaining.len > 0) {
        var bw: c.UINT = 0;
        clearLastIoError();
        const res = c.f_write(dst_file, remaining.ptr, @intCast(remaining.len), &bw);
        if (res != c.FR_OK) return reportFatError(ctx, kind, "write", res);
        if (bw == 0) {
            try ctx.log.print("{s}: out of space while writing '{s}'.\n", .{ kind.name(), guest_path });
            return cli.DriverError.DontPrintHelp;
        }
        remaining = remaining[bw..];
    }
}

fn copyHostFileToFat(
    ctx: *const cli.Context,
    kind: FsKind,
    dst_file: *c.FIL,
    io_buf: []u8,
    host_path: []const u8,
    guest_path: [:0]const u8,
    force: bool,
) !void {
    const host_file = std.Io.Dir.cwd().openFile(ctx.io, host_path, .{}) catch |err| {
        try ctx.log.print("{s}: failed to open host file '{s}' ({s}).\n", .{ kind.name(), host_path, @errorName(err) });
        return cli.DriverError.DontPrintHelp;
    };
    defer host_file.close(ctx.io);

    const stat = host_file.stat(ctx.io) catch |err| {
        try ctx.log.print("{s}: failed to stat host file '{s}' ({s}).\n", .{ kind.name(), host_path, @errorName(err) });
        return cli.DriverError.DontPrintHelp;
    };
    if (stat.kind == .directory) {
        try ctx.log.print("{s}: '{s}' is a directory. Use 'putdir' instead.\n", .{ kind.name(), host_path });
        return cli.DriverError.DontPrintHelp;
    }
    if (stat.kind != .file) {
        try ctx.log.print("{s}: '{s}' is not a regular file.\n", .{ kind.name(), host_path });
        return cli.DriverError.DontPrintHelp;
    }

    try ensureParentDirs(ctx, kind, guest_path);

    const mode: c.BYTE = if (force)
            c.FA_WRITE | c.FA_CREATE_ALWAYS
        else
            c.FA_WRITE | c.FA_CREATE_NEW;

    clearLastIoError();
    const open_res = c.f_open(dst_file, guest_path.ptr, mode);
    if (open_res == c.FR_EXIST) {
        try ctx.log.print(
            "{s}: file '{s}' already exists in image. Pass 'force:true' to overwrite.\n",
            .{ kind.name(), guest_path },
        );
        return cli.DriverError.DontPrintHelp;
    }
    if (open_res != c.FR_OK) return reportFatError(ctx, kind, "open destination file", open_res);

    var dst_open = true;
    defer if (dst_open) {
        _ = c.f_close(dst_file);
    };

    var file_reader = host_file.reader(ctx.io, io_buf);
    while (true) {
        const chunk = file_reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => {
                const cause = file_reader.err orelse err;
                try ctx.log.print("{s}: failed while reading '{s}' ({s}).\n", .{ kind.name(), host_path, @errorName(cause) });
                return cli.DriverError.DontPrintHelp;
            },
        };
        try writeAllFat(ctx, kind, dst_file, guest_path, chunk);
        file_reader.interface.toss(chunk.len);
    }

    clearLastIoError();
    const close_res = c.f_close(dst_file);
    dst_open = false;
    if (close_res != c.FR_OK) return reportFatError(ctx, kind, "close destination file", close_res);
}

// --- Command handlers --- //

const Session = struct {
    fs: *c.FATFS,
    mounted: bool = false,
    sector_size: u64,
    sector_count: u64,

    fn unmount(self: *Session) void {
        if (self.mounted) {
            _ = c.f_mount(null, "", 0);
            self.mounted = false;
        }
    }

    fn mountAndVerify(self: *Session, ctx: *const cli.Context, kind: FsKind, after_format: bool) !void {
        self.unmount();
        self.fs.* = std.mem.zeroes(c.FATFS);

        clearLastIoError();
        const fr = c.f_mount(self.fs, "", 1);
        if (fr == c.FR_NO_FILESYSTEM) {
            try ctx.log.print("{s}: no valid filesystem found. Run '{s} format' first.\n", .{ kind.name(), kind.name() });
            return cli.DriverError.DontPrintHelp;
        }
        if (fr != c.FR_OK) return reportFatError(ctx, kind, "mount", fr);
        self.mounted = true;

        if (self.fs.fs_type != kind.fsType()) {
            const actual = fsTypeName(self.fs.fs_type);
            self.unmount();
            if (after_format) {
                try ctx.log.print(
                    "{s}: formatted volume became {s} instead of {s}. Adjust partition size or 'cluster:<bytes>'.\n",
                    .{ kind.name(), actual, kind.name() },
                );
            } else {
                try ctx.log.print(
                    "{s}: expected {s} filesystem, found {s}.\n",
                    .{ kind.name(), kind.name(), actual },
                );
            }
            return cli.DriverError.DontPrintHelp;
        }
    }
};

fn handleFormat(ctx: *const cli.Context, kind: FsKind, session: *Session, command: *cli.parser.Command) !void {
    if (command.arguments.len > 0) {
        try ctx.log.print("{s}: 'format' command expects 0 arguments but found {d}.\n", .{ kind.name(), command.arguments.len });
        return cli.DriverError.DontPrintHelp;
    }

    const label: ?[]const u8 = if (command.parameters.get("label")) |val| blk: {
        if (val.len == 0) {
            try ctx.log.print("{s}: parameter 'label' cannot be empty.\n", .{kind.name()});
            return cli.DriverError.DontPrintHelp;
        }
        if (kind == .exfat) {
            const len16 = std.unicode.calcUtf16LeLen(val) catch {
                try ctx.log.print("{s}: parameter 'label' is not valid UTF-8.\n", .{kind.name()});
                return cli.DriverError.DontPrintHelp;
            };
            if (len16 > 11) {
                try ctx.log.print("{s}: parameter 'label' exceeds 11 UTF-16 code units.\n", .{kind.name()});
                return cli.DriverError.DontPrintHelp;
            }
        } else if (val.len > 11) {
            try ctx.log.print("{s}: parameter 'label' exceeds 11 characters.\n", .{kind.name()});
            return cli.DriverError.DontPrintHelp;
        }
        break :blk val;
    } else null;

    const cluster_signed = try command.parameters.expect(ctx, .numeric, "cluster", 0);
    if (cluster_signed < 0) {
        try ctx.log.print("{s}: parameter 'cluster' must be 0 (auto) or positive.\n", .{kind.name()});
        return cli.DriverError.DontPrintHelp;
    }
    var au_size: c.DWORD = 0;
    if (cluster_signed > 0) {
        const cluster_bytes: u64 = @intCast(cluster_signed);
        if (cluster_bytes % session.sector_size != 0) {
            try ctx.log.print(
                "{s}: parameter 'cluster' ({d} bytes) must be a multiple of block length ({d} bytes).\n",
                .{ kind.name(), cluster_bytes, session.sector_size },
            );
            return cli.DriverError.DontPrintHelp;
        }
        const spc = cluster_bytes / session.sector_size;
        if (!std.math.isPowerOfTwo(spc)) {
            try ctx.log.print("{s}: parameter 'cluster' must be a power-of-two multiple of block length.\n", .{kind.name()});
            return cli.DriverError.DontPrintHelp;
        }
        if (kind == .exfat) {
            if (cluster_bytes > 32 * 1024 * 1024) {
                try ctx.log.print("{s}: parameter 'cluster' cannot exceed 32 MiB on exFAT.\n", .{kind.name()});
                return cli.DriverError.DontPrintHelp;
            }
        } else if (spc > 128 or cluster_bytes > 64 * 1024) {
            try ctx.log.print("{s}: parameter 'cluster' exceeds FAT limits (max 128 sectors and 64 KiB).\n", .{kind.name()});
            return cli.DriverError.DontPrintHelp;
        }
        au_size = @intCast(cluster_bytes);
    }

    const align_signed = try command.parameters.expect(ctx, .numeric, "align", 0);
    if (align_signed < 0) {
        try ctx.log.print("{s}: parameter 'align' must be 0 (auto) or positive.\n", .{kind.name()});
        return cli.DriverError.DontPrintHelp;
    }
    var align_sectors: c.UINT = 0;
    if (align_signed > 0) {
        const align_bytes: u64 = @intCast(align_signed);
        if (align_bytes % session.sector_size != 0) {
            try ctx.log.print(
                "{s}: parameter 'align' ({d} bytes) must be a multiple of block length ({d} bytes).\n",
                .{ kind.name(), align_bytes, session.sector_size },
            );
            return cli.DriverError.DontPrintHelp;
        }
        align_sectors = std.math.cast(c.UINT, align_bytes / session.sector_size) orelse {
            try ctx.log.print("{s}: parameter 'align' is too large.\n", .{kind.name()});
            return cli.DriverError.DontPrintHelp;
        };
    }

    const nfat_signed = try command.parameters.expect(ctx, .numeric, "nfat", 0);
    if (nfat_signed < 0 or nfat_signed > 2) {
        try ctx.log.print("{s}: parameter 'nfat' must be 0 (auto), 1, or 2.\n", .{kind.name()});
        return cli.DriverError.DontPrintHelp;
    }
    if (kind == .exfat and nfat_signed == 2) {
        try ctx.log.print("{s}: exFAT only supports a single FAT copy ('nfat:1' or omit).\n", .{kind.name()});
        return cli.DriverError.DontPrintHelp;
    }
    const n_fat: c.BYTE = @intCast(nfat_signed);

    const nroot_signed = try command.parameters.expect(ctx, .numeric, "nroot", 0);
    if (nroot_signed < 0 or nroot_signed > 32768) {
        try ctx.log.print("{s}: parameter 'nroot' must be between 0 and 32768.\n", .{kind.name()});
        return cli.DriverError.DontPrintHelp;
    }
    if ((kind == .fat32 or kind == .exfat) and nroot_signed != 0) {
        try ctx.log.print("{s}: parameter 'nroot' only applies to FAT12 and FAT16.\n", .{kind.name()});
        return cli.DriverError.DontPrintHelp;
    }
    if (nroot_signed != 0) {
        const entries_per_sector = session.sector_size / 32;
        if (@as(u64, @intCast(nroot_signed)) % entries_per_sector != 0) {
            try ctx.log.print(
                "{s}: parameter 'nroot' ({d}) must be a multiple of {d} for {d}-byte sectors.\n",
                .{ kind.name(), nroot_signed, entries_per_sector, session.sector_size },
            );
            return cli.DriverError.DontPrintHelp;
        }
    }
    const n_root: c.UINT = @intCast(nroot_signed);

    if (au_size == 0) {
        switch (kind) {
            .fat12, .fat16 => {
                au_size = selectAutoClusterSize(session.sector_count, session.sector_size, n_root, n_fat, kind) orelse {
                    if (kind == .fat12) {
                        try ctx.log.print(
                            "fat12: volume size ({d} bytes) cannot fit within FAT12 cluster limits (1..{d} clusters). Shrink the partition or use 'fat16'/'fat32'.\n",
                            .{ session.sector_count * session.sector_size, MAX_FAT12_CLUSTERS },
                        );
                    } else {
                        try ctx.log.print(
                            "fat16: volume size ({d} bytes) cannot fit within FAT16 cluster limits ({d}..{d} clusters). Use 'fat12' for tiny images or 'fat32' for larger ones.\n",
                            .{ session.sector_count * session.sector_size, MIN_FAT16_CLUSTERS, MAX_FAT16_CLUSTERS },
                        );
                    }
                    return cli.DriverError.DontPrintHelp;
                };
            },
            .fat32 => {
                const eff_nfat: u64 = if (n_fat == 0) 2 else n_fat;
                const max_possible = estimateFatClusters(session.sector_count, session.sector_size, 1, 0, eff_nfat, .fat32);
                if (max_possible < MIN_FAT32_CLUSTERS) {
                    try ctx.log.print(
                        "fat32: volume is too small ({d} clusters at 1 sector/cluster; FAT32 requires at least {d}). Use ~34 MiB+ for 512 B sectors or ~260 MiB+ for 4096 B sectors.\n",
                        .{ max_possible, MIN_FAT32_CLUSTERS },
                    );
                    return cli.DriverError.DontPrintHelp;
                }
            },
            .exfat => {},
        }
    }

    session.unmount();

    var opt: c.MKFS_PARM = .{
        .fmt = kind.mkfsFmt(),
        .n_fat = n_fat,
        .@"align" = align_sectors,
        .n_root = n_root,
        .au_size = au_size,
    };

    const work_len = @max(MKFS_WORK_SIZE, @as(usize, @intCast(session.sector_size)));
    const work_buf = try ctx.gpa.alloc(u8, work_len);
    defer ctx.gpa.free(work_buf);

    clearLastIoError();
    const mk_fr = c.f_mkfs("", &opt, work_buf.ptr, @intCast(work_buf.len));
    if (mk_fr != c.FR_OK) return reportFatError(ctx, kind, "format", mk_fr);

    try session.mountAndVerify(ctx, kind, true);

    if (label) |raw_label| {
        const label_z = try ctx.gpa.dupeSentinel(u8, raw_label, 0);
        defer ctx.gpa.free(label_z);

        clearLastIoError();
        const lbl_fr = c.f_setlabel(label_z.ptr);
        if (lbl_fr != c.FR_OK) return reportFatError(ctx, kind, "set label", lbl_fr);
    }

    if (active_volume) |*state| try state.view.flush();
}

fn handleOpen(ctx: *const cli.Context, kind: FsKind, session: *Session, command: *cli.parser.Command) !void {
    if (command.arguments.len > 0) {
        try ctx.log.print("{s}: 'open' command expects 0 arguments but found {d}.\n", .{ kind.name(), command.arguments.len });
        return cli.DriverError.DontPrintHelp;
    }

    try session.mountAndVerify(ctx, kind, false);
}

fn handlePutFile(ctx: *const cli.Context, kind: FsKind, session: *Session, command: *cli.parser.Command) !void {
    if (!session.mounted) {
        try ctx.log.print("{s}: no filesystem mounted. Run '{s} format' or '{s} open' first.\n", .{ kind.name(), kind.name(), kind.name() });
        return cli.DriverError.DontPrintHelp;
    }
    if (command.arguments.len < 1 or command.arguments.len > 2) {
        try ctx.log.print(
            "{s}: 'putfile' expects 1 or 2 arguments (<src> [<dst>]) but found {d}.\n",
            .{ kind.name(), command.arguments.len },
        );
        return cli.DriverError.DontPrintHelp;
    }

    const force = try command.parameters.expect(ctx, .boolean, "force", false);
    const host_path = command.arguments[0];
    const guest_path = if (command.arguments.len == 2)
        normalizeGuestPath(ctx.gpa, command.arguments[1]) catch |err| switch (err) {
            error.InvalidPath => {
                try ctx.log.print("{s}: invalid destination path '{s}'.\n", .{ kind.name(), command.arguments[1] });
                return cli.DriverError.DontPrintHelp;
            },
            else => return err,
        }
    else blk: {
        const base = std.fs.path.basename(host_path);
        if (base.len == 0) {
            try ctx.log.print("{s}: cannot derive destination filename from '{s}'.\n", .{ kind.name(), host_path });
            return cli.DriverError.DontPrintHelp;
        }
        break :blk try std.fmt.allocPrintSentinel(ctx.gpa, "/{s}", .{base}, 0);
    };
    defer ctx.gpa.free(guest_path);

    if (std.mem.eql(u8, guest_path, "/")) {
        try ctx.log.print("{s}: destination path for 'putfile' cannot be '/'.\n", .{kind.name()});
        return cli.DriverError.DontPrintHelp;
    }

    const dst_file = try ctx.gpa.create(c.FIL);
    defer ctx.gpa.destroy(dst_file);

    const io_buf = try ctx.gpa.alloc(u8, IO_CHUNK_SIZE);
    defer ctx.gpa.free(io_buf);

    try copyHostFileToFat(ctx, kind, dst_file, io_buf, host_path, guest_path, force);
    if (active_volume) |*state| try state.view.flush();
}

fn handlePutDir(ctx: *const cli.Context, kind: FsKind, session: *Session, command: *cli.parser.Command) !void {
    if (!session.mounted) {
        try ctx.log.print("{s}: no filesystem mounted. Run '{s} format' or '{s} open' first.\n", .{ kind.name(), kind.name(), kind.name() });
        return cli.DriverError.DontPrintHelp;
    }
    if (command.arguments.len < 1 or command.arguments.len > 2) {
        try ctx.log.print(
            "{s}: 'putdir' expects 1 or 2 arguments (<src> [<dst>]) but found {d}.\n",
            .{ kind.name(), command.arguments.len },
        );
        return cli.DriverError.DontPrintHelp;
    }

    const force = try command.parameters.expect(ctx, .boolean, "force", false);
    const skip_junk = try command.parameters.expect(ctx, .boolean, "skipjunk", false);
    const warn = try command.parameters.expect(ctx, .boolean, "warn", true);

    const host_root = command.arguments[0];
    const guest_root = if (command.arguments.len == 2)
        normalizeGuestPath(ctx.gpa, command.arguments[1]) catch |err| switch (err) {
            error.InvalidPath => {
                try ctx.log.print("{s}: invalid destination directory '{s}'.\n", .{ kind.name(), command.arguments[1] });
                return cli.DriverError.DontPrintHelp;
            },
            else => return err,
        }
    else
        try ctx.gpa.dupeSentinel(u8, "/", 0);
    defer ctx.gpa.free(guest_root);

    try ensureDir(ctx, kind, guest_root);

    const dst_file = try ctx.gpa.create(c.FIL);
    defer ctx.gpa.destroy(dst_file);

    const io_buf = try ctx.gpa.alloc(u8, IO_CHUNK_SIZE);
    defer ctx.gpa.free(io_buf);

    var pending: std.ArrayList([]u8) = .empty;
    defer {
        for (pending.items) |item| ctx.gpa.free(item);
        pending.deinit(ctx.gpa);
    }

    try pending.append(ctx.gpa, try ctx.gpa.dupe(u8, ""));

    while (pending.pop()) |rel_dir| {
        defer ctx.gpa.free(rel_dir);

        const current_host = if (rel_dir.len == 0)
            host_root
        else
            try std.fs.path.join(ctx.gpa, &.{ host_root, rel_dir });
        defer if (rel_dir.len != 0) ctx.gpa.free(current_host);

        var dir = std.Io.Dir.cwd().openDir(ctx.io, current_host, .{ .iterate = true }) catch |err| {
            try ctx.log.print("{s}: failed to open host directory '{s}' ({s}).\n", .{ kind.name(), current_host, @errorName(err) });
            return cli.DriverError.DontPrintHelp;
        };
        defer dir.close(ctx.io);

        var it = dir.iterate();
        while (it.next(ctx.io) catch |err| {
            try ctx.log.print("{s}: failed while reading directory '{s}' ({s}).\n", .{ kind.name(), current_host, @errorName(err) });
            return cli.DriverError.DontPrintHelp;
        }) |entry| {
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
            if (skip_junk and (std.mem.eql(u8, entry.name, ".DS_Store") or std.mem.startsWith(u8, entry.name, "._"))) {
                continue;
            }

            const rel_entry = if (rel_dir.len == 0)
                try ctx.gpa.dupe(u8, entry.name)
            else
                try std.fs.path.join(ctx.gpa, &.{ rel_dir, entry.name });
            var transferred = false;
            defer if (!transferred) ctx.gpa.free(rel_entry);

            const host_entry = try std.fs.path.join(ctx.gpa, &.{ current_host, entry.name });
            defer ctx.gpa.free(host_entry);

            const guest_dir_prefix = if (rel_dir.len == 0)
                try ctx.gpa.dupeSentinel(u8, guest_root, 0)
            else
                try joinGuestPath(ctx.gpa, guest_root, rel_dir);
            defer ctx.gpa.free(guest_dir_prefix);

            const guest_entry = try joinGuestPath(ctx.gpa, guest_dir_prefix, entry.name);
            defer ctx.gpa.free(guest_entry);

            switch (entry.kind) {
                .directory => {
                    try ensureDir(ctx, kind, guest_entry);
                    try pending.append(ctx.gpa, rel_entry);
                    transferred = true;
                },
                .file => {
                    try copyHostFileToFat(ctx, kind, dst_file, io_buf, host_entry, guest_entry, force);
                },
                .sym_link => {
                    if (warn) {
                        try ctx.log.print(
                            "warn: {s}: skipping symlink '{s}' (unsupported by FAT/exFAT).\n",
                            .{ kind.name(), host_entry },
                        );
                    }
                },
                else => {
                    if (warn) {
                        try ctx.log.print(
                            "warn: {s}: skipping special entry '{s}'.\n",
                            .{ kind.name(), host_entry },
                        );
                    }
                },
            }
        }
    }

    if (active_volume) |*state| try state.view.flush();
}

// --- Shared dispatcher --- //

fn handle(ctx: *const cli.Context, view: shared.View, commands: []cli.parser.Command, kind: FsKind) anyerror!?shared.View {
    const layout = try validateLayout(ctx, kind, &view);

    assert(active_volume == null);
    active_volume = .{
        .view = &view,
        .sector_size = layout.sector_size,
        .sector_count = layout.sector_count,
        .io = ctx.io,
    };
    defer active_volume = null;

    const fs = try ctx.gpa.create(c.FATFS);
    defer ctx.gpa.destroy(fs);
    fs.* = std.mem.zeroes(c.FATFS);

    var session: Session = .{
        .fs = fs,
        .sector_size = layout.sector_size,
        .sector_count = layout.sector_count,
    };
    defer session.unmount();

    for (commands) |*command| {
        if (std.mem.eql(u8, command.name, "format")) {
            try handleFormat(ctx, kind, &session, command);
        } else if (std.mem.eql(u8, command.name, "open")) {
            try handleOpen(ctx, kind, &session, command);
        } else if (std.mem.eql(u8, command.name, "putfile")) {
            try handlePutFile(ctx, kind, &session, command);
        } else if (std.mem.eql(u8, command.name, "putdir")) {
            try handlePutDir(ctx, kind, &session, command);
        } else {
            try ctx.log.print("{s}: unknown command '{s}'.\n", .{ kind.name(), command.name });
            return cli.DriverError.DontPrintHelp;
        }
    }

    return null;
}

pub fn handleFat12(ctx: *const cli.Context, view: shared.View, commands: []cli.parser.Command) anyerror!?shared.View {
    return handle(ctx, view, commands, .fat12);
}

pub fn handleFat16(ctx: *const cli.Context, view: shared.View, commands: []cli.parser.Command) anyerror!?shared.View {
    return handle(ctx, view, commands, .fat16);
}

pub fn handleFat32(ctx: *const cli.Context, view: shared.View, commands: []cli.parser.Command) anyerror!?shared.View {
    return handle(ctx, view, commands, .fat32);
}

pub fn handleExFat(ctx: *const cli.Context, view: shared.View, commands: []cli.parser.Command) anyerror!?shared.View {
    return handle(ctx, view, commands, .exfat);
}
