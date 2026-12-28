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
const main = @import("main.zig");
const Context = main.Context;

// --- parser.zig --- //

pub const Error = error{
    Unexpected,
    Malformed,
};

pub const Args = struct {
    args: []const [:0]const u8,
    position: usize = 0,

    pub fn seek(self: *Args) ?[]const u8 {
        if (self.position >= self.args.len) return null;
        return self.args[self.position];
    }

    pub fn ended(self: *Args) bool {
        return self.seek() == null;
    }

    pub fn next(self: *Args) ?[]const u8 {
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

pub const Parameters = struct {
    map: std.hash_map.String(Value) = .empty,

    pub fn isParam(arg: []const u8) bool {
        if (arg.len < 3 or offsetFromSep(arg) != null) return false;
        if (std.mem.count(u8, arg, ":") == 1) {
            var it = std.mem.splitAny(u8, arg, ":");
            const first = it.next() orelse "";
            const second = it.next() orelse "";

            if (first.len > 0 and second.len > 0) return true;
        }
        return false;
    }

    fn isOnlyAlpha(s: []const u8) bool {
        if (s.len == 0) return false;
        for (s) |c| {
            if (!std.ascii.isAlphabetic(c)) return false;
        }
        return true;
    }

    pub fn parse(context: *const Context, args: *Args) !Parameters {
        var parameters: Parameters = .{};
        errdefer parameters.deinit(context.gpa);

        while (!args.ended()) {
            const arg = args.seek() orelse unreachable;
            if (!isParam(arg)) break;
            _ = args.skip();

            var it = std.mem.splitAny(u8, arg, ":");

            const raw_key = it.next() orelse unreachable;
            const lowered_key = try std.ascii.allocLowerString(context.arena, raw_key);
            if (!isOnlyAlpha(raw_key)) {
                try context.log.print("key parameter '{s}' must only contain ascii alphabetic.\n", .{lowered_key});
                return Error.Malformed;
            }

            const raw_value = it.next() orelse unreachable;
            const lowered_value = try std.ascii.allocLowerString(context.arena, raw_value);
            var formatted_value: Value.Formatted = .{ .lowered = lowered_value };

            if (std.mem.eql(u8, lowered_value, "true")) {
                formatted_value = .{ .boolean = true };
            } else if (std.mem.eql(u8, lowered_value, "false")) {
                formatted_value = .{ .boolean = false };
            } else int_fmt: {
                var multiplier: i64 = 1;
                var raw_numeric = lowered_value;

                const suffixes = [_]struct { name: []const u8, mult: i64 }{
                    .{ .name = "kib", .mult = 1024 },
                    .{ .name = "kb", .mult = 1000 },
                    .{ .name = "mib", .mult = 1024 * 1024 },
                    .{ .name = "mb", .mult = 1000 * 1000 },
                    .{ .name = "gib", .mult = 1024 * 1024 * 1024 },
                    .{ .name = "gb", .mult = 1000 * 1000 * 1000 },
                    .{ .name = "tib", .mult = 1024 * 1024 * 1024 * 1024 },
                    .{ .name = "tb", .mult = 1000 * 1000 * 1000 * 1000 },
                };

                for (suffixes) |s| {
                    if (std.mem.endsWith(u8, raw_numeric, s.name)) {
                        multiplier = s.mult;
                        raw_numeric = raw_numeric[0 .. raw_numeric.len - s.name.len];
                        break;
                    }
                }

                var mul_overflow: u1 = 0;
                const parsed_numeric, mul_overflow = @mulWithOverflow(std.fmt.parseInt(i64, raw_numeric, 0) catch |err| switch (err) {
                    std.fmt.ParseIntError.Overflow => {
                        try context.log.print("value of parameter '{s}' is too big.\n", .{lowered_key});
                        return Error.Malformed;
                    },
                    std.fmt.ParseIntError.InvalidCharacter => break :int_fmt,
                }, multiplier);

                if (mul_overflow == 1) {
                    try context.log.print("value of parameter '{s}' is too big.\n", .{lowered_key});
                    return Error.Malformed;
                }

                formatted_value = .{ .numeric = parsed_numeric };
            }

            try parameters.map.put(context.gpa, lowered_key, .{
                .raw = raw_value,
                .formatted = formatted_value,
            });
        }

        return parameters;
    }

    pub fn deinit(self: *Parameters, allocator: std.mem.Allocator) void {
        self.map.deinit(allocator);
    }

    pub fn get(self: *Parameters, key: []const u8) ?[]const u8 {
        if (self.map.get(key)) |val| return val.raw;
        return null;
    }

    pub fn expect(
        self: *Parameters,
        context: *const Context,
        comptime format: Value.Format,
        key: []const u8,
        comptime default: ?Value.Format.Underlying(format),
    ) !Value.Format.Underlying(format) {
        const value = self.map.get(key) orelse if (default == null) {
            try context.log.print("error: missing parameter '{s}'\n", .{key});
            return Error.Malformed;
        } else return default.?;

        if (value.formatted != format) {
            try context.log.print("error: parameter '{s}' expected " ++ @tagName(format) ++ " but found '{s}'\n", .{ key, value.raw });
            return Error.Malformed;
        } else {
            return @field(value.formatted, @tagName(format));
        }
    }

    pub const Value = struct {
        raw: []const u8,
        formatted: Formatted,

        pub const Format = enum {
            numeric,
            boolean,
            lowered,

            pub fn Underlying(comptime self: Format) type {
                return switch (self) {
                    .numeric => i64,
                    .boolean => bool,
                    .lowered => []const u8,
                };
            }
        };

        pub const Formatted = union(Format) {
            numeric: i64,
            boolean: bool,
            lowered: []const u8,
        };

        pub fn format(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            switch (self.formatted) {
                .numeric => |n| try writer.print("\"{s}\" (numeric: {d})", .{ self.raw, n }),
                .boolean => |b| try writer.print("\"{s}\" (boolean: {})", .{ self.raw, b }),
                .lowered => |s| try writer.print("\"{s}\" (lowered: \"{s}\")", .{ self.raw, s }),
            }
        }
    };
};

pub const Argument = []const u8;

pub const Command = struct {
    name: []const u8 = "",
    arguments: []Argument = &.{},
    parameters: Parameters = .{},

    pub fn parse(context: *const Context, args: *Args) !Command {
        var command: Command = .{};
        errdefer command.deinit(context.gpa);

        command.name = args.next() orelse unreachable;
        command.parameters = try Parameters.parse(context, args);

        var argument_list: std.ArrayList(Argument) = .empty;
        errdefer argument_list.deinit(context.gpa);

        while (!args.ended()) {
            const arg = args.seek() orelse unreachable;
            if (std.mem.eql(u8, arg, "+") or offsetFromSep(arg) != null) break;
            _ = args.skip();

            try argument_list.append(context.gpa, arg);
        }

        command.arguments = try argument_list.toOwnedSlice(context.gpa);

        return command;
    }

    pub fn deinit(self: *Command, allocator: std.mem.Allocator) void {
        allocator.free(self.arguments);
        self.parameters.deinit(allocator);
    }

    pub fn getName(self: *const Command) []const u8 {
        return self.name;
    }

    pub fn getArg(self: *const Command, index: usize) ?Argument {
        if (index >= self.arguments.len) return null;
        return self.arguments[index];
    }

    pub fn getParam(self: *Command, key: []const u8) ?Parameters.Value {
        return self.parameters.get(key);
    }
};

fn offsetFromSep(arg: []const u8) ?usize {
    if (arg.len == 0) return null;
    if (std.mem.eql(u8, arg, "::")) return 0;

    var offset: usize = 0;
    for (arg) |char| {
        if (char == ';') {
            offset += 1;
        } else if (offset == 1 and char == ':') {
            return std.math.maxInt(usize);
        } else {
            return null;
        }
    }
    return offset;
}

pub const Stage = struct {
    backward_offset: usize = 0,
    driver: []const u8 = "",
    commands: []Command = &.{},

    pub fn parse(context: *const Context, args: *Args) !Stage {
        var stage: Stage = .{};
        errdefer stage.deinit(context.gpa);

        const sep_arg = args.next() orelse unreachable;
        stage.backward_offset = offsetFromSep(sep_arg) orelse {
            try context.log.print("error: unexpected '{s}'.\n", .{sep_arg});
            return Error.Unexpected;
        };

        stage.driver = args.next() orelse {
            try context.log.print("error: missing driver identifier.\n", .{});
            return Error.Unexpected;
        };

        var command_list: std.ArrayList(Command) = .empty;
        errdefer {
            for (command_list.items) |*command| {
                command.deinit(context.gpa);
            }

            command_list.deinit(context.gpa);
        }

        while (!args.ended()) {
            try command_list.append(context.gpa, try Command.parse(context, args));

            const arg = args.seek() orelse break;
            if (!std.mem.eql(u8, arg, "+")) break;
            _ = args.skip();
        }

        stage.commands = try command_list.toOwnedSlice(context.gpa);

        return stage;
    }

    pub fn deinit(self: *Stage, allocator: std.mem.Allocator) void {
        for (self.commands) |*command| {
            command.deinit(allocator);
        }
        allocator.free(self.commands);
    }
};

pub const Image = struct {
    path: []const u8 = "",
    parameters: Parameters = .{},

    pub fn parse(context: *const Context, args: *Args) !Image {
        var image: Image = .{};
        errdefer image.deinit(context.gpa);

        image.path = args.next() orelse {
            try context.log.print("error: missing image path.\n", .{});
            return Error.Unexpected;
        };

        image.parameters = try Parameters.parse(context, args);

        return image;
    }

    pub fn deinit(self: *Image, allocator: std.mem.Allocator) void {
        self.parameters.deinit(allocator);
    }
};

pub const Script = struct {
    image: Image = .{},
    stages: []Stage = &.{},

    pub fn parse(context: *const Context, args: *Args) !Script {
        var script: Script = .{};
        errdefer script.deinit(context.gpa);

        script.image = try Image.parse(context, args);

        var stage_list: std.ArrayList(Stage) = .empty;
        errdefer {
            for (stage_list.items) |*stage| {
                stage.deinit(context.gpa);
            }

            stage_list.deinit(context.gpa);
        }

        while (!args.ended()) {
            try stage_list.append(context.gpa, try Stage.parse(context, args));
        }

        script.stages = try stage_list.toOwnedSlice(context.gpa);

        return script;
    }

    pub fn deinit(self: *Script, allocator: std.mem.Allocator) void {
        self.image.deinit(allocator);
        for (self.stages) |*stage| {
            stage.deinit(allocator);
        }
        allocator.free(self.stages);
    }
};
