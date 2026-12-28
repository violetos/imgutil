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

const build_options = @import("build_options");
const shared = @import("shared");
const std = @import("std");

const assert = std.safety.assert;

const View = shared.View;

// --- shared/Adapter.zig --- //

const Adapter = @This();

/// If `false` calls to `VTable.write` or `VTable.flush` will cause `Error.WriteUncapable`.
write_capable: bool = false,

/// The size in bytes of the underlying device.
size_bytes: usize,

/// Reading or writing to an unaligned offset will cause `Error.BadAccess`.
offset_alignment: std.mem.Alignment,

read_limits: SizeLimits = .{},
write_limits: SizeLimits = .{},

vtable: VTable,

/// The size of a buffer submitted to writing or reading not respecting those limits will cause `Error.SizeMalformation`.
pub const SizeLimits = struct {
    min_size: ?usize = null,
    max_size: ?usize = null,
    size_align: std.mem.Alignment = .@"1",
};

pub const Error = error{
    BadAccess,
    DeviceUnreachable,
    SizeMalformation,
    WriteUncapable,
};

pub const VTable = struct {
    context: *anyopaque,

    read: *const fn (context: *anyopaque, offset: usize, destination: []u8) Error!void,
    write: *const fn (context: *anyopaque, offset: usize, source: []const u8) Error!void,
    /// `null` means that calls to `write` are immediate.
    flush: ?*const fn (context: *anyopaque) Error!void,
};

// --- //

pub fn view(self: *const Adapter) View {
    return .{
        .adapter = self,
        .start_bytes = 0,
        .size_bytes = self.size_bytes,
    };
}

// --- //

inline fn checkAccess(adapter: *const Adapter, offset: usize, buffer: []const u8) Error!void {
    if (!std.mem.isAligned(offset, adapter.offset_alignment.toByteUnits())) return Error.BadAccess;
    const limit, const overflow = @addWithOverflow(offset, buffer.len);
    if (overflow == 1 or limit > adapter.size_bytes) return Error.BadAccess;
}

inline fn checkLimits(buffer: []const u8, limits: SizeLimits) Error!void {
    if (!std.mem.isAligned(buffer.len, limits.size_align.toByteUnits())) return Error.SizeMalformation;
    if (limits.min_size) |min_size| if (buffer.len < min_size) return Error.SizeMalformation;
    if (limits.max_size) |max_size| if (buffer.len > max_size) return Error.SizeMalformation;
}

pub fn read(self: *const Adapter, offset: usize, destination: []u8) Error!void {
    try checkAccess(self, offset, destination);
    try checkLimits(destination, self.read_limits);
    return self.vtable.read(self.vtable.context, offset, destination);
}

pub fn write(self: *const Adapter, offset: usize, source: []const u8) Error!void {
    assert(build_options.allow_write);
    if (!self.write_capable) return Error.WriteUncapable;

    try checkAccess(self, offset, source);
    try checkLimits(source, self.write_limits);
    return self.vtable.write(self.vtable.context, offset, source);
}

pub fn flush(self: *const Adapter) Error!void {
    assert(build_options.allow_write);

    if (!self.write_capable) return Error.WriteUncapable;

    if (self.vtable.flush) |flush_fn| {
        return flush_fn(self.vtable.context);
    }
}

// --- //

/// To allow writing use `Adapter.makeWritable()` after this.
pub fn fromBuffer(comptime T: type, buffer: []const T) Adapter {
    const alignment: std.mem.Alignment = .fromByteUnits(@alignOf(T));
    const size = @sizeOf(T);

    const limits = SizeLimits{
        .min_size = size,
        .size_align = alignment,
    };

    return .{
        .size_bytes = buffer.len * size,
        .offset_alignment = alignment,
        .read_limits = limits,
        .write_limits = limits,
        .vtable = .{
            .context = @ptrCast(@constCast(buffer.ptr)),
            .read = buffer_read,
            .write = buffer_write,
            .flush = null,
        },
    };
}

pub fn makeWritable(self: *Adapter) void {
    assert(build_options.allow_write);
    self.write_capable = true;
}

// --- //

// This implementation is highly unsafe if used directly.

fn buffer_read(context: *anyopaque, offset: usize, destination: []u8) Error!void {
    const source: [*]const u8 = @ptrCast(@alignCast(context));
    @memcpy(destination, source[offset..]);
}

fn buffer_write(context: *anyopaque, offset: usize, source: []const u8) Error!void {
    const destination: [*]u8 = @ptrCast(@alignCast(context));
    @memcpy(destination[offset..], source);
}
