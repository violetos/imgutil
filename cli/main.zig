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
const gpt = @import("gpt");

pub fn main(init: std.process.Init) !void {
    var device: shared.Device = try .init(init.gpa, .{
        .logical_size = 512,
        .logical_count = 128,
    });
    defer device.deinit();

    const adapter = device.adapter(true);
    const view = adapter.view();

    var write_buffer: [512]u8 = @splat(16);
    var read_buffer: [512]u8 = @splat(0);

    try view.write(1024, &write_buffer);

    try view.read(1024, &read_buffer);
    std.log.info("before flush(): {any}", .{read_buffer[0]});

    try view.flush();
    try view.read(1024, &read_buffer);
    std.log.info("after flush(): {any}", .{read_buffer[0]});

    // const buffer = try init.gpa.alloc(u8, 4096);
    // defer init.gpa.free(buffer);

    // var adapter: shared.Adapter = .fromBuffer(u8, buffer);
    // adapter.makeWritable();
    // const view = adapter.view();

    // var write_buffer: [32]u8 = @splat(6);
    // var read_buffer: [32]u8 = @splat(0);
    // try view.write(0, &write_buffer);
    // std.log.info("{any}", .{read_buffer});
    // try view.read(0, &read_buffer);
    // std.log.info("{any}", .{read_buffer});

    // const sub_view = try view.subView(16, 32);

    // try sub_view.read(0, &read_buffer);
    // std.log.info("{any}", .{read_buffer});
}
