//! Implements `wasi_snapshot_preview1` for Zig components running on WASI 0.3.0.
const std = @import("std");
const w = std.os.wasi;
const abi = @import("abi.zig");
const wasi = @import("../bindings/wasi.zig");
const fs = wasi.filesystem;
const Errno = w.errno_t;
const Fd = w.fd_t;
const second = std.time.ns_per_s;

const sockets = @import("io.zig");
const Input = @typeInfo(@TypeOf(fs.Descriptor.readViaStream)).@"fn".return_type.?;
const Directory = @typeInfo(@TypeOf(fs.Descriptor.readDirectory)).@"fn".return_type.?;
const Bytes = @FieldType(Input, "0");
const Completion = @FieldType(Input, "1");
const Output = struct { Bytes.Writer, Completion };
const Stdin = @typeInfo(@TypeOf(wasi.stdin.readViaStream)).@"fn".return_type.?;
var stdin: ?Stdin = null;
var stdin_end = false;
var stdin_byte: ?u8 = null;

fn retain(pair: anytype) @TypeOf(pair) {
    inline for (pair) |handle| abi.keep(@TypeOf(handle), handle);
    return pair;
}

fn release(pair: anytype) void {
    inline for (pair) |handle| abi.drop(@TypeOf(handle), handle);
}

const File = struct {
    desc: fs.Descriptor,
    offset: u64 = 0,
    flags: w.fdflags_t = .{},
    preopen: ?[]const u8 = null,
    rights: w.rights_t,
    inheriting: w.rights_t,
    input: ?Input = null,
    output: ?Output = null,
    directory: ?Directory = null,
    cookie: u64 = 0,

    fn flush(f: *File) Errno {
        const output = f.output orelse return .SUCCESS;
        f.output = null;
        abi.drop(Bytes.Writer, output[0]);
        return status(output[1].wait() catch return .IO);
    }

    fn reset(f: *File) Errno {
        if (f.input) |input| release(input);
        f.input = null;
        if (f.directory) |dir| release(dir);
        f.directory = null;
        f.cookie = 0;
        return f.flush();
    }
};

fn rootRights(desc: fs.Descriptor) w.rights_t {
    const flags = desc.getFlags();
    const mutable = flags == .ok and flags.ok.mutate_directory;
    return .{
        .FD_READDIR = true,
        .FD_FILESTAT_GET = true,
        .PATH_OPEN = true,
        .PATH_FILESTAT_GET = true,
        .PATH_READLINK = true,
        .PATH_LINK_SOURCE = true,
        .FD_SYNC = true,
        .FD_DATASYNC = true,
        .PATH_CREATE_DIRECTORY = mutable,
        .PATH_CREATE_FILE = mutable,
        .PATH_LINK_TARGET = mutable,
        .PATH_RENAME_SOURCE = mutable,
        .PATH_RENAME_TARGET = mutable,
        .PATH_FILESTAT_SET_SIZE = mutable,
        .PATH_FILESTAT_SET_TIMES = mutable,
        .PATH_SYMLINK = mutable,
        .PATH_REMOVE_DIRECTORY = mutable,
        .PATH_UNLINK_FILE = mutable,
    };
}

fn children(rights: w.rights_t) w.rights_t {
    var result = rights;
    result.FD_READ = true;
    result.FD_SYNC = true;
    result.FD_DATASYNC = true;
    result.FD_SEEK = true;
    result.FD_TELL = true;
    result.FD_ADVISE = true;
    result.FD_FDSTAT_SET_FLAGS = true;
    result.POLL_FD_READWRITE = true;
    if (rights.PATH_CREATE_FILE) {
        result.FD_WRITE = true;
        result.FD_FILESTAT_SET_SIZE = true;
        result.FD_FILESTAT_SET_TIMES = true;
        result.FD_ALLOCATE = true;
    }
    return result;
}

fn intersect(a: w.rights_t, b: w.rights_t) w.rights_t {
    return @bitCast(@as(u64, @bitCast(a)) & @as(u64, @bitCast(b)));
}

// Zig 0.17's dirOpenDirWasi repeats its directory mask for children,
// omitting file rights even when access_sub_paths is enabled.
const zig_dir_rights: w.rights_t = .{
    .FD_FILESTAT_GET = true,
    .FD_FDSTAT_SET_FLAGS = true,
    .FD_FILESTAT_SET_TIMES = true,
    .FD_READDIR = true,
    .PATH_CREATE_DIRECTORY = true,
    .PATH_CREATE_FILE = true,
    .PATH_LINK_SOURCE = true,
    .PATH_LINK_TARGET = true,
    .PATH_OPEN = true,
    .PATH_READLINK = true,
    .PATH_RENAME_SOURCE = true,
    .PATH_RENAME_TARGET = true,
    .PATH_FILESTAT_GET = true,
    .PATH_FILESTAT_SET_SIZE = true,
    .PATH_FILESTAT_SET_TIMES = true,
    .PATH_SYMLINK = true,
    .PATH_REMOVE_DIRECTORY = true,
    .PATH_UNLINK_FILE = true,
};

fn directoryRights(allowed: w.rights_t) struct { w.rights_t, w.rights_t } {
    const base = intersect(zig_dir_rights, allowed);
    return .{ base, intersect(children(base), allowed) };
}

fn subset(request: w.rights_t, allowed: w.rights_t) bool {
    return @as(u64, @bitCast(request)) & ~@as(u64, @bitCast(allowed)) == 0;
}

fn access(fd: Fd, comptime right: []const u8) FileError!*File {
    const f = try file(fd);
    if (!@field(f.rights, right)) return error.NotCapable;
    return f;
}

const first_fd = 3;
const max_files = 4096;
const max_subscriptions = 4096;
var files: std.ArrayList(?File) = .empty;

const FileError = error{ BadDescriptor, NotCapable, OutOfMemory };

fn fileError(err: FileError) Errno {
    return switch (err) {
        error.BadDescriptor => .BADF,
        error.NotCapable => .NOTCAPABLE,
        error.OutOfMemory => .NOMEM,
    };
}

fn initPreopens() error{OutOfMemory}!void {
    const dirs = wasi.preopens.getDirectories();
    try files.ensureUnusedCapacity(abi.heap, dirs.len);
    // Leave ownership with the call frame until every path has been copied.
    errdefer {
        for (files.items) |slot| abi.heap.free(slot.?.preopen.?);
        files.clearRetainingCapacity();
    }
    for (dirs) |dir| {
        const rights = rootRights(dir[0]);
        files.appendAssumeCapacity(.{
            .rights = rights,
            .inheriting = children(rights),
            .desc = dir[0],
            .preopen = try abi.heap.dupe(u8, dir[1]),
        });
    }
    for (dirs) |dir| dir[0].keep();
}

fn file(fd: Fd) FileError!*File {
    if (fd < first_fd) return error.BadDescriptor;
    if (files.items.len == 0) try initPreopens();
    const i: usize = @intCast(fd - first_fd);
    if (i >= files.items.len) return error.BadDescriptor;
    return if (files.items[i]) |*f| f else error.BadDescriptor;
}

fn notSocket(fd: Fd) Errno {
    _ = file(fd) catch |err| return fileError(err);
    return .NOTSOCK;
}

/// Returns true if any open file has a cached output stream.
pub fn hasWriter() bool {
    for (files.items) |slot| if (slot) |f| {
        if (f.output != null) return true;
    };
    return false;
}

/// Flushes writers that refer to the same file as `desc`. Before a write,
/// also discard any data that other descriptors read ahead.
pub fn synchronize(desc: fs.Descriptor, writing: bool) Errno {
    for (files.items) |*slot| {
        const other = if (slot.*) |*f| f else continue;
        if (other.output == null and (!writing or other.input == null)) continue;
        if (desc != other.desc and !desc.isSameObject(other.desc)) continue;
        const result = other.reset();
        if (result != .SUCCESS) return result;
    }
    return .SUCCESS;
}

fn errno(code: fs.ErrorCode) Errno {
    return switch (code) {
        .access => .ACCES,
        .already => .ALREADY,
        .bad_descriptor => .BADF,
        .busy => .BUSY,
        .deadlock => .DEADLK,
        .quota => .DQUOT,
        .exist => .EXIST,
        .file_too_large => .FBIG,
        .illegal_byte_sequence => .ILSEQ,
        .in_progress => .INPROGRESS,
        .interrupted => .INTR,
        .invalid => .INVAL,
        .io, .other => .IO,
        .is_directory => .ISDIR,
        .loop => .LOOP,
        .too_many_links => .MLINK,
        .message_size => .MSGSIZE,
        .name_too_long => .NAMETOOLONG,
        .no_device => .NODEV,
        .no_entry => .NOENT,
        .no_lock => .NOLCK,
        .insufficient_memory => .NOMEM,
        .insufficient_space => .NOSPC,
        .not_directory => .NOTDIR,
        .not_empty => .NOTEMPTY,
        .not_recoverable => .NOTRECOVERABLE,
        .unsupported => .OPNOTSUPP,
        .no_tty => .NOTTY,
        .no_such_device => .NXIO,
        .overflow => .OVERFLOW,
        .not_permitted => .PERM,
        .pipe => .PIPE,
        .read_only => .ROFS,
        .invalid_seek => .SPIPE,
        .text_file_busy => .TXTBSY,
        .cross_device => .XDEV,
    };
}

fn status(result: abi.Result(void, fs.ErrorCode)) Errno {
    return if (result == .ok) .SUCCESS else errno(result.err);
}

fn kind(t: fs.DescriptorType) w.filetype_t {
    return switch (t) {
        .block_device => .BLOCK_DEVICE,
        .character_device => .CHARACTER_DEVICE,
        .directory => .DIRECTORY,
        .regular_file => .REGULAR_FILE,
        .symbolic_link => .SYMBOLIC_LINK,
        else => .UNKNOWN,
    };
}

fn nanos(time: ?fs.Instant) u64 {
    const t = time orelse return 0;
    if (t.seconds < 0) return 0;
    return @as(u64, @intCast(t.seconds)) *| second +| t.nanoseconds;
}

fn timestamp(ns: u64, set: bool, now: bool) fs.NewTimestamp {
    if (now) return .now;
    if (!set) return .no_change;
    return .{ .timestamp = .{ .seconds = @intCast(ns / second), .nanoseconds = @intCast(ns % second) } };
}

fn stat(hash: abi.Result(fs.MetadataHashValue, fs.ErrorCode), result: abi.Result(fs.DescriptorStat, fs.ErrorCode), out: *w.filestat_t) Errno {
    const st = switch (result) {
        .ok => |v| v,
        .err => |e| return errno(e),
    };
    out.* = .{
        .dev = if (hash == .ok) hash.ok.upper else 0,
        .ino = if (hash == .ok) hash.ok.lower else 0,
        .filetype = kind(st.type),
        .nlink = st.link_count,
        .size = st.size,
        .atim = nanos(st.data_access_timestamp),
        .mtim = nanos(st.data_modification_timestamp),
        .ctim = nanos(st.status_change_timestamp),
    };
    return .SUCCESS;
}

fn finish(reader: anytype, completion: anytype, count: usize) Errno {
    abi.drop(@TypeOf(reader), reader);
    // A short read intentionally stops the producer before EOF.
    if (count != 0) {
        abi.drop(@TypeOf(completion), completion);
        return .SUCCESS;
    }
    return status(completion.wait() catch return .IO);
}

fn send(completion: anytype, writer: anytype, vectors: []const w.ciovec_t, count: *usize) Errno {
    count.* = 0;
    outer: for (vectors) |v| {
        var data = v.base[0..v.len];
        while (data.len != 0) {
            const n = writer.write(data, null) catch break :outer;
            if (n == 0) break :outer;
            count.* += n;
            data = data[n..];
        }
    }
    abi.drop(@TypeOf(writer), writer);
    const result = completion.wait() catch return .IO;
    if (result == .ok) return .SUCCESS;
    if (comptime @TypeOf(result.err) == fs.ErrorCode) return errno(result.err);
    return .IO;
}

fn stdio(comptime output: type, vectors: []const w.ciovec_t, count: *usize) Errno {
    const Stream = @typeInfo(@TypeOf(output.writeViaStream)).@"fn".param_types[0].?;
    const reader, const writer = Stream.pipe();
    return send(output.writeViaStream(reader), writer, vectors, count);
}

fn copy(buf: []u8, data: []const u8) usize {
    const n = @min(buf.len, data.len);
    @memcpy(buf[0..n], data[0..n]);
    return n;
}

fn readStdin(buf: []u8, out: *usize, timeout: ?u64) Errno {
    out.* = 0;
    if (stdin_end) return .SUCCESS;
    if (stdin == null) stdin = retain(wasi.stdin.readViaStream());
    const reader, const done = stdin.?;
    out.* = reader.read(buf, timeout) catch |err| {
        if (err == error.Timeout) return .AGAIN;
        stdin = null;
        stdin_end = true;
        abi.drop(@TypeOf(reader), reader);
        const result = done.wait() catch return .IO;
        return if (result == .ok) .SUCCESS else .IO;
    };
    return .SUCCESS;
}

const Host = struct {
    pub fn fd_prestat_get(fd: Fd, out: *w.prestat_t) callconv(.c) Errno {
        const path = (file(fd) catch |err| return fileError(err)).preopen orelse return .BADF;
        out.* = .{ .pr_type = .DIR, .u = .{ .dir = .{ .pr_name_len = path.len } } };
        return .SUCCESS;
    }

    pub fn fd_prestat_dir_name(fd: Fd, ptr: [*]u8, len: usize) callconv(.c) Errno {
        const path = (file(fd) catch |err| return fileError(err)).preopen orelse return .BADF;
        if (len < path.len) return .NAMETOOLONG;
        @memcpy(ptr[0..path.len], path);
        return .SUCCESS;
    }

    pub fn path_open(
        fd: Fd,
        lookup: w.lookupflags_t,
        ptr: [*]const u8,
        len: usize,
        open: w.oflags_t,
        requested: w.rights_t,
        inherited: w.rights_t,
        flags: w.fdflags_t,
        out: *Fd,
    ) callconv(.c) Errno {
        if (!std.unicode.utf8ValidateSlice(ptr[0..len])) return .ILSEQ;
        const parent = file(fd) catch |err| return fileError(err);
        const std_dir = open.DIRECTORY and
            std.meta.eql(requested, zig_dir_rights) and
            std.meta.eql(inherited, zig_dir_rights);
        const rights, const inheriting = if (std_dir) directoryRights(parent.inheriting) else .{ requested, inherited };
        if (!parent.rights.PATH_OPEN) return .NOTCAPABLE;
        if (open.CREAT and !parent.rights.PATH_CREATE_FILE) return .NOTCAPABLE;
        if (open.TRUNC and !parent.rights.PATH_FILESTAT_SET_SIZE) return .NOTCAPABLE;
        if (!subset(rights, parent.inheriting) or !subset(inheriting, parent.inheriting))
            return .NOTCAPABLE;
        const dir = parent.desc;
        // Flush aliases before truncating, or a buffered write could restore the old contents.
        const resize = open.TRUNC and hasWriter();
        const result = dir.openAt(.{ .symlink_follow = lookup.SYMLINK_FOLLOW }, ptr[0..len], .{
            .create = open.CREAT,
            .directory = open.DIRECTORY,
            .exclusive = open.EXCL,
            .truncate = open.TRUNC and !resize,
        }, .{
            .read = rights.FD_READ or rights.FD_READDIR,
            .write = rights.FD_WRITE or resize,
            .mutate_directory = rights.PATH_CREATE_FILE or rights.PATH_CREATE_DIRECTORY or rights.PATH_UNLINK_FILE,
            .data_integrity_sync = flags.DSYNC,
            .file_integrity_sync = flags.SYNC,
            .requested_write_sync = flags.RSYNC,
        });
        if (result == .err) return errno(result.err);
        if (open.TRUNC) {
            const result_code = synchronize(result.ok, true);
            if (result_code != .SUCCESS) return result_code;
            if (resize) {
                const resized = status(result.ok.setSize(0));
                if (resized != .SUCCESS) return resized;
            }
        }
        const i = for (files.items, 0..) |slot, i| {
            if (slot == null) break i;
        } else blk: {
            if (files.items.len >= max_files) return .MFILE;
            files.append(abi.heap, null) catch return .NOMEM;
            break :blk files.items.len - 1;
        };
        result.ok.keep();
        files.items[i] = .{ .desc = result.ok, .flags = flags, .rights = rights, .inheriting = inheriting };
        out.* = @intCast(i + first_fd);
        return .SUCCESS;
    }

    pub fn fd_close(fd: Fd) callconv(.c) Errno {
        if (sockets.isSocket(fd)) return sockets.closeFd(fd);
        var f = (file(fd) catch |err| return fileError(err)).*;
        files.items[@intCast(fd - first_fd)] = null;
        if (f.preopen) |path| abi.heap.free(path);
        defer f.desc.deinit();
        return f.reset();
    }

    pub fn fd_fdstat_get(fd: Fd, out: *w.fdstat_t) callconv(.c) Errno {
        if (sockets.isSocket(fd)) return sockets.fdInfo(fd, out);
        out.* = .{
            .fs_filetype = .CHARACTER_DEVICE,
            .fs_flags = .{},
            .fs_rights_base = .{ .FD_READ = fd == 0, .FD_WRITE = fd == 1 or fd == 2 },
            .fs_rights_inheriting = .{},
        };
        if (fd >= 0 and fd < first_fd) return .SUCCESS;
        const f = (file(fd) catch |err| return fileError(err)).*;
        const t = f.desc.getType();
        if (t == .err) return errno(t.err);
        out.fs_filetype = kind(t.ok);
        out.fs_flags = f.flags;
        out.fs_rights_base = f.rights;
        out.fs_rights_inheriting = f.inheriting;
        return .SUCCESS;
    }

    pub fn fd_filestat_get(fd: Fd, out: *w.filestat_t) callconv(.c) Errno {
        const f = access(fd, "FD_FILESTAT_GET") catch |err| return fileError(err);
        const result = synchronize(f.desc, false);
        if (result != .SUCCESS) return result;
        return stat(f.desc.metadataHash(), f.desc.stat(), out);
    }

    pub fn path_filestat_get(
        fd: Fd,
        flags: w.lookupflags_t,
        p: [*]const u8,
        n: usize,
        out: *w.filestat_t,
    ) callconv(.c) Errno {
        if (!std.unicode.utf8ValidateSlice(p[0..n])) return .ILSEQ;
        const parent = access(fd, "PATH_FILESTAT_GET") catch |err| return fileError(err);
        const d = parent.desc;
        const lookup: fs.PathFlags = .{ .symlink_follow = flags.SYMLINK_FOLLOW };
        const hash = d.metadataHashAt(lookup, p[0..n]);
        for (files.items) |*slot| {
            const f = if (slot.*) |*value| value else continue;
            if (f.output == null) continue;
            const other = f.desc.metadataHash();
            if (hash == .ok and other == .ok and !std.meta.eql(hash.ok, other.ok)) continue;
            const flushed = f.flush();
            if (flushed != .SUCCESS) return flushed;
        }
        return stat(hash, d.statAt(lookup, p[0..n]), out);
    }

    pub fn fd_filestat_set_size(fd: Fd, size: u64) callconv(.c) Errno {
        const f = access(fd, "FD_FILESTAT_SET_SIZE") catch |err| return fileError(err);
        const desc = f.desc;
        const result = synchronize(desc, true);
        if (result != .SUCCESS) return result;
        return status(desc.setSize(size));
    }

    pub fn fd_filestat_set_times(fd: Fd, a: u64, m: u64, flags: w.fstflags_t) callconv(.c) Errno {
        if ((flags.ATIM and flags.ATIM_NOW) or (flags.MTIM and flags.MTIM_NOW)) return .INVAL;
        const f = access(fd, "FD_FILESTAT_SET_TIMES") catch |err| return fileError(err);
        const desc = f.desc;
        const flushed = f.reset();
        if (flushed != .SUCCESS) return flushed;
        return status(desc.setTimes(
            timestamp(a, flags.ATIM, flags.ATIM_NOW),
            timestamp(m, flags.MTIM, flags.MTIM_NOW),
        ));
    }

    pub fn fd_seek(fd: Fd, delta: i64, whence: w.whence_t, out: *u64) callconv(.c) Errno {
        const seekable = access(fd, "FD_SEEK") catch |err| return fileError(err);
        const flushed = seekable.reset();
        if (flushed != .SUCCESS) return flushed;
        const f = file(fd) catch |err| return fileError(err);
        const base: u64 = switch (whence) {
            .SET => 0,
            .CUR => f.offset,
            .END => switch (f.desc.stat()) {
                .ok => |v| v.size,
                .err => |e| return errno(e),
            },
        };
        f.offset = std.math.cast(u64, @as(i128, base) + delta) orelse return .INVAL;
        out.* = f.offset;
        return .SUCCESS;
    }

    pub fn fd_tell(fd: Fd, out: *u64) callconv(.c) Errno {
        const f = access(fd, "FD_TELL") catch |err| return fileError(err);
        out.* = f.offset;
        return .SUCCESS;
    }

    pub fn fd_sync(fd: Fd) callconv(.c) Errno {
        const f = access(fd, "FD_SYNC") catch |err| return fileError(err);
        const desc = f.desc;
        const flushed = f.reset();
        if (flushed != .SUCCESS) return flushed;
        return status(desc.sync());
    }

    pub fn fd_datasync(fd: Fd) callconv(.c) Errno {
        const f = access(fd, "FD_DATASYNC") catch |err| return fileError(err);
        const desc = f.desc;
        const flushed = f.reset();
        if (flushed != .SUCCESS) return flushed;
        return status(desc.syncData());
    }

    pub fn fd_pread(
        fd: Fd,
        ptr: [*]const w.iovec_t,
        len: usize,
        offset: u64,
        out: *usize,
    ) callconv(.c) Errno {
        const f = access(fd, "FD_READ") catch |err| return fileError(err);
        if (!f.rights.FD_SEEK) return .NOTCAPABLE;
        var positional: File = .{
            .desc = f.desc,
            .offset = offset,
            .rights = .{ .FD_READ = true },
            .inheriting = .{},
        };
        defer _ = positional.reset();
        return readVectors(&positional, ptr[0..len], out);
    }

    pub fn fd_read(fd: Fd, ptr: [*]const w.iovec_t, len: usize, out: *usize) callconv(.c) Errno {
        out.* = 0;
        if (sockets.isSocket(fd)) {
            var flags: w.roflags_t = 0;
            return sock_recv(fd, @constCast(ptr), len, 0, out, &flags);
        }
        if (fd == 0) {
            for (ptr[0..len]) |v| {
                if (v.len == 0) continue;
                if (stdin_byte) |byte| {
                    v.base[0] = byte;
                    stdin_byte = null;
                    out.* = 1;
                    return .SUCCESS;
                }
                return readStdin(v.base[0..v.len], out, null);
            }
            return .SUCCESS;
        }
        const f = access(fd, "FD_READ") catch |err| return fileError(err);
        return readVectors(f, ptr[0..len], out);
    }

    fn readVectors(f: *File, vectors: []const w.iovec_t, out: *usize) Errno {
        out.* = 0;
        for (vectors) |v| {
            if (v.len == 0) continue;
            if (f.input == null) {
                const result = synchronize(f.desc, false);
                if (result != .SUCCESS) return result;
                f.input = retain(f.desc.readViaStream(f.offset));
            }
            const input = f.input.?;
            var rest = v.base[0..v.len];
            while (rest.len != 0) {
                const n = input[0].read(rest, null) catch {
                    f.input = null;
                    return finish(input[0], input[1], out.*);
                };
                if (n == 0) return .SUCCESS;
                f.offset += n;
                out.* += n;
                rest = rest[n..];
            }
        }
        return .SUCCESS;
    }

    pub fn fd_pwrite(
        fd: Fd,
        ptr: [*]const w.ciovec_t,
        len: usize,
        offset: u64,
        out: *usize,
    ) callconv(.c) Errno {
        const f = access(fd, "FD_WRITE") catch |err| return fileError(err);
        if (!f.rights.FD_SEEK) return .NOTCAPABLE;
        const flushed = synchronize(f.desc, true);
        if (flushed != .SUCCESS) return flushed;
        const reader, const writer = Bytes.pipe();
        const completion = f.desc.writeViaStream(reader, offset);
        return send(completion, writer, ptr[0..len], out);
    }

    pub fn fd_write(fd: Fd, ptr: [*]const w.ciovec_t, len: usize, out: *usize) callconv(.c) Errno {
        if (sockets.isSocket(fd)) return sock_send(fd, ptr, len, 0, out);
        if (fd == 1) return stdio(wasi.stdout, ptr[0..len], out);
        if (fd == 2) return stdio(wasi.stderr, ptr[0..len], out);
        const f = access(fd, "FD_WRITE") catch |err| return fileError(err);
        out.* = 0;
        for (ptr[0..len]) |v| {
            if (v.len == 0) continue;
            if (f.output == null) {
                const result = synchronize(f.desc, true);
                if (result != .SUCCESS) return result;
                if (f.flags.APPEND) {
                    const st = f.desc.stat();
                    if (st == .err) return errno(st.err);
                    f.offset = st.ok.size;
                }
                const reader, const writer = Bytes.pipe();
                const done = if (f.flags.APPEND) f.desc.appendViaStream(reader) else f.desc.writeViaStream(reader, f.offset);
                f.output = retain(@as(Output, .{ writer, done }));
            }
            var rest = v.base[0..v.len];
            while (rest.len != 0) {
                const n = f.output.?[0].write(rest, null) catch 0;
                if (n == 0) {
                    const result = f.flush();
                    if (out.* != 0) return .SUCCESS;
                    return if (result == .SUCCESS) .IO else result;
                }
                f.offset += n;
                out.* += n;
                rest = rest[n..];
            }
        }
        return if (f.flags.SYNC or f.flags.DSYNC) f.flush() else .SUCCESS;
    }

    pub fn fd_readdir(fd: Fd, ptr: [*]u8, len: usize, cookie: u64, out: *usize) callconv(.c) Errno {
        const f = access(fd, "FD_READDIR") catch |err| return fileError(err);
        if (cookie != f.cookie) _ = f.reset();
        if (f.directory == null) f.directory = retain(f.desc.readDirectory());
        const reader, const done = f.directory.?;
        out.* = 0;
        while (out.* < len) {
            const entry = reader.next(null) catch {
                f.directory = null;
                f.cookie = 0;
                return finish(reader, done, 0);
            };
            f.cookie += 1;
            if (f.cookie <= cookie) continue;
            var header = std.mem.zeroes(w.dirent_t);
            header.next = f.cookie;
            header.namlen = @intCast(entry.name.len);
            header.type = kind(entry.type);
            out.* += copy(ptr[out.*..len], std.mem.asBytes(&header));
            out.* += copy(ptr[out.*..len], entry.name);
        }
        return .SUCCESS;
    }

    pub fn path_create_directory(fd: Fd, p: [*]const u8, n: usize) callconv(.c) Errno {
        if (!std.unicode.utf8ValidateSlice(p[0..n])) return .ILSEQ;
        const f = access(fd, "PATH_CREATE_DIRECTORY") catch |err| return fileError(err);
        return status(f.desc.createDirectoryAt(p[0..n]));
    }

    pub fn path_remove_directory(fd: Fd, p: [*]const u8, n: usize) callconv(.c) Errno {
        if (!std.unicode.utf8ValidateSlice(p[0..n])) return .ILSEQ;
        const f = access(fd, "PATH_REMOVE_DIRECTORY") catch |err| return fileError(err);
        return status(f.desc.removeDirectoryAt(p[0..n]));
    }

    pub fn path_unlink_file(fd: Fd, p: [*]const u8, n: usize) callconv(.c) Errno {
        if (!std.unicode.utf8ValidateSlice(p[0..n])) return .ILSEQ;
        const f = access(fd, "PATH_UNLINK_FILE") catch |err| return fileError(err);
        return status(f.desc.unlinkFileAt(p[0..n]));
    }

    pub fn path_rename(
        fd: Fd,
        p: [*]const u8,
        n: usize,
        to: Fd,
        q: [*]const u8,
        m: usize,
    ) callconv(.c) Errno {
        if (!std.unicode.utf8ValidateSlice(p[0..n]) or !std.unicode.utf8ValidateSlice(q[0..m])) return .ILSEQ;
        const f = access(fd, "PATH_RENAME_SOURCE") catch |err| return fileError(err);
        const target = access(to, "PATH_RENAME_TARGET") catch |err| return fileError(err);
        return status(f.desc.renameAt(p[0..n], target.desc, q[0..m]));
    }

    pub fn path_symlink(p: [*]const u8, n: usize, fd: Fd, q: [*]const u8, m: usize) callconv(.c) Errno {
        if (!std.unicode.utf8ValidateSlice(p[0..n]) or !std.unicode.utf8ValidateSlice(q[0..m])) return .ILSEQ;
        const f = access(fd, "PATH_SYMLINK") catch |err| return fileError(err);
        return status(f.desc.symlinkAt(p[0..n], q[0..m]));
    }

    pub fn path_link(
        fd: Fd,
        flags: w.lookupflags_t,
        p: [*]const u8,
        n: usize,
        to: Fd,
        q: [*]const u8,
        m: usize,
    ) callconv(.c) Errno {
        if (!std.unicode.utf8ValidateSlice(p[0..n]) or !std.unicode.utf8ValidateSlice(q[0..m])) return .ILSEQ;
        const f = access(fd, "PATH_LINK_SOURCE") catch |err| return fileError(err);
        const target = access(to, "PATH_LINK_TARGET") catch |err| return fileError(err);
        return status(f.desc.linkAt(
            .{ .symlink_follow = flags.SYMLINK_FOLLOW },
            p[0..n],
            target.desc,
            q[0..m],
        ));
    }

    pub fn path_readlink(
        fd: Fd,
        p: [*]const u8,
        n: usize,
        buf: [*]u8,
        len: usize,
        out: *usize,
    ) callconv(.c) Errno {
        if (!std.unicode.utf8ValidateSlice(p[0..n])) return .ILSEQ;
        const f = access(fd, "PATH_READLINK") catch |err| return fileError(err);
        const result = f.desc.readlinkAt(p[0..n]);
        if (result == .err) return errno(result.err);
        out.* = copy(buf[0..len], result.ok);
        return .SUCCESS;
    }

    pub fn random_get(p: [*]u8, len: usize) callconv(.c) Errno {
        var buf = p[0..len];
        while (buf.len != 0) {
            const data = wasi.random.getRandomBytes(@min(buf.len, 65536));
            if (data.len == 0) return .IO;
            buf = buf[copy(buf, data)..];
        }
        return .SUCCESS;
    }

    pub fn clock_time_get(id: w.clockid_t, _: u64, out: *u64) callconv(.c) Errno {
        out.* = switch (id) {
            .REALTIME => nanos(wasi.system_clock.now()),
            .MONOTONIC => wasi.monotonic_clock.now(),
            else => return .INVAL,
        };
        return .SUCCESS;
    }

    pub fn clock_res_get(id: w.clockid_t, out: *u64) callconv(.c) Errno {
        out.* = switch (id) {
            .REALTIME => wasi.system_clock.getResolution(),
            .MONOTONIC => wasi.monotonic_clock.getResolution(),
            else => return .INVAL,
        };
        return .SUCCESS;
    }

    pub fn fd_advise(fd: Fd, offset: u64, len: u64, advice: w.advice_t) callconv(.c) Errno {
        const f = access(fd, "FD_ADVISE") catch |err| return fileError(err);
        return status(f.desc.advise(offset, len, @fromBackingInt(@backingInt(advice))));
    }

    pub fn fd_allocate(fd: Fd, offset: u64, len: u64) callconv(.c) Errno {
        const f = access(fd, "FD_ALLOCATE") catch |err| return fileError(err);
        const end = std.math.add(u64, offset, len) catch return .OVERFLOW;
        const result = synchronize(f.desc, true);
        if (result != .SUCCESS) return result;
        const st = f.desc.stat();
        if (st == .err) return errno(st.err);
        if (st.ok.size >= end) return .SUCCESS;
        // Preview 3 can extend a file but cannot reserve physical blocks.
        return status(f.desc.setSize(end));
    }

    pub fn fd_renumber(from: Fd, to: Fd) callconv(.c) Errno {
        if (to < first_fd or to >= sockets.first_handle) return .OPNOTSUPP;
        const moved = (file(from) catch |err| return fileError(err)).*;
        if (from == to) return .SUCCESS;
        const index: usize = @intCast(to - first_fd);
        if (index >= max_files) return .MFILE;
        if (index >= files.items.len) {
            files.appendNTimes(abi.heap, null, index + 1 - files.items.len) catch return .NOMEM;
        } else if (files.items[index] != null) {
            const result = fd_close(to);
            if (result != .SUCCESS) return result;
        }
        files.items[index] = moved;
        files.items[@intCast(from - first_fd)] = null;
        return .SUCCESS;
    }

    pub fn fd_fdstat_set_rights(fd: Fd, rights: w.rights_t, inheriting: w.rights_t) callconv(.c) Errno {
        const f = file(fd) catch |err| return fileError(err);
        if (!subset(rights, f.rights) or !subset(inheriting, f.inheriting)) return .NOTCAPABLE;
        const result = f.reset();
        if (result != .SUCCESS) return result;
        f.rights = rights;
        f.inheriting = inheriting;
        return .SUCCESS;
    }

    pub fn fd_fdstat_set_flags(fd: Fd, flags: w.fdflags_t) callconv(.c) Errno {
        if (sockets.isSocket(fd)) {
            if (flags.APPEND or flags.SYNC or flags.RSYNC or flags.DSYNC) return .INVAL;
            return sockets.setNonblock(fd, flags.NONBLOCK);
        }
        const f = access(fd, "FD_FDSTAT_SET_FLAGS") catch |err| return fileError(err);
        if (flags.SYNC != f.flags.SYNC or flags.DSYNC != f.flags.DSYNC or flags.RSYNC != f.flags.RSYNC) return .OPNOTSUPP;
        const result = f.reset();
        if (result != .SUCCESS) return result;
        f.flags = flags;
        return .SUCCESS;
    }

    pub fn path_filestat_set_times(
        fd: Fd,
        flags: w.lookupflags_t,
        p: [*]const u8,
        n: usize,
        a: u64,
        m: u64,
        times: w.fstflags_t,
    ) callconv(.c) Errno {
        if (!std.unicode.utf8ValidateSlice(p[0..n])) return .ILSEQ;
        const f = access(fd, "PATH_FILESTAT_SET_TIMES") catch |err| return fileError(err);
        if ((times.ATIM and times.ATIM_NOW) or (times.MTIM and times.MTIM_NOW)) return .INVAL;
        return status(f.desc.setTimesAt(
            .{ .symlink_follow = flags.SYMLINK_FOLLOW },
            p[0..n],
            timestamp(a, times.ATIM, times.ATIM_NOW),
            timestamp(m, times.MTIM, times.MTIM_NOW),
        ));
    }

    pub fn proc_exit(code: u32) callconv(.c) noreturn {
        wasi.exit.exitWithCode(@intCast(@min(code, 255)));
        @trap();
    }

    pub fn sched_yield() callconv(.c) Errno {
        wasi.monotonic_clock.waitFor(0);
        return .SUCCESS;
    }

    pub fn sock_accept(fd: Fd, flags: w.fdflags_t, out: *Fd) callconv(.c) Errno {
        return sockets.acceptFd(fd, flags, out);
    }

    pub fn sock_recv(
        fd: Fd,
        vec: [*]w.iovec_t,
        n: usize,
        flags: w.riflags_t,
        out: *usize,
        ro: *w.roflags_t,
    ) callconv(.c) Errno {
        if (!sockets.isSocket(fd)) return notSocket(fd);
        return sockets.recvFd(fd, vec[0..n], flags, out, ro);
    }

    pub fn sock_send(
        fd: Fd,
        vec: [*]const w.ciovec_t,
        n: usize,
        flags: w.siflags_t,
        out: *usize,
    ) callconv(.c) Errno {
        if (!sockets.isSocket(fd)) return notSocket(fd);
        return sockets.sendFd(fd, vec[0..n], flags, out);
    }

    pub fn sock_shutdown(fd: Fd, how: w.sdflags_t) callconv(.c) Errno {
        if (!sockets.isSocket(fd)) return notSocket(fd);
        return sockets.shutdownFd(fd, how);
    }

    pub fn poll_oneoff(
        in: *const w.subscription_t,
        out: *w.event_t,
        n: usize,
        count: *usize,
    ) callconv(.c) Errno {
        if (n == 0) return .INVAL;
        if (n > max_subscriptions) return .NOMEM;
        const subs = @as([*]const w.subscription_t, @ptrCast(in))[0..n];
        const events = @as([*]w.event_t, @ptrCast(out))[0..n];
        const deadlines = abi.heap.alloc(u64, n) catch return .NOMEM;
        defer abi.heap.free(deadlines);
        const start = wasi.monotonic_clock.now();
        for (subs, deadlines) |sub, *deadline| {
            if (sub.u.tag != .CLOCK) continue;
            const clock = sub.u.u.clock;
            var now: u64 = 0;
            if (clock.id != .REALTIME and clock.id != .MONOTONIC) return .INVAL;
            if (clock.flags & w.SUBSCRIPTION_CLOCK_ABSTIME != 0) {
                if (clock_time_get(clock.id, 0, &now) != .SUCCESS) return .INVAL;
            }
            deadline.* = start +| (clock.timeout -| now);
        }
        count.* = 0;
        while (true) {
            const now = wasi.monotonic_clock.now();
            var delay: u64 = std.math.maxInt(u64);
            for (subs, 0..) |sub, i| {
                var event = std.mem.zeroes(w.event_t);
                event.userdata = sub.userdata;
                event.type = sub.u.tag;
                if (sub.u.tag == .CLOCK) {
                    if (now < deadlines[i]) {
                        delay = @min(delay, deadlines[i] - now);
                        continue;
                    }
                } else {
                    const read = sub.u.tag == .FD_READ;
                    const fd = if (read) sub.u.u.fd_read.fd else sub.u.u.fd_write.fd;
                    if (pollFd(fd, read, &event)) |result| {
                        event.@"error" = result;
                    } else {
                        delay = @min(delay, std.time.ns_per_ms);
                        continue;
                    }
                }
                events[count.*] = event;
                count.* += 1;
            }
            if (count.* != 0) return .SUCCESS;
            wasi.monotonic_clock.waitFor(delay);
        }
    }

    fn pollFd(fd: Fd, read: bool, event: *w.event_t) ?Errno {
        if (fd == 0 and read) {
            if (stdin_byte == null and !stdin_end) {
                var byte: [1]u8 = undefined;
                var count: usize = 0;
                const result = readStdin(&byte, &count, 0);
                if (result == .AGAIN) return null;
                if (result != .SUCCESS) return result;
                if (count != 0) stdin_byte = byte[0];
            }
            event.fd_readwrite.nbytes = @intFromBool(stdin_byte != null);
            if (stdin_end) event.fd_readwrite.flags = w.EVENT_FD_READWRITE_HANGUP;
            return .SUCCESS;
        }
        if ((fd == 1 or fd == 2) and !read) return .SUCCESS;
        if (sockets.isSocket(fd)) return sockets.pollFd(fd, read, event);
        const f = file(fd) catch |err| return fileError(err);
        if (!f.rights.POLL_FD_READWRITE or !(if (read) f.rights.FD_READ else f.rights.FD_WRITE)) return .NOTCAPABLE;
        if (read) {
            const result = f.flush();
            if (result != .SUCCESS) return result;
            const st = f.desc.stat();
            if (st == .err) return errno(st.err);
            event.fd_readwrite.nbytes = st.ok.size -| f.offset;
        }
        return .SUCCESS;
    }

    pub fn environ_sizes_get(count: *usize, size: *usize) callconv(.c) Errno {
        const env = wasi.environment.getEnvironment();
        count.* = env.len;
        size.* = 0;
        for (env) |pair| size.* += pair[0].len + pair[1].len + 2;
        return .SUCCESS;
    }

    pub fn environ_get(entries: [*][*:0]u8, buf: [*]u8) callconv(.c) Errno {
        var pos: usize = 0;
        for (wasi.environment.getEnvironment(), 0..) |pair, i| {
            entries[i] = @ptrCast(buf + pos);
            inline for (pair, 0..) |part, j| {
                @memcpy(buf[pos..][0..part.len], part);
                pos += part.len;
                buf[pos] = if (j == 0) '=' else 0;
                pos += 1;
            }
        }
        return .SUCCESS;
    }

    pub fn args_sizes_get(count: *usize, size: *usize) callconv(.c) Errno {
        const args = wasi.environment.getArguments();
        count.* = args.len;
        size.* = 0;
        for (args) |arg| size.* += arg.len + 1;
        return .SUCCESS;
    }

    pub fn args_get(entries: [*][*:0]u8, buf: [*]u8) callconv(.c) Errno {
        var pos: usize = 0;
        for (wasi.environment.getArguments(), 0..) |arg, i| {
            entries[i] = @ptrCast(buf + pos);
            @memcpy(buf[pos..][0..arg.len], arg);
            pos += arg.len;
            buf[pos] = 0;
            pos += 1;
        }
        return .SUCCESS;
    }
};

pub fn register() void {
    for (std.meta.declarations(Host)) |name| {
        const implementation: *const @TypeOf(@field(w, name)) = &@field(Host, name);
        @export(implementation, .{ .name = "p3_" ++ name });
    }
}

test "Preview 1 timestamps preserve nanoseconds and clamp dates before the epoch" {
    const ns = 3 * second + 123456789;
    try std.testing.expectEqual(ns, nanos(timestamp(ns, true, false).timestamp));
    try std.testing.expectEqual(0, nanos(.{ .seconds = -1, .nanoseconds = 999999999 }));
    try std.testing.expectEqual(0, nanos(null));
    try std.testing.expect(timestamp(ns, false, true) == .now);
    try std.testing.expect(timestamp(ns, false, false) == .no_change);
}

/// Refresh libc if the host adds preopens after reactor initialization.
pub fn initLibc() void {
    const libc = struct {
        extern fn __wasilibc_reset_preopens() void;
        extern fn __wasilibc_populate_preopens() void;
    };
    libc.__wasilibc_reset_preopens();
    libc.__wasilibc_populate_preopens();
}

test "rights may be reduced but never expanded" {
    const allowed: w.rights_t = .{ .FD_READ = true, .PATH_OPEN = true };
    try std.testing.expect(subset(.{ .FD_READ = true }, allowed));
    try std.testing.expect(!subset(.{ .FD_READ = true, .FD_WRITE = true }, allowed));
    try std.testing.expect(!subset(.{ .PATH_CREATE_FILE = true }, children(allowed)));
}

test "Zig directory opens inherit only file access allowed by the parent" {
    const allowed: w.rights_t = .{ .PATH_OPEN = true, .FD_READ = true, .FD_READDIR = true };
    const base, const child = directoryRights(allowed);
    try std.testing.expect(base.PATH_OPEN and child.FD_READ);
    try std.testing.expect(!child.FD_WRITE and !base.PATH_CREATE_FILE);
    try std.testing.expect(subset(child, allowed));
}
