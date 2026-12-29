const std = @import("std");

const os = std.os;
const http = @import("httpz.zig");
const buffer = @import("buffer.zig");
const metrics = @import("metrics.zig");

const Self = @This();

const posix = @import("posix.zig");
const Url = @import("url.zig").Url;
const Params = @import("params.zig").Params;
const HTTPConn = @import("worker.zig").HTTPConn;
const Config = @import("config.zig").Config.Request;
const StringKeyValue = @import("key_value.zig").StringKeyValue;
const MultiFormKeyValue = @import("key_value.zig").MultiFormKeyValue;

const Address = std.Io.net.IpAddress;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

pub const Request = struct {
    // The URL of the request
    url: Url,

    // httpz's wrapper around a stream, the brave can access the underlying .stream
    conn: *HTTPConn,

    // the address of the client
    address: Address,

    // Path params (extracted from the URL based on the route).
    // Using req.param(NAME) is preferred.
    params: *Params,

    // The headers of the request. Using req.header(NAME) is preferred.
    headers: *StringKeyValue,

    // The request method.
    method: http.Method,

    // The method as a string, only set when method == .OTHER, else emtpy
    method_string: []const u8,

    // The request protocol.
    protocol: http.Protocol,

    // The body of the request, if any.
    body_buffer: ?buffer.Buffer = null,
    body_len: usize = 0,

    // The number of unread bytes from the body. This can only happen when
    // lazy_read_size is configured and the request is larger that this value.
    // There can still be _part_ of the body in body_buffer.
    unread_body: usize,

    // cannot use an optional on qs, because it's pre-allocated so always exists
    qs_read: bool = false,

    // The query string lookup.
    qs: *StringKeyValue,

    // cannot use an optional on fd, because it's pre-allocated so always exists
    fd_read: bool = false,

    // The formData lookup.
    fd: *StringKeyValue,

    // The multiFormData lookup.
    mfd: *MultiFormKeyValue,

    // Spare space we still have in our static buffer after parsing the request
    // We can use this, if needed, for example to unescape querystring parameters
    spare: []u8,

    // An arena that will be reset at the end of each request. Can be used
    // internally by this framework. The application is also free to make use of
    // this arena. This is the same arena as response.arena.
    arena: Allocator,

    route_data: ?*const anyopaque,

    // Arbitrary place for middlewares (or really anyone), to store data.
    // Middleware can store data here while executing, and then provide a function
    // to retrieved the [typed] data to the action.
    middlewares: *std.StringHashMap(*anyopaque),

    pub const State = Self.State;

    pub fn init(arena: Allocator, conn: *HTTPConn) Request {
        const state = &conn.req_state;
        return .{
            .conn = conn,
            .arena = arena,
            .qs = &state.qs,
            .fd = &state.fd,
            .mfd = &state.mfd,
            .method = state.method.?,
            .unread_body = state.unread_body,
            .method_string = state.method_string orelse "",
            .protocol = state.protocol.?,
            .url = Url.parse(state.url.?),
            .address = conn.address,
            .route_data = null,
            .params = &state.params,
            .headers = &state.headers,
            .body_buffer = state.body,
            .body_len = state.body_len,
            .spare = state.buf[state.pos..],
            .middlewares = &state.middlewares,
        };
    }

    pub fn canKeepAlive(self: *const Request) bool {
        return switch (self.protocol) {
            http.Protocol.HTTP11 => {
                if (self.headers.get("connection")) |conn| {
                    return !std.mem.eql(u8, conn, "close");
                }
                return true;
            },
            http.Protocol.HTTP10 => return false, // TODO: support this in the cases where it can be
        };
    }

    pub fn body(self: *const Request) ?[]const u8 {
        const buf = self.body_buffer orelse return null;
        return buf.data[0..self.body_len];
    }

    /// `name` should be full lowercase
    pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
        return self.headers.get(name);
    }

    pub fn param(self: *const Request, name: []const u8) ?[]const u8 {
        return self.params.get(name);
    }

    pub fn query(self: *Request) !*StringKeyValue {
        if (self.qs_read) {
            return self.qs;
        }
        return self.parseQuery();
    }

    pub fn cookies(self: *const Request) Cookie {
        return .{
            .header = self.header("cookie") orelse "",
        };
    }

    pub fn json(self: *Request, comptime T: type) !?T {
        const b = self.body() orelse return null;
        return try std.json.parseFromSliceLeaky(T, self.arena, b, .{});
    }

    pub fn jsonValue(self: *Request) !?std.json.Value {
        const b = self.body() orelse return null;
        return try std.json.parseFromSliceLeaky(std.json.Value, self.arena, b, .{});
    }

    pub fn jsonObject(self: *Request) !?std.json.ObjectMap {
        const value = try self.jsonValue() orelse return null;
        switch (value) {
            .object => |o| return o,
            else => return null,
        }
    }

    pub fn formData(self: *Request) !*StringKeyValue {
        if (self.fd_read) {
            return self.fd;
        }
        return self.parseFormData();
    }

    pub fn multiFormData(self: *Request) !*MultiFormKeyValue {
        if (self.fd_read) {
            return self.mfd;
        }
        return self.parseMultiFormData();
    }

    pub fn reader(self: *Request, timeout_ms: usize) !Reader {
        var buf: []const u8 = &.{};
        if (self.body_buffer) |bb| {
            if (bb.type == .static) {
                buf = bb.data;
            } else {
                buf = bb.data[0..self.body_len];
            }
        }

        const conn = self.conn;
        if (self.unread_body > 0) {
            try conn.blockingMode();
            const timeval = std.mem.toBytes(posix.timeval{
                .sec = @intCast(@divTrunc(timeout_ms, 1000)),
                .usec = @intCast(@mod(timeout_ms, 1000) * 1000),
            });
            try posix.setsockopt(conn.stream.socket.handle, posix.SOL.SOCKET, posix.SO.RCVTIMEO, &timeval);
        }

        return .{
            .buffer = buf,
            .socket = conn.stream.socket.handle,
            .unread_body = &self.unread_body,
            .interface = .{
                .end = 0,
                .seek = 0,
                .buffer = &.{},
                .vtable = &.{
                    .stream = Reader.stream,
                },
            },
        };
    }

    // OK, this is a bit complicated.
    // We might need to allocate memory to parse the querystring. Specifically, if
    // there's a url-escaped component (a key or value), we need memory to store
    // the un-escaped version. Ideally, we'd like to use our static buffer for this
    // but, we might not have enough space.
    fn parseQuery(self: *Request) !*StringKeyValue {
        const raw = self.url.query;
        if (raw.len == 0) {
            self.qs_read = true;
            return self.qs;
        }

        var qs = self.qs;
        var buf = self.spare;
        const allocator = self.arena;

        var it = std.mem.splitScalar(u8, raw, '&');
        while (it.next()) |pair| {
            if (std.mem.indexOfScalarPos(u8, pair, 0, '=')) |sep| {
                const key_res = try Url.unescape(allocator, buf, pair[0..sep]);
                if (key_res.buffered) {
                    buf = buf[key_res.value.len..];
                }

                const value_res = try Url.unescape(allocator, buf, pair[sep + 1 ..]);
                if (value_res.buffered) {
                    buf = buf[value_res.value.len..];
                }

                qs.add(key_res.value, value_res.value);
            } else {
                const key_res = try Url.unescape(allocator, buf, pair);
                if (key_res.buffered) {
                    buf = buf[key_res.value.len..];
                }
                qs.add(key_res.value, "");
            }
        }

        self.spare = buf;
        self.qs_read = true;
        return self.qs;
    }

    fn parseFormData(self: *Request) !*StringKeyValue {
        const b = self.body() orelse "";
        if (b.len == 0) {
            self.fd_read = true;
            return self.fd;
        }

        var fd = self.fd;
        var buf = self.spare;
        const allocator = self.arena;

        var it = std.mem.splitScalar(u8, b, '&');
        while (it.next()) |pair| {
            if (std.mem.indexOfScalarPos(u8, pair, 0, '=')) |sep| {
                const key_res = try Url.unescape(allocator, buf, pair[0..sep]);
                if (key_res.buffered) {
                    buf = buf[key_res.value.len..];
                }

                const value_res = try Url.unescape(allocator, buf, pair[sep + 1 ..]);
                if (value_res.buffered) {
                    buf = buf[value_res.value.len..];
                }
                fd.add(key_res.value, value_res.value);
            } else {
                const key_res = try Url.unescape(allocator, buf, pair);
                if (key_res.buffered) {
                    buf = buf[key_res.value.len..];
                }
                fd.add(key_res.value, "");
            }
        }

        self.spare = buf;
        self.fd_read = true;
        return self.fd;
    }

    fn parseMultiFormData(self: *Request) !*MultiFormKeyValue {
        const body_ = self.body() orelse "";
        if (body_.len == 0) {
            self.fd_read = true;
            return self.mfd;
        }

        const content_type = blk: {
            if (self.header("content-type")) |content_type| {
                if (std.ascii.startsWithIgnoreCase(content_type, "multipart/form-data")) {
                    break :blk content_type;
                }
            }
            return error.NotMultipartForm;
        };

        // Max boundary length is 70. Plus the two leading dashes (--)
        var boundary_buf: [72]u8 = undefined;
        const boundary = blk: {
            const directive = content_type["multipart/form-data".len..];
            for (directive, 0..) |b, i| loop: {
                if (b != ' ' and b != ';') {
                    if (std.ascii.startsWithIgnoreCase(directive[i..], "boundary=")) {
                        const raw_boundary = directive["boundary=".len + i ..];
                        if (raw_boundary.len > 0 and raw_boundary.len <= 70) {
                            boundary_buf[0] = '-';
                            boundary_buf[1] = '-';
                            if (raw_boundary[0] == '"') {
                                if (raw_boundary.len > 2 and raw_boundary[raw_boundary.len - 1] == '"') {
                                    // it's really -2, since we need to strip out the two quotes
                                    // but buf is already at + 2, so they cancel out.
                                    const end = raw_boundary.len;
                                    @memcpy(boundary_buf[2..end], raw_boundary[1 .. raw_boundary.len - 1]);
                                    break :blk boundary_buf[0..end];
                                }
                            } else {
                                const end = 2 + raw_boundary.len;
                                @memcpy(boundary_buf[2..end], raw_boundary);
                                break :blk boundary_buf[0..end];
                            }
                        }
                    }
                    // not valid, break out of the loop so we can return
                    // an error.InvalidMultiPartFormDataHeader
                    break :loop;
                }
            }
            return error.InvalidMultiPartFormDataHeader;
        };

        var mfd = self.mfd;
        var entry_it = std.mem.splitSequence(u8, body_, boundary);

        {
            // We expect the body to begin with a boundary
            const first = entry_it.next() orelse {
                self.fd_read = true;
                return self.mfd;
            };
            if (first.len != 0) {
                return error.InvalidMultiPartEncoding;
            }
        }

        while (entry_it.next()) |entry| {
            // body ends with -- after a final boundary
            if (entry.len == 4 and entry[0] == '-' and entry[1] == '-' and entry[2] == '\r' and entry[3] == '\n') {
                break;
            }

            if (entry.len < 2 or entry[0] != '\r' or entry[1] != '\n') return error.InvalidMultiPartEncoding;

            // [2..] to skip our boundary's trailing line terminator
            const field = try parseMultiPartEntry(entry[2..]);
            mfd.add(field.name, field.value);
        }

        self.fd_read = true;
        return self.mfd;
    }

    const MultiPartField = struct {
        name: []const u8,
        value: MultiFormKeyValue.Value,
    };

    // I'm sorry
    fn parseMultiPartEntry(entry: []const u8) !MultiPartField {
        var pos: usize = 0;
        var attributes: ?ContentDispositionAttributes = null;

        while (true) {
            const end_line_pos = std.mem.indexOfScalarPos(u8, entry, pos, '\n') orelse return error.InvalidMultiPartEncoding;
            const line = entry[pos..end_line_pos];

            pos = end_line_pos + 1;
            if (line.len == 0 or line[line.len - 1] != '\r') return error.InvalidMultiPartEncoding;

            if (line.len == 1) {
                break;
            }

            // we need to look for the name
            if (std.ascii.startsWithIgnoreCase(line, "content-disposition:") == false) {
                continue;
            }

            const value = trimLeadingSpace(line["content-disposition:".len..]);
            if (std.ascii.startsWithIgnoreCase(value, "form-data;") == false) {
                return error.InvalidMultiPartEncoding;
            }

            // constCast is safe here because we know this ultilately comes from one of our buffers
            const value_start = "form-data;".len;
            const value_end = value.len - 1; // remove the trailing \r
            attributes = try getContentDispotionAttributes(@constCast(trimLeadingSpace(value[value_start..value_end])));
        }

        const value = entry[pos..];
        if (value.len < 2 or value[value.len - 2] != '\r' or value[value.len - 1] != '\n') {
            return error.InvalidMultiPartEncoding;
        }

        const attr = attributes orelse return error.InvalidMultiPartEncoding;

        return .{
            .name = attr.name,
            .value = .{
                .value = value[0 .. value.len - 2],
                .filename = attr.filename,
            },
        };
    }

    const ContentDispositionAttributes = struct {
        name: []const u8,
        filename: ?[]const u8 = null,
    };

    // I'm sorry
    fn getContentDispotionAttributes(fields: []u8) !ContentDispositionAttributes {
        var pos: usize = 0;

        var name: ?[]const u8 = null;
        var filename: ?[]const u8 = null;

        while (pos < fields.len) {
            {
                const b = fields[pos];
                if (b == ';' or b == ' ' or b == '\t') {
                    pos += 1;
                    continue;
                }
            }

            const sep = std.mem.indexOfScalarPos(u8, fields, pos, '=') orelse return error.InvalidMultiPartEncoding;
            const field_name = fields[pos..sep];

            // skip the equal
            const value_start = sep + 1;
            if (value_start == fields.len) {
                return error.InvalidMultiPartEncoding;
            }

            var value: []const u8 = undefined;
            if (fields[value_start] != '"') {
                const value_end = std.mem.indexOfScalarPos(u8, fields, value_start, ';') orelse fields.len;
                pos = value_end;
                value = fields[value_start..value_end];
            } else blk: {
                // skip the double quote
                pos = value_start + 1;
                var write_pos = pos;
                while (pos < fields.len) {
                    switch (fields[pos]) {
                        '\\' => {
                            if (pos + 1 == fields.len) {
                                return error.InvalidMultiPartEncoding;
                            }
                            // supposedly MSIE doesn't always escape \, so if the \ isn't escape
                            // one of the special characters, it must be a single \. This is what Go does.
                            switch (fields[pos + 1]) {
                                // from Go's mime parser func isTSpecial(r rune) bool
                                '(', ')', '<', '>', '@', ',', ';', ':', '"', '/', '[', ']', '?', '=' => |n| {
                                    fields[write_pos] = n;
                                    pos += 1;
                                },
                                else => fields[write_pos] = '\\',
                            }
                        },
                        '"' => {
                            pos += 1;
                            value = fields[value_start + 1 .. write_pos];
                            break :blk;
                        },
                        else => |b| fields[write_pos] = b,
                    }
                    pos += 1;
                    write_pos += 1;
                }
                return error.InvalidMultiPartEncoding;
            }

            if (std.mem.eql(u8, field_name, "name")) {
                name = value;
            } else if (std.mem.eql(u8, field_name, "filename")) {
                filename = value;
            }
        }

        return .{
            .name = name orelse return error.InvalidMultiPartEncoding,
            .filename = filename,
        };
    }

    pub const Reader = struct {
        buffer: []const u8,
        unread_body: *usize,
        socket: posix.socket_t,
        interface: std.Io.Reader,

        pub fn stream(io_r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *Reader = @alignCast(@fieldParentPtr("interface", io_r));
            const buf = limit.slice(try w.writableSliceGreedy(1));
            const n = self.read(buf) catch return error.ReadFailed;
            w.advance(n);
            return n;
        }

        pub fn read(self: *Reader, into: []u8) !usize {
            const b = self.buffer;
            if (b.len != 0) {
                const l = @min(b.len, into.len);
                @memcpy(into[0..l], b[0..l]);
                self.buffer = b[l..];
                return l;
            }

            const unread = self.unread_body.*;
            if (unread == 0) {
                return 0;
            }

            const buf = if (into.len > unread) into[0..unread] else into;
            const n = try posix.read(self.socket, buf);
            self.unread_body.* = unread - n;
            return n;
        }
    };

    pub const Cookie = struct {
        header: []const u8,

        pub fn get(self: Cookie, name: []const u8) ?[]const u8 {
            var it = std.mem.splitScalar(u8, self.header, ';');
            while (it.next()) |kv| {
                const trimmed = std.mem.trimStart(u8, kv, " ");
                if (name.len >= trimmed.len) {
                    // need at least an '=' beyond the name
                    continue;
                }

                if (std.mem.startsWith(u8, trimmed, name) == false) {
                    continue;
                }
                if (trimmed[name.len] != '=') {
                    continue;
                }
                return trimmed[name.len + 1 ..];
            }
            return null;
        }
    };
};

// All the upfront memory allocation that we can do. Each worker keeps a pool
// of these to re-use.
pub const State = struct {
    // Header must fit in here. Extra space can be used to fit the body or decode
    // URL parameters.
    buf: []u8,

    // position in buf that we've parsed up to
    pos: usize,

    // length of buffer for which we have valid data
    len: usize,

    // Lazy-loaded in request.query();
    qs: StringKeyValue,

    // Lazy-loaded in request.formData();
    fd: StringKeyValue,

    // Lazy-loaded in request.multiFormData();
    mfd: MultiFormKeyValue,

    // Populated after we've parsed the request, once we're matching the request
    // to a route.
    params: Params,

    // constant config
    max_body_size: usize,

    // constant config
    lazy_read_size: ?usize,

    // For reading the body, we might need more than `buf`.
    buffer_pool: *buffer.Pool,

    // URL, if we've parsed it
    url: ?[]u8,

    // The authority of an absolute-form request target (GET http://host/path),
    // which replaces the Host header
    authority: ?[]const u8,

    // Method, if we've parsed it
    method: ?http.Method,

    // Only set when method == .OTHER
    method_string: ?[]const u8,

    // Protocol, if we've parsed it
    protocol: ?http.Protocol,

    // The headers, might be partially parsed. From the outside, there's no way
    // to know if this is fully parsed or not. There doesn't have to be. This
    // is because once we finish parsing the headers, if there's no body, we'll
    // signal the worker that we have a complete request and it can proceed to
    // handle it. Thus, body == null or body_len == 0 doesn't mean anything.
    headers: StringKeyValue,

    // Our body. This be a slice pointing to` buf`, or be from the buffer_pool or
    // be dynamically allocated.
    body: ?buffer.Buffer,

    // position in body.data that we have valid data for
    body_pos: usize,

    // the full length of the body, we might not have that much data yet, but we
    // know what it is from the content-length header
    body_len: usize,

    // Happens when lazy_read_size is enabled and we get a large body.
    // It'll be up to the app to read it!
    unread_body: usize,

    // Set when the request is using Transfer-Encoding: chunked. While decoding,
    // body_pos tracks how many decoded bytes we've written into self.body.data,
    // and body_len is set to body_pos once the terminating 0-sized chunk is seen.
    chunked: ?Chunked,

    // The headers that decide how the request is framed and routed, recorded
    // as they're parsed
    content_length: ?[]const u8 = null,
    transfer_encoding: ?[]const u8 = null,
    has_host: bool = false,

    middlewares: std.StringHashMap(*anyopaque),

    const asUint = @import("url.zig").asUint;

    const Chunked = struct {
        state: Chunked.State,

        // bytes left in the current chunk's data section
        chunk_remaining: usize,

        // current capacity of self.body.?.data
        body_capacity: usize,

        // Dedicated raw-input buffer. We can't recycle self.buf here because
        // URL and header-value slices point into it; mutating it would
        // invalidate them.
        raw: []u8,
        raw_pos: usize,
        raw_len: usize,

        const State = enum {
            size_line,
            data,
            trailing_crlf,
            trailers,
            done,
        };
    };

    pub fn init(arena: Allocator, buffer_pool: *buffer.Pool, config: *const Config) !Request.State {
        return .{
            .pos = 0,
            .len = 0,
            .url = null,
            .authority = null,
            .body = null,
            .body_pos = 0,
            .body_len = 0,
            .method = null,
            .method_string = "",
            .protocol = null,
            .unread_body = 0,
            .chunked = null,
            .buffer_pool = buffer_pool,
            .lazy_read_size = config.lazy_read_size,
            .max_body_size = config.max_body_size orelse 1_048_576,
            .middlewares = std.StringHashMap(*anyopaque).init(arena),
            .qs = try StringKeyValue.init(arena, config.max_query_count orelse 32),
            .fd = try StringKeyValue.init(arena, config.max_form_count orelse 0),
            .mfd = try MultiFormKeyValue.init(arena, config.max_multiform_count orelse 0),
            .buf = try arena.alloc(u8, config.buffer_size orelse 4_096),
            .headers = try StringKeyValue.init(arena, config.max_header_count orelse 32),
            .params = try Params.init(arena, config.max_param_count orelse 10),
        };
    }

    pub fn deinit(self: *State) void {
        if (self.body) |buf| {
            self.buffer_pool.release(buf);
            self.body = null;
        }
    }

    pub fn reset(self: *State) void {
        // not our job to clear the arena!
        self.pos = 0;
        self.len = 0;
        self.url = null;
        self.authority = null;
        self.method = null;
        self.unread_body = 0;
        self.chunked = null;
        self.method_string = null;
        self.protocol = null;
        self.content_length = null;
        self.transfer_encoding = null;
        self.has_host = false;

        self.body_pos = 0;
        self.body_len = 0;
        if (self.body) |buf| {
            self.buffer_pool.release(buf);
            self.body = null;
        }

        self.qs.reset();
        self.fd.reset();
        self.mfd.reset();
        self.params.reset();
        self.headers.reset();
        self.middlewares.clearRetainingCapacity();
    }

    // returns true if the header has been fully parsed
    pub fn parse(self: *State, conn: *HTTPConn, source: anytype) !bool {
        if (self.body != null) {
            if (self.chunked != null) {
                return self.readChunked(conn, source);
            }
            // if we have a body, then we've read the header. We want to read into
            // self.body, not self.buf.
            return self.readBody(source);
        }

        var len = self.len;
        const buf = self.buf;
        const n = try zig016HackRead(source, buf[len..]);
        if (n == 0) {
            return false;
        }
        len = len + n;
        self.len = len;

        // When https://github.com/ziglang/zig/issues/8220 lands, we can probably
        // DRY this up.
        if (self.method == null) {
            if (try self.parseMethod(buf[0..len]) == false) {
                return false;
            }
            if (try self.parseUrl(buf[self.pos..len]) == false) {
                return false;
            }
            if (try self.parseProtocol(buf[self.pos..len]) == false) {
                return false;
            }
            if (try self.parseHeaders(conn, buf[self.pos..len]) == true) {
                return true;
            }
        } else if (self.url == null) {
            if (try self.parseUrl(buf[self.pos..len]) == false) {
                return false;
            }
            if (try self.parseProtocol(buf[self.pos..len]) == false) {
                return false;
            }
            if (try self.parseHeaders(conn, buf[self.pos..len]) == true) {
                return true;
            }
        } else if (self.protocol == null) {
            if (try self.parseProtocol(buf[self.pos..len]) == false) {
                return false;
            }
            if (try self.parseHeaders(conn, buf[self.pos..len]) == true) {
                return true;
            }
        } else {
            if (try self.parseHeaders(conn, buf[self.pos..len]) == true) {
                return true;
            }
        }

        if (self.body == null and len == buf.len) {
            metrics.headerTooBig();
            return error.HeaderTooBig;
        }

        return false;
    }

    fn parseMethod(self: *State, buf: []u8) !bool {
        const buf_len = buf.len;

        // Shortest method is only 3 characters (+1 trailing space), so
        // this seems like it should be: if (buf_len < 4)
        // But the longest method, OPTIONS, is 7 characters (+1 trailing space).
        // Now even if we have a short method, like "GET ", we'll eventually expect
        // a URL + protocol. The shorter valid line is: e.g. GET / HTTP/1.1
        // If buf_len < 8, we _might_ have a method, but we still need more data
        // and might as well break early.
        // If buf_len > = 8, then we can safely parse any (valid) method without
        // having to do any other bound-checking.
        if (buf_len < 8) return false;

        // this approach to matching method name comes from zhp
        switch (@as(u32, @bitCast(buf[0..4].*))) {
            asUint("GET ") => {
                self.pos = 4;
                self.method = .GET;
            },
            asUint("PUT ") => {
                self.pos = 4;
                self.method = .PUT;
            },
            asUint("POST") => {
                if (buf[4] != ' ') return error.UnknownMethod;
                self.pos = 5;
                self.method = .POST;
            },
            asUint("HEAD") => {
                if (buf[4] != ' ') return error.UnknownMethod;
                self.pos = 5;
                self.method = .HEAD;
            },
            asUint("PATC") => {
                if (buf[4] != 'H' or buf[5] != ' ') return error.UnknownMethod;
                self.pos = 6;
                self.method = .PATCH;
            },
            asUint("DELE") => {
                if (@as(u32, @bitCast(buf[3..7].*)) != asUint("ETE ")) return error.UnknownMethod;
                self.pos = 7;
                self.method = .DELETE;
            },
            asUint("OPTI") => {
                if (@as(u32, @bitCast(buf[4..8].*)) != asUint("ONS ")) return error.UnknownMethod;
                self.pos = 8;
                self.method = .OPTIONS;
            },
            asUint("CONN") => {
                if (@as(u32, @bitCast(buf[4..8].*)) != asUint("ECT ")) return error.UnknownMethod;
                self.pos = 8;
                self.method = .CONNECT;
            },
            else => {
                const space = std.mem.indexOfScalarPos(u8, buf, 0, ' ') orelse return error.UnknownMethod;
                if (space == 0) {
                    return error.UnknownMethod;
                }

                const candidate = buf[0..space];
                for (candidate) |c| {
                    if (c < 'A' or c > 'Z') {
                        return error.UnknownMethod;
                    }
                }

                // + 1 to skip the space
                self.pos = space + 1;
                self.method = .OTHER;
                self.method_string = candidate;
            },
        }
        return true;
    }

    fn parseUrl(self: *State, buf: []u8) !bool {
        const buf_len = buf.len;
        if (buf_len == 0) return false;

        var len: usize = 0;
        switch (buf[0]) {
            '/' => {
                const end_index = std.mem.indexOfScalarPos(u8, buf[1..buf_len], 0, ' ') orelse return false;
                // +1 since we skipped the leading / in our indexOfScalar and +1 to consume the space
                len = end_index + 2;
                const url = buf[0 .. end_index + 1];
                if (!Url.isValid(url)) return error.InvalidRequestTarget;
                self.url = url;
            },
            '*' => {
                if (buf_len == 1) return false;
                // Read never returns 0, so if we're here, buf.len >= 1
                if (buf[1] != ' ') return error.InvalidRequestTarget;
                len = 2;
                self.url = buf[0..1];
            },
            'h', 'H' => {
                // absolute-form, e.g. GET http://example.com/path?q. A server MUST
                // accept it (RFC 9112 section 3.2.2). The path and query become the
                // url, and the authority replaces the Host header (see
                // applyAuthority).
                const end_index = std.mem.indexOfAnyPos(u8, buf, 0, " \r\n") orelse return false;
                if (buf[end_index] != ' ') return error.InvalidRequestTarget;
                len = end_index + 1;
                const target = buf[0..end_index];

                const scheme_end = std.mem.indexOf(u8, target, "://") orelse return error.InvalidRequestTarget;
                const scheme = target[0..scheme_end];
                if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) {
                    return error.InvalidRequestTarget;
                }

                var authority_start = scheme_end + 3;
                const authority_end = std.mem.indexOfAnyPos(u8, target, authority_start, "/?") orelse target.len;
                const authority_len = authority_end - authority_start;
                if (!isValidAuthority(target[authority_start..authority_end])) {
                    return error.InvalidRequestTarget;
                }

                var path_start = authority_end;
                if (path_start == target.len or target[path_start] == '?') {
                    // An empty path is "/". Move the authority one byte to the left,
                    // over the second slash of "://", to make room for it.
                    std.mem.copyForwards(u8, buf[authority_start - 1 .. authority_end - 1], buf[authority_start..authority_end]);
                    authority_start -= 1;
                    path_start -= 1;
                    buf[path_start] = '/';
                }

                const url = buf[path_start..end_index];
                const authority = buf[authority_start .. authority_start + authority_len];
                if (!Url.isValid(url)) return error.InvalidRequestTarget;
                self.url = url;
                self.authority = authority;
            },
            else => return error.InvalidRequestTarget,
        }

        self.pos += len;
        return true;
    }

    fn parseProtocol(self: *State, buf: []u8) !bool {
        if (buf.len < 10) return false;

        if (@as(u32, @bitCast(buf[0..4].*)) != asUint("HTTP")) {
            return error.UnknownProtocol;
        }

        self.protocol = switch (@as(u32, @bitCast(buf[4..8].*))) {
            asUint("/1.1") => http.Protocol.HTTP11,
            asUint("/1.0") => http.Protocol.HTTP10,
            else => return error.UnsupportedProtocol,
        };

        if (buf[8] != '\r' or buf[9] != '\n') {
            return error.UnknownProtocol;
        }

        self.pos += 10;
        return true;
    }

    fn parseHeaders(self: *State, conn: *HTTPConn, full: []u8) !bool {
        var buf = full;
        var headers = &self.headers;
        const req_arena = conn.req_arena.allocator();

        line: while (buf.len > 0) {
            for (buf, 0..) |bn, i| {
                switch (bn) {
                    'a'...'z', '0'...'9', '-', '_' => {},
                    'A'...'Z' => buf[i] = bn + 32,
                    ':' => {
                        const value_start = i + 1; // skip the colon
                        var value, const skip_len = trimLeadingSpaceCount(buf[value_start..]);
                        for (value, 0..) |bv, j| {
                            if (allowedHeaderValueByte[bv] == true) {
                                continue;
                            }

                            // To keep ALLOWED_HEADER_VALUE small, we said \r
                            // was illegal. I mean, it _is_ illegal in a header value
                            // but it isn't part of the header value, it's (probably) the end of line
                            if (bv != '\r') {
                                return error.InvalidHeaderLine;
                            }

                            const next = j + 1;
                            if (next == value.len) {
                                // we don't have any more data, we can't tell
                                return false;
                            }

                            if (value[next] != '\n') {
                                // we have a \r followed by something that isn't
                                // a \n. Can't be valid
                                return error.InvalidHeaderLine;
                            }

                            // If we're here, it means our value had valid characters
                            // up until the point of a newline (\r\n), which means
                            // we have a valid value (and name)
                            value = value[0..j];
                            break;
                        } else {
                            // for loop reached the end without finding a \r
                            // we need more data
                            return false;
                        }

                        // +2 to skip the \r\n. Use the untrimmed length here so
                        // the advance still covers any trailing whitespace.
                        const next_line = value_start + skip_len + value.len + 2;

                        // RFC 7230 §3.2.4: OWS surrounding the field value is
                        // not part of the value. Leading was handled by
                        // trimLeadingSpaceCount; trim trailing here.
                        while (value.len > 0) {
                            const last = value[value.len - 1];
                            if (last != ' ' and last != '\t') break;
                            value = value[0 .. value.len - 1];
                        }

                        const name = buf[0..i];
                        try self.trackHeader(name, value);
                        // a no-op past max_header_count
                        headers.add(name, value);

                        self.pos += next_line;
                        buf = buf[next_line..];
                        continue :line;
                    },
                    '\r' => {
                        if (i != 0) {
                            // We're still parsing the header name, so a
                            // \r should either be at the very start (to indicate the end of our headers)
                            // or not be there at all
                            return error.InvalidHeaderLine;
                        }

                        if (buf.len == 1) {
                            // we don't have any more data, we need more data
                            return false;
                        }

                        if (buf[1] == '\n') {
                            // we have \r\n at the start of a line, we're done
                            self.pos += 2;
                            return try self.prepareForBody(conn, req_arena);
                        }
                        // we have a \r followed by something that isn't a \n, can't be right
                        return error.InvalidHeaderLine;
                    },
                    else => return error.InvalidHeaderLine,
                }
            } else {
                // didn't find a colon or blank line, we need more data
                return false;
            }
        }
        return false;
    }

    // Called for every header line, whether or not it fits in self.headers.
    fn trackHeader(self: *State, name: []const u8, value: []const u8) !void {
        switch (name.len) {
            4 => if (std.mem.eql(u8, name, "host")) {
                if (self.has_host) return error.InvalidHost;
                if (value.len > 0 and !isValidAuthority(value)) return error.InvalidHost;
                self.has_host = true;
            },
            14 => if (std.mem.eql(u8, name, "content-length")) {
                if (self.content_length != null) return error.InvalidContentLength;
                self.content_length = value;
            },
            17 => if (std.mem.eql(u8, name, "transfer-encoding")) {
                // We only accept "chunked", a second one can't be valid
                if (self.transfer_encoding != null) return error.InvalidTransferEncoding;
                self.transfer_encoding = value;
            },
            else => {},
        }
    }

    // With an absolute-form request target, the Host header is ignored and the
    // target's authority is used instead (RFC 9112 section 3.2.2).
    fn applyAuthority(self: *State) !void {
        const authority = self.authority orelse return;
        const headers = &self.headers;
        for (headers.keys[0..headers.len], 0..) |key, i| {
            if (std.mem.eql(u8, key, "host")) {
                headers.values[i] = authority;
                return;
            }
        }
        // No stored Host (none sent, or it was past max_header_count). add is
        // a no-op when the headers are full, which would leave the request
        // without a Host.
        if (headers.len == headers.keys.len) return error.InvalidHost;
        headers.add("host", authority);
    }

    // The authority of an absolute-form target: host[:port], where host is a
    // reg-name, IPv4 address or IP-literal (RFC 3986 section 3.2). Userinfo
    // (user@host) is an error (RFC 9110 section 4.2.4) and so is an empty host
    // (RFC 9110 section 4.2.1). Since '#' isn't allowed, a fragment is rejected.
    fn isValidAuthority(authority: []const u8) bool {
        if (authority.len == 0 or authority[0] == ':') return false;
        for (authority) |c| {
            switch (c) {
                'a'...'z', 'A'...'Z', '0'...'9' => {},
                '-', '.', '_', '~', '%', '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=', ':', '[', ']' => {},
                else => return false,
            }
        }
        return true;
    }

    // we've finished reading the header
    fn prepareForBody(self: *State, conn: *HTTPConn, req_arena: Allocator) !bool {
        try self.applyAuthority();
        const content_length_str = self.content_length;

        if (self.transfer_encoding) |te| {
            if (!std.ascii.eqlIgnoreCase(te, "chunked")) {
                return error.InvalidTransferEncoding;
            }
            // RFC 7230 §3.3.3: a sender MUST NOT send Content-Length together with
            // Transfer-Encoding. Reject to avoid request smuggling ambiguity.
            if (content_length_str != null) {
                return error.InvalidTransferEncoding;
            }
            if (self.headers.get("expect")) |expect| {
                if (std.ascii.eqlIgnoreCase(expect, "100-continue")) {
                    try conn.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
                }
            }
            return self.prepareForChunkedBody(req_arena);
        }

        const str = content_length_str orelse return true;
        const cl = atoi(str) orelse return error.InvalidContentLength;

        if (self.headers.get("expect")) |expect| {
            if (std.ascii.eqlIgnoreCase(expect, "100-continue")) {
                // TODO: Maybe support an application-defined handler for this
                try conn.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
            }
        }

        self.body_len = cl;
        if (cl == 0) return true;

        if (self.lazy_read_size == null and cl > self.max_body_size) {
            return error.BodyTooBig;
        }

        const pos = self.pos;
        const len = self.len;
        const buf = self.buf;

        // how much (if any) of the body we've already read
        const read = len - pos;

        if (read > cl) {
            return error.InvalidContentLength;
        }

        // how much of the body are we missing
        const missing = cl - read;

        if (self.lazy_read_size) |lazy_read| {
            if (cl >= lazy_read) {
                self.pos = len;
                self.unread_body = missing;
                self.body = .{ .type = .static, .data = buf[pos..len] };
                return true;
            }
        }

        if (missing == 0) {
            // we've read the entire body into buf, point to that.
            self.pos = len;
            self.body = .{ .type = .static, .data = buf[pos..len] };
            return true;
        }

        // how much spare space we have in our static buffer
        const spare = buf.len - len;
        if (missing < spare) {
            // we don't have the [full] body, but we have enough space in our static
            // buffer for it
            self.body = .{ .type = .static, .data = buf[pos .. pos + cl] };

            // While we don't have this yet, we know that this will be the final
            // position of valid data within self.buf. We need this so that
            // we create create our `spare` slice, we can slice starting from
            // self.pos (everything before that is the full raw request)
            self.pos = len + missing;
        } else {
            // We don't have the [full] body, and our static buffer is too small
            const body_buf = try self.buffer_pool.arenaAlloc(req_arena, cl);
            @memcpy(body_buf.data[0..read], buf[pos .. pos + read]);
            self.body = body_buf;
        }
        self.body_pos = read;
        return false;
    }

    fn readBody(self: *State, source: anytype) !bool {
        const buf = self.body.?.data;
        self.body_pos += try zig016HackRead(source, buf[self.body_pos..]);
        return (self.body_pos == self.body_len);
    }

    fn prepareForChunkedBody(self: *State, req_arena: Allocator) !bool {
        // Initial decoded-body buffer. Try the pool first; if empty, arena-alloc
        // a buffer of the same size so the consumer always sees a contiguous []u8
        // regardless of which path we took.
        const initial: buffer.Buffer = self.buffer_pool.tryAlloc() orelse blk: {
            const data = try req_arena.alloc(u8, self.buffer_pool.buffer_size);
            break :blk .{ .type = .arena, .data = data };
        };
        self.body = initial;
        self.body_pos = 0;
        self.body_len = 0;

        // Allocate a dedicated raw-input buffer; copy whatever already sits
        // past the headers in self.buf. We never write back into self.buf
        // because URL/header-value slices reference it.
        const raw = try req_arena.alloc(u8, self.buf.len);
        const carry = self.len - self.pos;
        @memcpy(raw[0..carry], self.buf[self.pos..self.len]);

        self.chunked = .{
            .state = .size_line,
            .chunk_remaining = 0,
            .body_capacity = initial.data.len,
            .raw = raw,
            .raw_pos = 0,
            .raw_len = carry,
        };
        // Drain anything that arrived in the same read as the headers.
        if (carry > 0) {
            return try self.processChunked(req_arena);
        }
        return false;
    }

    fn readChunked(self: *State, conn: *HTTPConn, source: anytype) !bool {
        const req_arena = conn.req_arena.allocator();
        var ck = &self.chunked.?;

        // Compact the raw buffer to make room for the upcoming read.
        if (ck.raw_pos > 0) {
            if (ck.raw_pos == ck.raw_len) {
                ck.raw_pos = 0;
                ck.raw_len = 0;
            } else {
                const remaining = ck.raw_len - ck.raw_pos;
                std.mem.copyForwards(u8, ck.raw[0..remaining], ck.raw[ck.raw_pos..ck.raw_len]);
                ck.raw_pos = 0;
                ck.raw_len = remaining;
            }
        }

        if (ck.raw_len == ck.raw.len) {
            // Couldn't progress and buffer is full — a chunk size line or
            // trailer line longer than ck.raw. Treat as malformed.
            return error.InvalidChunkSize;
        }

        // Match readBody's shape: one read per parse() call. The worker's
        // event loop re-invokes us when more data arrives, so we must not
        // try to read past what's currently available.
        const n = try zig016HackRead(source, ck.raw[ck.raw_len..]);
        if (n == 0) {
            return false;
        }
        ck.raw_len += n;
        return try self.processChunked(req_arena);
    }

    // Decodes as much of the raw buffer as possible into self.body. Returns
    // true once the terminating 0-sized chunk and trailers have been
    // consumed. Returns false to indicate "need more raw input".
    fn processChunked(self: *State, req_arena: Allocator) !bool {
        var ck = &self.chunked.?;
        while (true) {
            switch (ck.state) {
                .size_line => {
                    const slice = ck.raw[ck.raw_pos..ck.raw_len];
                    const lf = std.mem.indexOfScalar(u8, slice, '\n') orelse {
                        // No \r\n yet. The size line is small in practice; if we
                        // already have more bytes than any reasonable size line,
                        // it's malformed.
                        if (slice.len > MAX_CHUNK_SIZE_LINE) {
                            return error.InvalidChunkSize;
                        }
                        return false;
                    };

                    if (lf == 0 or slice[lf - 1] != '\r') {
                        return error.InvalidChunkLine;
                    }

                    // size = hex digits up to ';' (extension) or '\r'
                    var end_hex: usize = 0;
                    while (end_hex < lf and slice[end_hex] != ';' and slice[end_hex] != '\r') : (end_hex += 1) {}
                    if (end_hex == 0) {
                        return error.InvalidChunkSize;
                    }

                    const size = parseHex(slice[0..end_hex]) orelse return error.InvalidChunkSize;
                    ck.raw_pos += lf + 1;
                    if (size == 0) {
                        ck.state = .trailers;
                    } else {
                        ck.chunk_remaining = size;
                        ck.state = .data;
                    }
                },
                .data => {
                    const avail = ck.raw_len - ck.raw_pos;
                    if (avail == 0) {
                        return false;
                    }
                    const take = @min(avail, ck.chunk_remaining);
                    const new_body_pos = self.body_pos + take;

                    if (new_body_pos > self.max_body_size) {
                        metrics.bodyTooBig();
                        return error.BodyTooBig;
                    }

                    if (new_body_pos > ck.body_capacity) {
                        try self.growBody(req_arena, new_body_pos);
                    }

                    @memcpy(self.body.?.data[self.body_pos..new_body_pos], ck.raw[ck.raw_pos .. ck.raw_pos + take]);
                    ck.raw_pos += take;
                    self.body_pos = new_body_pos;
                    ck.chunk_remaining -= take;
                    if (ck.chunk_remaining == 0) {
                        ck.state = .trailing_crlf;
                    }
                },
                .trailing_crlf => {
                    if (ck.raw_len - ck.raw_pos < 2) {
                        return false;
                    }
                    if (ck.raw[ck.raw_pos] != '\r' or ck.raw[ck.raw_pos + 1] != '\n') {
                        return error.InvalidChunkLine;
                    }
                    ck.raw_pos += 2;
                    ck.state = .size_line;
                },
                .trailers => {
                    const slice = ck.raw[ck.raw_pos..ck.raw_len];
                    const lf = std.mem.indexOfScalar(u8, slice, '\n') orelse return false;
                    if (lf == 0 or slice[lf - 1] != '\r') {
                        return error.InvalidChunkLine;
                    }

                    ck.raw_pos += lf + 1;
                    if (lf == 1) {
                        // empty line — end of trailers, body fully decoded
                        self.body_len = self.body_pos;
                        ck.state = .done;
                        return true;
                    }
                    // non-empty trailer line; discard and keep looking for the
                    // empty terminator
                },
                .done => return true,
            }
        }
    }

    fn growBody(self: *State, req_arena: Allocator, needed: usize) !void {
        var ck = &self.chunked.?;
        const cur = ck.body_capacity;
        var new_cap = cur * 2;

        if (new_cap < needed) {
            new_cap = needed;
        }

        if (new_cap > self.max_body_size) {
            new_cap = self.max_body_size;
        }

        if (new_cap < needed) {
            metrics.bodyTooBig();
            return error.BodyTooBig;
        }

        const new_data = try req_arena.alloc(u8, new_cap);
        @memcpy(new_data[0..self.body_pos], self.body.?.data[0..self.body_pos]);
        // releases pool buffers; no-op for arena buffers
        self.buffer_pool.release(self.body.?);
        self.body = .{ .type = .arena, .data = new_data };
        ck.body_capacity = new_cap;
    }
};

// Hex digits, optional ';' + extension, then '\r\n'. Generous cap; real-world
// values are always tiny.
const MAX_CHUNK_SIZE_LINE: usize = 64;

fn parseHex(str: []const u8) ?usize {
    if (str.len == 0) {
        return null;
    }

    var n: usize = 0;
    for (str) |b| {
        const d: usize = switch (b) {
            '0'...'9' => @intCast(b - '0'),
            'a'...'f' => @intCast(b - 'a' + 10),
            'A'...'F' => @intCast(b - 'A' + 10),
            else => return null,
        };
        n = std.math.shlExact(usize, n, 4) catch return null;
        n = std.math.add(usize, n, d) catch return null;
    }
    return n;
}

// Zig 0.16's Io.net.Stream doesn't expose WouldBlock. It just panics. I don't
// understand why it's like that. But we're in a transition, and I just want to
// make this work. So, in "real" code, `source` will be a socket_t. In tests,
// `source` will be an Io.Reader.
// In theory, I woulc wrap the `socket_t` in a `Io.Reader` that behaves like I
// want it to, but this is _a lot_ easier, especially since all of this will
// be re-worked when networking is fully working in Zig.
fn zig016HackRead(source: anytype, buf: []u8) !usize {
    if (@TypeOf(source) == posix.socket_t) {
        const n = try posix.read(source, buf);
        if (n == 0) {
            return error.ConnectionClosed;
        }
        return n;
    }

    // source is a reader
    var vecs: [1][]u8 = .{buf};
    return source.readVec(&vecs);
}

const allowedHeaderValueByte = blk: {
    var v: [256]bool = @splat(false);
    for ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_ :;.,/\"'?!(){}[]@<>=-+*#$&`|~^%\t\\") |b| {
        v[b] = true;
    }
    // RFC 9110 section 5.5: field-vchar allows obs-text (%x80-FF) as opaque data.
    for (0x80..0x100) |b| {
        v[b] = true;
    }
    break :blk v;
};

inline fn trimLeadingSpaceCount(in: []const u8) struct { []const u8, usize } {
    if (in.len > 1 and in[0] == ' ') {
        // very common case
        const n = in[1];
        if (n != ' ' and n != '\t') {
            return .{ in[1..], 1 };
        }
    }

    for (in, 0..) |b, i| {
        if (b != ' ' and b != '\t') return .{ in[i..], i };
    }
    return .{ "", in.len };
}

inline fn trimLeadingSpace(in: []const u8) []const u8 {
    const out, _ = trimLeadingSpaceCount(in);
    return out;
}

fn atoi(str: []const u8) ?usize {
    if (str.len == 0) {
        return null;
    }

    var n: usize = 0;
    for (str) |b| {
        if (b < '0' or b > '9') {
            return null;
        }
        n = std.math.mul(usize, n, 10) catch return null;
        n = std.math.add(usize, n, @intCast(b - '0')) catch return null;
    }
    return n;
}

const t = @import("t.zig");
test "atoi" {
    var buf: [5]u8 = undefined;
    for (0..99999) |i| {
        var writer = std.Io.Writer.fixed(&buf);
        try writer.printInt(i, 10, .lower, .{});
        try t.expectEqual(i, atoi(buf[0..writer.end]).?);
    }

    try t.expectEqual(null, atoi(""));
    try t.expectEqual(null, atoi("392a"));
    try t.expectEqual(null, atoi("b392"));
    try t.expectEqual(null, atoi("3c92"));
}

test "allowedHeaderValueByte" {
    var all = std.mem.zeroes([256]bool);
    for ('a'..('z' + 1)) |b| all[b] = true;
    for ('A'..('Z' + 1)) |b| all[b] = true;
    for ('0'..('9' + 1)) |b| all[b] = true;
    for ([_]u8{ '_', ' ', ',', ':', ';', '.', ',', '\\', '/', '"', '\'', '?', '!', '(', ')', '{', '}', '[', ']', '@', '<', '>', '=', '-', '+', '*', '#', '$', '&', '`', '|', '~', '^', '%', '\t' }) |b| {
        all[b] = true;
    }
    for (0x80..0x100) |b| all[b] = true;

    for (all, 0..) |allowed, b| {
        try t.expectEqual(allowed, allowedHeaderValueByte[@intCast(b)]);
    }
}

test "request: header too big" {
    try expectParseError(error.HeaderTooBig, "GET / HTTP/1.1\r\n\r\n", .{ .buffer_size = 17 });
    try expectParseError(error.HeaderTooBig, "GET / HTTP/1.1\r\nH: v\r\n\r\n", .{ .buffer_size = 23 });
}

test "request: parse method" {
    defer t.reset();
    {
        try expectParseError(error.UnknownMethod, " PUT / HTTP/1.1", .{});
        try expectParseError(error.UnknownMethod, "GET/HTTP/1.1", .{});
        try expectParseError(error.UnknownMethod, "PUT/HTTP/1.1", .{});

        try expectParseError(error.UnknownMethod, "get / HTTP/1.1", .{}); // lowecase
        try expectParseError(error.UnknownMethod, "Other / HTTP/1.1", .{}); // lowercase
    }

    {
        const r = try testParse("GET / HTTP/1.1\r\n\r\n", .{});
        try t.expectEqual(http.Method.GET, r.method);
        try t.expectString("", r.method_string);
    }

    {
        const r = try testParse("PUT / HTTP/1.1\r\n\r\n", .{});
        try t.expectEqual(http.Method.PUT, r.method);
        try t.expectString("", r.method_string);
    }

    {
        const r = try testParse("POST / HTTP/1.1\r\n\r\n", .{});
        try t.expectEqual(http.Method.POST, r.method);
        try t.expectString("", r.method_string);
    }

    {
        const r = try testParse("HEAD / HTTP/1.1\r\n\r\n", .{});
        try t.expectEqual(http.Method.HEAD, r.method);
        try t.expectString("", r.method_string);
    }

    {
        const r = try testParse("PATCH / HTTP/1.1\r\n\r\n", .{});
        try t.expectEqual(http.Method.PATCH, r.method);
        try t.expectString("", r.method_string);
    }

    {
        const r = try testParse("DELETE / HTTP/1.1\r\n\r\n", .{});
        try t.expectEqual(http.Method.DELETE, r.method);
        try t.expectString("", r.method_string);
    }

    {
        const r = try testParse("OPTIONS / HTTP/1.1\r\n\r\n", .{});
        try t.expectEqual(http.Method.OPTIONS, r.method);
        try t.expectString("", r.method_string);
    }

    {
        const r = try testParse("TEA / HTTP/1.1\r\n\r\n", .{});
        try t.expectEqual(http.Method.OTHER, r.method);
        try t.expectString("TEA", r.method_string);
    }
}

test "request: parse request target" {
    defer t.reset();
    {
        try expectParseError(error.InvalidRequestTarget, "GET NOPE", .{});
        try expectParseError(error.InvalidRequestTarget, "GET nope ", .{});
        try expectParseError(error.InvalidRequestTarget, "GET ftp://www.pondzpondz.com/test ", .{});
        try expectParseError(error.InvalidRequestTarget, "GET http:/www.pondzpondz.com/test ", .{});
        try expectParseError(error.InvalidRequestTarget, "GET http:///test ", .{});
        try expectParseError(error.InvalidRequestTarget, "GET http://user@www.pondzpondz.com/test ", .{});
        try expectParseError(error.InvalidRequestTarget, "GET http://:8080/test ", .{});
        try expectParseError(error.InvalidRequestTarget, "GET http://evil.com#good.com ", .{});
        try expectParseError(error.InvalidRequestTarget, "GET http://evil.com#good.com/test ", .{});
        try expectParseError(error.InvalidRequestTarget, "GET http://a\"b<c>/ ", .{});
        try expectParseError(error.InvalidRequestTarget, "GET http://a\\b/ ", .{});
        try expectParseError(error.InvalidRequestTarget, "TEA HTTP/1.1\r\n", .{});
        try expectParseError(error.InvalidRequestTarget, "PUT hello ", .{});
        try expectParseError(error.InvalidRequestTarget, "POST  /hello ", .{});
        try expectParseError(error.InvalidRequestTarget, "POST *hello ", .{});
    }

    {
        const r = try testParse("PUT / HTTP/1.1\r\n\r\n", .{});
        try t.expectString("/", r.url.raw);
    }

    {
        const r = try testParse("PUT /api/v2 HTTP/1.1\r\n\r\n", .{});
        try t.expectString("/api/v2", r.url.raw);
    }

    {
        const r = try testParse("DELETE /API/v2?hack=true&over=9000%20!! HTTP/1.1\r\n\r\n", .{});
        try t.expectString("/API/v2?hack=true&over=9000%20!!", r.url.raw);
    }

    {
        const r = try testParse("PUT * HTTP/1.1\r\n\r\n", .{});
        try t.expectString("*", r.url.raw);
    }

    {
        // absolute-form: the authority replaces the Host header
        const r = try testParse("GET http://www.pondzpondz.com/test?a=1 HTTP/1.1\r\nHost: other.com\r\n\r\n", .{});
        try t.expectString("/test?a=1", r.url.raw);
        try t.expectString("/test", r.url.path);
        try t.expectString("a=1", r.url.query);
        try t.expectString("www.pondzpondz.com", r.header("host").?);
    }

    {
        // an empty path is "/", and a missing Host header is added
        const r = try testParse("GET HTTPS://pondzpondz.com:8443?a=1 HTTP/1.1\r\n\r\n", .{});
        try t.expectString("/?a=1", r.url.raw);
        try t.expectString("/", r.url.path);
        try t.expectString("pondzpondz.com:8443", r.header("host").?);
    }

    {
        // no room left to add the Host
        try expectParseError(error.InvalidHost, "GET http://pondzpondz.com/ HTTP/1.1\r\nA: 1\r\nB: 2\r\n\r\n", .{ .max_header_count = 2 });
        const r = try testParse("GET http://pondzpondz.com/ HTTP/1.1\r\nA: 1\r\nHost: other.com\r\n\r\n", .{ .max_header_count = 2 });
        try t.expectString("pondzpondz.com", r.header("host").?);
    }

    {
        // IP-literal with a port
        const r = try testParse("GET http://[::1]:8080/x HTTP/1.1\r\n\r\n", .{});
        try t.expectString("/x", r.url.raw);
        try t.expectString("[::1]:8080", r.header("host").?);
    }

    {
        const r = try testParse("OPTIONS http://pondzpondz.com HTTP/1.1\r\nHost: pondzpondz.com\r\n\r\n", .{});
        try t.expectString("/", r.url.raw);
        try t.expectString("pondzpondz.com", r.header("host").?);
    }
}

test "request: parse protocol" {
    defer t.reset();
    {
        try expectParseError(error.UnknownProtocol, "GET / http/1.1\r\n", .{});
        try expectParseError(error.UnsupportedProtocol, "GET / HTTP/2.0\r\n", .{});
    }

    {
        const r = try testParse("PUT / HTTP/1.0\r\n\r\n", .{});
        try t.expectEqual(http.Protocol.HTTP10, r.protocol);
    }

    {
        const r = try testParse("PUT / HTTP/1.1\r\n\r\n", .{});
        try t.expectEqual(http.Protocol.HTTP11, r.protocol);
    }
}

test "request: parse headers" {
    defer t.reset();
    {
        try expectParseError(error.InvalidHeaderLine, "GET / HTTP/1.1\r\nHost\r\n", .{});
    }

    {
        const r = try testParse("PUT / HTTP/1.0\r\n\r\n", .{});
        try t.expectEqual(0, r.headers.len);
    }

    {
        var r = try testParse("PUT / HTTP/1.0\r\nHost: pondzpondz.com\r\n\r\n", .{});

        try t.expectEqual(1, r.headers.len);
        try t.expectString("pondzpondz.com", r.headers.get("host").?);
    }

    {
        var r = try testParse("PUT / HTTP/1.0\r\nHost: pondzpondz.com\r\nMisc:  Some-Value\r\nAuthorization:none\r\n\r\n", .{});
        try t.expectEqual(3, r.headers.len);
        try t.expectString("pondzpondz.com", r.header("host").?);
        try t.expectString("Some-Value", r.header("misc").?);
        try t.expectString("none", r.header("authorization").?);
    }

    {
        // RFC 7230 §3.2.4 — leading and trailing OWS (space, tab) is not
        // part of the field value.
        var r = try testParse("PUT / HTTP/1.0\r\nA: trailing-space   \r\nB:\tboth\t \r\nC:no-trim\r\nD:   \r\n\r\n", .{});
        try t.expectString("trailing-space", r.header("a").?);
        try t.expectString("both", r.header("b").?);
        try t.expectString("no-trim", r.header("c").?);
        try t.expectString("", r.header("d").?);
    }

    {
        // RFC 9110 section 5.5: obs-text (%x80-FF) is valid in field values.
        var r = try testParse("GET / HTTP/1.1\r\nCF-IPCity: M\xc3\xbcnchen\r\nX-Obs: \x80\xff\r\n\r\n", .{});
        try t.expectString("M\xc3\xbcnchen", r.header("cf-ipcity").?);
        try t.expectString("\x80\xff", r.header("x-obs").?);
    }

    {
        try expectParseError(error.InvalidHeaderLine, "GET / HTTP/1.1\r\nX-Bad: a\x00b\r\n\r\n", .{});
        try expectParseError(error.InvalidHeaderLine, "GET / HTTP/1.1\r\nX-Bad: a\x1fb\r\n\r\n", .{});
        try expectParseError(error.InvalidHeaderLine, "GET / HTTP/1.1\r\nX-Bad: a\x7fb\r\n\r\n", .{});
    }
}

test "request: canKeepAlive" {
    defer t.reset();
    {
        // implicitly keepalive for 1.1
        var r = try testParse("GET / HTTP/1.1\r\n\r\n", .{});
        try t.expectEqual(true, r.canKeepAlive());
    }

    {
        // explicitly keepalive for 1.1
        var r = try testParse("GET / HTTP/1.1\r\nConnection: keep-alive\r\n\r\n", .{});
        try t.expectEqual(true, r.canKeepAlive());
    }

    {
        // explicitly not keepalive for 1.1
        var r = try testParse("GET / HTTP/1.1\r\nConnection: close\r\n\r\n", .{});
        try t.expectEqual(false, r.canKeepAlive());
    }
}

test "request: query" {
    defer t.reset();
    {
        // none
        var r = try testParse("PUT / HTTP/1.1\r\n\r\n", .{});
        try t.expectEqual(0, (try r.query()).len);
    }

    {
        // none with path
        var r = try testParse("PUT /why/would/this/matter HTTP/1.1\r\n\r\n", .{});
        try t.expectEqual(0, (try r.query()).len);
    }

    {
        // value-less
        var r = try testParse("PUT /?a HTTP/1.1\r\n\r\n", .{});
        const query = try r.query();
        try t.expectEqual(1, query.len);
        try t.expectString("", query.get("a").?);
        try t.expectEqual(null, query.get("b"));
    }

    {
        // single
        var r = try testParse("PUT /?a=1 HTTP/1.1\r\n\r\n", .{});
        const query = try r.query();
        try t.expectEqual(1, query.len);
        try t.expectString("1", query.get("a").?);
        try t.expectEqual(null, query.get("b"));
    }

    {
        // multiple
        var r = try testParse("PUT /path?Teg=Tea&it%20%20IS=over%209000%24&ha%09ck HTTP/1.1\r\n\r\n", .{});
        const query = try r.query();
        try t.expectEqual(3, query.len);
        try t.expectString("Tea", query.get("Teg").?);
        try t.expectString("over 9000$", query.get("it  IS").?);
        try t.expectString("", query.get("ha\tck").?);
    }
}

test "request: body content-length" {
    defer t.reset();
    {
        // too big
        try expectParseError(error.BodyTooBig, "POST / HTTP/1.0\r\nContent-Length: 10\r\n\r\nOver 9000!", .{ .max_body_size = 9 });
    }

    {
        // no body
        var r = try testParse("PUT / HTTP/1.0\r\nHost: pondzpondz.com\r\nContent-Length: 0\r\n\r\n", .{ .max_body_size = 10 });
        try t.expectEqual(null, r.body());
        try t.expectEqual(null, r.body());
    }

    {
        // fits into static buffer
        var r = try testParse("POST / HTTP/1.0\r\nContent-Length: 10\r\n\r\nOver 9000!", .{});
        try t.expectString("Over 9000!", r.body().?);
        try t.expectString("Over 9000!", r.body().?);
    }

    {
        // Requires dynamic buffer
        var r = try testParse("POST / HTTP/1.0\r\nContent-Length: 11\r\n\r\nOver 9001!!", .{ .buffer_size = 40 });
        try t.expectString("Over 9001!!", r.body().?);
        try t.expectString("Over 9001!!", r.body().?);
    }
}

// the query and body both (can) occupy space in our static buffer
test "request: query & body" {
    defer t.reset();

    // query then body
    var r = try testParse("POST /?search=keemun%20tea HTTP/1.0\r\nContent-Length: 10\r\n\r\nOver 9000!", .{});
    try t.expectString("keemun tea", (try r.query()).get("search").?);
    try t.expectString("Over 9000!", r.body().?);

    // results should be cached internally, but let's double check
    try t.expectString("keemun tea", (try r.query()).get("search").?);
}

test "request: invalid content-length" {
    defer t.reset();
    try expectParseError(error.InvalidContentLength, "GET / HTTP/1.0\r\nContent-Length: 1\r\n\r\nabc", .{});
    try expectParseError(error.InvalidContentLength, "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\nContent-Length: 1\r\n\r\n", .{});
    try expectParseError(error.InvalidContentLength, "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n", .{});
}

test "request: invalid host" {
    defer t.reset();
    try expectParseError(error.InvalidHost, "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", .{});
    try expectParseError(error.InvalidHost, "GET / HTTP/1.1\r\nHost: a\r\nHost: a\r\n\r\n", .{});
    try expectParseError(error.InvalidHost, "GET / HTTP/1.1\r\nHost: m\xc3\xbcnchen.de\r\n\r\n", .{});
    try expectParseError(error.InvalidHost, "GET / HTTP/1.1\r\nHost: a b\r\n\r\n", .{});
    try expectParseError(error.InvalidHost, "GET / HTTP/1.1\r\nHost: user@host\r\n\r\n", .{});
    try expectParseError(error.InvalidHost, "GET / HTTP/1.1\r\nHost: :8080\r\n\r\n", .{});

    {
        var r = try testParse("GET / HTTP/1.1\r\nHost: [::1]:8080\r\n\r\n", .{});
        try t.expectString("[::1]:8080", r.header("host").?);
    }
    {
        var r = try testParse("OPTIONS * HTTP/1.1\r\nHost:\r\n\r\n", .{});
        try t.expectString("", r.header("host").?);
    }
}

test "request: body chunked" {
    defer t.reset();
    {
        // simple two-chunk body that fits in initial pooled buffer
        var r = try testParse("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nHello\r\n6\r\n World\r\n0\r\n\r\n", .{});
        try t.expectString("Hello World", r.body().?);
        try t.expectString("Hello World", r.body().?);
    }

    {
        // empty body via single 0-sized chunk
        var r = try testParse("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", .{});
        try t.expectString("", r.body().?);
    }

    {
        // chunk size with extension is accepted (extension ignored)
        var r = try testParse("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5;name=value\r\nHello\r\n0\r\n\r\n", .{});
        try t.expectString("Hello", r.body().?);
    }

    {
        // hex size > 9 (uppercase and lowercase)
        var r = try testParse("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nA\r\n0123456789\r\nb\r\nabcdefghijk\r\n0\r\n\r\n", .{});
        try t.expectString("0123456789abcdefghijk", r.body().?);
    }

    {
        // trailers are accepted and discarded
        var r = try testParse("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nHello\r\n0\r\nX-Trailer: yes\r\nX-Other: 1\r\n\r\n", .{});
        try t.expectString("Hello", r.body().?);
    }

    {
        // case-insensitive transfer-encoding value, surrounding whitespace OK
        var r = try testParse("POST / HTTP/1.1\r\nTransfer-Encoding: ChUnKeD \r\n\r\n3\r\nfoo\r\n0\r\n\r\n", .{});
        try t.expectString("foo", r.body().?);
    }
}

test "request: chunked overflows initial pool buffer" {
    defer t.reset();
    // pool buffer_size is 256 in test setup; send a chunked body that's larger
    // so the grow path runs.
    const big_chunk_size = 1000;
    const aa = t.arena.allocator();
    const buf = aa.alloc(u8, big_chunk_size) catch unreachable;
    for (buf, 0..) |*b, i| b.* = @intCast(('a' + (i % 26)));

    const req = std.fmt.allocPrint(aa, "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ big_chunk_size, buf }) catch unreachable;
    var r = try testParse(req, .{});
    try t.expectString(buf, r.body().?);
}

test "request: chunked too big" {
    defer t.reset();
    // 11-byte body, max_body_size = 10
    try expectParseError(
        error.BodyTooBig,
        "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nHello\r\n6\r\n World\r\n0\r\n\r\n",
        .{ .max_body_size = 10 },
    );
}

test "request: invalid transfer-encoding" {
    defer t.reset();
    // Non-chunked TE
    try expectParseError(error.InvalidTransferEncoding, "POST / HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n", .{});
    // Combined with content-length is rejected
    try expectParseError(error.InvalidTransferEncoding, "POST / HTTP/1.1\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n", .{});
    // Multi-coding with chunked is rejected
    try expectParseError(error.InvalidTransferEncoding, "POST / HTTP/1.1\r\nTransfer-Encoding: gzip, chunked\r\n\r\n", .{});
    // As is a second Transfer-Encoding, whatever the first one is
    try expectParseError(error.InvalidTransferEncoding, "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n", .{});
    try expectParseError(error.InvalidTransferEncoding, "POST / HTTP/1.1\r\nTransfer-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n", .{});
}

// Headers past max_header_count are dropped, but the ones that frame the
// request (and Host) must still be honored and checked for duplicates.
// Otherwise a Content-Length past the cap leaves the body to be parsed as the
// next request: request smuggling behind a proxy that allows more headers.
test "request: framing headers past max_header_count" {
    defer t.reset();
    const config: Config = .{ .max_header_count = 2 };

    {
        const r = try testParse("POST / HTTP/1.1\r\nA: 1\r\nB: 2\r\nContent-Length: 5\r\n\r\nhello", config);
        try t.expectString("hello", r.body().?);
        // still dropped from the headers the application sees
        try t.expectEqual(null, r.header("content-length"));
    }

    {
        const r = try testParse("POST / HTTP/1.1\r\nA: 1\r\nB: 2\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n", config);
        try t.expectString("hello", r.body().?);
    }

    // duplicates where only the first one fits
    try expectParseError(error.InvalidContentLength, "POST / HTTP/1.1\r\nContent-Length: 0\r\nB: 2\r\nContent-Length: 5\r\n\r\nhello", config);
    try expectParseError(error.InvalidTransferEncoding, "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nB: 2\r\nTransfer-Encoding: chunked\r\n\r\n", config);
    try expectParseError(error.InvalidHost, "GET / HTTP/1.1\r\nHost: a\r\nB: 2\r\nHost: b\r\n\r\n", config);

    // Content-Length and Transfer-Encoding together, with either past the cap
    try expectParseError(error.InvalidTransferEncoding, "POST / HTTP/1.1\r\nContent-Length: 5\r\nB: 2\r\nTransfer-Encoding: chunked\r\n\r\n", config);
    try expectParseError(error.InvalidTransferEncoding, "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nB: 2\r\nContent-Length: 5\r\n\r\n", config);

    // an invalid Transfer-Encoding past the cap is still rejected
    try expectParseError(error.InvalidTransferEncoding, "POST / HTTP/1.1\r\nA: 1\r\nB: 2\r\nTransfer-Encoding: gzip\r\n\r\n", config);
}

test "request: invalid chunked framing" {
    defer t.reset();
    // bad hex in chunk size
    try expectParseError(error.InvalidChunkSize, "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nZZ\r\nHello\r\n0\r\n\r\n", .{});
    // empty hex
    try expectParseError(error.InvalidChunkSize, "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n;ext\r\n0\r\n\r\n", .{});
    // missing trailing \r\n after chunk data
    try expectParseError(error.InvalidChunkLine, "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nHelloXX0\r\n\r\n", .{});
}

test "request: chunked across fragmented reads" {
    defer t.reset();
    const aa = t.arena.allocator();

    // Build a chunked body where the body itself exceeds the initial pool
    // buffer (256 bytes), forcing a grow, and feed it through the FakeReader
    // which fragments reads at random byte boundaries.
    const big = 600;
    var body = aa.alloc(u8, big) catch unreachable;
    for (body, 0..) |*b, i| b.* = @intCast('A' + (i % 26));

    const req = std.fmt.allocPrint(
        aa,
        // two chunks split, plus a trailer line
        "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n{x}\r\n{s}\r\n0\r\nX-Note: ok\r\n\r\n",
        .{ 200, body[0..200], big - 200, body[200..] },
    ) catch unreachable;

    var ctx = t.Context.init(.{ .request = .{ .buffer_size = 128 } });
    ctx.fake = true;
    defer ctx.deinit();

    ctx.write(req);
    var fake = ctx.fakeReader();
    const fr = &fake.interface;
    while (true) {
        const done = try ctx.conn.req_state.parse(ctx.conn, fr);
        if (done) break;
    }
    var request = Request.init(ctx.conn.req_arena.allocator(), ctx.conn);
    try t.expectString(body, request.body().?);
}

test "parseHex" {
    try t.expectEqual(@as(?usize, 0), parseHex("0"));
    try t.expectEqual(@as(?usize, 10), parseHex("a"));
    try t.expectEqual(@as(?usize, 10), parseHex("A"));
    try t.expectEqual(@as(?usize, 255), parseHex("ff"));
    try t.expectEqual(@as(?usize, 255), parseHex("Ff"));
    try t.expectEqual(@as(?usize, 0x1A2b), parseHex("1A2b"));
    try t.expectEqual(@as(?usize, null), parseHex(""));
    try t.expectEqual(@as(?usize, null), parseHex("g"));
    try t.expectEqual(@as(?usize, null), parseHex("12g"));
}

test "body: json" {
    defer t.reset();
    const Tea = struct {
        type: []const u8,
    };

    {
        // too big
        try expectParseError(error.BodyTooBig, "POST / HTTP/1.0\r\nContent-Length: 17\r\n\r\n{\"type\":\"keemun\"}", .{ .max_body_size = 16 });
    }

    {
        // no body
        var r = try testParse("PUT / HTTP/1.0\r\nHost: pondzpondz.com\r\nContent-Length: 0\r\n\r\n", .{ .max_body_size = 10 });
        try t.expectEqual(null, try r.json(Tea));
        try t.expectEqual(null, try r.json(Tea));
    }

    {
        // parses json
        var r = try testParse("POST / HTTP/1.0\r\nContent-Length: 17\r\n\r\n{\"type\":\"keemun\"}", .{});
        try t.expectString("keemun", (try r.json(Tea)).?.type);
        try t.expectString("keemun", (try r.json(Tea)).?.type);
    }
}

test "body: jsonValue" {
    defer t.reset();
    {
        // too big
        try expectParseError(error.BodyTooBig, "POST / HTTP/1.0\r\nContent-Length: 17\r\n\r\n{\"type\":\"keemun\"}", .{ .max_body_size = 16 });
    }

    {
        // no body
        var r = try testParse("PUT / HTTP/1.0\r\nHost: pondzpondz.com\r\nContent-Length: 0\r\n\r\n", .{ .max_body_size = 10 });
        try t.expectEqual(null, try r.jsonValue());
        try t.expectEqual(null, try r.jsonValue());
    }

    {
        // parses json
        var r = try testParse("POST / HTTP/1.0\r\nContent-Length: 17\r\n\r\n{\"type\":\"keemun\"}", .{});
        try t.expectString("keemun", (try r.jsonValue()).?.object.get("type").?.string);
        try t.expectString("keemun", (try r.jsonValue()).?.object.get("type").?.string);
    }
}

test "body: jsonObject" {
    defer t.reset();
    {
        // too big
        try expectParseError(error.BodyTooBig, "POST / HTTP/1.0\r\nContent-Length: 17\r\n\r\n{\"type\":\"keemun\"}", .{ .max_body_size = 16 });
    }

    {
        // no body
        var r = try testParse("PUT / HTTP/1.0\r\nHost: pondzpondz.com\r\nContent-Length: 0\r\n\r\n", .{ .max_body_size = 10 });
        try t.expectEqual(null, try r.jsonObject());
        try t.expectEqual(null, try r.jsonObject());
    }

    {
        // not an object
        var r = try testParse("POST / HTTP/1.0\r\nContent-Length: 7\r\n\r\n\"hello\"", .{});
        try t.expectEqual(null, try r.jsonObject());
        try t.expectEqual(null, try r.jsonObject());
    }

    {
        // parses json
        var r = try testParse("POST / HTTP/1.0\r\nContent-Length: 17\r\n\r\n{\"type\":\"keemun\"}", .{});
        try t.expectString("keemun", (try r.jsonObject()).?.get("type").?.string);
        try t.expectString("keemun", (try r.jsonObject()).?.get("type").?.string);
    }
}

test "body: formData" {
    defer t.reset();
    {
        // too big
        try expectParseError(error.BodyTooBig, "POST / HTTP/1.0\r\nContent-Length: 22\r\n\r\nname=test", .{ .max_body_size = 21 });
    }

    {
        // no body
        var r = try testParse("POST / HTTP/1.0\r\n\r\nContent-Length: 0\r\n\r\n", .{ .max_body_size = 10 });
        const formData = try r.formData();
        try t.expectEqual(null, formData.get("name"));
        try t.expectEqual(null, formData.get("name"));
    }

    {
        // parses formData
        var r = try testParse("POST / HTTP/1.0\r\nContent-Length: 9\r\n\r\nname=test", .{ .max_form_count = 2 });
        const formData = try r.formData();
        try t.expectString("test", formData.get("name").?);
        try t.expectString("test", formData.get("name").?);
    }

    {
        // multiple inputs
        var r = try testParse("POST / HTTP/1.0\r\nContent-Length: 25\r\n\r\nname=test1&password=test2", .{ .max_form_count = 2 });

        const formData = try r.formData();
        try t.expectString("test1", formData.get("name").?);
        try t.expectString("test1", formData.get("name").?);

        try t.expectString("test2", formData.get("password").?);
        try t.expectString("test2", formData.get("password").?);
    }

    {
        // test decoding
        var r = try testParse("POST / HTTP/1.0\r\nContent-Length: 44\r\n\r\ntest=%21%40%23%24%25%5E%26*%29%28-%3D%2B%7C+", .{ .max_form_count = 2 });

        const formData = try r.formData();
        try t.expectString("!@#$%^&*)(-=+| ", formData.get("test").?);
        try t.expectString("!@#$%^&*)(-=+| ", formData.get("test").?);
    }
}

test "body: multiFormData valid" {
    defer t.reset();

    {
        // no body
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=BX1" }, &.{}), .{ .max_multiform_count = 5 });
        const formData = try r.multiFormData();
        try t.expectEqual(0, formData.len);
        try t.expectString("multipart/form-data; boundary=BX1", r.header("content-type").?);
    }

    {
        // parses single field
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=-90x" }, &.{ "---90x\r\n", "Content-Disposition: form-data; name=\"description\"\r\n\r\n", "the-desc\r\n", "---90x--\r\n" }), .{ .max_multiform_count = 5 });

        const formData = try r.multiFormData();
        try t.expectString("the-desc", formData.get("description").?.value);
        try t.expectString("the-desc", formData.get("description").?.value);
    }

    {
        // parses single field with filename
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=-90x" }, &.{ "---90x\r\n", "Content-Disposition: form-data; filename=\"file1.zig\"; name=file\r\n\r\n", "some binary data\r\n", "---90x--\r\n" }), .{ .max_multiform_count = 5 });

        const formData = try r.multiFormData();
        const field = formData.get("file").?;
        try t.expectString("some binary data", field.value);
        try t.expectString("file1.zig", field.filename.?);
    }

    {
        // quoted boundary
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=\"-90x\"" }, &.{ "---90x\r\n", "Content-Disposition: form-data; name=\"description\"\r\n\r\n", "the-desc\r\n", "---90x--\r\n" }), .{ .max_multiform_count = 5 });

        const formData = try r.multiFormData();
        const field = formData.get("description").?;
        try t.expectEqual(null, field.filename);
        try t.expectString("the-desc", field.value);
    }

    {
        // multiple fields
        var r = try testParse(buildRequest(&.{ "GET /something HTTP/1.1", "Content-Type: multipart/form-data; boundary=----99900AB" }, &.{ "------99900AB\r\n", "content-type: text/plain; charset=utf-8\r\n", "content-disposition: form-data; name=\"fie\\\" \\?l\\d\"\r\n\r\n", "Value - 1\r\n", "------99900AB\r\n", "Content-Disposition: form-data; filename=another.zip; name=field2\r\n\r\n", "Value - 2\r\n", "------99900AB--\r\n" }), .{ .max_multiform_count = 5 });

        const formData = try r.multiFormData();
        try t.expectEqual(2, formData.len);

        const field1 = formData.get("fie\" ?l\\d").?;
        try t.expectEqual(null, field1.filename);
        try t.expectString("Value - 1", field1.value);

        const field2 = formData.get("field2").?;
        try t.expectString("Value - 2", field2.value);
        try t.expectString("another.zip", field2.filename.?);
    }

    {
        // repeated field names (e.g. <input type=file multiple>)
        var r = try testParse(buildRequest(&.{ "POST /upload HTTP/1.1", "Content-Type: multipart/form-data; boundary=XYZ" }, &.{ "--XYZ\r\n", "Content-Disposition: form-data; name=\"name\"\r\n\r\n", "leto\r\n", "--XYZ\r\n", "Content-Disposition: form-data; name=\"files\"; filename=\"a.txt\"\r\n\r\n", "content a\r\n", "--XYZ\r\n", "Content-Disposition: form-data; name=\"files\"; filename=\"b.txt\"\r\n\r\n", "content b\r\n", "--XYZ\r\n", "Content-Disposition: form-data; name=\"files\"; filename=\"c.txt\"\r\n\r\n", "content c\r\n", "--XYZ--\r\n" }), .{ .max_multiform_count = 5 });

        const formData = try r.multiFormData();
        try t.expectEqual(4, formData.len);

        // get returns the first
        try t.expectString("a.txt", formData.get("files").?.filename.?);

        var it = formData.getAll("files");
        {
            const f = it.next().?;
            try t.expectString("a.txt", f.filename.?);
            try t.expectString("content a", f.value);
        }
        {
            const f = it.next().?;
            try t.expectString("b.txt", f.filename.?);
            try t.expectString("content b", f.value);
        }
        {
            const f = it.next().?;
            try t.expectString("c.txt", f.filename.?);
            try t.expectString("content c", f.value);
        }
        try t.expectEqual(null, it.next());

        var name_it = formData.getAll("name");
        try t.expectString("leto", name_it.next().?.value);
        try t.expectEqual(null, name_it.next());
    }

    {
        // semicolon before '=' after a valid attribute does not panic on unquoted value slice
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=-90x" }, &.{ "---90x\r\n", "Content-Disposition: form-data; name=ok; broken; x=1\r\n\r\n", "the-desc\r\n", "---90x--\r\n" }), .{ .max_multiform_count = 5 });
        const formData = try r.multiFormData();
        try t.expectString("the-desc", formData.get("ok").?.value);
    }

    {
        // enforce limit
        var r = try testParse(buildRequest(&.{ "GET /something HTTP/1.1", "Content-Type: multipart/form-data; boundary=----99900AB" }, &.{ "------99900AB\r\n", "Content-Type: text/plain; charset=utf-8\r\n", "Content-Disposition: form-data; name=\"fie\\\" \\?l\\d\"\r\n\r\n", "Value - 1\r\n", "------99900AB\r\n", "Content-Disposition: form-data; filename=another; name=field2\r\n\r\n", "Value - 2\r\n", "------99900AB--\r\n" }), .{ .max_multiform_count = 1 });

        defer t.reset();
        const formData = try r.multiFormData();
        try t.expectEqual(1, formData.len);
        try t.expectString("Value - 1", formData.get("fie\" ?l\\d").?.value);
    }
}

test "body: multiFormData invalid" {
    defer t.reset();
    {
        // large boundary
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=12345678901234567890123456789012345678901234567890123456789012345678901" }, &.{"garbage"}), .{});
        try t.expectError(error.InvalidMultiPartFormDataHeader, r.multiFormData());
    }

    {
        // no closing quote
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=\"123" }, &.{"garbage"}), .{});
        try t.expectError(error.InvalidMultiPartFormDataHeader, r.multiFormData());
    }

    {
        // no content-dispotion field header
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=-90x" }, &.{ "---90x\r\n", "the-desc\r\n", "---90x--\r\n" }), .{ .max_multiform_count = 5 });
        try t.expectError(error.InvalidMultiPartEncoding, r.multiFormData());
    }

    {
        // no content dispotion naem
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=-90x" }, &.{ "---90x\r\n", "Content-Disposition: form-data; x=a", "the-desc\r\n", "---90x--\r\n" }), .{ .max_multiform_count = 5 });
        try t.expectError(error.InvalidMultiPartEncoding, r.multiFormData());
    }

    {
        // missing name end quote
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=-90x" }, &.{ "---90x\r\n", "Content-Disposition: form-data; name=\"hello\r\n\r\n", "the-desc\r\n", "---90x--\r\n" }), .{ .max_multiform_count = 5 });
        try t.expectError(error.InvalidMultiPartEncoding, r.multiFormData());
    }

    {
        // missing missing newline
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=-90x" }, &.{ "---90x\r\n", "Content-Disposition: form-data; name=hello\r\n", "the-desc\r\n", "---90x--\r\n" }), .{ .max_multiform_count = 5 });
        try t.expectError(error.InvalidMultiPartEncoding, r.multiFormData());
    }

    {
        // missing missing newline x2
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=-90x" }, &.{ "---90x\r\n", "Content-Disposition: form-data; name=hello", "the-desc\r\n", "---90x--\r\n" }), .{ .max_multiform_count = 5 });
        try t.expectError(error.InvalidMultiPartEncoding, r.multiFormData());
    }

    {
        // trailing backslash at end of quoted attribute value (regression for OOB read)
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=-90x" }, &.{ "---90x\r\n", "Content-Disposition: form-data; name=\"a\\\r\n\r\n", "the-desc\r\n", "---90x--\r\n" }), .{ .max_multiform_count = 5 });
        try t.expectError(error.InvalidMultiPartEncoding, r.multiFormData());
    }

    {
        // lone trailing backslash in quoted attribute value
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=-90x" }, &.{ "---90x\r\n", "Content-Disposition: form-data; name=\"\\\r\n\r\n", "the-desc\r\n", "---90x--\r\n" }), .{ .max_multiform_count = 5 });
        try t.expectError(error.InvalidMultiPartEncoding, r.multiFormData());
    }

    {
        // unclosed double backslash at end of quoted attribute value
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=-90x" }, &.{ "---90x\r\n", "Content-Disposition: form-data; name=\"a\\\\\r\n\r\n", "the-desc\r\n", "---90x--\r\n" }), .{ .max_multiform_count = 5 });
        try t.expectError(error.InvalidMultiPartEncoding, r.multiFormData());
    }

    {
        // trailing backslash in quoted filename attribute
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=-90x" }, &.{ "---90x\r\n", "Content-Disposition: form-data; name=\"ok\"; filename=\"f\\\r\n\r\n", "the-desc\r\n", "---90x--\r\n" }), .{ .max_multiform_count = 5 });
        try t.expectError(error.InvalidMultiPartEncoding, r.multiFormData());
    }

    {
        // semicolon before '=' in unquoted attribute (regression for value_start > value_end slice panic)
        var r = try testParse(buildRequest(&.{ "POST / HTTP/1.0", "Content-Type: multipart/form-data; boundary=-90x" }, &.{ "---90x\r\n", "Content-Disposition: form-data; a;name=1\r\n\r\n", "the-desc\r\n", "---90x--\r\n" }), .{ .max_multiform_count = 5 });
        try t.expectError(error.InvalidMultiPartEncoding, r.multiFormData());
    }
}

test "request: fuzz" {
    // We have a bunch of data to allocate for testing, like header names and
    // values. Easier to use this arena and reset it after each test run.
    const aa = t.arena.allocator();
    defer t.reset();

    var r = t.getRandom();
    const random = r.random();
    for (0..1000) |_| {
        // important to test with different buffer sizes, since there's a lot of
        // special handling for different cases (e.g the buffer is full and has
        // some of the body in it, so we need to copy that to a dynamically allocated
        // buffer)
        const buffer_size = random.uintAtMost(u16, 1024) + 1024;

        var ctx = t.Context.init(.{
            .request = .{ .buffer_size = buffer_size },
        });

        // enable fake mode, we don't go through a real socket, instead we go
        // through a fake one, that can simulate having data spread across multiple
        // calls to read()
        ctx.fake = true;
        defer ctx.deinit();

        // how many requests should we make on this 1 individual socket (simulating
        // keepalive AND the request pool)
        const number_of_requests = random.uintAtMost(u8, 10) + 1;

        for (0..number_of_requests) |_| {
            defer ctx.conn.requestDone(4096, true) catch unreachable;
            const method = randomMethod(random);
            const url = t.randomString(random, aa, 20);

            ctx.write(method);
            ctx.write(" /");
            ctx.write(url);

            const number_of_qs = random.uintAtMost(u8, 4);
            if (number_of_qs != 0) {
                ctx.write("?");
            }

            var query = std.StringHashMap([]const u8).init(aa);
            for (0..number_of_qs) |_| {
                const key = t.randomString(random, aa, 20);
                const value = t.randomString(random, aa, 20);
                if (!query.contains(key)) {
                    // TODO: figure out how we want to handle duplicate query values
                    // (the spec doesn't specify what to do)
                    query.put(key, value) catch unreachable;
                    ctx.write(key);
                    ctx.write("=");
                    ctx.write(value);
                    ctx.write("&");
                }
            }

            ctx.write(" HTTP/1.1\r\n");

            var headers = std.StringHashMap([]const u8).init(aa);
            for (0..random.uintAtMost(u8, 4)) |_| {
                const name = t.randomString(random, aa, 20);
                const value = t.randomString(random, aa, 20);
                if (!headers.contains(name)) {
                    // TODO: figure out how we want to handle duplicate query values
                    // Note, the spec says we should merge these!
                    headers.put(name, value) catch unreachable;
                    ctx.write(name);
                    ctx.write(": ");
                    ctx.write(value);
                    ctx.write("\r\n");
                }
            }

            var body: ?[]u8 = null;
            if (random.uintAtMost(u8, 4) == 0) {
                ctx.write("\r\n"); // no body
            } else {
                body = t.randomString(random, aa, 8000);
                const cl = std.fmt.allocPrint(aa, "{d}", .{body.?.len}) catch unreachable;
                headers.put("content-length", cl) catch unreachable;
                ctx.write("content-length: ");
                ctx.write(cl);
                ctx.write("\r\n\r\n");
                ctx.write(body.?);
            }

            var conn = ctx.conn;
            var fake_reader = ctx.fakeReader();
            const fr = &fake_reader.interface;
            while (true) {
                const done = try conn.req_state.parse(conn, fr);
                if (done) break;
            }

            var request = Request.init(conn.req_arena.allocator(), conn);

            // assert the headers
            var it = headers.iterator();
            while (it.next()) |entry| {
                try t.expectString(entry.value_ptr.*, request.header(entry.key_ptr.*).?);
            }

            // assert the querystring
            var actualQuery = request.query() catch unreachable;
            it = query.iterator();
            while (it.next()) |entry| {
                try t.expectString(entry.value_ptr.*, actualQuery.get(entry.key_ptr.*).?);
            }

            const actual_body = request.body();
            if (body) |b| {
                try t.expectString(b, actual_body.?);
            } else {
                try t.expectEqual(null, actual_body);
            }
        }
    }
}

test "request: cookie" {
    defer t.reset();
    {
        const r = try testParse("PUT / HTTP/1.0\r\n\r\n", .{});
        const cookies = r.cookies();
        try t.expectEqual(null, cookies.get(""));
        try t.expectEqual(null, cookies.get("auth"));
    }

    {
        const r = try testParse("PUT / HTTP/1.0\r\nCookie: \r\n\r\n", .{});
        const cookies = r.cookies();
        try t.expectEqual(null, cookies.get(""));
        try t.expectEqual(null, cookies.get("auth"));
    }

    {
        const r = try testParse("PUT / HTTP/1.0\r\nCookie: auth=hello\r\n\r\n", .{});
        const cookies = r.cookies();
        try t.expectEqual(null, cookies.get(""));
        try t.expectString("hello", cookies.get("auth").?);
        try t.expectEqual(null, cookies.get("world"));
    }

    {
        const r = try testParse("PUT / HTTP/1.0\r\nCookie: Name=leto; power=9000\r\n\r\n", .{});
        const cookies = r.cookies();
        try t.expectEqual(null, cookies.get(""));
        try t.expectEqual(null, cookies.get("name"));
        try t.expectString("leto", cookies.get("Name").?);
        try t.expectString("9000", cookies.get("power").?);
    }

    {
        const r = try testParse("PUT / HTTP/1.0\r\nCookie: Name=Ghanima;id=Name\r\n\r\n", .{});
        const cookies = r.cookies();
        try t.expectEqual(null, cookies.get(""));
        try t.expectEqual(null, cookies.get("name"));
        try t.expectString("Ghanima", cookies.get("Name").?);
        try t.expectString("Name", cookies.get("id").?);
    }
}

fn testParse(input: []const u8, config: Config) !Request {
    var ctx = t.Context.allocInit(t.arena.allocator(), .{ .request = config });
    ctx.write(input);
    var reader = ctx.stream.reader(t.io, &.{});
    const r = &reader.interface;
    while (true) {
        const done = try ctx.conn.req_state.parse(ctx.conn, r);
        if (done) break;
    }
    return Request.init(ctx.conn.req_arena.allocator(), ctx.conn);
}

fn expectParseError(expected: anyerror, input: []const u8, config: Config) !void {
    var ctx = t.Context.init(.{ .request = config });
    defer ctx.deinit();

    var reader = ctx.stream.reader(t.io, &.{});
    const r = &reader.interface;
    ctx.write(input);
    try t.expectError(expected, ctx.conn.req_state.parse(ctx.conn, r));
}

fn randomMethod(random: std.Random) []const u8 {
    return switch (random.uintAtMost(usize, 6)) {
        0 => "GET",
        1 => "PUT",
        2 => "POST",
        3 => "PATCH",
        4 => "DELETE",
        5 => "OPTIONS",
        6 => "HEAD",
        else => unreachable,
    };
}

fn buildRequest(header: []const []const u8, body: []const []const u8) []const u8 {
    var header_len: usize = 0;
    for (header) |h| {
        header_len += h.len;
    }

    var body_len: usize = 0;
    for (body) |b| {
        body_len += b.len;
    }

    var aw: std.Io.Writer.Allocating = .init(t.arena.allocator());
    // 100 for the Content-Length that we'll add and all the \r\n
    aw.ensureTotalCapacity(header_len + body_len + 100) catch unreachable;

    for (header) |h| {
        aw.writer.writeAll(h) catch unreachable;
        aw.writer.writeAll("\r\n") catch unreachable;
    }
    aw.writer.writeAll("Content-Length: ") catch unreachable;
    aw.writer.print("{d}", .{body_len}) catch unreachable;
    aw.writer.writeAll("\r\n\r\n") catch unreachable;

    for (body) |b| {
        aw.writer.writeAll(b) catch unreachable;
    }

    return aw.written();
}
