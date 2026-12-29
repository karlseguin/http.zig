const std = @import("std");
const builtin = @import("builtin");

pub const testing = @import("testing.zig");
pub const websocket = @import("websocket");

const posix = @import("posix.zig");
pub const routing = @import("router.zig");
pub const request = @import("request.zig");
pub const response = @import("response.zig");
pub const key_value = @import("key_value.zig");
pub const middleware = @import("middleware/middleware.zig");

pub const Router = routing.Router;
pub const Request = request.Request;
pub const Response = response.Response;
pub const Url = @import("url.zig").Url;
pub const Config = @import("config.zig").Config;

const Thread = std.Thread;
const Io = std.Io;
const net = std.net;
const Allocator = std.mem.Allocator;
const FixedBufferAllocator = std.heap.FixedBufferAllocator;

const log = std.log.scoped(.httpz);

const worker = @import("worker.zig");
const HTTPConn = worker.HTTPConn;

const build = @import("build");
const force_blocking: bool = if (@hasDecl(build, "httpz_blocking")) build.httpz_blocking else false;

const MAX_REQUEST_COUNT = std.math.maxInt(usize);

pub fn writeMetrics(writer: *std.Io.Writer) !void {
    return @import("metrics.zig").write(writer);
}

pub const Protocol = enum {
    HTTP10,
    HTTP11,
};

pub const Method = enum {
    GET,
    HEAD,
    POST,
    PUT,
    PATCH,
    DELETE,
    OPTIONS,
    CONNECT,
    OTHER,
};

pub const ContentType = enum {
    BINARY,
    CSS,
    CSV,
    EOT,
    EVENTS,
    GIF,
    GZ,
    HTML,
    ICO,
    JPG,
    JS,
    JSON,
    OTF,
    PDF,
    PNG,
    SVG,
    TAR,
    TEXT,
    TTF,
    WASM,
    WEBP,
    WOFF,
    WOFF2,
    XML,
    UNKNOWN,

    const asUint = @import("url.zig").asUint;

    pub fn forExtension(ext: []const u8) ContentType {
        if (ext.len == 0) return .UNKNOWN;
        const temp = if (ext[0] == '.') ext[1..] else ext;
        if (temp.len > 5) return .UNKNOWN;

        var normalized: [5]u8 = undefined;
        for (temp, 0..) |c, i| {
            normalized[i] = std.ascii.toLower(c);
        }

        switch (temp.len) {
            2 => {
                switch (@as(u16, @bitCast(normalized[0..2].*))) {
                    asUint("js") => return .JS,
                    asUint("gz") => return .GZ,
                    else => return .UNKNOWN,
                }
            },
            3 => {
                switch (@as(u24, @bitCast(normalized[0..3].*))) {
                    asUint("css") => return .CSS,
                    asUint("csv") => return .CSV,
                    asUint("eot") => return .EOT,
                    asUint("gif") => return .GIF,
                    asUint("htm") => return .HTML,
                    asUint("ico") => return .ICO,
                    asUint("jpg") => return .JPG,
                    asUint("otf") => return .OTF,
                    asUint("pdf") => return .PDF,
                    asUint("png") => return .PNG,
                    asUint("svg") => return .SVG,
                    asUint("tar") => return .TAR,
                    asUint("ttf") => return .TTF,
                    asUint("xml") => return .XML,
                    else => return .UNKNOWN,
                }
            },
            4 => {
                switch (@as(u32, @bitCast(normalized[0..4].*))) {
                    asUint("jpeg") => return .JPG,
                    asUint("json") => return .JSON,
                    asUint("html") => return .HTML,
                    asUint("text") => return .TEXT,
                    asUint("wasm") => return .WASM,
                    asUint("woff") => return .WOFF,
                    asUint("webp") => return .WEBP,
                    else => return .UNKNOWN,
                }
            },
            5 => {
                switch (@as(u40, @bitCast(normalized[0..5].*))) {
                    asUint("woff2") => return .WOFF2,
                    else => return .UNKNOWN,
                }
            },
            else => return .UNKNOWN,
        }
        return .UNKNOWN;
    }

    pub fn forFile(file_name: []const u8) ContentType {
        return forExtension(std.fs.path.extension(file_name));
    }
};

// When we initialize our Server(handler: type) with a non-void handler,
// the ActionContext will either be defined by the handler or it'll be the
// handler itself. So, for this type, "ActionContext" can be either
// the Handler or ActionContext from the Server.
pub fn Action(comptime ActionContext: type) type {
    if (ActionContext == void) {
        return *const fn (*Request, *Response) anyerror!void;
    }
    return *const fn (ActionContext, *Request, *Response) anyerror!void;
}

pub fn Dispatcher(comptime Handler: type, comptime ActionArg: type) type {
    if (Handler == void) {
        return *const fn (Action(void), *Request, *Response) anyerror!void;
    }
    return *const fn (Handler, ActionArg, *Request, *Response) anyerror!void;
}

pub fn DispatchableAction(comptime Handler: type, comptime ActionArg: type) type {
    return struct {
        data: ?*const anyopaque,
        handler: Handler,
        action: ActionArg,
        dispatcher: Dispatcher(Handler, ActionArg),
        middlewares: []const Middleware(Handler) = &.{},
    };
}

pub fn Middleware(comptime H: type) type {
    return struct {
        ptr: *anyopaque,
        deinitFn: *const fn (ptr: *anyopaque) void,
        executeFn: *const fn (ptr: *anyopaque, req: *Request, res: *Response, executor: *Server(H).Executor) anyerror!void,

        const Self = @This();

        pub fn init(ptr: anytype) Self {
            const T = @TypeOf(ptr);
            const ptr_info = @typeInfo(T);

            const gen = struct {
                pub fn deinit(pointer: *anyopaque) void {
                    const self: T = @ptrCast(@alignCast(pointer));
                    if (std.meta.hasMethod(T, "deinit")) {
                        return ptr_info.pointer.child.deinit(self);
                    }
                }

                pub fn execute(pointer: *anyopaque, req: *Request, res: *Response, executor: *Server(H).Executor) anyerror!void {
                    const self: T = @ptrCast(@alignCast(pointer));
                    return ptr_info.pointer.child.execute(self, req, res, executor);
                }
            };

            return .{
                .ptr = ptr,
                .deinitFn = gen.deinit,
                .executeFn = gen.execute,
            };
        }

        pub fn deinit(self: Self) void {
            self.deinitFn(self.ptr);
        }

        pub fn execute(self: Self, req: *Request, res: *Response, executor: *Server(H).Executor) !void {
            return self.executeFn(self.ptr, req, res, executor);
        }
    };
}

// When no WebsocketHandler is specified, we give it a dummy handler just to get
// the code to compile.
pub const DummyWebsocketHandler = struct {
    pub fn clientMessage(_: DummyWebsocketHandler, _: []const u8) !void {}
};

pub const MiddlewareConfig = struct {
    arena: Allocator,
    allocator: Allocator,
};

pub fn Server(comptime H: type) type {
    const Handler = switch (@typeInfo(H)) {
        .@"struct" => H,
        .pointer => |ptr| ptr.child,
        .void => void,
        else => @compileError("Server handler must be a struct, got: " ++ @tagName(@typeInfo(H))),
    };

    const ActionArg = if (comptime std.meta.hasFn(Handler, "dispatch")) @typeInfo(@TypeOf(Handler.dispatch)).@"fn".param_types[1].? else Action(H);

    const has_websocket = Handler != void and @hasDecl(Handler, "WebsocketHandler");
    const WebsocketHandler = if (has_websocket) Handler.WebsocketHandler else DummyWebsocketHandler;

    const RouterConfig = struct {
        middlewares: []const Middleware(H) = &.{},
    };

    const MiddlewareItem = struct {
        middleware: Middleware(H),
        node: std.SinglyLinkedList.Node = .{},
    };

    return struct {
        io: Io,
        handler: H,
        config: Config,
        arena: Allocator,
        allocator: Allocator,
        _router: Router(H, ActionArg),
        _mut: Io.Mutex,
        _workers: []Worker,
        _cond: Io.Condition,
        _listener: ?posix.fd_t,
        _max_request_per_connection: usize,
        _middlewares: []const Middleware(H),
        _websocket_state: websocket.server.WorkerState,
        _middleware_registry: std.SinglyLinkedList,

        const Self = @This();
        const Worker = if (blockingMode()) worker.Blocking(*Self, WebsocketHandler) else worker.NonBlocking(*Self, WebsocketHandler);

        pub fn init(io: Io, allocator: Allocator, config: Config, handler: H) !Self {
            // Be mindful about where we pass this arena. Most things are able to
            // do dynamic allocation, and need to be able to free when they're
            // done with their memory. Only use this for stuff that's created on
            // startup and won't dynamically need to grow/shrink.
            const arena = try allocator.create(std.heap.ArenaAllocator);
            errdefer allocator.destroy(arena);
            arena.* = std.heap.ArenaAllocator.init(allocator);
            errdefer arena.deinit();

            const default_dispatcher = if (comptime Handler == void) defaultDispatcher else defaultDispatcherWithHandler;

            // do not pass arena.allocator to WorkerState, it needs to be able to
            // allocate and free at will.

            const ws_config = config.websocket;
            var websocket_state = try websocket.server.WorkerState.init(io, allocator, .{
                .max_message_size = ws_config.max_message_size,
                .buffers = .{
                    .small_size = if (has_websocket) ws_config.small_buffer_size else 0,
                    .small_pool = if (has_websocket) ws_config.small_buffer_pool else 0,
                    .large_size = if (has_websocket) ws_config.large_buffer_size else 0,
                    .large_pool = if (has_websocket) ws_config.large_buffer_pool else 0,
                },
                // disable handshake memory allocation since httpz is handling
                // the handshake request directly
                .handshake = .{
                    .count = 0,
                    .max_size = 0,
                    .max_headers = 0,
                },
                .compression = if (ws_config.compression) .{
                    .write_threshold = ws_config.compression_write_treshold,
                    .retain_write_buffer = ws_config.compression_retain_writer,
                } else null,
            });
            errdefer websocket_state.deinit();

            const workers = try arena.allocator().alloc(Worker, config.workerCount());

            return .{
                .io = io,
                .config = config,
                .handler = handler,
                .allocator = allocator,
                .arena = arena.allocator(),
                ._mut = .init,
                ._cond = .init,
                ._workers = workers,
                ._listener = null,
                ._middlewares = &.{},
                ._middleware_registry = .{},
                ._websocket_state = websocket_state,
                ._router = try Router(H, ActionArg).init(arena.allocator(), default_dispatcher, handler),
                ._max_request_per_connection = config.timeout.request_count orelse MAX_REQUEST_COUNT,
            };
        }

        pub fn deinit(self: *Self) void {
            self._websocket_state.deinit();

            var node = self._middleware_registry.first;
            while (node) |n| {
                const item: *MiddlewareItem = @fieldParentPtr("node", n);
                item.middleware.deinit();
                node = n.next;
            }

            const arena: *std.heap.ArenaAllocator = @ptrCast(@alignCast(self.arena.ptr));
            arena.deinit();
            self.allocator.destroy(arena);
        }

        pub fn listen(self: *Self) !void {
            // incase "stop" is waiting
            const io = self.io;

            defer self._cond.signal(io);
            self._mut.lockUncancelable(io);
            errdefer self._mut.unlock(io);

            const config = self.config;
            const address = try config.address.toPosix(io);
            const is_unix_socket = address.any.family == posix.AF.UNIX;

            const listener = blk: {
                var sock_flags: u32 = posix.SOCK.STREAM | posix.CLOEXEC;
                if (blockingMode() == false) sock_flags |= posix.NONBLOCK;

                const proto = if (is_unix_socket) @as(u32, 0) else posix.IPPROTO.TCP;
                break :blk try posix.socket(address.any.family, sock_flags, proto);
            };

            errdefer {
                posix.close(listener);
                self._listener = null;
            }

            if (is_unix_socket == false) {
                try posix.setsockopt(listener, posix.IPPROTO.TCP, posix.TCP.NODELAY, &std.mem.toBytes(@as(c_int, 1)));
            }

            try posix.setsockopt(listener, posix.SOL.SOCKET, posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));

            if (is_unix_socket == false and self._workers.len > 1) {
                if (@hasDecl(posix.SO, "REUSEPORT_LB")) {
                    try posix.setsockopt(listener, posix.SOL.SOCKET, posix.SO.REUSEPORT_LB, &std.mem.toBytes(@as(c_int, 1)));
                } else if (@hasDecl(posix.SO, "REUSEPORT")) {
                    try posix.setsockopt(listener, posix.SOL.SOCKET, posix.SO.REUSEPORT, &std.mem.toBytes(@as(c_int, 1)));
                }
            }

            {
                const socklen = address.getOsSockLen();
                try posix.bind(listener, &address.any, socklen);
                try posix.listen(listener, 1024); // kernel backlog
            }

            self._listener = listener;

            var workers = self._workers;
            const allocator = self.allocator;

            if (comptime blockingMode()) {
                workers[0] = try worker.Blocking(*Self, WebsocketHandler).init(io, allocator, self, &config);
                defer workers[0].deinit();

                const thrd = try Thread.spawn(.{}, worker.Blocking(*Self, WebsocketHandler).listen, .{ &workers[0], listener });

                // incase listenInNewThread was used and is waiting for us to start
                self._cond.signal(io);
                self._mut.unlock(io);

                // This will unblock when server.stop() is called and the listening
                // socket is closed.
                thrd.join();
            } else {
                var started: usize = 0;
                defer for (0..started) |i| {
                    workers[i].deinit();
                };

                errdefer for (0..started) |i| {
                    workers[i].stop();
                };

                var ready_sem = Io.Semaphore{};
                const threads = try self.arena.alloc(Thread, workers.len);
                for (0..workers.len) |i| {
                    workers[i] = try Worker.init(io, allocator, self, &config);
                    errdefer {
                        workers[i].stop();
                        workers[i].deinit();
                    }
                    threads[i] = try Thread.spawn(.{}, Worker.run, .{ &workers[i], listener, &ready_sem });
                    started += 1;
                }

                for (0..workers.len) |_| {
                    ready_sem.waitUncancelable(io);
                }

                // incase listenInNewThread was used and is waiting for us to start
                self._cond.signal(io);
                self._mut.unlock(io);

                for (threads) |thrd| {
                    thrd.join();
                }

                // Closed here rather than in stop(): until its thread exits, a
                // worker can still re-arm the listener in its event loop.
                posix.close(listener);
            }
        }

        pub fn listenInNewThread(self: *Self) !std.Thread {
            const io = self.io;
            self._mut.lockUncancelable(io);
            defer self._mut.unlock(io);
            const thrd = try std.Thread.spawn(.{}, listen, .{self});

            // we don't return until listen() signals us that the server is up
            self._cond.waitUncancelable(io, &self._mut);

            return thrd;
        }

        pub fn stop(self: *Self) void {
            const io = self.io;
            self._mut.lockUncancelable(io);
            defer self._mut.unlock(io);

            for (self._workers) |*w| {
                if (self._listener == null) {
                    log.err("Cannot stop server, .listen() was never called", .{});
                    break;
                }

                w.stop();
            }

            if (comptime blockingMode()) {
                if (self._listener) |l| {
                    // necessary to unblock accept on linux
                    // (which might not be that necessary since, on Linux,
                    // NonBlocking should be used)
                    posix.shutdown(l, .recv) catch {};
                    posix.close(l);
                }
            }
            // In nonblocking mode, listen() closes the listener once its
            // workers have exited.
        }

        pub fn router(self: *Self, config: RouterConfig) !*Router(H, ActionArg) {
            // we store this in self for us when no route is found (these will
            // still be executed).

            const owned = try self.arena.dupe(Middleware(H), config.middlewares);
            self._middlewares = owned;

            // we store this in router to append to add/append to created routes
            self._router.middlewares = owned;

            return &self._router;
        }

        fn defaultDispatcher(action: ActionArg, req: *Request, res: *Response) !void {
            return action(req, res);
        }

        fn defaultDispatcherWithHandler(handler: H, action: ActionArg, req: *Request, res: *Response) !void {
            if (comptime std.meta.hasFn(Handler, "dispatch")) {
                return handler.dispatch(action, req, res);
            }
            return action(handler, req, res);
        }

        // This is always called from within a threadpool thread. For nonblocking,
        // notifyingHandler (above) was the threadpool's main entry and it called this.
        // For blocking, the threadpool was directed to the worker's handleConnection
        // which eventually called this.
        // thread_buf is a thread-specific configurable-sized buffer that we're
        // free to use as we want. This is, by far, the most efficient memory
        // we can use because it's allocated on server start and re-used on
        // each request (which is safe, because, in blocking or nonblocking, once
        // a request reaches this point, processing is blocking from the point
        // of view of the server).
        // We'll use thread_buf as part of a FallBackAllocator with the conn
        // arena for our request ONLY. We cannot use thread_buf for the response
        // because the response data must outlive the execution of this function
        // (and thus, in nonblocking, outlives this threadpool's execution unit).
        pub fn handleRequest(self: *Self, conn: *HTTPConn, thread_buf: []u8) void {
            const aa = conn.req_arena.allocator();

            var fba = FixedBufferAllocator.init(thread_buf);
            var fb = FallbackAllocator{
                .fba = &fba,
                .fallback = aa,
                .fixed = fba.allocator(),
            };

            const allocator = fb.allocator();
            var req = Request.init(allocator, conn);
            var res = Response.init(allocator, conn);
            res.head = req.method == .HEAD;

            defer std.debug.assert(res.written == true);

            if (comptime std.meta.hasFn(Handler, "handle")) {
                if (comptime @typeInfo(@TypeOf(Handler.handle)).@"fn".return_type != void) {
                    @compileError(@typeName(Handler) ++ ".handle must return 'void'");
                }
                self.handler.handle(&req, &res);
            } else {
                const dispatchable_action = self._router.route(req.method, req.method_string, req.url.path, req.params);

                var executor = Executor{
                    .index = 0,
                    .req = &req,
                    .res = &res,
                    .handler = self.handler,
                    .middlewares = undefined,
                    .dispatchable_action = dispatchable_action,
                };

                if (dispatchable_action) |da| {
                    req.route_data = da.data;
                    executor.middlewares = da.middlewares;
                } else {
                    req.route_data = null;
                    executor.middlewares = self._middlewares;
                }

                executor.next() catch |err| {
                    if (comptime std.meta.hasFn(Handler, "uncaughtError")) {
                        self.handler.uncaughtError(&req, &res, err);
                    } else {
                        res.status = 500;
                        res.body = "Internal Server Error";
                        std.log.warn("httpz: unhandled exception for request: {s}\nErr: {}", .{ req.url.raw, err });
                    }
                };
            }

            if (conn.handover == .unknown) {
                // close is the default
                conn.handover = if (req.canKeepAlive() and conn.request_count < self._max_request_per_connection) .keepalive else .close;
            }

            res.write() catch {
                conn.handover = .close;
            };

            if (req.unread_body > 0 and conn.handover == .keepalive) {
                drain(&req) catch {
                    conn.handover = .close;
                };
            }
        }

        pub fn middleware(self: *Self, comptime M: type, config: M.Config) !Middleware(H) {
            const arena = self.arena;

            const node = try arena.create(MiddlewareItem);
            errdefer arena.destroy(node);

            const m = try arena.create(M);
            errdefer arena.destroy(m);
            switch (comptime @typeInfo(@TypeOf(M.init)).@"fn".param_types.len) {
                1 => m.* = try M.init(config),
                2 => m.* = try M.init(config, MiddlewareConfig{
                    .arena = arena,
                    .allocator = self.allocator,
                }),
                else => @compileError(@typeName(M) ++ ".init should accept 1 or 2 parameters"),
            }

            const iface = Middleware(H).init(m);
            node.*.middleware = iface;
            self._middleware_registry.prepend(&node.node);

            return iface;
        }

        pub const Executor = struct {
            index: usize,
            req: *Request,
            res: *Response,
            handler: H,
            // pull this out of da since we'll access it a lot (not really, but w/e)
            middlewares: []const Middleware(H),
            dispatchable_action: ?*const DispatchableAction(H, ActionArg),

            pub fn next(self: *Executor) !void {
                const index = self.index;
                const middlewares = self.middlewares;

                if (index < middlewares.len) {
                    self.index = index + 1;
                    return middlewares[index].execute(self.req, self.res, self);
                }

                // done executing our middlewares, now we either execute the
                // dispatcher or not found.
                if (self.dispatchable_action) |da| {
                    if (comptime H == void) {
                        return da.dispatcher(da.action, self.req, self.res);
                    }
                    return da.dispatcher(da.handler, da.action, self.req, self.res);
                }

                if (comptime std.meta.hasFn(Handler, "notFound")) {
                    return self.handler.notFound(self.req, self.res);
                }
                self.res.status = 404;
                self.res.body = "Not Found";
                return;
            }
        };
    };
}

pub fn blockingMode() bool {
    if (force_blocking) {
        return true;
    }
    return switch (builtin.os.tag) {
        .linux, .macos, .ios, .tvos, .watchos, .freebsd, .netbsd, .dragonfly, .openbsd => false,
        else => true,
    };
}

pub fn upgradeWebsocket(comptime H: type, req: *Request, res: *Response, ctx: anytype) !bool {
    const upgrade = req.header("upgrade") orelse return false;
    if (std.ascii.eqlIgnoreCase(upgrade, "websocket") == false) {
        return false;
    }

    const version = req.header("sec-websocket-version") orelse return false;
    if (std.ascii.eqlIgnoreCase(version, "13") == false) {
        return false;
    }

    // firefox will send multiple values for this header
    const connection = req.header("connection") orelse return false;
    if (std.ascii.findIgnoreCase(connection, "upgrade") == null) {
        return false;
    }

    const key = req.header("sec-websocket-key") orelse return false;

    const http_conn = res.conn;
    const ws_worker: *websocket.server.Worker(H) = @ptrCast(@alignCast(http_conn.ws_worker));

    var hc = try ws_worker.createConn(http_conn.stream.socket.handle, http_conn.address, worker.timestamp(http_conn.io));
    errdefer ws_worker.releaseConn(hc);

    hc.handler = try H.init(&hc.conn, ctx);

    var compression = false;
    if (ws_worker.canCompress()) {
        if (req.header("sec-websocket-extensions")) |ext| {
            compression = try websocket.Handshake.parseExtension(ext) != null;
        }
    }

    // From here on, websocket.zig writes to the socket (afterInit can too), and
    // its writes assume a blocking socket, like the ones its own accept makes.
    // Our event loop still drives reads, one read per readiness event, so they
    // don't block. (A no-op in blocking mode.)
    try http_conn.blockingMode();

    var reply_buf: [512]u8 = undefined;
    const reply = try websocket.Handshake.createReply(key, null, compression, &reply_buf);
    try http_conn.writeAll(reply);

    if (comptime std.meta.hasFn(H, "afterInit")) {
        const params = @typeInfo(@TypeOf(H.afterInit)).@"fn".param_types;
        try if (comptime params.len == 1) hc.handler.?.afterInit() else hc.handler.?.afterInit(ctx);
    }
    try ws_worker.setupConnection(hc);
    res.written = true;
    http_conn.handover = .{ .websocket = hc };
    return true;
}

// std.heap.StackFallbackAllocator is very specific. It's really _stack_ as it
// requires a comptime size. Also, it uses non-public calls from the FixedBufferAllocator.
// There should be a more generic FallbackAllocator that just takes 2 allocators...
// which is what this is.
const FallbackAllocator = struct {
    fixed: Allocator,
    fallback: Allocator,
    fba: *FixedBufferAllocator,

    pub fn allocator(self: *FallbackAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .free = free,
                .remap = remap,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FallbackAllocator = @ptrCast(@alignCast(ctx));
        return self.fixed.rawAlloc(len, alignment, ra) orelse self.fallback.rawAlloc(len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *FallbackAllocator = @ptrCast(@alignCast(ctx));
        if (self.fba.ownsPtr(buf.ptr)) {
            // A failed resize must leave the allocation valid. Callers like
            // ArenaAllocator keep using the buffer after a false return, so
            // we cannot reclaim it here (that caused memory to be handed out
            // twice and corrupted live arena nodes).
            return self.fixed.rawResize(buf, alignment, new_len, ra);
        }
        return self.fallback.rawResize(buf, alignment, new_len, ra);
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *FallbackAllocator = @ptrCast(@alignCast(ctx));
        if (self.fba.ownsPtr(buf.ptr)) {
            // reclaims thread_buf space when buf is the fba's last allocation
            self.fixed.rawFree(buf, alignment, ra);
        }
        // else: fallback is an arena in our specific usage, freeing is a noop
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        if (resize(ctx, memory, alignment, new_len, ret_addr)) {
            return memory.ptr;
        }
        return null;
    }
};

// Called when we have unread bytes on the request and want to keepalive the
// connection. Only happens when lazy_read_size is configured and the client
// didn't read the [whole] body
// There should already be a receive timeout on the socket since the only
// way for this to be
fn drain(req: *Request) !void {
    var r = try req.reader(2000);
    var buf: [4096]u8 = undefined;
    while (true) {
        if (try r.read(&buf) == 0) {
            return;
        }
    }
}

const t = @import("t.zig");
var global_test_allocator = std.heap.DebugAllocator(.{}){};

var test_handler_dispatch = TestHandlerDispatch{ .state = 10 };
var test_handler_disaptch_context = TestHandlerDispatchContext{ .state = 20 };
var test_handler_default_dispatch1 = TestHandlerDefaultDispatch{ .state = 3 };
var test_handler_default_dispatch2 = TestHandlerDefaultDispatch{ .state = 99 };
var test_handler_default_dispatch3 = TestHandlerDefaultDispatch{ .state = 20 };

var default_server: Server(void) = undefined;
var dispatch_default_server: Server(*TestHandlerDefaultDispatch) = undefined;
var dispatch_server: Server(*TestHandlerDispatch) = undefined;
var dispatch_action_context_server: Server(*TestHandlerDispatchContext) = undefined;
var reuse_server: Server(void) = undefined;
var handle_server: Server(TestHandlerHandle) = undefined;
var websocket_server: Server(TestWebsocketHandler) = undefined;
var cors_wildcard_server: Server(void) = undefined;
var cors_single_server: Server(void) = undefined;
var cors_multiple_server: Server(void) = undefined;
var chunked_server: Server(void) = undefined;

var test_server_threads: [11]Thread = undefined;

test "tests:beforeAll" {
    // this will leak since the server will run until the process exits. If we use
    // our testing allocator, it'll report the leak.
    const ga = global_test_allocator.allocator();

    {
        default_server = try Server(void).init(t.io, ga, .{
            .address = .localhost(5992),
            .request = .{
                .lazy_read_size = 4_096,
                .max_body_size = 1_048_576,
            },
        }, {});

        // only need to do this because we're using listenInNewThread instead
        // of blocking here. So the array to hold the middleware needs to outlive
        // this function.
        var cors = try default_server.arena.alloc(Middleware(void), 1);
        cors[0] = try default_server.middleware(middleware.Cors, .{
            .max_age = "300",
            .methods = "GET,POST",
            .origin = "httpz.local",
            .headers = "content-type",
        });

        var middlewares = try default_server.arena.alloc(Middleware(void), 2);
        middlewares[0] = try default_server.middleware(TestMiddleware, .{ .id = 100 });
        middlewares[1] = cors[0];

        var router = try default_server.router(.{});
        // router.get("/test/ws", testWS);
        router.get("/fail", TestDummyHandler.fail, .{});
        router.get("/test/json", TestDummyHandler.jsonRes, .{});
        router.get("/test/method", TestDummyHandler.method, .{});
        router.put("/test/method", TestDummyHandler.method, .{});
        router.method("TEA", "/test/method", TestDummyHandler.method, .{});
        router.method("PING", "/test/method", TestDummyHandler.method, .{});
        router.get("/test/query", TestDummyHandler.reqQuery, .{});
        router.get("/test/stream", TestDummyHandler.eventStream, .{});
        router.get("/test/streamsync", TestDummyHandler.eventStreamSync, .{});
        router.get("/test/req_reader", TestDummyHandler.reqReader, .{});
        router.get("/test/chunked", TestDummyHandler.chunked, .{});
        router.head("/test/chunked", TestDummyHandler.chunked, .{});
        router.head("/fail", TestDummyHandler.fail, .{});
        router.get("/test/route_data", TestDummyHandler.routeData, .{ .data = &TestDummyHandler.RouteData{ .power = 12345 } });
        router.all("/test/cors", TestDummyHandler.jsonRes, .{ .middlewares = cors });
        router.all("/test/middlewares", TestDummyHandler.middlewares, .{ .middlewares = middlewares });
        router.all("/test/dispatcher", TestDummyHandler.dispatchedAction, .{ .dispatcher = TestDummyHandler.routeSpecificDispacthcer });
        test_server_threads[0] = try default_server.listenInNewThread();
    }

    {
        dispatch_default_server = try Server(*TestHandlerDefaultDispatch).init(t.io, ga, .{ .address = .localhost(5993) }, &test_handler_default_dispatch1);
        var router = try dispatch_default_server.router(.{});
        router.get("/", TestHandlerDefaultDispatch.echo, .{});
        router.get("/write/*", TestHandlerDefaultDispatch.echoWrite, .{});
        router.get("/fail", TestHandlerDefaultDispatch.fail, .{});
        router.post("/login", TestHandlerDefaultDispatch.echo, .{});
        router.get("/test/body/cl", TestHandlerDefaultDispatch.clBody, .{});
        router.get("/test/headers", TestHandlerDefaultDispatch.headers, .{});
        router.all("/api/:version/users/:UserId", TestHandlerDefaultDispatch.params, .{});

        var admin_routes = router.group("/admin/", .{ .dispatcher = TestHandlerDefaultDispatch.dispatch2, .handler = &test_handler_default_dispatch2 });
        admin_routes.get("/users", TestHandlerDefaultDispatch.echo, .{});
        admin_routes.put("/users/:id", TestHandlerDefaultDispatch.echo, .{});

        var debug_routes = router.group("/debug", .{ .dispatcher = TestHandlerDefaultDispatch.dispatch3, .handler = &test_handler_default_dispatch3 });
        debug_routes.head("/ping", TestHandlerDefaultDispatch.echo, .{});
        debug_routes.options("/stats", TestHandlerDefaultDispatch.echo, .{});

        test_server_threads[1] = try dispatch_default_server.listenInNewThread();
    }

    {
        dispatch_server = try Server(*TestHandlerDispatch).init(t.io, ga, .{ .address = .localhost(5994) }, &test_handler_dispatch);
        var router = try dispatch_server.router(.{});
        router.get("/", TestHandlerDispatch.root, .{});
        test_server_threads[2] = try dispatch_server.listenInNewThread();
    }

    {
        dispatch_action_context_server = try Server(*TestHandlerDispatchContext).init(t.io, ga, .{ .address = .localhost(5995) }, &test_handler_disaptch_context);
        var router = try dispatch_action_context_server.router(.{});
        router.get("/", TestHandlerDispatchContext.root, .{});
        test_server_threads[3] = try dispatch_action_context_server.listenInNewThread();
    }

    {
        // with only 1 worker, and a min/max conn of 1, each request should
        // hit our reset path.
        reuse_server = try Server(void).init(t.io, ga, .{ .address = .localhost(5996), .workers = .{ .count = 1, .min_conn = 1, .max_conn = 1 } }, {});
        var router = try reuse_server.router(.{});
        router.get("/test/writer", TestDummyHandler.reuseWriter, .{});
        test_server_threads[4] = try reuse_server.listenInNewThread();
    }

    {
        handle_server = try Server(TestHandlerHandle).init(t.io, ga, .{ .address = .localhost(5997) }, TestHandlerHandle{});
        test_server_threads[5] = try handle_server.listenInNewThread();
    }

    {
        websocket_server = try Server(TestWebsocketHandler).init(t.io, ga, .{ .address = .localhost(5998) }, TestWebsocketHandler{});
        var router = try websocket_server.router(.{});
        router.get("/ws", TestWebsocketHandler.upgrade, .{});
        test_server_threads[6] = try websocket_server.listenInNewThread();
    }

    {
        cors_wildcard_server = try Server(void).init(t.io, ga, .{ .address = .localhost(5999) }, {});
        var cors_wildcard = try cors_wildcard_server.arena.alloc(Middleware(void), 1);
        cors_wildcard[0] = try cors_wildcard_server.middleware(middleware.Cors, .{
            .origin = "*",
            .max_age = "600",
            .methods = "GET,POST,PUT",
            .headers = "authorization,content-type",
        });
        var router = try cors_wildcard_server.router(.{});
        router.all("/test/cors", TestDummyHandler.jsonRes, .{ .middlewares = cors_wildcard });
        test_server_threads[7] = try cors_wildcard_server.listenInNewThread();
    }

    {
        cors_single_server = try Server(void).init(t.io, ga, .{ .address = .localhost(6000) }, {});
        var cors_single = try cors_single_server.arena.alloc(Middleware(void), 1);
        cors_single[0] = try cors_single_server.middleware(middleware.Cors, .{
            .origin = "https://example.com",
            .credentials = "true",
            .max_age = "3600",
        });
        var router = try cors_single_server.router(.{});
        router.all("/test/cors", TestDummyHandler.jsonRes, .{ .middlewares = cors_single });
        test_server_threads[8] = try cors_single_server.listenInNewThread();
    }

    {
        cors_multiple_server = try Server(void).init(t.io, ga, .{ .address = .localhost(6001) }, {});
        var cors_multiple = try cors_multiple_server.arena.alloc(Middleware(void), 1);
        cors_multiple[0] = try cors_multiple_server.middleware(middleware.Cors, .{
            .origin = "https://example.com, https://api.example.com, https://test.local",
            .credentials = "true",
            .methods = "GET,POST,DELETE",
            .headers = "x-custom-header",
        });
        var router = try cors_multiple_server.router(.{});
        router.all("/test/cors", TestDummyHandler.jsonRes, .{ .middlewares = cors_multiple });
        test_server_threads[9] = try cors_multiple_server.listenInNewThread();
    }

    {
        // Dedicated server for chunked-encoding integration tests. Small
        // max_body_size lets us cover BodyTooBig, and a small pool buffer
        // forces growth on bodies larger than 1KB.
        chunked_server = try Server(void).init(t.io, ga, .{
            .address = .localhost(6002),
            .request = .{ .max_body_size = 32_768 },
            .workers = .{ .large_buffer_size = 1024 },
        }, {});
        var router = try chunked_server.router(.{});
        router.post("/echo_body", TestDummyHandler.echoBody, .{});
        test_server_threads[10] = try chunked_server.listenInNewThread();
    }

    std.testing.refAllDecls(@This());
}

test "tests:afterAll" {
    default_server.stop();
    dispatch_default_server.stop();
    dispatch_server.stop();
    dispatch_action_context_server.stop();
    reuse_server.stop();
    handle_server.stop();
    websocket_server.stop();
    cors_wildcard_server.stop();
    cors_single_server.stop();
    cors_multiple_server.stop();
    chunked_server.stop();

    for (test_server_threads) |thread| {
        thread.join();
    }

    default_server.deinit();
    dispatch_default_server.deinit();
    dispatch_server.deinit();
    dispatch_action_context_server.deinit();
    reuse_server.deinit();
    handle_server.deinit();
    websocket_server.deinit();
    cors_wildcard_server.deinit();
    cors_single_server.deinit();
    cors_multiple_server.deinit();
    chunked_server.deinit();

    try t.expectEqual(0, global_test_allocator.detectLeaks());
}

test "httpz: quick shutdown" {
    var server = try Server(void).init(t.io, t.allocator, .{ .address = .localhost(6992) }, {});
    const thrd = try server.listenInNewThread();
    server.stop();
    thrd.join();
    server.deinit();
}

test "httpz: bind failure releases mutex" {
    // Start a server to occupy the port
    var server1 = try Server(void).init(t.io, t.allocator, .{ .address = .localhost(6993) }, {});
    const thrd1 = try server1.listenInNewThread();
    defer {
        server1.stop();
        thrd1.join();
        server1.deinit();
    }

    // Try to start another server on the same port - will fail to bind
    var server2 = try Server(void).init(t.io, t.allocator, .{ .address = .localhost(6993) }, {});
    defer server2.deinit();

    // First call fails with AddressInUse
    try t.expectError(error.AddressInUse, server2.listen());

    // Before fix: second call would deadlock because mutex left locked
    // After fix: errdefer releases mutex, so second call can proceed
    try t.expectError(error.AddressInUse, server2.listen());
}

test "httpz: shutdown without listen" {
    // Should not throw a .BADF (unreachable) error
    var server = try Server(void).init(t.io, t.allocator, .{ .address = .localhost(6992) }, {});
    server.stop();
    server.deinit();
}

// https://github.com/karlseguin/http.zig/issues/223
// A handler that's still in-flight when the server is stopped completes during
// deinit (thread_pool.stop() joins it), which puts its conn in handover_list
// with the event loop already gone - so processSignal never applies the
// handover. Shutting that list down has to respect the handover, or we close a
// socket the application already owns (and here, already closed): .BADF, which
// posix.close treats as unreachable.
test "httpz: disowned connection still in handover at shutdown" {
    const H = ShutdownDisownHandler;
    H.in_handler.store(false, .release);
    H.may_finish.store(false, .release);

    var server = try Server(H).init(t.io, t.allocator, .{ .address = .localhost(6994) }, H{});
    const thrd = try server.listenInNewThread();

    {
        const stream = testStream(6994);
        defer stream.close(t.io);
        var writer = stream.writer(t.io, &.{});
        try writer.interface.writeAll("GET / HTTP/1.1\r\nContent-Length: 0\r\n\r\n");

        while (H.in_handler.load(.acquire) == false) {
            try t.io.sleep(.fromMilliseconds(5), .awake);
        }

        // The handler is parked inside the request. Stop the server out from
        // under it, then let it finish and disown.
        server.stop();
        H.may_finish.store(true, .release);
    }

    thrd.join();
    server.deinit();
}

const ShutdownDisownHandler = struct {
    var in_handler: std.atomic.Value(bool) = .init(false);
    var may_finish: std.atomic.Value(bool) = .init(false);

    pub fn handle(_: ShutdownDisownHandler, _: *Request, res: *Response) void {
        in_handler.store(true, .release);
        while (may_finish.load(.acquire) == false) {
            t.io.sleep(.fromMilliseconds(5), .awake) catch unreachable;
        }

        const socket = res.conn.stream.socket.handle;
        res.disown() catch unreachable;

        // We're the owner now, so we're the one that closes it. httpz must not
        // close it again during shutdown.
        posix.close(socket);
    }
};

// Stopping the server while a websocket handler is still in clientMessage.
// The websocket connections may only be shut down (which calls the handler's
// close() and closes the socket) once that call has returned: before, httpz
// shut them down as soon as the event loop stopped, while the thread pool was
// still running.
test "httpz: websocket handler still in clientMessage at shutdown" {
    const H = ShutdownWebsocketHandler;
    H.in_message.store(false, .release);
    H.may_finish.store(false, .release);
    H.closed.store(false, .release);
    H.closed_during_message.store(false, .release);

    var server = try Server(H).init(t.io, t.allocator, .{ .address = .localhost(6998) }, H{});
    var router = try server.router(.{});
    router.get("/ws", H.upgrade, .{});
    const thrd = try server.listenInNewThread();

    {
        const stream = testStream(6998);
        defer stream.close(t.io);
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /ws HTTP/1.1\r\nContent-Length: 0\r\nupgrade: websocket\r\nsec-websocket-version: 13\r\nconnection: upgrade\r\nsec-websocket-key: a-secret-key\r\n\r\n");
        var res = testReadHeader(stream);
        res.deinit();

        try w.writeAll(&websocket.frameText("wait"));
        while (H.in_message.load(.acquire) == false) {
            try t.io.sleep(.fromMilliseconds(5), .awake);
        }

        // The handler is parked inside clientMessage. Stop the server, give
        // it time to (wrongly) shut the connection down, then let it finish.
        server.stop();
        try t.io.sleep(.fromMilliseconds(50), .awake);
        H.may_finish.store(true, .release);
    }

    thrd.join();
    server.deinit();

    try t.expectEqual(true, H.closed.load(.acquire));
    try t.expectEqual(false, H.closed_during_message.load(.acquire));
}

// An ended websocket session must give back everything it held: its socket,
// and in nonblocking mode its Conn and its slot in the worker's max_conn.
// With max_conn = 2, leaking slots stops the worker from accepting anything
// after the second session.
test "httpz: ended websocket sessions release their socket and connection slot" {
    const H = WebsocketSlotTest;
    H.socket_count = 0;

    var server = try Server(H).init(t.io, t.allocator, .{
        .address = .localhost(6999),
        .workers = .{ .count = 1, .max_conn = 2 },
    }, H{});
    var router = try server.router(.{});
    router.get("/", H.index, .{});
    router.get("/ws", H.upgrade, .{});
    const thrd = try server.listenInNewThread();
    defer {
        server.stop();
        thrd.join();
        server.deinit();
    }

    for (0..6) |i| {
        const stream = testStream(6999);
        defer stream.close(t.io);

        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /ws HTTP/1.1\r\nContent-Length: 0\r\nupgrade: websocket\r\nsec-websocket-version: 13\r\nconnection: upgrade\r\nsec-websocket-key: a-secret-key\r\n\r\n");
        var res = testReadHeader(stream);
        defer res.deinit();
        try t.expectEqual(101, res.status);

        try w.writeAll(&websocket.frameText("hello"));
        var buf: [16]u8 = undefined;
        try H.readExactly(stream, buf[0..7]);
        try t.expectString("hello", buf[2..7]);

        if (i % 2 == 0) {
            // The handler closes the connection on "close". Otherwise, the
            // client just goes away.
            try w.writeAll(&websocket.frameText("close"));
            try H.readExactly(stream, buf[0..4]);
            try t.expectString(&.{ 136, 2, 3, 232 }, buf[0..4]);
        }
    }

    {
        // the worker still accepts and serves connections
        const stream = testStream(6999);
        defer stream.close(t.io);
        var writer = stream.writer(t.io, &.{});
        try writer.interface.writeAll("GET / HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
        var res = testReadParsed(stream);
        defer res.deinit();
        try t.expectEqual(200, res.status);
    }

    // Every session's server-side socket must be closed. Sockets are
    // identified by inode (fd numbers get reused), via /proc, so Linux only.
    if (comptime builtin.os.tag != .linux) return;
    try t.expectEqual(6, H.socket_count);
    for (H.sockets[0..H.socket_count]) |*socket| {
        const link = std.mem.sliceTo(socket, 0);
        // sockets are closed asynchronously, give the server a moment
        var waited_ms: usize = 0;
        while (H.isOpen(link)) : (waited_ms += 10) {
            if (waited_ms == 1000) {
                std.debug.print("server socket still open: {s}\n", .{link});
                return error.SocketLeaked;
            }
            try t.io.sleep(.fromMilliseconds(10), .awake);
        }
    }
}

const WebsocketSlotTest = struct {
    // "socket:[inode]" of each session's server-side socket. Sessions run one
    // at a time, so no locking.
    var sockets: [8][32:0]u8 = undefined;
    var socket_count: usize = 0;

    pub const WebsocketHandler = struct {
        conn: *websocket.Conn,

        pub fn init(conn: *websocket.Conn, _: void) !WebsocketHandler {
            if (comptime builtin.os.tag == .linux) {
                const link = (try fdLink(conn.stream.socket.handle, &sockets[socket_count])) orelse return error.NoFdLink;
                sockets[socket_count][link.len] = 0;
                socket_count += 1;
            }
            return .{ .conn = conn };
        }

        pub fn clientMessage(self: *WebsocketHandler, data: []const u8) !void {
            if (std.mem.eql(u8, data, "close")) {
                self.conn.close(.{}) catch {};
                return;
            }
            try self.conn.write(data);
        }
    };

    pub fn upgrade(_: WebsocketSlotTest, req: *Request, res: *Response) !void {
        if (try upgradeWebsocket(WebsocketHandler, req, res, {}) == false) {
            res.status = 500;
        }
    }

    pub fn index(_: WebsocketSlotTest, _: *Request, res: *Response) !void {
        res.body = "ok";
    }

    // What /proc/self/fd/<fd> points to, or null if fd isn't open.
    fn fdLink(fd: posix.fd_t, buf: []u8) !?[]const u8 {
        var path_buf: [32]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buf, "/proc/self/fd/{d}", .{fd}, 0);
        const n = std.c.readlink(path.ptr, buf.ptr, buf.len);
        if (n < 0) return null;
        return buf[0..@intCast(n)];
    }

    fn isOpen(link: []const u8) bool {
        var buf: [64]u8 = undefined;
        for (0..4096) |fd| {
            const l = (fdLink(@intCast(fd), &buf) catch unreachable) orelse continue;
            if (std.mem.eql(u8, l, link)) return true;
        }
        return false;
    }

    // testStream sets a short read timeout, so retry WouldBlock for a while
    fn readExactly(stream: Io.net.Stream, buf: []u8) !void {
        var pos: usize = 0;
        var waits: usize = 0;
        while (pos < buf.len) {
            const n = posix.read(stream.socket.handle, buf[pos..]) catch |err| switch (err) {
                error.WouldBlock => {
                    waits += 1;
                    if (waits == 100) return error.Timeout;
                    continue;
                },
                else => return err,
            };
            if (n == 0) return error.Closed;
            pos += n;
        }
    }
};

// An upgraded socket is written to by websocket.zig, which assumes a blocking
// socket (its own accept clears O_NONBLOCK). If httpz hands it over in
// nonblocking mode, a write to a client that isn't keeping up fails with
// WouldBlock after a partial write, and the client gets a truncated frame.
// The client here waits before reading a frame much larger than the socket
// buffers.
test "httpz: websocket write to a slow reader sends the whole frame" {
    const H = SlowReaderWebsocketHandler;
    H.write_done.store(false, .release);
    H.write_failed.store(false, .release);

    var server = try Server(H).init(t.io, t.allocator, .{ .address = .localhost(6991) }, H{});
    var router = try server.router(.{});
    router.get("/ws", H.upgrade, .{});
    const thrd = try server.listenInNewThread();
    defer {
        server.stop();
        thrd.join();
        server.deinit();
    }

    const stream = testStream(6991);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /ws HTTP/1.1\r\nContent-Length: 0\r\nupgrade: websocket\r\nsec-websocket-version: 13\r\nconnection: upgrade\r\nsec-websocket-key: a-secret-key\r\n\r\n");
    var res = testReadHeader(stream);
    defer res.deinit();
    try t.expectEqual(101, res.status);

    try w.writeAll(&websocket.frameText("big"));

    // let the server fill the socket buffers before we read anything
    try t.io.sleep(.fromMilliseconds(200), .awake);

    const header_len = 10;
    const total = header_len + H.payload_len;
    const buf = try t.allocator.alloc(u8, total);
    defer t.allocator.free(buf);

    var pos: usize = 0;
    var waits: usize = 0;
    while (pos < total) {
        const n = posix.read(stream.socket.handle, buf[pos..]) catch |err| switch (err) {
            error.WouldBlock => {
                // nothing more is coming if the write already failed
                if (H.write_done.load(.acquire) or waits == 250) break;
                waits += 1;
                continue;
            },
            else => return err,
        };
        if (n == 0) break;
        pos += n;
        waits = 0;
    }

    try t.expectEqual(false, H.write_failed.load(.acquire));
    try t.expectEqual(total, pos);
    try t.expectEqual(0x81, buf[0]);
    try t.expectEqual(127, buf[1]);
    try t.expectEqual(H.payload_len, std.mem.readInt(u64, buf[2..10], .big));
    for (buf[header_len..], 0..) |b, i| {
        if (b != H.payloadByte(i)) {
            std.debug.print("payload mismatch at {d}\n", .{i});
            return error.PayloadMismatch;
        }
    }
}

// With config.timeout.write, a write to a client that stopped reading fails
// instead of holding the thread forever, and the connection is closed (part
// of a frame may have been sent).
test "httpz: websocket write timeout" {
    const H = WriteTimeoutHandler;
    H.reset();

    var server = try Server(H).init(t.io, t.allocator, .{
        .address = .localhost(6990),
        .timeout = .{ .write = 1 },
    }, H{});
    var router = try server.router(.{});
    router.get("/ws", H.upgrade, .{});
    const thrd = try server.listenInNewThread();
    defer {
        server.stop();
        thrd.join();
        server.deinit();
    }

    const stream = testStream(6990);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /ws HTTP/1.1\r\nContent-Length: 0\r\nupgrade: websocket\r\nsec-websocket-version: 13\r\nconnection: upgrade\r\nsec-websocket-key: a-secret-key\r\n\r\n");
    var res = testReadHeader(stream);
    defer res.deinit();
    try t.expectEqual(101, res.status);

    // and then never read
    try w.writeAll(&websocket.frameText("big"));
    try H.waitForWrite(10_000);

    try t.expectEqual(error.Timeout, H.write_error.?);
    try t.expectEqual(true, H.closed_after_error);

    // the server closed its end: everything that was sent, then EOF
    try H.readUntilClosed(stream);
}

// A response to a client that stopped reading must not tie up the only pool
// thread forever: once the write times out, other requests get served.
test "httpz: http write timeout frees the thread" {
    const H = WriteTimeoutHandler;
    H.reset();

    var server = try Server(H).init(t.io, t.allocator, .{
        .address = .localhost(6989),
        .timeout = .{ .write = 1 },
        .thread_pool = .{ .count = 1 },
        .workers = .{ .count = 1 },
    }, H{});
    var router = try server.router(.{});
    router.get("/big", H.big, .{});
    router.get("/small", H.small, .{});
    const thrd = try server.listenInNewThread();
    defer {
        server.stop();
        thrd.join();
        server.deinit();
    }

    const slow = testStream(6989);
    defer slow.close(t.io);
    var slow_writer = slow.writer(t.io, &.{});
    try slow_writer.interface.writeAll("GET /big HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    // and then never read

    while (H.big_started.load(.acquire) == false) {
        try t.io.sleep(.fromMilliseconds(5), .awake);
    }

    const stream = testStream(6989);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    try writer.interface.writeAll("GET /small HTTP/1.1\r\nContent-Length: 0\r\n\r\n");

    // allow for the 1s write timeout, but not forever
    const expected = "HTTP/1.1 200 \r\nContent-Length: 5\r\n\r\nsmall";
    var buf: [100]u8 = undefined;
    var pos: usize = 0;
    var waits: usize = 0;
    while (pos < expected.len) {
        const n = posix.read(stream.socket.handle, buf[pos..]) catch |err| switch (err) {
            error.WouldBlock => {
                waits += 1;
                // 20ms read timeout
                if (waits == 250) return error.SmallRequestNotServed;
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.Closed;
        pos += n;
    }
    try t.expectString(expected, buf[0..pos]);

    // and the slow connection was closed
    try H.readUntilClosed(slow);
}

const WriteTimeoutHandler = struct {
    const payload_len = 32 * 1024 * 1024;
    var write_done: std.atomic.Value(bool) = .init(false);
    var big_started: std.atomic.Value(bool) = .init(false);
    var write_error: ?anyerror = null;
    var closed_after_error = false;

    fn reset() void {
        write_done.store(false, .release);
        big_started.store(false, .release);
        write_error = null;
        closed_after_error = false;
    }

    fn waitForWrite(timeout_ms: usize) !void {
        var waited: usize = 0;
        while (write_done.load(.acquire) == false) : (waited += 10) {
            if (waited >= timeout_ms) return error.WriteNeverFinished;
            try t.io.sleep(.fromMilliseconds(10), .awake);
        }
    }

    // reads (and discards) until EOF
    fn readUntilClosed(stream: Io.net.Stream) !void {
        var buf: [65536]u8 = undefined;
        var waits: usize = 0;
        while (true) {
            const n = posix.read(stream.socket.handle, &buf) catch |err| switch (err) {
                error.WouldBlock => {
                    waits += 1;
                    if (waits == 250) return error.NotClosed;
                    continue;
                },
                error.ConnectionResetByPeer => return,
                else => return err,
            };
            if (n == 0) return;
            waits = 0;
        }
    }

    pub fn big(_: WriteTimeoutHandler, _: *Request, res: *Response) !void {
        big_started.store(true, .release);
        const body = try res.arena.alloc(u8, payload_len);
        @memset(body, 'b');
        res.body = body;
    }

    pub fn small(_: WriteTimeoutHandler, _: *Request, res: *Response) !void {
        res.body = "small";
    }

    pub const WebsocketHandler = struct {
        conn: *websocket.Conn,

        pub fn init(conn: *websocket.Conn, _: void) !WebsocketHandler {
            return .{ .conn = conn };
        }

        pub fn clientMessage(self: *WebsocketHandler, _: []const u8) !void {
            defer write_done.store(true, .release);
            const payload = try t.allocator.alloc(u8, payload_len);
            defer t.allocator.free(payload);
            @memset(payload, 'w');

            self.conn.write(payload) catch |err| {
                write_error = err;
                closed_after_error = self.conn.isClosed();
                return;
            };
        }
    };

    pub fn upgrade(_: WriteTimeoutHandler, req: *Request, res: *Response) !void {
        if (try upgradeWebsocket(WebsocketHandler, req, res, {}) == false) {
            res.status = 500;
        }
    }
};

const SlowReaderWebsocketHandler = struct {
    // well past the default loopback send + receive buffers combined
    const payload_len = 32 * 1024 * 1024;
    var write_done: std.atomic.Value(bool) = .init(false);
    var write_failed: std.atomic.Value(bool) = .init(false);

    fn payloadByte(i: usize) u8 {
        return @intCast(i % 251);
    }

    pub const WebsocketHandler = struct {
        conn: *websocket.Conn,

        pub fn init(conn: *websocket.Conn, _: void) !WebsocketHandler {
            return .{ .conn = conn };
        }

        pub fn clientMessage(self: *WebsocketHandler, _: []const u8) !void {
            defer write_done.store(true, .release);
            const payload = try t.allocator.alloc(u8, payload_len);
            defer t.allocator.free(payload);
            for (payload, 0..) |*b, i| b.* = payloadByte(i);

            self.conn.write(payload) catch |err| {
                std.debug.print("websocket write failed: {}\n", .{err});
                write_failed.store(true, .release);
            };
        }
    };

    pub fn upgrade(_: SlowReaderWebsocketHandler, req: *Request, res: *Response) !void {
        if (try upgradeWebsocket(WebsocketHandler, req, res, {}) == false) {
            res.status = 500;
        }
    }
};

const ShutdownWebsocketHandler = struct {
    var in_message: std.atomic.Value(bool) = .init(false);
    var may_finish: std.atomic.Value(bool) = .init(false);
    var closed: std.atomic.Value(bool) = .init(false);
    var closed_during_message: std.atomic.Value(bool) = .init(false);

    pub const WebsocketHandler = struct {
        pub fn init(_: *websocket.Conn, _: void) !WebsocketHandler {
            return .{};
        }

        pub fn clientMessage(_: *WebsocketHandler, _: []const u8) !void {
            in_message.store(true, .release);
            defer in_message.store(false, .release);
            while (may_finish.load(.acquire) == false) {
                try t.io.sleep(.fromMilliseconds(5), .awake);
            }
        }

        pub fn close(_: *WebsocketHandler) void {
            if (in_message.load(.acquire)) {
                closed_during_message.store(true, .release);
            }
            closed.store(true, .release);
        }
    };

    pub fn upgrade(_: ShutdownWebsocketHandler, req: *Request, res: *Response) !void {
        if (try upgradeWebsocket(WebsocketHandler, req, res, {}) == false) {
            res.status = 500;
        }
    }
};

// Closing a socket removes it from epoll only when no other copy of it is open. A process forked from the server (a handler that
// starts a child) holds a copy of every open socket until it execs. The server must therefore take a connection out of epoll itself
// before it closes it: otherwise the registration outlives the connection, and its event points at the freed Conn.
// `dup` stands in for the forked copy. Covers the parse-error path and the keepalive timeout sweep, on one server.
test "httpz: a closed connection leaves epoll while another copy of its socket is open" {
    const H = HeldSocketHandler;
    H.held.store(-1, .release);

    // The 1s keepalive doesn't affect the parse-error case: its second request arrives right after the first response.
    var server = try Server(H).init(t.io, t.allocator, .{ .address = .localhost(6995), .timeout = .{ .keepalive = 1 } }, H{});
    const thrd = try server.listenInNewThread();
    defer {
        server.stop();
        thrd.join();
        server.deinit();
    }

    var buf: [200]u8 = undefined;

    // closed on a parse error
    {
        const stream = testStream(6995);
        var writer = stream.writer(t.io, &.{});
        try writer.interface.writeAll("GET / HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
        _ = testReadAll(stream, &buf);
        try t.expectEqual(true, H.held.load(.acquire) >= 0);

        // The second request on the same connection does not parse: the server answers 400 and closes its side.
        try writer.interface.writeAll("TEA HTTP/1.1\r\n\r\n");
        try t.expectString("HTTP/1.1 400 \r\nConnection: Close\r\nContent-Length: 15\r\n\r\nInvalid Request", testReadAll(stream, &buf));

        // The client hangs up. If the registration is still in epoll, the event for it names a connection that no longer exists.
        stream.close(t.io);
        try t.io.sleep(.fromMilliseconds(200), .awake);
        posix.close(H.held.swap(-1, .acq_rel));
    }

    // closed by the keepalive timeout sweep
    {
        const stream = testStream(6995);
        var writer = stream.writer(t.io, &.{});
        try writer.interface.writeAll("GET / HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
        _ = testReadAll(stream, &buf);
        try t.expectEqual(true, H.held.load(.acquire) >= 0);

        // The connection idles past its keepalive timeout and the server closes its side, then the client hangs up.
        try t.io.sleep(.fromMilliseconds(3500), .awake);
        stream.close(t.io);
        try t.io.sleep(.fromMilliseconds(200), .awake);
        posix.close(H.held.swap(-1, .acq_rel));
    }
}

const HeldSocketHandler = struct {
    var held: std.atomic.Value(posix.fd_t) = .init(-1);

    pub fn handle(_: HeldSocketHandler, _: *Request, res: *Response) void {
        held.store(std.c.dup(res.conn.stream.socket.handle), .release);
        res.status = 200;
    }
};

test "httpz: request timeout resets pooled parser state" {
    if (comptime blockingMode()) return error.SkipZigTest;

    // Force the next client to reuse the timed-out client's HTTPConn.
    var server = try Server(void).init(t.io, t.allocator, .{
        .address = .localhost(6996),
        .workers = .{ .count = 1, .min_conn = 1, .max_conn = 1 },
        .thread_pool = .{ .count = 1 },
        .timeout = .{ .request = 1, .keepalive = 1 },
    }, {});
    var router = try server.router(.{});
    router.post("/echo", TestDummyHandler.echoBody, .{});
    const thrd = try server.listenInNewThread();
    defer {
        server.stop();
        thrd.join();
        server.deinit();
    }

    const timeout = std.mem.toBytes(posix.timeval{ .sec = 3, .usec = 0 });
    for ([_][]const u8{
        "GET /old HTTP/1.1\r\nHost: old\r\n",
        "POST /echo HTTP/1.1\r\nContent-Length: 8\r\n\r\nab",
    }) |partial| {
        {
            const stream = testStream(6996);
            defer stream.close(t.io);
            try posix.setsockopt(stream.socket.handle, posix.SOL.SOCKET, posix.SO.RCVTIMEO, &timeout);
            var writer = stream.writer(t.io, &.{});
            try writer.interface.writeAll(partial);

            // Wait for the server's timeout close, rather than relying on a sleep.
            var byte: [1]u8 = undefined;
            try t.expectEqual(0, try posix.read(stream.socket.handle, &byte));
        }

        const stream = testStream(6996);
        defer stream.close(t.io);
        try posix.setsockopt(stream.socket.handle, posix.SOL.SOCKET, posix.SO.RCVTIMEO, &timeout);
        var writer = stream.writer(t.io, &.{});
        try writer.interface.writeAll("POST /echo HTTP/1.1\r\nContent-Length: 5\r\nConnection: close\r\n\r\nfresh");

        var res = testReadParsed(stream);
        defer res.deinit();
        try t.expectEqual(200, res.status);
        try t.expectString("fresh", res.body);
    }
}

// The keepalive timeout starts once the response is sent, however long the
// handler took, and is enforced when nothing else happens on the server.
test "httpz: keepalive timeout after a slow handler" {
    const H = struct {
        pub fn handle(_: @This(), _: *Request, res: *Response) void {
            t.io.sleep(.fromMilliseconds(3500), .awake) catch unreachable;
            res.body = "slow";
        }
    };

    var server = try Server(H).init(t.io, t.allocator, .{
        .address = .localhost(6003),
        .workers = .{ .count = 1 },
        .timeout = .{ .keepalive = 2 },
    }, H{});
    const thrd = try server.listenInNewThread();
    defer {
        server.stop();
        thrd.join();
        server.deinit();
    }

    // let the server go idle
    try t.io.sleep(.fromMilliseconds(2500), .awake);

    const stream = testStream(6003);
    defer stream.close(t.io);
    const timeout = std.mem.toBytes(posix.timeval{ .sec = 8, .usec = 0 });
    try posix.setsockopt(stream.socket.handle, posix.SOL.SOCKET, posix.SO.RCVTIMEO, &timeout);

    var writer = stream.writer(t.io, &.{});
    try writer.interface.writeAll("GET / HTTP/1.1\r\nContent-Length: 0\r\n\r\n");

    var buf: [200]u8 = undefined;
    const n = try posix.read(stream.socket.handle, &buf);
    try t.expectEqual(true, std.mem.endsWith(u8, buf[0..n], "slow"));

    const start = std.Io.Timestamp.now(t.io, .awake).toMilliseconds();
    try t.expectEqual(0, try posix.read(stream.socket.handle, &buf));
    const elapsed = std.Io.Timestamp.now(t.io, .awake).toMilliseconds() - start;

    // timeouts have a resolution of 1 second
    if (elapsed < 900 or elapsed > 6000) {
        std.debug.print("closed after {d}ms\n", .{elapsed});
        return error.WrongKeepaliveTimeout;
    }
}

// https://github.com/karlseguin/http.zig/issues/233
test "httpz: event loop does not spin while a handler runs" {
    if (comptime blockingMode()) return error.SkipZigTest;

    const H = ParkedHandler;
    var server = try Server(H).init(t.io, t.allocator, .{ .address = .localhost(6997) }, H{});
    const thrd = try server.listenInNewThread();
    defer {
        H.release();
        server.stop();
        thrd.join();
        server.deinit();
    }

    var buf: [1024]u8 = undefined;

    // The client gives up (closes) while the handler is still running, as a
    // reverse proxy does when an upstream request times out.
    {
        H.reset();
        const stream = testStream(6997);
        var writer = stream.writer(t.io, &.{});
        try writer.interface.writeAll("GET /park HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
        try H.waitParked();

        stream.close(t.io);
        try expectIdleCpu("client closed");

        H.release();
        try H.waitDone();
    }

    // The client sends a second (pipelined) request while the first one is
    // still being handled.
    {
        H.reset();
        const stream = testStream(6997);
        defer stream.close(t.io);
        var writer = stream.writer(t.io, &.{});
        try writer.interface.writeAll("GET /park HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
        try H.waitParked();

        try writer.interface.writeAll("GET /fast HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
        try expectIdleCpu("pipelined request");

        H.release();
        try H.waitDone();

        // The first response must arrive. What follows depends on the server's
        // policy: the pipelined request is answered, or the connection is
        // closed. Either way, it must not hang.
        const timeout = std.mem.toBytes(posix.timeval{ .sec = 2, .usec = 0 });
        try posix.setsockopt(stream.socket.handle, posix.SOL.SOCKET, posix.SO.RCVTIMEO, &timeout);
        var pos: usize = 0;
        while (pos < buf.len) {
            const n = posix.read(stream.socket.handle, buf[pos..]) catch |err| switch (err) {
                error.ConnectionResetByPeer => break,
                error.WouldBlock => return error.ConnectionHung,
                else => return err,
            };
            if (n == 0) break;
            pos += n;
            if (std.mem.endsWith(u8, buf[0..pos], "fast")) break;
        }
        const data = buf[0..pos];
        try t.expectEqual(true, std.mem.startsWith(u8, data, "HTTP/1.1 200 \r\n"));
        try t.expectEqual(true, std.mem.indexOf(u8, data, "parked") != null);
        std.debug.print("\n  pipelined request answered: {}\n", .{std.mem.indexOf(u8, data, "fast") != null});
    }
}

// Process-wide CPU time over a window in which the only thing the server has to
// do is wait. The other test servers are idle, as is this thread (sleeping).
fn expectIdleCpu(label: []const u8) !void {
    const window_ms = 500;
    const start = cpuMicros();
    try t.io.sleep(.fromMilliseconds(window_ms), .awake);
    const used_ms = @divTrunc(cpuMicros() - start, 1000);
    std.debug.print("\n  {s}: {d}ms CPU over {d}ms\n", .{ label, used_ms, window_ms });
    if (used_ms > window_ms / 4) return error.EventLoopSpinning;
}

fn cpuMicros() i64 {
    const ru = std.posix.getrusage(std.posix.rusage.SELF);
    return (ru.utime.sec + ru.stime.sec) * 1_000_000 + ru.utime.usec + ru.stime.usec;
}

const ParkedHandler = struct {
    var parked: std.atomic.Value(bool) = .init(false);
    var may_finish: std.atomic.Value(bool) = .init(false);
    var done: std.atomic.Value(bool) = .init(false);

    fn reset() void {
        parked.store(false, .release);
        may_finish.store(false, .release);
        done.store(false, .release);
    }

    fn release() void {
        may_finish.store(true, .release);
    }

    fn waitParked() !void {
        return waitFor(&parked);
    }

    fn waitDone() !void {
        return waitFor(&done);
    }

    fn waitFor(flag: *std.atomic.Value(bool)) !void {
        var i: usize = 0;
        while (flag.load(.acquire) == false) : (i += 1) {
            if (i == 400) return error.Timeout;
            try t.io.sleep(.fromMilliseconds(5), .awake);
        }
    }

    pub fn handle(_: ParkedHandler, req: *Request, res: *Response) void {
        if (std.mem.eql(u8, req.url.path, "/fast")) {
            res.body = "fast";
            return;
        }
        parked.store(true, .release);
        while (may_finish.load(.acquire) == false) {
            t.io.sleep(.fromMilliseconds(5), .awake) catch unreachable;
        }
        res.body = "parked";
        done.store(true, .release);
    }
};

test "httpz: invalid request" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("TEA HTTP/1.1\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 400 \r\nConnection: Close\r\nContent-Length: 15\r\n\r\nInvalid Request", testReadAll(stream, &buf));
}

test "httpz: invalid request path" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("TEA /hello\rn\nWorld:test HTTP/1.1\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 400 \r\nConnection: Close\r\nContent-Length: 15\r\n\r\nInvalid Request", testReadAll(stream, &buf));
}

test "httpz: invalid header name" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET / HTTP/1.1\r\nOver: 9000\r\nHel\tlo:World\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 400 \r\nConnection: Close\r\nContent-Length: 15\r\n\r\nInvalid Request", testReadAll(stream, &buf));
}

test "httpz: invalid content length value (1)" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET / HTTP/1.1\r\nContent-Length: HaHA\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 400 \r\nConnection: Close\r\nContent-Length: 15\r\n\r\nInvalid Request", testReadAll(stream, &buf));
}

test "httpz: invalid content length value (2)" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET / HTTP/1.1\r\nContent-Length: 1.0\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 400 \r\nConnection: Close\r\nContent-Length: 15\r\n\r\nInvalid Request", testReadAll(stream, &buf));
}

test "httpz: body too big" {
    const stream = testStream(5993);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("POST / HTTP/1.1\r\nContent-Length: 999999999999999999\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 413 \r\nConnection: Close\r\nContent-Length: 23\r\n\r\nRequest body is too big", testReadAll(stream, &buf));
}

test "httpz: overflow content length" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET / HTTP/1.1\r\nContent-Length: 999999999999999999999999999\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 400 \r\nConnection: Close\r\nContent-Length: 15\r\n\r\nInvalid Request", testReadAll(stream, &buf));
}

test "httpz: chunked body" {
    // small body — fits entirely in the initial pooled buffer (1024 bytes
    // on this test server). Split into two chunks plus a chunk extension,
    // which must be ignored.
    const stream = testStream(6002);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("POST /echo_body HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5;ext=1\r\nHello\r\n6\r\n World\r\n0\r\n\r\n");
    try w.flush();

    var buf: [200]u8 = undefined;
    try t.expectString("HTTP/1.1 200 \r\nContent-Length: 11\r\n\r\nHello World", testReadAll(stream, &buf));
}

test "httpz: chunked body grows past pool buffer" {
    // pool buffer_size is 1024 on this server; send a 5000-byte body so the
    // grow path runs at least twice (1024 -> 2048 -> 4096 -> needed).
    const total: usize = 5000;
    const aa = t.arena.allocator();
    defer t.reset();

    const body = aa.alloc(u8, total) catch unreachable;
    for (body, 0..) |*b, i| {
        b.* = @intCast('A' + (i % 26));
    }

    // Build the whole request up-front so it goes out in one shot — avoids
    // any partial-write/timeout interaction with the small SNDTIMEO on the
    // test socket.
    var aw: std.Io.Writer.Allocating = .init(aa);
    try aw.writer.writeAll("POST /echo_body HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n");
    var sent: usize = 0;
    while (sent < total) {
        const take = @min(@as(usize, 1250), total - sent);
        try aw.writer.print("{x}\r\n", .{take});
        try aw.writer.writeAll(body[sent .. sent + take]);
        try aw.writer.writeAll("\r\n");
        sent += take;
    }
    try aw.writer.writeAll("0\r\n\r\n");

    const stream = testStream(6002);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll(aw.written());
    try w.flush();

    const buf = aa.alloc(u8, total + 1024) catch unreachable;
    const expected = std.fmt.allocPrint(aa, "HTTP/1.1 200 \r\nContent-Length: {d}\r\n\r\n{s}", .{ total, body }) catch unreachable;
    try t.expectString(expected, testReadAll(stream, buf));
}

test "httpz: chunked body too big" {
    // max_body_size is 32768; send 40000 bytes split into chunks. Server
    // should fail with 413 once the cap is exceeded.
    const total: usize = 40_000;
    const aa = t.arena.allocator();
    defer t.reset();

    const body = aa.alloc(u8, total) catch unreachable;
    @memset(body, 'x');

    const stream = testStream(6002);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("POST /echo_body HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n");
    var sent: usize = 0;
    while (sent < total) {
        const take = @min(@as(usize, 4096), total - sent);
        try w.print("{x}\r\n", .{take});
        try w.writeAll(body[sent .. sent + take]);
        try w.writeAll("\r\n");
        sent += take;
    }
    try w.writeAll("0\r\n\r\n");
    // The server may close the connection mid-write once it errors; ignore
    // a broken pipe.
    w.flush() catch {};

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 413 \r\nConnection: Close\r\nContent-Length: 23\r\n\r\nRequest body is too big", testReadAll(stream, &buf));
}

test "httpz: invalid transfer-encoding" {
    const stream = testStream(6002);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("POST /echo_body HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 400 \r\nConnection: Close\r\nContent-Length: 15\r\n\r\nInvalid Request", testReadAll(stream, &buf));
}

test "httpz: chunked with content-length is rejected" {
    const stream = testStream(6002);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("POST /echo_body HTTP/1.1\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nHello\r\n0\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 400 \r\nConnection: Close\r\nContent-Length: 15\r\n\r\nInvalid Request", testReadAll(stream, &buf));
}

test "httpz: chunked with malformed chunk size" {
    const stream = testStream(6002);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("POST /echo_body HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nZZ\r\nnope\r\n0\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 400 \r\nConnection: Close\r\nContent-Length: 15\r\n\r\nInvalid Request", testReadAll(stream, &buf));
}

test "httpz: no route" {
    const stream = testStream(5992);
    defer stream.close(t.io);

    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET / HTTP/1.1\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 404 \r\nContent-Length: 9\r\n\r\nNot Found", testReadAll(stream, &buf));
}

test "httpz: HEAD no route sends no body" {
    const stream = testStream(5992);
    defer stream.close(t.io);

    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("HEAD / HTTP/1.1\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 404 \r\nContent-Length: 9\r\n\r\n", testReadAll(stream, &buf));
}

test "httpz: HEAD unhandled exception sends no body" {
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;

    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("HEAD /fail HTTP/1.1\r\n\r\n");
    try w.flush();

    var buf: [150]u8 = undefined;
    try t.expectString("HTTP/1.1 500 \r\nContent-Length: 21\r\n\r\n", testReadAll(stream, &buf));
}

test "httpz: HEAD chunked sends no chunks" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("HEAD /test/chunked HTTP/1.1\r\n\r\n");
    try w.flush();

    var buf: [1000]u8 = undefined;
    try t.expectString("HTTP/1.1 200 \r\nOver: 9000!\r\nTransfer-Encoding: chunked\r\n\r\n", testReadAll(stream, &buf));
}

test "httpz: HEAD then GET on a keepalive connection" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;

    // a client reading a HEAD response stops after the headers, so anything
    // else would be read as the start of the next response
    try w.writeAll("HEAD / HTTP/1.1\r\n\r\n");
    try w.flush();
    var buf: [200]u8 = undefined;
    try t.expectString("HTTP/1.1 404 \r\nContent-Length: 9\r\n\r\n", testReadAll(stream, &buf));

    try w.writeAll("GET /test/query?fav=tea HTTP/1.1\r\n\r\n");
    try w.flush();
    try t.expectString("HTTP/1.1 200 \r\nContent-Length: 3\r\n\r\ntea", testReadAll(stream, &buf));
}

test "httpz: no route with custom notFound handler" {
    const stream = testStream(5993);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /not_found HTTP/1.1\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 404 \r\nstate: 3\r\nContent-Length: 10\r\n\r\nwhere lah?", testReadAll(stream, &buf));
}

test "httpz: unhandled exception" {
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;

    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /fail HTTP/1.1\r\n\r\n");
    try w.flush();

    var buf: [150]u8 = undefined;
    try t.expectString("HTTP/1.1 500 \r\nContent-Length: 21\r\n\r\nInternal Server Error", testReadAll(stream, &buf));
}

test "httpz: unhandled exception with custom error handler" {
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;

    const stream = testStream(5993);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /fail HTTP/1.1\r\n\r\n");
    try w.flush();

    var buf: [150]u8 = undefined;
    try t.expectString("HTTP/1.1 500 \r\nstate: 3\r\nerr: TestUnhandledError\r\nContent-Length: 29\r\n\r\n#/why/arent/tags/hierarchical", testReadAll(stream, &buf));
}

test "httpz: custom methods" {
    const stream = testStream(5992);
    defer stream.close(t.io);

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /test/method HTTP/1.1\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();
        try res.expectJson(.{ .method = "GET", .string = "" });
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("PUT /test/method HTTP/1.1\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();
        try res.expectJson(.{ .method = "PUT", .string = "" });
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("TEA /test/method HTTP/1.1\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();
        try res.expectJson(.{ .method = "OTHER", .string = "TEA" });
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("PING /test/method HTTP/1.1\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();
        try res.expectJson(.{ .method = "OTHER", .string = "PING" });
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("TEA /test/other HTTP/1.1\r\n\r\n");
        try w.flush();
        var buf: [100]u8 = undefined;
        try t.expectString("HTTP/1.1 404 \r\nContent-Length: 9\r\n\r\nNot Found", testReadAll(stream, &buf));
    }
}

test "httpz: route params" {
    const stream = testStream(5993);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /api/v2/users/9001 HTTP/1.1\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 200 \r\nContent-Length: 20\r\n\r\nversion=v2,user=9001", testReadAll(stream, &buf));
}

test "httpz: request and response headers" {
    const stream = testStream(5993);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /test/headers HTTP/1.1\r\nHeader-Name: Header-Value\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 200 \r\nstate: 3\r\nEcho: Header-Value\r\nother: test-value\r\nContent-Length: 0\r\n\r\n", testReadAll(stream, &buf));
}

test "httpz: content-length body" {
    const stream = testStream(5993);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /test/body/cl HTTP/1.1\r\nHeader-Name: Header-Value\r\nContent-Length: 4\r\n\r\nabcz");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 200 \r\nEcho-Body: abcz\r\nContent-Length: 0\r\n\r\n", testReadAll(stream, &buf));
}

test "httpz: json response" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /test/json HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    try w.flush();

    var buf: [200]u8 = undefined;
    try t.expectString("HTTP/1.1 201 \r\nContent-Type: application/json; charset=UTF-8\r\nContent-Length: 26\r\n\r\n{\"over\":9000,\"teg\":\"soup\"}", testReadAll(stream, &buf));
}

test "httpz: query" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /test/query?fav=keemun%20te%61%21 HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    try w.flush();

    var buf: [200]u8 = undefined;
    try t.expectString("HTTP/1.1 200 \r\nContent-Length: 11\r\n\r\nkeemun tea!", testReadAll(stream, &buf));
}

test "httpz: chunked" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /test/chunked HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    try w.flush();

    var buf: [1000]u8 = undefined;
    try t.expectString("HTTP/1.1 200 \r\nOver: 9000!\r\nTransfer-Encoding: chunked\r\n\r\n7\r\nChunk 1\r\n11\r\nand another chunk\r\n0\r\n\r\n", testReadAll(stream, &buf));
}

test "httpz: route-specific dispatcher" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("HEAD /test/dispatcher HTTP/1.1\r\n\r\n");
    try w.flush();

    var buf: [200]u8 = undefined;
    try t.expectString("HTTP/1.1 200 \r\ndispatcher: test-dispatcher-1\r\nContent-Length: 6\r\n\r\n", testReadAll(stream, &buf));
}

test "httpz: middlewares" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;

    {
        try w.writeAll("GET /test/middlewares HTTP/1.1\r\nOrigin: httpz.local\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try res.expectJson(.{ .v1 = "tm1-100", .v2 = "tm2-100" });
        try t.expectString("httpz.local", res.headers.get("Access-Control-Allow-Origin").?);
    }
}

test "httpz: CORS" {
    const stream = testStream(5992);
    defer stream.close(t.io);

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /echo HTTP/1.1\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();
        try t.expectEqual(null, res.headers.get("Access-Control-Max-Age"));
        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Methods"));
        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Headers"));
        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Origin"));
    }

    {
        // cors endpoint but not cors options
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("OPTIONS /test/cors HTTP/1.1\r\nOrigin: httpz.local\r\nSec-Fetch-Mode: navigate\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectEqual(null, res.headers.get("Access-Control-Max-Age"));
        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Methods"));
        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Headers"));
        try t.expectString("httpz.local", res.headers.get("Access-Control-Allow-Origin").?);
    }

    {
        // cors request
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("OPTIONS /test/cors HTTP/1.1\r\nOrigin: httpz.local\r\nSec-Fetch-Mode: cors\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectString("300", res.headers.get("Access-Control-Max-Age").?);
        try t.expectString("GET,POST", res.headers.get("Access-Control-Allow-Methods").?);
        try t.expectString("content-type", res.headers.get("Access-Control-Allow-Headers").?);
        try t.expectString("httpz.local", res.headers.get("Access-Control-Allow-Origin").?);
    }

    {
        // cors request, non-options
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /test/cors HTTP/1.1\r\nOrigin: httpz.local\r\nSec-Fetch-Mode: cors\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectEqual(null, res.headers.get("Access-Control-Max-Age"));
        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Methods"));
        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Headers"));
        try t.expectString("httpz.local", res.headers.get("Access-Control-Allow-Origin").?);
    }
}

test "httpz: CORS wildcard origin" {
    const stream = testStream(5999);
    defer stream.close(t.io);

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /test/cors HTTP/1.1\r\nOrigin: https://example.com\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectString("*", res.headers.get("Access-Control-Allow-Origin").?);
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /test/cors HTTP/1.1\r\nOrigin: https://any-domain.com\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectString("*", res.headers.get("Access-Control-Allow-Origin").?);
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("OPTIONS /test/cors HTTP/1.1\r\nOrigin: https://test.com\r\nSec-Fetch-Mode: cors\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectString("*", res.headers.get("Access-Control-Allow-Origin").?);
        try t.expectString("600", res.headers.get("Access-Control-Max-Age").?);
        try t.expectString("GET,POST,PUT", res.headers.get("Access-Control-Allow-Methods").?);
        try t.expectString("authorization,content-type", res.headers.get("Access-Control-Allow-Headers").?);
        try t.expectEqual(@as(u16, 204), res.status);
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /test/cors HTTP/1.1\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Origin"));
    }
}

test "httpz: CORS single origin" {
    const stream = testStream(6000);
    defer stream.close(t.io);

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /test/cors HTTP/1.1\r\nOrigin: https://example.com\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectString("https://example.com", res.headers.get("Access-Control-Allow-Origin").?);
        try t.expectString("true", res.headers.get("Access-Control-Allow-Credentials").?);
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /test/cors HTTP/1.1\r\nOrigin: https://attacker.com\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Origin"));
        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Credentials"));
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("OPTIONS /test/cors HTTP/1.1\r\nOrigin: https://example.com\r\nSec-Fetch-Mode: cors\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectString("https://example.com", res.headers.get("Access-Control-Allow-Origin").?);
        try t.expectString("true", res.headers.get("Access-Control-Allow-Credentials").?);
        try t.expectString("3600", res.headers.get("Access-Control-Max-Age").?);
        try t.expectEqual(@as(u16, 204), res.status);
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("OPTIONS /test/cors HTTP/1.1\r\nOrigin: https://wrong.com\r\nSec-Fetch-Mode: cors\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Origin"));
        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Credentials"));
    }
}

test "httpz: CORS multiple origins" {
    const stream = testStream(6001);
    defer stream.close(t.io);

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /test/cors HTTP/1.1\r\nOrigin: https://example.com\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectString("https://example.com", res.headers.get("Access-Control-Allow-Origin").?);
        try t.expectString("true", res.headers.get("Access-Control-Allow-Credentials").?);
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /test/cors HTTP/1.1\r\nOrigin: https://api.example.com\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectString("https://api.example.com", res.headers.get("Access-Control-Allow-Origin").?);
        try t.expectString("true", res.headers.get("Access-Control-Allow-Credentials").?);
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /test/cors HTTP/1.1\r\nOrigin: https://test.local\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectString("https://test.local", res.headers.get("Access-Control-Allow-Origin").?);
        try t.expectString("true", res.headers.get("Access-Control-Allow-Credentials").?);
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /test/cors HTTP/1.1\r\nOrigin: https://attacker.com\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Origin"));
        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Credentials"));
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("OPTIONS /test/cors HTTP/1.1\r\nOrigin: https://api.example.com\r\nSec-Fetch-Mode: cors\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectString("https://api.example.com", res.headers.get("Access-Control-Allow-Origin").?);
        try t.expectString("true", res.headers.get("Access-Control-Allow-Credentials").?);
        try t.expectString("GET,POST,DELETE", res.headers.get("Access-Control-Allow-Methods").?);
        try t.expectString("x-custom-header", res.headers.get("Access-Control-Allow-Headers").?);
        try t.expectEqual(@as(u16, 204), res.status);
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("OPTIONS /test/cors HTTP/1.1\r\nOrigin: https://not-in-list.com\r\nSec-Fetch-Mode: cors\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try t.expectEqual(null, res.headers.get("Access-Control-Allow-Origin"));
    }
}

test "httpz: router groups" {
    const stream = testStream(5993);
    defer stream.close(t.io);

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET / HTTP/1.1\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try res.expectJson(.{ .state = 3, .method = "GET", .path = "/" });
        try t.expectEqual(true, res.headers.get("dispatcher") == null);
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("GET /admin/users HTTP/1.1\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try res.expectJson(.{ .state = 99, .method = "GET", .path = "/admin/users" });
        try t.expectString("test-dispatcher-2", res.headers.get("dispatcher").?);
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("PUT /admin/users/:id HTTP/1.1\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try res.expectJson(.{ .state = 99, .method = "PUT", .path = "/admin/users/:id" });
        try t.expectString("test-dispatcher-2", res.headers.get("dispatcher").?);
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("HEAD /debug/ping HTTP/1.1\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        // HEAD: the headers of the echo (including its Content-Length), but no body
        try t.expectString("", res.body);
        try t.expectEqual(true, res.headers.get("Content-Length") != null);
        try t.expectString("test-dispatcher-3", res.headers.get("dispatcher").?);
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("OPTIONS /debug/stats HTTP/1.1\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try res.expectJson(.{ .state = 20, .method = "OPTIONS", .path = "/debug/stats" });
        try t.expectString("test-dispatcher-3", res.headers.get("dispatcher").?);
    }

    {
        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;
        try w.writeAll("POST /login HTTP/1.1\r\n\r\n");
        try w.flush();
        var res = testReadParsed(stream);
        defer res.deinit();

        try res.expectJson(.{ .state = 3, .method = "POST", .path = "/login" });
        try t.expectEqual(true, res.headers.get("dispatcher") == null);
    }
}

test "httpz: event stream" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /test/stream HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    try w.flush();

    var res = testReadParsed(stream);
    defer res.deinit();

    try t.expectEqual(818, res.status);
    try t.expectEqual(true, res.headers.get("Content-Length") == null);
    try t.expectString("text/event-stream; charset=UTF-8", res.headers.get("Content-Type").?);
    try t.expectString("no-cache", res.headers.get("Cache-Control").?);
    try t.expectString("keep-alive", res.headers.get("Connection").?);
    try t.expectString("helloa message", res.body);
}

test "httpz: event stream sync" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /test/streamsync HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    try w.flush();

    var res = testReadParsed(stream);
    defer res.deinit();

    try t.expectEqual(818, res.status);
    try t.expectEqual(true, res.headers.get("Content-Length") == null);
    try t.expectString("text/event-stream; charset=UTF-8", res.headers.get("Content-Type").?);
    try t.expectString("no-cache", res.headers.get("Cache-Control").?);
    try t.expectString("keep-alive", res.headers.get("Connection").?);
    try t.expectString("helloa sync message", res.body);
}

test "httpz: keepalive" {
    const stream = testStream(5993);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /api/v2/users/9001 HTTP/1.1\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 200 \r\nContent-Length: 20\r\n\r\nversion=v2,user=9001", testReadAll(stream, &buf));

    try w.writeAll("GET /api/v2/users/123 HTTP/1.1\r\n\r\n");
    try w.flush();
    try t.expectString("HTTP/1.1 200 \r\nContent-Length: 19\r\n\r\nversion=v2,user=123", testReadAll(stream, &buf));
}

test "httpz: route data" {
    const stream = testStream(5992);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /test/route_data HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    try w.flush();

    var res = testReadParsed(stream);
    defer res.deinit();
    try res.expectJson(.{ .power = 12345 });
}

test "httpz: keepalive with explicit write" {
    const stream = testStream(5993);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /write/9001 HTTP/1.1\r\n\r\n");
    try w.flush();

    var buf: [1000]u8 = undefined;
    try t.expectString("HTTP/1.1 200 \r\nContent-Length: 47\r\n\r\n{\"state\":3,\"method\":\"GET\",\"path\":\"/write/9001\"}", testReadAll(stream, &buf));

    try w.writeAll("GET /write/123 HTTP/1.1\r\n\r\n");
    try w.flush();
    try t.expectString("HTTP/1.1 200 \r\nContent-Length: 46\r\n\r\n{\"state\":3,\"method\":\"GET\",\"path\":\"/write/123\"}", testReadAll(stream, &buf));
}

test "httpz: request in chunks" {
    const stream = testStream(5993);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /api/v2/use");
    try w.flush();
    try t.io.sleep(.fromMilliseconds(10), .awake);
    try w.writeAll("rs/11 HTTP/1.1\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 200 \r\nContent-Length: 18\r\n\r\nversion=v2,user=11", testReadAll(stream, &buf));
}

test "httpz: writer re-use" {
    defer t.reset();

    const stream = testStream(5996);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;

    var expected: [10]TestUser = undefined;

    var buf: [100]u8 = undefined;
    for (0..10) |i| {
        expected[i] = .{
            .id = try std.fmt.allocPrint(t.arena.allocator(), "id-{d}", .{i}),
            .power = i,
        };
        try w.writeAll(try std.fmt.bufPrint(&buf, "GET /test/writer?count={d} HTTP/1.1\r\nContent-Length: 0\r\n\r\n", .{i + 1}));
        try w.flush();

        var res = testReadParsed(stream);
        defer res.deinit();

        try res.expectJson(.{ .data = expected[0 .. i + 1] });
    }
}

test "httpz: custom dispatch without action context" {
    const stream = testStream(5994);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET / HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    try w.flush();

    var buf: [200]u8 = undefined;
    try t.expectString("HTTP/1.1 200 \r\nContent-Type: application/json; charset=UTF-8\r\ndstate: 10\r\ndispatch: TestHandlerDispatch\r\nContent-Length: 12\r\n\r\n{\"state\":10}", testReadAll(stream, &buf));
}

test "httpz: custom dispatch with action context" {
    const stream = testStream(5995);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /?name=teg HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    try w.flush();

    var buf: [200]u8 = undefined;
    try t.expectString("HTTP/1.1 200 \r\nContent-Type: application/json; charset=UTF-8\r\ndstate: 20\r\ndispatch: TestHandlerDispatchContext\r\nContent-Length: 12\r\n\r\n{\"other\":30}", testReadAll(stream, &buf));
}

test "httpz: custom handle" {
    const stream = testStream(5997);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /whatever?name=teg HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    try w.flush();

    var buf: [100]u8 = undefined;
    try t.expectString("HTTP/1.1 200 \r\nContent-Length: 9\r\n\r\nhello teg", testReadAll(stream, &buf));
}

test "httpz: request body reader" {
    {
        // no body
        const stream = testStream(5992);
        defer stream.close(t.io);

        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;

        try w.writeAll("GET /test/req_reader HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
        try w.flush();

        var res = testReadParsed(stream);
        defer res.deinit();
        try res.expectJson(.{ .length = 0 });
    }

    {
        // small body
        const stream = testStream(5992);
        defer stream.close(t.io);

        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;

        try w.writeAll("GET /test/req_reader HTTP/1.1\r\nContent-Length: 4\r\n\r\n123z");
        try w.flush();

        var res = testReadParsed(stream);
        defer res.deinit();
        try res.expectJson(.{ .length = 4 });
    }

    comptime var length = 4043;
    {
        // medium body
        const stream = testStream(5992);
        defer stream.close(t.io);

        var writer = stream.writer(t.io, &.{});
        const w = &writer.interface;

        try w.writeAll(std.fmt.comptimePrint("GET /test/req_reader HTTP/1.1\r\nContent-Length: {d}\r\n\r\n" ++ @as([length]u8, @splat('a')), .{length}));
        try w.flush();

        var res = testReadParsed(stream);
        defer res.deinit();
        try res.expectJson(.{ .length = length });
    }

    var r = t.getRandom();
    const random = r.random();
    length = 20000;

    // a bit of fuzzing
    for (0..10) |_| {
        const stream = testStream(5992);
        defer stream.close(t.io);

        var buf: [1024]u8 = undefined;
        var writer = stream.writer(t.io, &buf);
        const w = &writer.interface;

        var req: []const u8 = std.fmt.comptimePrint("GET /test/req_reader HTTP/1.1\r\nContent-Length: {d}\r\n\r\n" ++ @as([length]u8, @splat('a')), .{length});
        while (req.len > 0) {
            const len = random.uintAtMost(usize, req.len - 1) + 1;
            try w.writeAll(req[0..len]);
            try t.io.sleep(.fromMilliseconds(2), .awake);
            req = req[len..];
        }

        try w.flush();

        var res = testReadParsed(stream);
        defer res.deinit();
        try res.expectJson(.{ .length = length });
    }
}

test "websocket: invalid request" {
    const stream = testStream(5998);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /ws HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    try w.flush();

    var res = testReadParsed(stream);
    defer res.deinit();
    try t.expectString("invalid websocket", res.body);
}

test "websocket: upgrade" {
    const stream = testStream(5998);
    defer stream.close(t.io);
    var writer = stream.writer(t.io, &.{});
    const w = &writer.interface;
    try w.writeAll("GET /ws HTTP/1.1\r\nContent-Length: 0\r\n");
    try w.writeAll("upgrade: WEBsocket\r\n");
    try w.writeAll("Sec-Websocket-verSIon: 13\r\n");
    try w.writeAll("ConnectioN: abc,upgrade,123\r\n");
    try w.writeAll("SEC-WEBSOCKET-KeY: a-secret-key\r\n\r\n");
    try w.flush();

    var res = testReadHeader(stream);
    defer res.deinit();
    try t.expectEqual(101, res.status);
    try t.expectString("websocket", res.headers.get("Upgrade").?);
    try t.expectString("upgrade", res.headers.get("Connection").?);
    try t.expectString("55eM2SNGu+68v5XXrr982mhPFkU=", res.headers.get("Sec-Websocket-Accept").?);

    try w.writeAll(&websocket.frameText("over 9000!"));

    // https://github.com/karlseguin/http.zig/pull/188
    try w.flush();
    try t.io.sleep(.fromMilliseconds(5), .awake);

    try w.writeAll(&websocket.frameText("close"));
    try w.flush();

    var pos: usize = 0;
    var buf: [100]u8 = undefined;
    var wait_count: usize = 0;

    while (pos < 16) {
        const n = posix.read(stream.socket.handle, buf[pos..]) catch |err| switch (err) {
            error.WouldBlock => {
                if (wait_count == 100) {
                    break;
                }
                wait_count += 1;
                try t.io.sleep(.fromMilliseconds(1), .awake);
                continue;
            },
            else => return err,
        };
        if (n == 0) {
            break;
        }
        pos += n;
    }
    try t.expectEqual(16, pos);
    try t.expectEqual(129, buf[0]);
    try t.expectEqual(10, buf[1]);
    try t.expectString("over 9000!", buf[2..12]);
    try t.expectString(&.{ 136, 2, 3, 232 }, buf[12..16]);
}

// Stress test: multiple concurrent websocket clients sending many messages each.
// Run repeatedly (e.g. zig build test -Dtest-filter="websocket: stress" or run 50x)
// to verify no race in reader.done() / allocator free when using thread pool.
test "websocket: stress" {
    if (force_blocking) return; // non-blocking mode only (thread pool)
    const num_clients = 8;
    const messages_per_client = 150;

    // When run with -Dtest-filter="websocket: stress", tests:beforeAll may not run,
    // so nothing is listening on 5998. Wait for port and start our own server if needed.
    var stress_server: ?Server(TestWebsocketHandler) = null;
    var stress_listen_thread: ?Thread = null;
    testing.waitForPort(5998) catch {
        stress_server = try Server(TestWebsocketHandler).init(t.io, t.allocator, .{ .address = .localhost(5998) }, TestWebsocketHandler{});
        var router = try stress_server.?.router(.{});
        router.get("/ws", TestWebsocketHandler.upgrade, .{});
        stress_listen_thread = try stress_server.?.listenInNewThread();
        try testing.waitForPort(5998);
    };
    defer if (stress_server) |*srv| {
        srv.stop();
        if (stress_listen_thread) |thrd| thrd.join();
        srv.deinit();
    };

    var threads: [num_clients]Thread = undefined;
    for (0..num_clients) |i| {
        threads[i] = Thread.spawn(.{}, struct {
            fn run(_: usize) void {
                const stream = testStream(5998);
                defer stream.close(t.io);

                var writer = stream.writer(t.io, &.{});
                const w = &writer.interface;
                w.writeAll("GET /ws HTTP/1.1\r\nContent-Length: 0\r\n") catch return;
                w.writeAll("upgrade: WEBsocket\r\n") catch return;
                w.writeAll("Sec-Websocket-verSIon: 13\r\n") catch return;
                w.writeAll("ConnectioN: upgrade\r\n") catch return;
                w.writeAll("SEC-WEBSOCKET-KeY: a-secret-key\r\n\r\n") catch return;
                w.flush() catch return;

                var buf: [1024]u8 = undefined;
                var pos: usize = 0;

                while (!std.mem.endsWith(u8, buf[0..pos], "\r\n\r\n")) {
                    if (pos >= buf.len) {
                        return;
                    }
                    const n = posix.read(stream.socket.handle, buf[pos..]) catch return;
                    if (n == 0) {
                        return;
                    }
                    pos += n;
                }
                if (pos < 12 or !std.mem.startsWith(u8, buf[0..12], "HTTP/1.1 101")) return;

                for (0..messages_per_client) |_| {
                    const frame = websocket.frameText("stress");
                    w.writeAll(&frame) catch return;
                }
                w.writeAll(&websocket.frameText("close")) catch return;
                w.flush() catch return;
            }
        }.run, .{i}) catch return;
    }
    for (&threads) |*th| th.join();
}

test "FallbackAllocator: failed resize leaves allocation valid" {
    var thread_buf: [1024]u8 = undefined;
    var req_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer req_arena.deinit();

    var fba = FixedBufferAllocator.init(&thread_buf);
    var fb = FallbackAllocator{
        .fba = &fba,
        .fallback = req_arena.allocator(),
        .fixed = fba.allocator(),
    };
    const allocator = fb.allocator();

    const a = try allocator.alloc(u8, 100);
    @memset(a, 1);

    // can't grow past thread_buf, must fail AND leave `a` valid
    try t.expectEqual(false, allocator.resize(a, 2000));

    // `a` is still live, a new allocation must not alias it
    const b = try allocator.alloc(u8, 100);
    @memset(b, 2);
    try t.expectEqual(true, a.ptr != b.ptr);
    try t.expectEqual(1, a[0]);

    // an explicit free should reclaim the fba space
    allocator.free(b);
    allocator.free(a);
    const c = try allocator.alloc(u8, 800);
    try t.expectEqual(true, fba.ownsPtr(c.ptr));
}

test "FallbackAllocator: nested arena survives node resize failure" {
    // Simulates a handler that creates its own arena on top of req.arena
    // while the response writer grows in the same allocator. The arena
    // grows its node via resize; when that fails, the node must remain
    // valid or its header gets overwritten by subsequent allocations.
    var thread_buf: [2048]u8 = undefined;
    var req_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer req_arena.deinit();

    var fba = FixedBufferAllocator.init(&thread_buf);
    var fb = FallbackAllocator{
        .fba = &fba,
        .fallback = req_arena.allocator(),
        .fixed = fba.allocator(),
    };
    const allocator = fb.allocator();

    var nested = std.heap.ArenaAllocator.init(allocator);
    defer nested.deinit();

    // first allocation puts an arena node in thread_buf, the second forces
    // a node resize that fails (larger than thread_buf)
    _ = try nested.allocator().alloc(u8, 64);
    _ = try nested.allocator().alloc(u8, 4096);

    // response writer keeps allocating from the same request allocator. If
    // the failed resize freed the node, this overwrites the node header and
    // nested.deinit() crashes.
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    for (0..100) |_| {
        try out.writer.writeAll("{\"key\": \"some json value written by the response writer\"}");
    }
}

test "ContentType: forX" {
    inline for (@typeInfo(ContentType).@"enum".field_names) |fname| {
        if (comptime std.mem.eql(u8, "BINARY", fname)) continue;
        if (comptime std.mem.eql(u8, "EVENTS", fname)) continue;
        try t.expectEqual(@field(ContentType, fname), ContentType.forExtension(fname));
        try t.expectEqual(@field(ContentType, fname), ContentType.forExtension("." ++ fname));
        try t.expectEqual(@field(ContentType, fname), ContentType.forFile("some_file." ++ fname));
    }
    // variations
    try t.expectEqual(ContentType.HTML, ContentType.forExtension(".htm"));
    try t.expectEqual(ContentType.JPG, ContentType.forExtension(".jpeg"));

    try t.expectEqual(ContentType.UNKNOWN, ContentType.forExtension(".spice"));
    try t.expectEqual(ContentType.UNKNOWN, ContentType.forExtension(""));
    try t.expectEqual(ContentType.UNKNOWN, ContentType.forExtension(".x"));
    try t.expectEqual(ContentType.UNKNOWN, ContentType.forFile(""));
    try t.expectEqual(ContentType.UNKNOWN, ContentType.forFile("css"));
    try t.expectEqual(ContentType.UNKNOWN, ContentType.forFile("css"));
    try t.expectEqual(ContentType.UNKNOWN, ContentType.forFile("must.spice"));
}

fn testStream(port: u16) Io.net.Stream {
    const timeout = std.mem.toBytes(posix.timeval{
        .sec = 0,
        .usec = 20_000,
    });

    const address = Io.net.IpAddress.parse("127.0.0.1", port) catch unreachable;
    const stream = address.connect(t.io, .{ .mode = .stream }) catch unreachable;
    posix.setsockopt(stream.socket.handle, posix.SOL.SOCKET, posix.SO.RCVTIMEO, &timeout) catch unreachable;
    posix.setsockopt(stream.socket.handle, posix.SOL.SOCKET, posix.SO.SNDTIMEO, &timeout) catch unreachable;
    return stream;
}

fn testReadAll(stream: Io.net.Stream, buf: []u8) []u8 {
    var pos: usize = 0;
    var blocked = false;
    while (true) {
        std.debug.assert(pos < buf.len);
        const n = posix.read(stream.socket.handle, buf[pos..]) catch |err| switch (err) {
            error.WouldBlock => {
                if (blocked) {
                    return buf[0..pos];
                }
                blocked = true;
                std.Io.sleep(t.io, .fromMilliseconds(1), .awake) catch unreachable;
                continue;
            },
            error.ConnectionResetByPeer => return buf[0..pos],
            else => @panic(@errorName(err)),
        };

        if (n == 0) {
            return buf[0..pos];
        }
        pos += n;
        blocked = false;
    }
    unreachable;
}

fn testReadParsed(stream: Io.net.Stream) testing.Testing.Response {
    var buf: [4096]u8 = undefined;
    const data = testReadAll(stream, &buf);
    return testing.parse(data) catch unreachable;
}

fn testReadHeader(stream: Io.net.Stream) testing.Testing.Response {
    var pos: usize = 0;
    var blocked = false;
    var buf: [1024]u8 = undefined;
    var reader = stream.reader(t.io, &.{});
    const r = &reader.interface;
    while (true) {
        std.debug.assert(pos < buf.len);
        var vecs: [1][]u8 = .{buf[pos..]};
        const n = r.readVec(&vecs) catch |err|
            switch (err) {
                error.ReadFailed => {
                    if (reader.err) |e| {
                        switch (e) {
                            // @ZIG016
                            // error.WouldBlock => {
                            //     if (blocked) unreachable;
                            //     blocked = true;
                            //     std.Thread.sleep(std.time.ns_per_ms);
                            //     continue;
                            // },
                            else => @panic(@errorName(e)),
                        }
                    }
                    @panic(@errorName(err));
                },
                error.EndOfStream => 0,
            };

        if (n == 0) unreachable;

        pos += n;
        if (std.mem.endsWith(u8, buf[0..pos], "\r\n\r\n")) {
            return testing.parse(buf[0..pos]) catch unreachable;
        }
        blocked = false;
    }
    unreachable;
}

const TestUser = struct {
    id: []const u8,
    power: usize,
};

// simulates having a void handler, but keeps the test actions organized within
// this namespace.
const TestDummyHandler = struct {
    const RouteData = struct {
        power: usize,
    };

    fn fail(_: *Request, _: *Response) !void {
        return error.Failure;
    }

    fn reqQuery(req: *Request, res: *Response) !void {
        res.status = 200;
        const query = try req.query();
        res.body = query.get("fav").?;
    }

    fn method(req: *Request, res: *Response) !void {
        try res.json(.{ .method = req.method, .string = req.method_string }, .{});
    }

    fn chunked(_: *Request, res: *Response) !void {
        res.header("Over", "9000!");
        res.status = 200;
        try res.chunk("Chunk 1");
        try res.chunk("and another chunk");
    }

    fn jsonRes(_: *Request, res: *Response) !void {
        res.setStatus(.created);
        try res.json(.{ .over = 9000, .teg = "soup" }, .{});
    }

    fn echoBody(req: *Request, res: *Response) !void {
        res.status = 200;
        res.body = req.body() orelse "";
    }

    fn routeData(req: *Request, res: *Response) !void {
        const rd: *const RouteData = @ptrCast(@alignCast(req.route_data.?));
        try res.json(.{ .power = rd.power }, .{});
    }

    fn eventStream(_: *Request, res: *Response) !void {
        res.status = 818;
        try res.startEventStream(StreamContext{ .data = "hello" }, StreamContext.handle);
    }

    fn eventStreamSync(_: *Request, res: *Response) !void {
        res.status = 818;
        const stream = try res.startEventStreamSync();
        var w = stream.writer(res.conn.io, &.{});
        w.interface.writeAll("hello") catch unreachable;
        w.interface.writeAll("a sync message") catch unreachable;
    }

    fn reqReader(req: *Request, res: *Response) !void {
        var reader = try req.reader(2000);

        var l: usize = 0;
        var buf: [1024]u8 = undefined;
        while (true) {
            const n = try reader.read(&buf);
            if (n == 0) {
                break;
            }
            if (req.body_len > 10 and std.mem.indexOfNonePos(u8, buf[0..n], 0, "a") != null) {
                return error.InvalidData;
            }
            l += n;
        }
        return res.json(.{ .length = l }, .{});
    }

    const StreamContext = struct {
        data: []const u8,

        fn handle(self: StreamContext, stream: Io.net.Stream) void {
            var writer = stream.writer(t.io, &.{});
            const w = &writer.interface;
            w.writeAll(self.data) catch unreachable;
            w.writeAll("a message") catch unreachable;
            w.flush() catch unreachable;
        }
    };

    fn routeSpecificDispacthcer(action: Action(void), req: *Request, res: *Response) !void {
        res.header("dispatcher", "test-dispatcher-1");
        return action(req, res);
    }

    fn dispatchedAction(_: *Request, res: *Response) !void {
        const writer = res.writer();
        return writer.writeAll("action");
    }

    fn middlewares(req: *Request, res: *Response) !void {
        return res.json(.{
            .v1 = TestMiddleware.value1(req),
            .v2 = TestMiddleware.value2(req),
        }, .{});
    }

    // called by the re-use server, but put here because, like the default server
    // this is a handler-less server
    fn reuseWriter(req: *Request, res: *Response) !void {
        res.status = 200;
        const query = try req.query();
        const count = try std.fmt.parseInt(u16, query.get("count").?, 10);

        var data = try res.arena.alloc(TestUser, count);
        for (0..count) |i| {
            data[i] = .{
                .id = try std.fmt.allocPrint(res.arena, "id-{d}", .{i}),
                .power = i,
            };
        }
        return res.json(.{ .data = data }, .{});
    }
};

const TestHandlerDefaultDispatch = struct {
    state: usize,

    fn dispatch2(h: *TestHandlerDefaultDispatch, action: Action(*TestHandlerDefaultDispatch), req: *Request, res: *Response) !void {
        res.header("dispatcher", "test-dispatcher-2");
        return action(h, req, res);
    }

    fn dispatch3(h: *TestHandlerDefaultDispatch, action: Action(*TestHandlerDefaultDispatch), req: *Request, res: *Response) !void {
        res.header("dispatcher", "test-dispatcher-3");
        return action(h, req, res);
    }

    fn echo(h: *TestHandlerDefaultDispatch, req: *Request, res: *Response) !void {
        return res.json(.{
            .state = h.state,
            .method = @tagName(req.method),
            .path = req.url.path,
        }, .{});
    }

    fn echoWrite(h: *TestHandlerDefaultDispatch, req: *Request, res: *Response) !void {
        const json_writer = std.json.fmt(.{
            .state = h.state,
            .method = @tagName(req.method),
            .path = req.url.path,
        }, .{});

        var aw: std.Io.Writer.Allocating = .init(res.arena);
        try json_writer.format(&aw.writer);

        res.body = aw.written();
        return res.write();
    }

    fn params(_: *TestHandlerDefaultDispatch, req: *Request, res: *Response) !void {
        const args = .{ req.param("version").?, req.param("UserId").? };
        res.body = try std.fmt.allocPrint(req.arena, "version={s},user={s}", args);
    }

    fn headers(h: *TestHandlerDefaultDispatch, req: *Request, res: *Response) !void {
        res.header("state", try std.fmt.allocPrint(res.arena, "{d}", .{h.state}));
        res.header("Echo", req.header("header-name").?);
        res.header("other", "test-value");
    }

    fn clBody(_: *TestHandlerDefaultDispatch, req: *Request, res: *Response) !void {
        res.header("Echo-Body", req.body().?);
    }

    fn fail(_: *TestHandlerDefaultDispatch, _: *Request, _: *Response) !void {
        return error.TestUnhandledError;
    }

    pub fn notFound(h: *TestHandlerDefaultDispatch, _: *Request, res: *Response) !void {
        res.status = 404;
        res.header("state", try std.fmt.allocPrint(res.arena, "{d}", .{h.state}));
        res.body = "where lah?";
    }

    pub fn uncaughtError(h: *TestHandlerDefaultDispatch, _: *Request, res: *Response, err: anyerror) void {
        res.status = 500;
        res.header("state", std.fmt.allocPrint(res.arena, "{d}", .{h.state}) catch unreachable);
        res.header("err", @errorName(err));
        res.body = "#/why/arent/tags/hierarchical";
    }
};

const TestHandlerDispatch = struct {
    state: usize,

    pub fn dispatch(self: *TestHandlerDispatch, action: Action(*TestHandlerDispatch), req: *Request, res: *Response) !void {
        res.header("dstate", try std.fmt.allocPrint(res.arena, "{d}", .{self.state}));
        res.header("dispatch", "TestHandlerDispatch");
        return action(self, req, res);
    }

    fn root(h: *TestHandlerDispatch, _: *Request, res: *Response) !void {
        return res.json(.{ .state = h.state }, .{});
    }
};

const TestHandlerDispatchContext = struct {
    state: usize,

    const ActionContext = struct {
        other: usize,
    };

    pub fn dispatch(self: *TestHandlerDispatchContext, action: Action(*ActionContext), req: *Request, res: *Response) !void {
        res.header("dstate", try std.fmt.allocPrint(res.arena, "{d}", .{self.state}));
        res.header("dispatch", "TestHandlerDispatchContext");
        var action_context = ActionContext{ .other = self.state + 10 };
        return action(&action_context, req, res);
    }

    pub fn root(a: *const ActionContext, _: *Request, res: *Response) !void {
        return res.json(.{ .other = a.other }, .{});
    }
};

const TestHandlerHandle = struct {
    pub fn handle(_: TestHandlerHandle, req: *Request, res: *Response) void {
        const query = req.query() catch unreachable;
        const writer = res.writer();
        writer.print("hello {s}", .{query.get("name") orelse "world"}) catch unreachable;
    }
};

const TestWebsocketHandler = struct {
    pub const WebsocketHandler = struct {
        ctx: u32,
        conn: *websocket.Conn,

        pub fn init(conn: *websocket.Conn, ctx: u32) !WebsocketHandler {
            return .{
                .ctx = ctx,
                .conn = conn,
            };
        }

        pub fn afterInit(self: *WebsocketHandler, ctx: u32) !void {
            try t.expectEqual(self.ctx, ctx);
        }

        pub fn clientMessage(self: *WebsocketHandler, data: []const u8) !void {
            if (std.mem.eql(u8, data, "close")) {
                self.conn.close(.{}) catch {};
                return;
            }
            try self.conn.write(data);
        }
    };

    pub fn upgrade(_: TestWebsocketHandler, req: *Request, res: *Response) !void {
        if (try upgradeWebsocket(WebsocketHandler, req, res, 9001) == false) {
            res.status = 500;
            res.body = "invalid websocket";
        }
    }
};

const TestMiddleware = struct {
    const Config = struct {
        id: i32,
    };

    allocator: Allocator,
    v1: []const u8,
    v2: []const u8,

    fn init(config: TestMiddleware.Config, mc: MiddlewareConfig) !TestMiddleware {
        return .{
            .allocator = mc.allocator,
            .v1 = try std.fmt.allocPrint(mc.arena, "tm1-{d}", .{config.id}),
            .v2 = try std.fmt.allocPrint(mc.allocator, "tm2-{d}", .{config.id}),
        };
    }

    pub fn deinit(self: *const TestMiddleware) void {
        self.allocator.free(self.v2);
    }

    fn value1(req: *const Request) []const u8 {
        const v: [*]u8 = @ptrCast(req.middlewares.get("text_middleware_1").?);
        return v[0..7];
    }

    fn value2(req: *const Request) []const u8 {
        const v: [*]u8 = @ptrCast(req.middlewares.get("text_middleware_2").?);
        return v[0..7];
    }

    fn execute(self: *const TestMiddleware, req: *Request, _: *Response, executor: anytype) !void {
        try req.middlewares.put("text_middleware_1", (try req.arena.dupe(u8, self.v1)).ptr);
        try req.middlewares.put("text_middleware_2", (try req.arena.dupe(u8, self.v2)).ptr);
        return executor.next();
    }
};
