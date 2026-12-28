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
const zon = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // --- Modules --- //

    const allow_write = b.option(bool, "allow_write", "If disabled any write attempt will result in unreachable.") orelse true;

    const build_options = b.addOptions();
    build_options.addOption(bool, "allow_write", allow_write);
    build_options.addOption([]const u8, "version", zon.version);
    const build_options_mod = build_options.createModule();

    const shared = b.addModule("shared", .{
        .root_source_file = b.path("shared/root.zig"),
        .imports = &.{
            .{ .name = "build_options", .module = build_options_mod },
        },
    });

    shared.addImport("shared", shared);

    const gpt = b.addModule("gpt", .{
        .root_source_file = b.path("gpt/root.zig"),
        .imports = &.{
            .{ .name = "shared", .module = shared },
        },
    });

    const mbr = b.addModule("mbr", .{
        .root_source_file = b.path("mbr/root.zig"),
        .imports = &.{
            .{ .name = "shared", .module = shared },
        },
    });

    const fat = b.addModule("fat", .{
        .root_source_file = b.path("fat/root.zig"),
        .imports = &.{
            .{ .name = "shared", .module = shared },
        },
    });

    const sac = b.addModule("sac", .{
        .root_source_file = b.path("sac/root.zig"),
        .imports = &.{
            .{ .name = "shared", .module = shared },
        },
    });

    // --- Command Line Interface --- //

    const exe = b.addExecutable(.{
        .name = "imgutil_cli",
        .root_module = b.createModule(.{
            .root_source_file = b.path("cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "shared", .module = shared },
                .{ .name = "build_options", .module = build_options_mod },
                .{ .name = "gpt", .module = gpt },
                .{ .name = "mbr", .module = mbr },
                .{ .name = "fat", .module = fat },
                .{ .name = "sac", .module = sac },
            },
        }),
    });

    gpt.addImport("cli", exe.root_module);
    mbr.addImport("cli", exe.root_module);
    fat.addImport("cli", exe.root_module);
    sac.addImport("cli", exe.root_module);

    b.installArtifact(exe);

    // --- Run Step --- //

    const run_step = b.step("run", "Run the cli");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
}
