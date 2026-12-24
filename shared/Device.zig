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

//! A thread-safe simple device emulation.
//!
//! Writes only appears after flush().

const shared = @import("shared");
const Adapter = shared.Adapter;
const Error = Adapter.Error;
const std = @import("std");
const assert = std.lang.assert;
const Allocator = std.mem.Allocator;

// --- shared/Device.zig --- //

const Device = @This();

allocator: Allocator,
options: Options,

storage: []u8,
storage_lock: RwLock = .{},

write_cache: std.ArrayList(WriteOperation) = .empty,
cache_lock: Spinlock = .unlocked,

pub const Options = struct {
    /// Must be a power of two.
    logical_size: usize,
    logical_count: usize,
};

pub fn init(allocator: Allocator, options: Options) !Device {
    assert(std.math.isPowerOfTwo(options.logical_size));

    const size_bytes = options.logical_count * options.logical_size;

    const storage = try allocator.alloc(u8, size_bytes);
    errdefer allocator.free(storage);

    return .{
        .allocator = allocator,
        .options = options,
        .storage = storage,
    };
}

pub fn deinit(self: *Device) void {
    for (self.write_cache.items) |operation| {
        self.allocator.free(operation.buffer);
    }

    self.write_cache.deinit(self.allocator);
    self.allocator.free(self.storage);
}

pub fn adapter(self: *const Device, write_capable: bool) Adapter {
    const limits = Adapter.SizeLimits{
        .min_size = 1,
        .max_size = self.options.logical_size,
        .size_align = .@"1",
    };

    return .{
        .write_capable = write_capable,
        .size_bytes = self.storage.len,
        .offset_alignment = .fromByteUnits(self.options.logical_size),
        .read_limits = limits,
        .write_limits = limits,
        .vtable = .{
            .context = @ptrCast(@constCast(self)),
            .read = device_read,
            .write = device_write,
            .flush = device_flush,
        },
    };
}

// --- //

const WriteOperation = struct {
    offset: usize,
    buffer: []const u8,
};

fn device_read(context: *anyopaque, offset: usize, destination: []u8) Error!void {
    const device: *Device = @ptrCast(@alignCast(context));

    const alignment: std.mem.Alignment = .fromByteUnits(device.options.logical_size);
    if (!alignment.check(offset)) return Error.BadAccess;
    const limit, const overflow = @addWithOverflow(offset, destination.len);
    if (overflow == 1 or limit > device.storage.len) return Error.BadAccess;

    device.storage_lock.lockRead();
    defer device.storage_lock.unlockRead();

    @memcpy(destination, device.storage[offset .. offset + destination.len]);
}

fn device_write(context: *anyopaque, offset: usize, source: []const u8) Error!void {
    const device: *Device = @ptrCast(@alignCast(context));

    const alignment: std.mem.Alignment = .fromByteUnits(device.options.logical_size);
    if (!alignment.check(offset)) return Error.BadAccess;
    const limit, const overflow = @addWithOverflow(offset, source.len);
    if (overflow == 1 or limit > device.storage.len) return Error.BadAccess;

    device.cache_lock.lock();
    defer device.cache_lock.unlock();

    const duped_source = device.allocator.dupe(u8, source) catch return Error.DeviceUnreachable;
    errdefer device.allocator.free(duped_source);

    device.write_cache.append(device.allocator, .{
        .offset = offset,
        .buffer = duped_source,
    }) catch return Error.DeviceUnreachable;
}

fn device_flush(context: *anyopaque) Error!void {
    const device: *Device = @ptrCast(@alignCast(context));

    // first make sure no one writes while flushing
    device.cache_lock.lock();
    defer device.cache_lock.unlock();

    // then make sure reading is suspended
    device.storage_lock.lockWrite();
    defer device.storage_lock.unlockWrite();

    for (device.write_cache.items) |operation| {
        @memcpy(device.storage[operation.offset .. operation.offset + operation.buffer.len], operation.buffer);
        device.allocator.free(operation.buffer);
    }

    device.write_cache.clearAndFree(device.allocator);
}

// --- //

/// A simple spinlock.
const Spinlock = enum(u8) {
    unlocked = 0,
    locked = 1,

    pub fn tryLock(self: *Spinlock) bool {
        return @cmpxchgStrong(Spinlock, self, .unlocked, .locked, .acq_rel, .monotonic) == null;
    }

    pub fn lock(self: *Spinlock) void {
        while (@cmpxchgWeak(Spinlock, self, .unlocked, .locked, .acq_rel, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *Spinlock) void {
        if (@cmpxchgStrong(Spinlock, self, .locked, .unlocked, .acq_rel, .acquire)) |old_value| {
            switch (old_value) {
                .locked => {},
                .unlocked => unreachable,
            }
        }
    }
};

/// A read-write spinlock.
pub const RwLock = struct {
    const Phase = enum {
        idle,
        readers,
        writer,
    };

    const Epoch = enum {
        reader,
        writer,
    };

    spin: Spinlock = .unlocked,
    phase: Phase = .idle,
    next_epoch: Epoch = .reader,
    active_readers: usize = 0,
    waiting_readers: usize = 0,
    next_writer_ticket: usize = 0,

    writer_turn: usize = 0,
    reader_epoch: usize = 0,

    pub fn lockRead(self: *RwLock) void {
        self.spin.lock();

        if (self.phase == .readers and !self.writersWaitingLocked()) {
            std.debug.assert(self.waiting_readers == 0);
            self.active_readers += 1;
            self.spin.unlock();
            return;
        }

        self.waiting_readers += 1;
        const observed_epoch = @atomicLoad(usize, &self.reader_epoch, .monotonic);

        self.scheduleLocked();
        self.spin.unlock();

        while (@atomicLoad(usize, &self.reader_epoch, .acquire) == observed_epoch) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlockRead(self: *RwLock) void {
        self.spin.lock();
        defer self.spin.unlock();

        std.debug.assert(self.phase == .readers);
        std.debug.assert(self.active_readers > 0);

        self.active_readers -= 1;
        if (self.active_readers == 0) {
            self.scheduleLocked();
        }
    }

    pub fn lockWrite(self: *RwLock) void {
        self.spin.lock();

        const ticket = self.next_writer_ticket;
        self.next_writer_ticket +%= 1;
        const target = ticket +% 1;

        self.scheduleLocked();
        self.spin.unlock();

        while (@atomicLoad(usize, &self.writer_turn, .acquire) != target) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlockWrite(self: *RwLock) void {
        self.spin.lock();
        defer self.spin.unlock();

        std.debug.assert(self.phase == .writer);
        std.debug.assert(self.active_readers == 0);
        std.debug.assert(self.next_epoch == .reader);

        self.phase = .idle;
        self.scheduleLocked();
    }

    fn writersWaitingLocked(self: *RwLock) bool {
        const turn = @atomicLoad(usize, &self.writer_turn, .monotonic);
        return turn != self.next_writer_ticket;
    }

    fn scheduleLocked(self: *RwLock) void {
        switch (self.phase) {
            .writer => return,
            .readers => {
                if (self.active_readers != 0) {
                    return;
                }
                self.phase = .idle;
            },
            .idle => {},
        }

        std.debug.assert(self.active_readers == 0);

        const readers_waiting = self.waiting_readers != 0;
        const writers_waiting = self.writersWaitingLocked();

        if (readers_waiting and
            (!writers_waiting or self.next_epoch == .reader))
        {
            self.startReadersLocked();
        } else if (writers_waiting) {
            self.startWriterLocked();
        } else if (readers_waiting) {
            self.startReadersLocked();
        }
    }

    fn startReadersLocked(self: *RwLock) void {
        std.debug.assert(self.phase == .idle);
        std.debug.assert(self.active_readers == 0);

        const count = self.waiting_readers;
        if (count == 0) {
            return;
        }

        self.waiting_readers = 0;
        self.active_readers = count;
        self.phase = .readers;
        self.next_epoch = .writer;

        const epoch = @atomicLoad(usize, &self.reader_epoch, .monotonic);
        @atomicStore(usize, &self.reader_epoch, epoch +% 1, .release);
    }

    fn startWriterLocked(self: *RwLock) void {
        std.debug.assert(self.phase == .idle);
        std.debug.assert(self.active_readers == 0);

        const turn = @atomicLoad(usize, &self.writer_turn, .monotonic);
        std.debug.assert(turn != self.next_writer_ticket);

        self.phase = .writer;
        self.next_epoch = .reader;

        @atomicStore(usize, &self.writer_turn, turn +% 1, .release);
    }
};
