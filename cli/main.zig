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

const Io = std.Io;

const log = std.log.scoped(.imgutil);

const View = shared.View;

pub const Context = struct {
    gpa: std.mem.Allocator,
    io: Io,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
};

pub const Command = struct {
    name: [:0]const u8 = "",
    arguments: [][:0]const u8 = &.{},

    pub fn deinit(self: *Command, allocator: std.mem.Allocator) void {
        allocator.free(self.arguments);
    }

    pub fn parse(context: *const Context, args: *Args) !Command {
        var command: Command = .{};

        const name = args.next() orelse {
            try context.stderr.print("expected command.\n", .{});
            try context.stderr.flush();
            std.process.exit(1);
        };

        command.name = name;

        var argument_list: std.ArrayList([:0]const u8) = .empty;
        defer argument_list.deinit(context.gpa);

        while (!args.ended()) {
            const str = args.seek() orelse break;
            const colon_count = std.mem.count(u8, str, ":");
            const eql_count = std.mem.count(u8, str, "=");
            if (colon_count > 1 or eql_count > 0) break;
            if (std.mem.eql(u8, str, "+")) break;
            _ = args.skip();

            try argument_list.append(context.gpa, str);
        }

        command.arguments = try argument_list.toOwnedSlice(context.gpa);

        return command;
    }
};

pub const Invocation = struct {
    driver: [:0]const u8 = "",
    parameters: std.hash_map.String(usize) = .empty,
    commands: []Command = &.{},
    backwards: usize = 0,

    pub fn deinit(self: *Invocation, allocator: std.mem.Allocator) void {
        for (self.commands) |*command| {
            command.deinit(allocator);
        }

        var key_it = self.parameters.keyIterator();
        while (key_it.next()) |key_ptr| {
            const key = key_ptr.*;
            allocator.free(key);
        }

        self.parameters.deinit(allocator);
        allocator.free(self.commands);
    }

    pub fn parse(context: *const Context, args: *Args, allow_cmd: bool) !?Invocation {
        var invocation: Invocation = .{};
        errdefer invocation.parameters.deinit(context.gpa);

        invocation.driver = args.next() orelse return null;

        var command_list: std.ArrayList(Command) = .empty;
        errdefer command_list.deinit(context.gpa);

        while (!args.ended()) {
            const str = args.seek() orelse break;
            const colon_count = std.mem.count(u8, str, ":");
            const eql_count = std.mem.count(u8, str, "=");
            if (colon_count > 1 or eql_count > 0) break;

            if (colon_count == 1 and command_list.items.len == 0) {
                _ = args.skip();

                var it = std.mem.splitAny(u8, str, ":");

                const key = it.next() orelse unreachable;
                if (key.len == 0) {
                    try context.stderr.print("parameter '{s}' does not have a key.\n", .{str});
                    try context.stderr.flush();
                    std.process.exit(1);
                }

                const value = it.next() orelse "";
                if (value.len == 0) {
                    try context.stderr.print("parameter '{s}' does not have a value.\n", .{str});
                    try context.stderr.flush();
                    std.process.exit(1);
                }

                if (!isOnlyAlpha(key)) {
                    try context.stderr.print("key of parameter '{s}' must be ascii alphabet.\n", .{str});
                    try context.stderr.flush();
                    std.process.exit(1);
                }

                var size_mul: usize = 1;
                const value_numerical: []const u8 = if (!isOnlyNumeric(value)) blk: {
                    const lowered_value = try std.ascii.allocLowerString(context.gpa, value);
                    defer context.gpa.free(lowered_value);

                    if (std.mem.endsWith(u8, lowered_value, "kib")) {
                        size_mul = 1024;
                    } else if (std.mem.endsWith(u8, lowered_value, "mib")) {
                        size_mul = 1024 * 1024;
                    } else if (std.mem.endsWith(u8, lowered_value, "gib")) {
                        size_mul = 1024 * 1024 * 1024;
                    } else if (std.mem.endsWith(u8, lowered_value, "tib")) {
                        size_mul = 1024 * 1024 * 1024 * 1024;
                    } else if (std.mem.endsWith(u8, lowered_value, "pib")) {
                        size_mul = 1024 * 1024 * 1024 * 1024 * 1024;
                    } else {
                        break :blk value;
                    }

                    break :blk value[0 .. value.len - 3];
                } else value;

                const parsed_value, const mul_overflow = @mulWithOverflow(std.fmt.parseInt(usize, value_numerical, 10) catch |err| switch (err) {
                    std.fmt.ParseIntError.Overflow => {
                        try context.stderr.print("value of parameter '{s}' is too big.\n", .{str});
                        try context.stderr.flush();
                        std.process.exit(1);
                    },
                    else => {
                        try context.stderr.print("value of parameter '{s}' must be numerical.\n", .{str});
                        try context.stderr.flush();
                        std.process.exit(1);
                    },
                }, size_mul);

                if (mul_overflow == 1) {
                    try context.stderr.print("value of parameter '{s}' is too big.\n", .{str});
                    try context.stderr.flush();
                    std.process.exit(1);
                }

                const lowered_key = try std.ascii.allocLowerString(context.gpa, key);
                errdefer context.gpa.free(lowered_key);

                try invocation.parameters.put(context.gpa, lowered_key, parsed_value);

                continue;
            } else if (allow_cmd) blk: {
                if (std.mem.eql(u8, str, "+")) {
                    _ = args.skip();
                } else if (command_list.items.len != 0) {
                    break :blk;
                }

                try command_list.append(context.gpa, try Command.parse(context, args));

                continue;
            }

            try context.stderr.print("unexpected '{s}'\n", .{str});
            try context.stderr.flush();
            std.process.exit(1);
        }

        invocation.commands = try command_list.toOwnedSlice(context.gpa);
        return invocation;
    }
};

fn isOnlyAlpha(s: []const u8) bool {
    if (s.len == 0) return false;

    for (s) |c| {
        if (!std.ascii.isAlphabetic(c)) return false;
    }
    return true;
}

fn isOnlyNumeric(s: []const u8) bool {
    if (s.len == 0) return false;

    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

pub const Args = struct {
    args: []const [:0]const u8,
    position: usize = 0,

    pub fn seek(self: *Args) ?[:0]const u8 {
        if (self.position >= self.args.len) return null;
        return self.args[self.position];
    }

    pub fn ended(self: *Args) bool {
        return self.seek() == null;
    }

    pub fn next(self: *Args) ?[:0]const u8 {
        if (self.seek()) |arg| {
            self.position += 1;
            return arg;
        }
        return null;
    }

    pub fn skip(self: *Args) bool {
        return self.next() != null;
    }
};

pub fn main(init: std.process.Init) !void {
    var args: Args = .{
        .args = try init.minimal.args.toSlice(init.arena.allocator()),
    };
    if (!args.skip()) return;

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [4096]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(init.io, &out_buffer);
    var stderr_writer = Io.File.stderr().writer(init.io, &err_buffer);

    const context: Context = .{
        .gpa = init.gpa,
        .io = init.io,
        .stdout = &stdout_writer.interface,
        .stderr = &stderr_writer.interface,
    };

    var invocation_list: std.ArrayList(Invocation) = .empty;
    defer invocation_list.deinit(context.gpa);
    defer for (invocation_list.items) |*invocation| {
        invocation.deinit(context.gpa);
    };

    var allow_cmd = false;
    var backwards: usize = 0;
    while (try Invocation.parse(&context, &args, allow_cmd)) |invocation| {
        allow_cmd = true;

        const str = args.seek() orelse {
            try invocation_list.append(context.gpa, invocation);
            break;
        };
        const eql_count = std.mem.count(u8, str, "=");

        if (eql_count > 0) {
            backwards = eql_count;
        } else if (!std.mem.eql(u8, str, "::")) {
            try context.stderr.print("unexpected '{s}'\n", .{str});
            try context.stderr.flush();
            std.process.exit(1);
        }
        _ = args.skip();

        var invoc = invocation;
        invoc.backwards = backwards;
        backwards = 0;

        try invocation_list.append(context.gpa, invoc);
    }

    const image_invocation = &invocation_list.items[0];

    if (image_invocation.backwards != 0) {
        try context.stderr.print("cannot backward on root.\n", .{});
        try context.stderr.flush();
        std.process.exit(1);
    }

    const new_val = image_invocation.parameters.get("new") orelse 0;
    const count_val = image_invocation.parameters.get("count") orelse 16384;
    const length_val = image_invocation.parameters.get("length") orelse 512;

    const expected_size = count_val * length_val;

    const image_file = blk: {
        if (new_val == 1 or new_val == 2) {
            break :blk try std.Io.Dir.cwd().createFile(context.io, image_invocation.driver, .{
                .exclusive = new_val == 1,
                .lock = .exclusive,
                .lock_nonblocking = true,
                .truncate = false,
            });
        } else if (new_val == 0) {
            break :blk try std.Io.Dir.cwd().openFile(context.io, image_invocation.driver, .{
                .lock_nonblocking = true,
                .mode = .read_write,
                .allow_directory = false,
                .lock = .exclusive,
            });
        } else {
            try context.stderr.print("unknown new with value '{}'.\n", .{new_val});
            try context.stderr.flush();
            std.process.exit(1);
        }
    };
    defer image_file.close(context.io);

    const found_size = try image_file.length(context.io);
    if (found_size == 0) {
        try image_file.setLength(context.io, expected_size);
    } else if (found_size != expected_size) {
        try context.stderr.print("expected size of '{}' but found '{}'.\n", .{ expected_size, found_size });
        try context.stderr.flush();
        std.process.exit(1);
    }

    var shared_file = try shared.File.init(context.io, image_file);
    var adapter = try shared_file.adapter();
    adapter.makeWritable();
    const view = adapter.view();
    _ = view;
}

// pub fn handle(ctx: *Context, view: *View, invocation: *Invocation) !?*View {
//     _ = ctx;
//     _ = view;
//     _ = invocation;

//     return null;
// }
