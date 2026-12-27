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

const shared = @import("shared");
const Adapter = shared.Adapter;
const Error = Adapter.Error;
const std = @import("std");
const assert = std.lang.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;

// --- shared/File.zig --- //

const File = @This();

io: Io,
file: Io.File,
length: usize,

pub fn init(io: Io, file: Io.File) !File {
    return .{ .io = io, .file = file, .length = try file.length(io) };
}

pub fn adapter(self: *File) !Adapter {
    const limits = shared.Adapter.SizeLimits{
        .min_size = 1,
        .size_align = .@"1",
    };

    return .{
        .size_bytes = self.length,
        .offset_alignment = .@"1",
        .read_limits = limits,
        .write_limits = limits,
        .vtable = .{
            .context = @ptrCast(@constCast(self)),
            .read = file_read,
            .write = file_write,
            .flush = null,
        },
    };
}

fn file_read(context: *anyopaque, offset: usize, destination: []u8) Error!void {
    const self: *File = @ptrCast(@alignCast(context));
    _ = self.file.readPositionalAll(self.io, destination, offset) catch return Error.DeviceUnreachable;
}

fn file_write(context: *anyopaque, offset: usize, source: []const u8) Error!void {
    const self: *File = @ptrCast(@alignCast(context));
    self.file.writePositionalAll(self.io, source, offset) catch return Error.DeviceUnreachable;
}
