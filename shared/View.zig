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
const shared = @import("shared");

const Adapter = shared.Adapter;

// --- shared/View.zig --- //

const View = @This();

adapter: *const Adapter,
start_bytes: usize,
size_bytes: usize,

pub const Error = error{OutOfView} || Adapter.Error;

// --- //

inline fn checkOffset(self: *const View, offset: usize, buffer: []const u8) Error!usize {
    const view_limit, var overflow = @addWithOverflow(offset, buffer.len);
    if (overflow == 1 or view_limit > self.size_bytes) return Error.OutOfView;

    const real_offset, overflow = @addWithOverflow(self.start_bytes, offset);
    if (overflow == 1) return Error.BadAccess;

    return real_offset;
}

pub fn read(self: *const View, offset: usize, destination: []u8) Error!void {
    const real_offset = try self.checkOffset(offset, destination);
    return self.adapter.read(real_offset, destination);
}

pub fn write(self: *const View, offset: usize, source: []const u8) Error!void {
    const real_offset = try self.checkOffset(offset, source);
    return self.adapter.write(real_offset, source);
}

pub fn flush(self: *const View) Error!void {
    return self.adapter.flush();
}

// --- //

pub fn subView(self: *const View, start_bytes: usize, size_bytes: usize) Error!View {
    const view_limit, var overflow = @addWithOverflow(start_bytes, size_bytes);
    if (overflow == 1 or view_limit > self.size_bytes) return Error.OutOfView;

    const real_start, overflow = @addWithOverflow(self.start_bytes, start_bytes);
    if (overflow == 1) return Error.BadAccess;

    return .{
        .adapter = self.adapter,
        .start_bytes = real_start,
        .size_bytes = size_bytes,
    };
}
