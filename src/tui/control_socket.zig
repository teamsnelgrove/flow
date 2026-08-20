//! Unix socket control interface. Accepts one JSON request per connection:
//!   {"cmd": "<command name>", "args": [...]}
//! The command is dispatched on the tui thread; the reply is a single JSON
//! line after which the connection is closed. "session_info" is answered
//! directly by the tui with editor state instead of running a command.
const std = @import("std");
const tp = @import("thespian");
const cbor = @import("cbor");
const root = @import("soft_root").root;

pub const listener_name = "control_socket";
const acceptor_tag = "RCTL_L";
const cbor_empty_array = &[_]u8{0x80};

pub fn start(allocator: std.mem.Allocator, path: []const u8) error{ OutOfMemory, ThespianSpawnFailed }!tp.pid {
    return Process.create(allocator, path);
}

const Connection = struct {
    tag: [:0]const u8,
    sock: tp.socket,
    rx: std.ArrayList(u8) = .empty,
    state: enum { reading, replying } = .reading,
};

const Process = struct {
    allocator: std.mem.Allocator,
    path: [:0]const u8,
    parent: tp.pid,
    receiver: Receiver,
    acceptor: ?tp.unx_acceptor = null,
    conns: std.StringHashMapUnmanaged(*Connection) = .empty,
    next_conn_id: usize = 0,

    const Receiver = tp.Receiver(*Process);

    fn create(allocator: std.mem.Allocator, path: []const u8) error{ OutOfMemory, ThespianSpawnFailed }!tp.pid {
        const self = try allocator.create(Process);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .path = try allocator.dupeZ(u8, path),
            .parent = tp.self_pid().clone(),
            .receiver = .init(receive, dtor, self),
        };
        return tp.spawn_link(allocator, self, Process.start, listener_name);
    }

    fn dtor(self: *Process) void {
        var i = self.conns.iterator();
        while (i.next()) |kv| self.free_conn(kv.value_ptr.*);
        self.conns.deinit(self.allocator);
        if (self.acceptor) |a| a.deinit();
        self.parent.deinit();
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    fn start(self: *Process) tp.result {
        _ = tp.set_trap(true);
        if (@import("builtin").os.tag != .windows)
            std.Io.Dir.cwd().deleteFile(root.get_io(), self.path) catch {};
        self.acceptor = tp.unx_acceptor.init(acceptor_tag) catch |e| return tp.exit_error(e, @errorReturnTrace());
        self.acceptor.?.listen(self.path, .file) catch |e| return tp.exit_error(e, @errorReturnTrace());
        tp.receive(&self.receiver);
    }

    fn receive(self: *Process, from: tp.pid_ref, m: tp.message) tp.result {
        return self.receive_safe(from, m) catch |e| switch (e) {
            error.ExitNormal => tp.exit_normal(),
            else => tp.exit_error(e, @errorReturnTrace()),
        };
    }

    fn receive_safe(self: *Process, _: tp.pid_ref, m: tp.message) !void {
        var fd: i32 = 0;
        var tag: []const u8 = undefined;
        var buf: []const u8 = undefined;
        var reason: []const u8 = undefined;
        var json: []const u8 = undefined;

        if (try m.match(.{ "acceptor", acceptor_tag, "accept", tp.extract(&fd) })) {
            self.accept(fd) catch |e| std.log.err("control_socket accept: {}", .{e});
        } else if (try m.match(.{ "acceptor", acceptor_tag, "error", tp.any, tp.extract(&reason) })) {
            std.log.err("control_socket acceptor: {s}", .{reason});
            return error.ExitNormal;
        } else if (try m.match(.{ "acceptor", acceptor_tag, "closed" })) {
            return error.ExitNormal;
        } else if (try m.match(.{ "socket", tp.extract(&tag), "read_complete", tp.extract(&buf) })) {
            if (self.conns.get(tag)) |conn| try self.read(conn, buf);
        } else if (try m.match(.{ "socket", tp.extract(&tag), "read_error", tp.more })) {
            if (self.conns.get(tag)) |conn| self.close_conn(conn);
        } else if (try m.match(.{ "socket", tp.extract(&tag), "write_complete", tp.more })) {
            if (self.conns.get(tag)) |conn| if (conn.state == .replying) self.close_conn(conn);
        } else if (try m.match(.{ "socket", tp.extract(&tag), "write_error", tp.more })) {
            if (self.conns.get(tag)) |conn| self.close_conn(conn);
        } else if (try m.match(.{ "socket", tp.extract(&tag), "closed" })) {
            if (self.conns.fetchRemove(tag)) |kv| self.free_conn(kv.value);
        } else if (try m.match(.{ "RCTL", tp.extract(&tag), "ok" })) {
            if (self.conns.get(tag)) |conn| self.reply(conn, "{\"ok\":true}\n");
        } else if (try m.match(.{ "RCTL", tp.extract(&tag), "error", tp.extract(&reason) })) {
            if (self.conns.get(tag)) |conn| self.reply_error(conn, reason);
        } else if (try m.match(.{ "RCTL", tp.extract(&tag), "result", tp.extract(&json) })) {
            if (self.conns.get(tag)) |conn| self.reply_json(conn, json);
        } else if (try m.match(.{"shutdown"})) {
            if (self.acceptor) |a| a.close() catch {};
            return error.ExitNormal;
        } else if (try m.match(.{ "exit", tp.more })) {
            return error.ExitNormal;
        } else {
            std.log.err("control_socket: {}", .{tp.unexpected(m)});
        }
    }

    fn accept(self: *Process, fd: i32) !void {
        const tag = try std.fmt.allocPrintSentinel(self.allocator, "RCTL_C{d}", .{self.next_conn_id}, 0);
        errdefer self.allocator.free(tag);
        self.next_conn_id += 1;
        const conn = try self.allocator.create(Connection);
        errdefer self.allocator.destroy(conn);
        conn.* = .{ .tag = tag, .sock = try tp.socket.init(tag, fd) };
        try self.conns.put(self.allocator, tag, conn);
        try conn.sock.read();
    }

    fn read(self: *Process, conn: *Connection, buf: []const u8) !void {
        if (conn.state != .reading) return;
        try conn.rx.appendSlice(self.allocator, buf);
        if (std.mem.indexOfScalar(u8, conn.rx.items, '\n')) |eol| {
            self.handle_request(conn, conn.rx.items[0..eol]);
        } else {
            conn.sock.read() catch self.close_conn(conn);
        }
    }

    fn handle_request(self: *Process, conn: *Connection, line: []const u8) void {
        const request = cbor.fromJsonAlloc(self.allocator, line) catch {
            self.reply_error(conn, "invalid json");
            return;
        };
        defer self.allocator.free(request);

        var cmd: ?[]const u8 = null;
        var args: []const u8 = cbor_empty_array;
        var iter = request;
        var len = cbor.decodeMapHeader(&iter) catch {
            self.reply_error(conn, "request must be a json object");
            return;
        };
        while (len > 0) : (len -= 1) {
            var field_name: []const u8 = undefined;
            if (!(cbor.matchString(&iter, &field_name) catch false)) {
                self.reply_error(conn, "invalid request");
                return;
            }
            if (std.mem.eql(u8, field_name, "cmd")) {
                var value: []const u8 = undefined;
                if (!(cbor.matchValue(&iter, cbor.extract(&value)) catch false)) {
                    self.reply_error(conn, "cmd must be a string");
                    return;
                }
                cmd = value;
            } else if (std.mem.eql(u8, field_name, "args")) {
                var value: []const u8 = undefined;
                if (!(cbor.matchValue(&iter, cbor.extract_cbor(&value)) catch false)) {
                    self.reply_error(conn, "invalid args");
                    return;
                }
                args = value;
            } else {
                cbor.skipValue(&iter) catch {
                    self.reply_error(conn, "invalid request");
                    return;
                };
            }
        }
        const cmd_ = cmd orelse {
            self.reply_error(conn, "missing cmd");
            return;
        };
        self.dispatch(conn, cmd_, args) catch self.reply_error(conn, "dispatch failed");
    }

    /// Send {"RCTL", conn, cmd, args} with args embedded as raw cbor rather
    /// than serialized as a byte string.
    fn dispatch(self: *Process, conn: *Connection, cmd: []const u8, args: []const u8) !void {
        var msg: std.Io.Writer.Allocating = .init(self.allocator);
        defer msg.deinit();
        const writer = &msg.writer;
        try cbor.writeArrayHeader(writer, 4);
        try cbor.writeValue(writer, "RCTL");
        try cbor.writeValue(writer, conn.tag);
        try cbor.writeValue(writer, cmd);
        try writer.writeAll(args);
        try self.parent.send_raw(.{ .buf = msg.written() });
    }

    fn reply(self: *Process, conn: *Connection, line: []const u8) void {
        conn.state = .replying;
        conn.sock.write_binary(line) catch self.close_conn(conn);
    }

    fn reply_json(self: *Process, conn: *Connection, json: []const u8) void {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        out.writer.writeAll(json) catch return self.close_conn(conn);
        out.writer.writeByte('\n') catch return self.close_conn(conn);
        self.reply(conn, out.written());
    }

    fn reply_error(self: *Process, conn: *Connection, message: []const u8) void {
        var cb: std.Io.Writer.Allocating = .init(self.allocator);
        defer cb.deinit();
        cbor.writeValue(&cb.writer, .{ .ok = false, .@"error" = message }) catch return self.close_conn(conn);
        const json = cbor.toJsonAlloc(self.allocator, cb.written()) catch return self.close_conn(conn);
        defer self.allocator.free(json);
        self.reply_json(conn, json);
    }

    fn close_conn(self: *Process, conn: *Connection) void {
        conn.sock.close() catch {
            if (self.conns.fetchRemove(conn.tag)) |kv| self.free_conn(kv.value);
        };
    }

    fn free_conn(self: *Process, conn: *Connection) void {
        conn.sock.deinit();
        conn.rx.deinit(self.allocator);
        self.allocator.free(conn.tag);
        self.allocator.destroy(conn);
    }
};
