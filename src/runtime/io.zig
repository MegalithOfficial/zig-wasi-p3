//! Zig handles file I/O through WASI Preview 1. The networking entries in
//! the `std.Io` vtable call `wasi:sockets` directly.

const std = @import("std");
const abi = @import("abi.zig");
const wasi = @import("../bindings/wasi.zig");

const Io = std.Io;
const net = Io.net;
const network = wasi.sockets;
const Tcp = network.TcpSocket;
const Udp = network.UdpSocket;
const Incoming = @typeInfo(@TypeOf(Tcp.receive)).@"fn".return_type.?;
const Bytes = @FieldType(Incoming, "0");
const Completion = @FieldType(Incoming, "1");
const Connections = @FieldType(@typeInfo(@TypeOf(Tcp.listen)).@"fn".return_type.?, "ok");
const Datagram = struct { from: net.IpAddress, data: []u8 };

// A readiness check can consume input. Keep it outside the call arena
// in case the next read comes from a later export.
const Entry = union(enum) {
    stream: struct {
        socket: Tcp,
        nonblock: bool = false,
        input: ?Bytes,
        received: ?Completion,
        output: ?Bytes.Writer,
        sent: ?Completion,
        pending: std.ArrayList(u8) = .empty,
        failed: bool = false,
    },
    listener: struct { socket: Tcp, incoming: Connections, pending: ?Tcp = null },
    datagram: struct { socket: Udp, pending: ?Datagram = null },
};

/// Socket handles start here so they can't be confused with WASI file descriptors.
pub const first_handle = 1 << 20;

var entries: std.ArrayList(?Entry) = .empty;

var fallback_operate: @FieldType(Io.VTable, "operate") = undefined;

var threaded: Io.Threaded = .init_single_threaded;
var custom: ?Io.VTable = null;

pub fn current() Io {
    if (custom == null) {
        custom = threaded.io().vtable.*;
        install(&custom.?);
    }
    return .{ .userdata = &threaded, .vtable = &custom.? };
}

fn install(vtable: *Io.VTable) void {
    fallback_operate = vtable.operate;
    vtable.operate = operate;
    vtable.netConnectIp = connectIp;
    vtable.netListenIp = listenIp;
    vtable.netAccept = accept;
    vtable.netBindIp = bindIp;
    vtable.netClose = close;
    vtable.netShutdown = shutdown;
    vtable.netLookup = lookup;
}

/// Returns true if an accept or read can complete immediately.
/// A stream at EOF is ready.
pub fn ready(handle: net.Socket.Handle) bool {
    return take(handle, 0) catch false;
}

fn duration(timeout: Io.Timeout) ?u64 {
    const deadline = timeout.toTimestamp(current()) orelse return null;
    return std.math.lossyCast(u64, deadline.durationFromNow(current()).raw.nanoseconds);
}

pub fn waitReady(handle: net.Socket.Handle, timeout: Io.Timeout) bool {
    return take(handle, duration(timeout)) catch false;
}

fn take(handle: net.Socket.Handle, timeout_ns: ?u64) error{SystemResources}!bool {
    return takeAfter(handle, timeout_ns, 0);
}

fn takeAfter(handle: net.Socket.Handle, timeout_ns: ?u64, skip: usize) error{SystemResources}!bool {
    switch (get(handle) orelse return false) {
        .stream => |st| {
            if (st.pending.items.len > skip or st.input == null) return true;
            // Reserve before reading. A failed allocation must not consume TCP data.
            var buf: [16 * 1024]u8 = undefined;
            const pending = &(entryOf(handle) orelse return false).stream.pending;
            pending.ensureUnusedCapacity(abi.heap, buf.len) catch return error.SystemResources;
            const n = st.input.?.read(&buf, timeout_ns) catch |err| {
                if (err == error.Timeout) return false;
                release(st.input.?);
                const result: abi.Result(void, network.ErrorCode) = st.received.?.wait() catch .{ .err = .connection_reset };
                const stream = &(entryOf(handle) orelse return false).stream;
                stream.input = null;
                stream.received = null;
                stream.failed = result == .err;
                return true;
            };
            const stream = &(entryOf(handle) orelse return false).stream;
            stream.pending.appendSliceAssumeCapacity(buf[0..n]);
            return n > 0;
        },
        .listener => |l| {
            if (l.pending != null) return true;
            const socket = l.incoming.next(timeout_ns) catch return false;
            const listener = &(entryOf(handle) orelse return false).listener;
            socket.keep();
            listener.pending = socket;
        },
        .datagram => |d| {
            if (d.pending != null) return true;
            const result = d.socket.receiveAsync().waitTimeout(timeout_ns) catch return false;
            if (result == .err) return false;
            const datagram = &(entryOf(handle) orelse return false).datagram;
            datagram.pending = .{
                .from = fromWasiSocket(result.ok[1]),
                .data = abi.heap.dupe(u8, result.ok[0]) catch return error.SystemResources,
            };
        },
    }
    return true;
}

fn release(value: anytype) void {
    abi.drop(@TypeOf(value), value);
}

/// Writes the immediately available prefix without waiting for the peer.
pub fn writeNow(handle: net.Socket.Handle, bytes: []const u8) error{ ConnectionResetByPeer, SocketUnconnected }!usize {
    const entry = get(handle) orelse return error.SocketUnconnected;
    if (entry != .stream) return error.SocketUnconnected;
    const output = entry.stream.output orelse return error.SocketUnconnected;
    return output.write(bytes, 0) catch |err| switch (err) {
        error.Timeout => 0,
        error.Closed => error.ConnectionResetByPeer,
    };
}

fn add(entry: Entry) error{SystemResources}!net.Socket.Handle {
    for (entries.items, 0..) |*slot, i| {
        if (slot.* == null) {
            slot.* = entry;
            return @intCast(first_handle + i);
        }
    }
    entries.append(abi.heap, entry) catch return error.SystemResources;
    return @intCast(first_handle + entries.items.len - 1);
}

fn get(handle: net.Socket.Handle) ?Entry {
    return (entryOf(handle) orelse return null).*;
}

fn entryOf(handle: net.Socket.Handle) ?*Entry {
    if (handle < first_handle) return null;
    const i: usize = @intCast(handle - first_handle);
    if (i >= entries.items.len) return null;
    return if (entries.items[i]) |*entry| entry else null;
}

fn toWasi(address: net.IpAddress) network.IpSocketAddress {
    return switch (address) {
        .ip4 => |a| .{ .ipv4 = .{ .port = a.port, .address = .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] } } },
        .ip6 => |a| blk: {
            var words: [8]u16 = undefined;
            for (&words, 0..) |*word, i| word.* = std.mem.readInt(u16, a.bytes[2 * i ..][0..2], .big);
            break :blk .{ .ipv6 = .{
                .port = a.port,
                .flow_info = a.flow,
                .address = .{ words[0], words[1], words[2], words[3], words[4], words[5], words[6], words[7] },
                .scope_id = a.interface.index,
            } };
        },
    };
}

fn fromWasi(address: network.IpAddress, port: u16) net.IpAddress {
    return switch (address) {
        .ipv4 => |a| .{ .ip4 = .{ .bytes = .{ a[0], a[1], a[2], a[3] }, .port = port } },
        .ipv6 => |a| blk: {
            var bytes: [16]u8 = undefined;
            inline for (0..8) |i| std.mem.writeInt(u16, bytes[2 * i ..][0..2], a[i], .big);
            break :blk .{ .ip6 = .{ .bytes = bytes, .port = port } };
        },
    };
}

fn fromWasiSocket(address: network.IpSocketAddress) net.IpAddress {
    return switch (address) {
        .ipv4 => |a| fromWasi(.{ .ipv4 = a.address }, a.port),
        .ipv6 => |a| blk: {
            var ip = fromWasi(.{ .ipv6 = a.address }, a.port);
            ip.ip6.flow = a.flow_info;
            ip.ip6.interface = .{ .index = a.scope_id };
            break :blk ip;
        },
    };
}

fn family(address: net.IpAddress) network.IpAddressFamily {
    return switch (address) {
        .ip4 => .ipv4,
        .ip6 => .ipv6,
    };
}

fn connectError(code: network.ErrorCode) net.IpAddress.ConnectError {
    return switch (code) {
        .access_denied => error.AccessDenied,
        .not_supported => error.AddressFamilyUnsupported,
        .out_of_memory => error.SystemResources,
        .timeout => error.Timeout,
        .address_not_bindable, .address_in_use => error.AddressUnavailable,
        .remote_unreachable => error.HostUnreachable,
        .connection_refused => error.ConnectionRefused,
        .connection_reset, .connection_aborted => error.ConnectionResetByPeer,
        else => error.Unexpected,
    };
}

fn bindError(code: network.ErrorCode) net.IpAddress.BindError {
    return switch (code) {
        .access_denied => error.Unexpected,
        .not_supported => error.AddressFamilyUnsupported,
        .out_of_memory => error.SystemResources,
        .address_in_use => error.AddressInUse,
        .address_not_bindable => error.AddressUnavailable,
        else => error.Unexpected,
    };
}

fn connectIp(_: ?*anyopaque, address: *const net.IpAddress, options: net.IpAddress.ConnectOptions) net.IpAddress.ConnectError!net.Socket {
    if (options.mode != .stream) return error.SocketModeUnsupported;
    if (options.protocol) |protocol| if (protocol != .tcp) return error.ProtocolUnsupportedByAddressFamily;

    const socket = switch (Tcp.create(family(address.*))) {
        .ok => |socket| socket,
        .err => |code| return connectError(code),
    };
    errdefer socket.deinit();

    const connected = socket.connectAsync(toWasi(address.*)).waitTimeout(duration(options.timeout)) catch return error.Timeout;
    if (connected == .err) return connectError(connected.err);
    return connectedSocket(socket, address.*);
}

fn connectedSocket(socket: Tcp, address: net.IpAddress) error{SystemResources}!net.Socket {
    const input, const received = socket.receive();
    const reader, const output = Bytes.pipe();
    const sent = socket.send(reader);
    const handle = try add(.{ .stream = .{
        .socket = socket,
        .input = input,
        .received = received,
        .output = output,
        .sent = sent,
    } });
    socket.keep();
    inline for (.{ input, received, output, sent }) |value| abi.keep(@TypeOf(value), value);
    return .{ .address = address, .handle = handle };
}

fn listenIp(_: ?*anyopaque, address: *const net.IpAddress, options: net.IpAddress.ListenOptions) net.IpAddress.ListenError!net.Socket {
    if (options.mode != .stream) return error.SocketModeUnsupported;
    if (options.protocol != .tcp) return error.ProtocolUnsupportedByAddressFamily;

    const socket = switch (Tcp.create(family(address.*))) {
        .ok => |socket| socket,
        .err => |code| return bindError(code),
    };
    errdefer socket.deinit();

    const bound = socket.bind(toWasi(address.*));
    if (bound == .err) return bindError(bound.err);
    _ = socket.setListenBacklogSize(options.kernel_backlog);
    const incoming = switch (socket.listen()) {
        .ok => |stream| stream,
        .err => |code| return bindError(code),
    };
    const local = socket.getLocalAddress();
    const handle = try add(.{ .listener = .{ .socket = socket, .incoming = incoming } });
    socket.keep();
    abi.keep(Connections, incoming);
    return .{
        .handle = handle,
        .address = if (local == .ok) fromWasiSocket(local.ok) else address.*,
    };
}

fn accept(_: ?*anyopaque, handle: net.Socket.Handle, _: net.Server.AcceptOptions) net.Server.AcceptError!net.Socket {
    const entry = entryOf(handle) orelse return error.SocketNotListening;
    if (entry.* != .listener) return error.SocketNotListening;
    const listener = &entry.listener;
    const socket = if (listener.pending) |socket| blk: {
        listener.pending = null;
        break :blk socket;
    } else listener.incoming.next(null) catch return error.ConnectionAborted;
    errdefer socket.deinit();
    const remote = socket.getRemoteAddress();
    if (remote == .err) return error.ConnectionAborted;
    return connectedSocket(socket, fromWasiSocket(remote.ok));
}

fn bindIp(_: ?*anyopaque, address: *const net.IpAddress, options: net.IpAddress.BindOptions) net.IpAddress.BindError!net.Socket {
    if (options.mode != .dgram) return error.SocketModeUnsupported;
    if (options.protocol) |protocol| if (protocol != .udp) return error.ProtocolUnsupportedByAddressFamily;

    const socket = switch (Udp.create(family(address.*))) {
        .ok => |socket| socket,
        .err => |code| return bindError(code),
    };
    errdefer socket.deinit();

    const bound = socket.bind(toWasi(address.*));
    if (bound == .err) return bindError(bound.err);
    const local = socket.getLocalAddress();
    const handle = try add(.{ .datagram = .{ .socket = socket } });
    socket.keep();
    return .{
        .handle = handle,
        .address = if (local == .ok) fromWasiSocket(local.ok) else address.*,
    };
}

fn send(op: Io.Operation.NetSend) Io.Operation.NetSend.Result {
    const outgoing = switch (get(op.socket_handle) orelse return .{ error.SocketUnconnected, 0 }) {
        .datagram => |d| d.socket,
        else => return .{ error.SocketUnconnected, 0 },
    };
    for (op.messages, 0..) |*message, i| {
        switch (outgoing.send(message.data_ptr[0..message.data_len], toWasi(message.address.*))) {
            .ok => {},
            .err => |code| return .{ switch (code) {
                .access_denied => error.AccessDenied,
                .datagram_too_large => error.MessageOversize,
                .remote_unreachable => error.HostUnreachable,
                .connection_refused => error.ConnectionRefused,
                else => error.Unexpected,
            }, i },
        }
    }
    return .{ null, op.messages.len };
}

fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    return switch (operation) {
        .net_receive => |op| .{ .net_receive = receive(op) },
        .net_send => |op| .{ .net_send = send(op) },
        .net_read => |op| .{ .net_read = read(op) },
        .net_write => |op| .{ .net_write = write(op) },
        else => fallback_operate(userdata, operation),
    };
}

fn receive(op: Io.Operation.NetReceive) Io.Operation.NetReceive.Result {
    const entry = entryOf(op.socket_handle) orelse return .{ error.SocketUnconnected, 0 };
    if (entry.* != .datagram) return .{ error.SocketUnconnected, 0 };
    if (op.message_buffer.len == 0) return .{ null, 0 };
    const available = take(op.socket_handle, null) catch |err| return .{ err, 0 };
    if (!available) return .{ error.Unexpected, 0 };
    const socket = &(entryOf(op.socket_handle) orelse return .{ error.SocketUnconnected, 0 }).datagram;
    const datagram = socket.pending.?;
    socket.pending = null;
    defer abi.heap.free(datagram.data);
    const message = &op.message_buffer[0];
    const n = @min(datagram.data.len, op.data_buffer.len);
    @memcpy(op.data_buffer[0..n], datagram.data[0..n]);
    message.from = datagram.from;
    message.data = op.data_buffer[0..n];
    message.flags = .{ .eor = true, .trunc = n < datagram.data.len, .ctrunc = false, .oob = false, .errqueue = false };
    return .{ null, 1 };
}

fn read(op: Io.Operation.NetRead) Io.Operation.NetRead.Result {
    if (!try take(op.socket_handle, null)) return error.SocketUnconnected;
    const entry = entryOf(op.socket_handle) orelse return error.SocketUnconnected;
    if (entry.* != .stream) return error.SocketUnconnected;
    const stream = &entry.stream;
    if (stream.failed) return error.ConnectionResetByPeer;
    const n = copyInto(op.data, stream.pending.items);
    stream.pending.replaceRangeAssumeCapacity(0, n, &.{});
    return .{ .data_len = n };
}

fn copyInto(data: [][]u8, bytes: []const u8) usize {
    var copied: usize = 0;
    for (data) |buffer| {
        const n = @min(buffer.len, bytes.len - copied);
        @memcpy(buffer[0..n], bytes[copied..][0..n]);
        copied += n;
    }
    return copied;
}

fn fill(buffer: []u8, len: usize, bytes: []const u8) usize {
    const n = @min(buffer.len - len, bytes.len);
    @memcpy(buffer[len..][0..n], bytes[0..n]);
    return len + n;
}

fn write(op: Io.Operation.NetWrite) Io.Operation.NetWrite.Result {
    const data = op.data;
    const output = switch (get(op.socket_handle) orelse return error.SocketUnconnected) {
        .stream => |s| s.output orelse return error.SocketUnconnected,
        else => return error.SocketUnconnected,
    };

    var buffer: [4096]u8 = undefined;
    var len = fill(&buffer, 0, op.header);
    for (data[0 .. data.len - 1]) |bytes| len = fill(&buffer, len, bytes);
    const pattern = data[data.len - 1];
    for (0..op.splat) |_| {
        if (len == buffer.len or pattern.len == 0) break;
        len = fill(&buffer, len, pattern);
    }
    if (len == 0) return 0;

    return output.write(buffer[0..len], null) catch error.ConnectionResetByPeer;
}

fn close(_: ?*anyopaque, sockets: []const net.Socket) void {
    for (sockets) |socket| {
        const handle = socket.handle;
        const entry = get(handle) orelse continue;
        entries.items[@intCast(handle - first_handle)] = null;
        switch (entry) {
            .stream => |st| {
                var pending = st.pending;
                pending.deinit(abi.heap);
                if (st.input) |input| release(input);
                if (st.received) |received| release(received);
                if (st.output) |output| release(output);
                if (st.sent) |sent| _ = sent.wait() catch {};
                st.socket.deinit();
            },
            .listener => |l| {
                if (l.pending) |socket_value| socket_value.deinit();
                release(l.incoming);
                l.socket.deinit();
            },
            .datagram => |d| {
                if (d.pending) |packet| abi.heap.free(packet.data);
                d.socket.deinit();
            },
        }
    }
}

fn shutdown(_: ?*anyopaque, handle: net.Socket.Handle, how: net.ShutdownHow) net.ShutdownError!void {
    const entry = entryOf(handle) orelse return error.SocketUnconnected;
    if (entry.* != .stream) return error.SocketUnconnected;
    const st = &entry.stream;
    if (how != .send) {
        if (st.input) |input| release(input);
        if (st.received) |received| release(received);
        st.input = null;
        st.received = null;
    }
    if (how != .recv) {
        if (st.output) |output| release(output);
        st.output = null;
        const sent = st.sent;
        st.sent = null;
        if (sent) |f| if ((f.wait() catch return error.Unexpected) == .err) return error.Unexpected;
    }
}

fn lookupError(code: wasi.ip_name_lookup.ErrorCode) net.HostName.LookupError {
    return switch (code) {
        .access_denied => error.Unexpected,
        .name_unresolvable => error.UnknownHostName,
        .temporary_resolver_failure, .permanent_resolver_failure => error.NameServerFailure,
        else => error.Unexpected,
    };
}

fn lookup(
    _: ?*anyopaque,
    host: net.HostName,
    results: *Io.Queue(net.HostName.LookupResult),
    options: net.HostName.LookupOptions,
) net.HostName.LookupError!void {
    const io = current();
    defer results.close(io);

    const addresses = switch (wasi.ip_name_lookup.resolveAddresses(host.bytes)) {
        .ok => |addresses| addresses,
        .err => |code| return lookupError(code),
    };
    // Callers only guarantee room for 16 results, including the canonical name.
    var found: usize = 0;
    for (addresses) |address| {
        if (found == 15) break;
        const ip = fromWasi(address, options.port);
        if (options.family) |f| if (ip != f) continue;
        results.putOne(io, .{ .address = ip }) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => |e| return e,
        };
        found += 1;
    }
    if (found == 0) return error.NoAddressReturned;

    const name: net.HostName = if (options.canonical_name_buffer) |buffer| blk: {
        @memcpy(buffer[0..host.bytes.len], host.bytes);
        break :blk .{ .bytes = buffer[0..host.bytes.len] };
    } else host;
    results.putOne(io, .{ .canonical_name = name }) catch |err| switch (err) {
        error.Closed => {},
        error.Canceled => |e| return e,
    };
}

// The Preview 1 socket API operates on handles returned by p3.io().
const w = std.os.wasi;
pub fn isSocket(fd: i32) bool {
    return fd >= first_handle and get(fd) != null;
}

pub fn closeFd(fd: i32) w.errno_t {
    close(null, &.{.{ .handle = fd, .address = undefined }});
    return .SUCCESS;
}

pub fn acceptFd(fd: i32, flags: w.fdflags_t, out: *i32) w.errno_t {
    if (!isSocket(fd)) return .BADF;
    if (flags.APPEND or flags.SYNC or flags.RSYNC or flags.DSYNC) return .INVAL;
    const socket = accept(null, fd, {}) catch |err| switch (err) {
        error.SystemResources => return .NOMEM,
        else => return .CONNABORTED,
    };
    out.* = socket.handle;
    entryOf(out.*).?.stream.nonblock = flags.NONBLOCK;
    return .SUCCESS;
}

pub fn setNonblock(fd: i32, value: bool) w.errno_t {
    const entry = entryOf(fd) orelse return .BADF;
    if (entry.* != .stream) return .OPNOTSUPP;
    entry.stream.nonblock = value;
    return .SUCCESS;
}

pub fn fdInfo(fd: i32, info: *w.fdstat_t) w.errno_t {
    const entry = get(fd) orelse return .BADF;
    info.* = .{
        .fs_filetype = if (entry == .datagram) .SOCKET_DGRAM else .SOCKET_STREAM,
        .fs_flags = .{ .NONBLOCK = entry == .stream and entry.stream.nonblock },
        .fs_rights_base = .{
            .FD_READ = entry != .listener,
            .FD_WRITE = entry == .stream,
            .POLL_FD_READWRITE = true,
            .SOCK_ACCEPT = entry == .listener,
            .SOCK_SHUTDOWN = entry == .stream,
            .FD_FDSTAT_SET_FLAGS = entry == .stream,
        },
        .fs_rights_inheriting = .{},
    };
    return .SUCCESS;
}

pub fn recvFd(fd: i32, vec: []const w.iovec_t, flags: w.riflags_t, out: *usize, ro: *w.roflags_t) w.errno_t {
    const peek = 1;
    const wait_all = 2;
    if (flags & ~@as(u16, peek | wait_all) != 0) return .INVAL;
    const entry = get(fd) orelse return .BADF;
    if (entry == .listener) return .NOTCONN;
    out.* = 0;
    ro.* = 0;
    var skip: usize = 0;
    for (vec) |v| {
        var dest = v.base[0..v.len];
        while (dest.len != 0) {
            const timeout: ?u64 = if (entry == .stream and entry.stream.nonblock) 0 else null;
            const available = takeAfter(fd, timeout, skip) catch
                return if (out.* == 0) .NOMEM else .SUCCESS;
            if (!available) return if (out.* == 0) .AGAIN else .SUCCESS;
            const current_entry = entryOf(fd) orelse return .BADF;
            const bytes = if (current_entry.* == .datagram) current_entry.datagram.pending.?.data else current_entry.stream.pending.items;
            if (current_entry.* == .stream and current_entry.stream.failed) return if (out.* == 0) .CONNRESET else .SUCCESS;
            const n = @min(dest.len, bytes.len - skip);
            if (n == 0) break;
            @memcpy(dest[0..n], bytes[skip..][0..n]);
            out.* += n;
            dest = dest[n..];
            if (current_entry.* == .datagram or flags & peek != 0) {
                skip += n;
                if (skip == bytes.len) {
                    if (current_entry.* == .datagram) break;
                    if (flags & wait_all == 0) return .SUCCESS;
                }
            } else {
                current_entry.stream.pending.replaceRangeAssumeCapacity(0, n, &.{});
                if (flags & wait_all == 0 and current_entry.stream.pending.items.len == 0) return .SUCCESS;
            }
        }
    }
    if (entry == .datagram) {
        const d = &entryOf(fd).?.datagram;
        if (d.pending) |packet| {
            if (out.* < packet.data.len) ro.* = w.SOCK.RECV_DATA_TRUNCATED;
            if (flags & peek == 0) {
                abi.heap.free(packet.data);
                d.pending = null;
            }
        }
    }
    return .SUCCESS;
}

pub fn sendFd(fd: i32, vec: []const w.ciovec_t, flags: w.siflags_t, out: *usize) w.errno_t {
    if (flags != 0) return .INVAL;
    const entry = get(fd) orelse return .BADF;
    if (entry != .stream) return .NOTCONN;
    const writer = entry.stream.output orelse return .PIPE;
    out.* = 0;
    for (vec) |v| {
        const n = writer.write(v.base[0..v.len], if (entry.stream.nonblock) 0 else null) catch |err| {
            if (out.* != 0) return .SUCCESS;
            return if (err == error.Timeout) .AGAIN else .PIPE;
        };
        out.* += n;
        if (n != v.len) break;
    }
    return .SUCCESS;
}

pub fn shutdownFd(fd: i32, how: w.sdflags_t) w.errno_t {
    if (!how.WR and !how.RD) return .INVAL;
    shutdown(null, fd, if (how.WR and how.RD) .both else if (how.WR) .send else .recv) catch return .NOTCONN;
    return .SUCCESS;
}

pub fn pollFd(fd: i32, reading: bool, event: *w.event_t) ?w.errno_t {
    if (reading and !(take(fd, 0) catch return .NOMEM)) return null;
    const entry = get(fd) orelse return .BADF;
    switch (entry) {
        .stream => |st| {
            if (reading) {
                event.fd_readwrite.nbytes = st.pending.items.len;
                if (st.input == null) event.fd_readwrite.flags = w.EVENT_FD_READWRITE_HANGUP;
                if (st.failed) return .CONNRESET;
            } else if (st.output == null) return .PIPE;
        },
        .listener => if (!reading) return .NOTCAPABLE,
        .datagram => |d| if (reading) {
            event.fd_readwrite.nbytes = d.pending.?.data.len;
        },
    }
    return .SUCCESS;
}

test "reject invalid socket handles before converting to an index" {
    try std.testing.expect(entryOf(-1) == null);
    try std.testing.expect(entryOf(first_handle - 1) == null);
    try std.testing.expect(entryOf(std.math.maxInt(net.Socket.Handle)) == null);
}
