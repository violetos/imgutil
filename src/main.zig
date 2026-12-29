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

const builtin = @import("builtin");
const std = @import("std");
const shared = @import("shared");
const build_options = @import("build_options");

pub const parser = @import("parser.zig");

const Io = std.Io;

pub const Context = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    log: *Io.Writer,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();

    var args: parser.Args = .{
        .args = try init.minimal.args.toSlice(arena),
    };
    if (!args.skip()) return;

    var log_buffer: [4096]u8 = undefined;
    var log_writer = Io.File.stderr().writer(init.io, &log_buffer);

    const context: Context = .{
        .gpa = init.gpa,
        .arena = arena,
        .io = init.io,
        .log = &log_writer.interface,
    };

    defer context.log.flush() catch {};

    var print_help = false;
    defer if (print_help) {
        context.log.print("\n" ++
            "imgutil v{s}\n" ++
            "\n" ++
            "usage:\n" ++
            "    imgutil <file> [<param>...] [<sep> <stage>]...\n" ++
            "\n" ++
            "syntax:\n" ++
            "    <sep>       ::              run next driver on current view\n" ++
            "                -, --, ...      pop 1, 2, ... views (reopen to revisit)\n" ++
            "    <stage>     <driver> <command> [+ <command>]...\n" ++
            "    <command>   <name> [<param>...] [<arg>...]\n" ++
            "    <param>     <key>:<value>   (sizes accept suffixes like mib, mb)\n" ++
            "\n" ++
            "image params:\n" ++
            "    create:bool     create image if missing (default: false; needs size != 0)\n" ++
            "    size:bytes      image size (default: 0 = keep existing length)\n" ++
            "    length:bytes    logical block size, power of 2 (default: 512)\n" ++
            "    force:bool      allow overwrite or resize (default: false)\n" ++
            "    warn:bool       show non-fatal warnings (default: true)\n" ++
            "\n" ++
            "drivers:\n" ++
            "    mbr             format, create, open   (legacy/protective; size:0 = max)\n" ++
            "    gpt             format, create, open   (CRC32 backup; size:0 = max)\n" ++
            "    fat12, fat16    format, open, putfile, putdir\n" ++
            "    fat32, exfat    format, open, putfile, putdir\n" ++
            "\n" ++
            "example:\n" ++
            "    imgutil disk.img size:82mib create:true \\\n" ++
            "      :: mbr format type:protective \\\n" ++
            "      :: gpt format + create name:ESP type:esp size:64mib \\\n" ++
            "      :: fat32 format label:ESP + putdir skipjunk:true sysroot / \\\n" ++
            "      - gpt create name:DATA size:16mib \\\n" ++
            "        type:custom guid:EBD0A0A2-B9E5-4433-87C0-68B6B72699C7 \\\n" ++
            "      :: exfat format label:DATA + putfile README.md /README.md\n" ++
            "\n", .{build_options.version}) catch {};

        context.log.flush() catch {};
    };

    wrapped(&context, &args) catch |err| {
        switch (err) {
            parser.Error.Unexpected, DriverError.PrintHelp => print_help = true,
            parser.Error.Malformed, DriverError.DontPrintHelp => {},
            else => if (builtin.mode == .debug) {
                return err;
            } else {
                context.log.print("encountered '{any}'\n", .{err}) catch {};
            },
        }
        return;
    };
}

pub const DriverError = error{
    PrintHelp,
    DontPrintHelp,
};

const Driver = struct {
    name: []const u8,
    handler: *const fn (ctx: *const Context, view: shared.View, commands: []parser.Command) anyerror!?shared.View,

    pub fn find(name: []const u8) ?Driver {
        for (drivers) |driver| {
            if (std.mem.eql(u8, driver.name, name)) return driver;
        }
        return null;
    }
};

const drivers = [_]Driver{
    .{ .name = "gpt", .handler = @import("gpt").handle },
    .{ .name = "mbr", .handler = @import("mbr").handle },

    .{ .name = "fat12", .handler = @import("fat").handleFat12 },
    .{ .name = "fat16", .handler = @import("fat").handleFat16 },
    .{ .name = "fat32", .handler = @import("fat").handleFat32 },
    .{ .name = "exfat", .handler = @import("fat").handleExFat },

    .{ .name = "sac", .handler = @import("sac").handle },
};

pub fn wrapped(context: *const Context, args: *parser.Args) !void {
    var script = try parser.Script.parse(context, args);
    defer script.deinit(context.gpa);

    const create_param = try script.image.parameters.expect(context, .boolean, "create", false);
    const length_param = try script.image.parameters.expect(context, .numeric, "length", 512);
    const size_param = try script.image.parameters.expect(context, .numeric, "size", 0);
    const warn_param = try script.image.parameters.expect(context, .boolean, "warn", true);
    const force_param = try script.image.parameters.expect(context, .boolean, "force", false);

    if (!std.math.isPowerOfTwo(length_param)) {
        try context.log.print("error: parameter 'length' must be a power of two.\n", .{});
        return DriverError.DontPrintHelp;
    }

    if (create_param and size_param == 0) {
        try context.log.print("error: parameter 'create' cannot be used with 'size:0' which use the existing image size.\n", .{});
        return DriverError.DontPrintHelp;
    }

    const cwd = std.Io.Dir.cwd();

    var image_file: std.Io.File = if (create_param) cwd.createFile(context.io, script.image.path, .{
        .read = true,
        .truncate = false,
        .exclusive = !force_param,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        std.Io.File.OpenError.PathAlreadyExists => {
            try context.log.print("error: file '{s}' already exists. Remove the parameter 'create:true' or add 'force:true'.\n", .{script.image.path});
            return DriverError.DontPrintHelp;
        },
        else => return err,
    } else cwd.openFile(context.io, script.image.path, .{
        .mode = .read_write,
        .allow_directory = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        std.Io.File.OpenError.FileNotFound => {
            try context.log.print("error: file '{s}' not found. To create the file, add the parameter 'create:true'.\n", .{script.image.path});
            return DriverError.DontPrintHelp;
        },
        else => return err,
    };
    defer image_file.close(context.io);

    var opened_size = try image_file.length(context.io);
    if (opened_size != size_param and size_param != 0) {
        if (!force_param and !create_param) {
            try context.log.print("error: parameter size ({} bytes) is different from the file length ({} bytes). Adjust it with 'size:<bytes>' or by omiting it, or force resize the image with 'force:true'.\n", .{ size_param, opened_size });
            return DriverError.DontPrintHelp;
        }
        try image_file.setLength(context.io, @intCast(size_param));
        opened_size = @intCast(size_param);
    }

    if (warn_param and !std.mem.isAligned(@intCast(opened_size), @intCast(length_param))) {
        try context.log.print("warn: image size ({} bytes) is misaligned with its block length ({} bytes). Adjust it with 'size:<bytes>', 'length:<bytes>', or bypass this check with 'warn:false'.\n", .{ size_param, length_param });
        try context.log.flush();
    }

    var image = try shared.File.init(context.io, image_file);
    var adapter = try image.adapter();
    adapter.offset_alignment = .fromByteUnits(@intCast(length_param));
    adapter.makeWritable();

    var view_list: std.ArrayList(shared.View) = .empty;
    defer view_list.deinit(context.gpa);
    try view_list.append(context.gpa, adapter.view());

    var view_index: usize = 0;

    for (script.stages) |*stage| {
        if (stage.backward_offset == std.math.maxInt(usize)) {
            view_index = 0;
        } else {
            view_index, const overflow = @subWithOverflow(view_index, stage.backward_offset);
            if (overflow == 1) {
                try context.log.print("error: stage gone too up.\n", .{});
                return DriverError.PrintHelp;
            }
        }
        view_list.shrinkRetainingCapacity(view_index + 1);

        const driver = Driver.find(stage.driver) orelse {
            try context.log.print("error: unknown driver '{s}'\n", .{stage.driver});
            return DriverError.DontPrintHelp;
        };

        const current_view = view_list.items[view_index];

        if (try driver.handler(context, current_view, stage.commands)) |result_view| {
            try view_list.append(context.gpa, result_view);
            view_index += 1;
        }
    }
}
