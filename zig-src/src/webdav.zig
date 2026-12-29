//! WebDAV server, mounted at `/dav`.
//!
//! Maps the WebDAV method set onto the existing `driver.Driver` vtable so the
//! nine drivers are served over WebDAV exactly as they are over the JSON API:
//!
//!   PROPFIND  -> list / details        (multistatus XML response)
//!   GET/HEAD  -> link                   (stream local files / proxy remote)
//!   PUT       -> put
//!   MKCOL     -> makeDir
//!   DELETE    -> details + remove
//!   MOVE      -> move / rename          (same-storage; cross-storage unsupported)
//!   COPY      -> link + put             (files only; directory copy unsupported)
//!   OPTIONS   -> DAV: 1 capability advertisement
//!
//! LOCK/UNLOCK/PROPPATCH are answered with 501 (PROPPATCH) or 405 (LOCK): this
//! build targets rclone, Cyberduck and the OpenList frontend's "mount as
//! WebDAV" feature, none of which require locking. Windows Explorer's MiniRedir
//! does send LOCK but falls back to unlocked access, so browsing still works.
//!
//! Authentication: WebDAV clients speak HTTP Basic. We validate the credential
//! against the single admin account (`admin_user` / `admin_hash`), exactly as
//! `/api/auth/login` does — there is no separate WebDAV password in this
//! single-admin build.
//!
//! ⚠️ `admin_hash` is **not** a bare SHA-256 of the password: it is Go's
//! `model.TwoHashPwd` = `sha256(sha256(pw + "-" + StaticHashSalt) + "-" +
//! salt)` (see `auth_mod.twoHashPwd` and the `admin_hash` doc comment in api.zig).
//! Comparing `sha256(pw)` against it can never succeed — that was a real bug
//! (every WebDAV client got a 401) until the e2e regression caught it
//! 2026-10-16. The JSON login path was always right; this path now shares the
//! same helper.

const std = @import("std");
const model = @import("model.zig");
const driver = @import("driver.zig");
const http = @import("http.zig");
const urlmod = @import("util/url.zig");
const cookiejar = @import("cookiejar.zig");
const log = @import("log.zig");
const rt = @import("rt.zig");
const Buf = @import("util/buf.zig").Buf;
const List = @import("util/buf.zig").List;
const api = @import("api.zig");
const download_mod = @import("download.zig");
const auth_mod = @import("auth.zig");
const client_mod = @import("client.zig");
const App = api.App;

const eql = std.mem.eql;

const Depth = enum { zero, one, infinity };

// INCIDENT 2026-12-17：Depth:infinity 曾把整棵目录树物化到请求级 arena，
// RSS 6.8MB → 181MB 后触发整机重启（512MB 无 swap + panic_on_oom=1）。
// 现在 infinity 走流式（见 propfindStream），每层目录用独立、可释放的 arena，
// 并受这两道硬预算约束 —— 防止病态树（超深链/超多条目）把 CPU/内存耗死。
// 正常网盘目录远低于此；超限会截断并在 XML 里插入 507 标记 + 告警日志。
const PROPFIND_MAX_DEPTH: usize = 32;
const PROPFIND_MAX_ENTRIES: usize = 50_000;

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

pub fn handle(app: *App, req: *http.Request, res: *http.Response) !void {
    // Go `WebDAVAuth`（server/webdav.go:86-90）：拿不到凭据时 **OPTIONS 会被
    // 放行**（以 guest 身份继续），能力探测因此不需要鉴权。其余方法一律 401。
    if (eql(u8, req.method, "OPTIONS")) return options(app, req, res);

    // Go `WebDAVAuth`（server/webdav.go:52-66）：**WebDAV 与 /api 登录共用同一份
    // 失败计数**。以前这里只校验凭据、不计数，于是 `/dav` 成了整套限速的后门 ——
    // `curl -u admin:猜 /dav/` 可以无限次试，5 次锁定形同虚设；而且每次失败都要
    // 跑一遍 `twoHashPwd`（双层加盐），等于白送一个 CPU 放大面。
    const peer = req.peer_ip;
    if (!auth_mod.authThrottleAllow(peer)) {
        // 锁定期内**每个请求**都会走到这里：keep-alive 单连接一秒能刷出成百
        // 上千条日志，而 `log.warn` 每条都要过全局日志锁 + 落 stderr —— 生产
        // 在光猫上由 supervisor 收进闪存，高频扫描日增 GB 级日志能直接写穿
        // 小容量 flash。锁定**进入**的那一下在 `auth_mod` 的 recordFailure 里告警一次
        // （带来源），这里只留 debug。
        log.debug("webdav: auth refused — account locked (from {s})", .{
            if (peer.len == 0) "unknown" else peer,
        });
        res.setStatus(429); // Go 这里只有 `c.Status(429)`，正文为空
        return;
    }

    switch (try checkBasic(app, req)) {
        .ok => {},
        .missing => {
            // **没带凭据不算失败**：Go 的 `LoginCache.Set(ip, count+1)` 只在凭据
            // 比对失败的分支里执行（`!ok` 分支直接 401）。不区分的话，任何扫描器
            // 随手发一个不带 Authorization 的 PROPFIND 就能把管理员锁 5 分钟。
            try rejectBasic(res);
            return;
        },
        .invalid => {
            auth_mod.authThrottleFailure(peer);
            try rejectBasic(res);
            return;
        },
    }
    auth_mod.authThrottleSuccess(peer);

    const m = req.method;
    if (eql(u8, m, "PROPFIND")) return propfind(app, req, res);
    // Go `ServeHTTP`（webdav.go:64）：GET / HEAD / **POST** 三个方法进同一个
    // `handleGetHeadPost`（POST 是若干下载器用来带参数取文件的写法）。
    if (eql(u8, m, "GET") or eql(u8, m, "HEAD") or eql(u8, m, "POST")) {
        return getOrHead(app, req, res, eql(u8, m, "HEAD"));
    }
    if (eql(u8, m, "PUT")) return put(app, req, res);
    if (eql(u8, m, "MKCOL")) return mkcol(app, req, res);
    if (eql(u8, m, "DELETE")) return delete(app, req, res);
    if (eql(u8, m, "COPY")) return copy(app, req, res);
    if (eql(u8, m, "MOVE")) return move(app, req, res);
    if (eql(u8, m, "PROPPATCH")) return proppatch(req, res);
    // LOCK / UNLOCK 以及其它未注册方法。
    //
    // 上游真的实现了 LOCK/UNLOCK（内存锁系统），本工程没有锁，所以一律 405
    // 并列出真实支持的方法集 —— 客户端（含 Windows MiniRedir）会自行降级为
    // 无锁访问，浏览不受影响。
    res.setStatus(405);
    try res.set("Allow", "OPTIONS,GET,HEAD,POST,PUT,DELETE,MKCOL,PROPFIND,COPY,MOVE,PROPPATCH");
    try res.set("Content-Type", "text/plain; charset=utf-8");
    try res.write("Method Not Allowed");
}

/// Go `handleOptions`（server/webdav/webdav.go:195-219）。
///
/// 三件事与之前的写法不同：
///  1. `Allow` 是**动态的**（按目标存在与否 + 是目录还是文件给出三套值）；
///     拿不到条目时用的是「还不存在的文件」那一套。
///  2. `DAV` 是 `"1, 2"`（RFC 4918 的 Class 2 = 支持 LOCK，因为上游有锁系统）
///     —— 以前只发 `"1"`。
///  3. 带 `MS-Author-Via: DAV`：Windows 的 Web Client（MiniRedir）靠这个头
///     决定要不要把该位置当 WebDAV 共享打开，缺了它资源管理器会退化成
///     「只读的 Web 文件夹」。
pub fn options(app: *App, req: *http.Request, res: *http.Response) !void {
    const a = req.arena;
    const vpath = vpathOf(req.path);
    var allow: []const u8 = "OPTIONS, LOCK, PUT, MKCOL";
    var is_dir = false;
    var known = false;
    if (eql(u8, vpath, "/")) {
        // 虚拟根本身就是个集合
        is_dir = true;
        known = true;
    } else if (app.resolve(vpath)) |r| {
        var ctx = driver.Ctx{ .alloc = a, .tag = r.mount.mount_path };
        if (r.mount.driver.details(&ctx, r.rel)) |f| {
            is_dir = f.is_dir;
            known = true;
        } else |_| {}
    }
    if (known) {
        allow = if (is_dir)
            "OPTIONS, LOCK, DELETE, PROPPATCH, COPY, MOVE, UNLOCK, PROPFIND"
        else
            "OPTIONS, LOCK, GET, HEAD, POST, DELETE, PROPPATCH, COPY, MOVE, UNLOCK, PROPFIND, PUT";
    }
    try res.set("Allow", allow);
    try res.set("DAV", "1, 2");
    try res.set("MS-Author-Via", "DAV");
}

/// Go `handleProppatch`（webdav.go:796-844）：本工程不存死属性，直接回一个
/// 空的 207（上游会为每个属性回 200 `<D:propstat>`，语义等价）。
fn proppatch(req: *http.Request, res: *http.Response) !void {
    var out = Buf.init(req.arena);
    try out.append("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<D:multistatus xmlns:D=\"DAV:\"/>\n");
    res.setStatus(207);
    try res.set("Content-Type", "text/xml; charset=utf-8");
    try res.write(out.slice());
}

// ---------------------------------------------------------------------------
// PROPFIND
// ---------------------------------------------------------------------------

fn propfind(app: *App, req: *http.Request, res: *http.Response) !void {
    const a = req.arena;
    const vpath = vpathOf(req.path);
    // Go `handlePropfind`（webdav.go:741-747）：**没带 Depth 时默认是
    // infinity**（不是 1），带了非法值则是 400。以前本实现默认 1 且不校验，
    // 于是 `Depth: 2` 这种请求会静默按 1 处理。
    const depth = parseDepth(req.header("Depth")) orelse {
        res.setStatus(400);
        try res.set("Content-Type", "text/plain; charset=utf-8");
        try res.write("Bad Request");
        return;
    };

    // INCIDENT 2026-12-17：infinity 不再整树物化，改走流式响应。
    // 关键点：stream.read 回调在 writeResponse 里执行，那时请求 arena 还活着
    // （http.zig 的 defer arena.deinit 在 writeResponse 之后），所以 stream 状态
    // 可以挂在 req.arena 上；而每层目录的 driver.list 结果用**独立的可释放
    // arena**（app.alloc = GPA），emit 完即 deinit，内存不随树大小累积。
    if (depth == .infinity) return propfindInfinity(app, req, res, vpath);

    var out = Buf.init(a);
    try out.append("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n");
    try out.append("<D:multistatus xmlns:D=\"DAV:\">\n");

    if (eql(u8, vpath, "/")) {
        try writeColEntry(a, &out, "/", "");
        if (depth != .zero) try writeRootChildren(app, a, &out, depth);
    } else {
        const r = app.resolve(vpath) orelse return webdavStatus(res, 404);
        var ctx = driver.Ctx{ .alloc = a, .tag = r.mount.mount_path };
        // Go `handlePropfind`（webdav.go:734-740）：fs.Get 失败时 404 / 405，
        // 但 `ServeHTTP`（webdav.go:85-88）对 PROPFIND 又统一改写成 **404**
        // —— 注释写明「对客户端把它当空目录」。
        const f = r.mount.driver.details(&ctx, r.rel) catch return webdavStatus(res, 404);
        if (f.is_dir) {
            try writeColEntry(a, &out, vpath, f.name);
            if (depth != .zero) try walkDir(app, a, &out, vpath, depth);
        } else {
            try writeObjEntry(a, &out, vpath, .{
                .name = f.name,
                .size = f.size,
                .is_dir = f.is_dir,
                .modified = f.modified,
                .created = f.created,
                .sign = f.sign,
                .thumb = f.thumb,
                .hash_info = f.hash_info,
            });
        }
    }

    try out.append("</D:multistatus>\n");
    res.setStatus(207);
    try res.set("DAV", "1");
    try res.set("Content-Type", "text/xml; charset=utf-8");
    try res.write(out.slice());
}

// ---------------------------------------------------------------------------
// Depth: infinity —— 流式 + 逐层 arena + 硬预算（INCIDENT 2026-12-17）
//
// 为什么不用 walkDir 递归：递归时每层的 driver.list 结果、davHref 分配、XML
// 片段全部挂在同一个请求级 arena 上，只有请求结束才释放 —— 整棵树驻留内存，
// 实测 6.8MB → 181MB → 整机重启。这里改成 pull 式 state machine：
//
//   * writeResponse 每拉一个 chunk 才调用 streamRead，客户端断开 → writeAll
//     报错 → 不再拉 -> 遍历自然停止（不需要显式"取消"信号）。
//   * 每层目录一个 ArenaAllocator(app.alloc=GPA)，emit 完该层就 deinit，
//     内存峰值 ≈ 单个最大目录的清单，与树总大小无关。
//   * 待遍历目录用显式队列（不是调用栈），配合深度/条目硬预算，病态树不会
//     无限展开；超限插入 507 标记并告警，而不是静默截断。
// ---------------------------------------------------------------------------

const InfinityState = struct {
    app: *App,
    /// 请求级 arena：只放状态结构 + 待办队列的 vpath 拷贝 + 当前条目的
    /// XML 暂存（单条 ~KB 级），体积极小且与树大小无关。
    arena: std.mem.Allocator,
    queue: List(Pending),
    queue_head: usize = 0,
    /// 当前层的独立 arena（app.alloc=GPA，可真正释放）；该层 emit 完即 deinit。
    layer: ?Layer = null,
    /// 还在排队的输出字节（XML 头 / 跨 chunk 的单条记录 / 结束标签）。
    pend: Buf,
    pend_off: usize = 0,
    phase: Phase = .header,
    entries: usize = 0,
    depth_hit: usize = 0,
    truncated: bool = false,
    marker_sent: bool = false,

    const Phase = enum { header, walk, tail, done };
    const Pending = struct { vpath: []const u8, level: usize };
    const Layer = struct {
        arena: std.heap.ArenaAllocator,
        objs: []model.Obj,
        idx: usize = 0,
        vpath: []const u8,
        level: usize,
    };
};

fn propfindInfinity(app: *App, req: *http.Request, res: *http.Response, vpath: []const u8) !void {
    const a = req.arena;
    const st = try a.create(InfinityState);
    st.* = .{
        .app = app,
        .arena = a,
        .queue = List(InfinityState.Pending).init(a),
        .pend = Buf.init(a),
    };

    // 先探根是不是目录（对齐 Depth:1 的 404 语义）；文件则退化为单条记录。
    var root_name: []const u8 = "";
    if (!eql(u8, vpath, "/")) {
        const r = app.resolve(vpath) orelse return webdavStatus(res, 404);
        var ctx = driver.Ctx{ .alloc = a, .tag = r.mount.mount_path };
        const f = r.mount.driver.details(&ctx, r.rel) catch return webdavStatus(res, 404);
        if (!f.is_dir) {
            // 单文件：infinity 与 zero 等价，普通缓冲路径即可（不涉及整树）。
            var out = Buf.init(a);
            try out.append("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<D:multistatus xmlns:D=\"DAV:\">\n");
            try writeObjEntry(a, &out, vpath, .{
                .name = f.name, .size = f.size, .is_dir = f.is_dir,
                .modified = f.modified, .created = f.created, .sign = f.sign,
                .thumb = f.thumb, .hash_info = f.hash_info,
            });
            try out.append("</D:multistatus>\n");
            res.setStatus(207);
            try res.set("DAV", "1");
            try res.set("Content-Type", "text/xml; charset=utf-8");
            try res.write(out.slice());
            return;
        }
        root_name = f.name;
    }

    // XML 头 + 根集合条目 + 各挂载的顶层条目 —— 都先在 header 阶段排队发出。
    try st.pend.append("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n");
    try st.pend.append("<D:multistatus xmlns:D=\"DAV:\">\n");
    try writeColEntry(a, &st.pend, vpath, root_name);

    if (eql(u8, vpath, "/")) {
        const mounts = app.mountsSnapshot();
        var has_root = false;
        var has_other = false;
        for (mounts) |m| {
            if (eql(u8, m.mount_path, "/")) has_root = true else has_other = true;
        }
        if (has_root and !has_other) {
            try st.queue.append(.{ .vpath = "/", .level = 1 });
        } else {
            for (mounts) |m| {
                if (eql(u8, m.mount_path, "/")) continue;
                const name = std.mem.trim(u8, m.mount_path, "/");
                const cv = try std.fmt.allocPrint(a, "/{s}", .{name});
                try writeObjEntry(a, &st.pend, cv, .{ .name = name, .is_dir = true });
                try st.queue.append(.{ .vpath = cv, .level = 1 });
            }
        }
    } else {
        try st.queue.append(.{ .vpath = vpath, .level = 1 });
    }

    res.setStatus(207);
    try res.set("DAV", "1");
    try res.set("Content-Type", "text/xml; charset=utf-8");
    res.stream = .{
        .ctx = st,
        .read = infinityRead,
        .len = null, // 未知长度 -> chunked；首字节立即发出，无需等整树
        .cleanup = infinityCleanup,
    };
}

/// pull 式生成：填满 writeResponse 的 64KiB chunk 就返回；客户端断开时
/// writeAll 抛错，循环终止，本函数不会再次被调用，遍历自然停止。
fn infinityRead(ctx: *anyopaque, out: []u8) anyerror!usize {
    const st: *InfinityState = @ptrCast(@alignCast(ctx));
    var n: usize = 0;

    while (n < out.len) {
        // 1) 先把排队的字节吐出去（可能跨多次 read 调用）。
        if (st.pend_off < st.pend.len) {
            const take = @min(out.len - n, st.pend.len - st.pend_off);
            @memcpy(out[n .. n + take], st.pend.data[st.pend_off .. st.pend_off + take]);
            n += take;
            st.pend_off += take;
            continue;
        }
        // 缓冲已空，复用容量（不释放，避免 arena 上反复分配）。
        st.pend.clearRetainingCapacity();
        st.pend_off = 0;

        switch (st.phase) {
            .done => break,

            .header => st.phase = .walk,

            .tail => {
                try st.pend.append("</D:multistatus>\n");
                st.phase = .done;
            },

            .walk => {
                // 超预算：插一条注释标记（合法 XML、客户端可忽略），再收尾。
                if (st.entries >= PROPFIND_MAX_ENTRIES or (st.queue_head >= st.queue.len and st.layer == null)) {
                    if (st.entries >= PROPFIND_MAX_ENTRIES) st.truncated = true;
                    if (!st.marker_sent) {
                        st.marker_sent = true;
                        if (st.truncated) {
                            try st.pend.append("<!-- webdav: PROPFIND infinity truncated by server budget; use Depth: 1 -->\n");
                            log.warn("webdav: PROPFIND infinity truncated at {d} entries (max {d}) / depth {d} (max {d})", .{
                                st.entries, PROPFIND_MAX_ENTRIES, st.depth_hit, PROPFIND_MAX_DEPTH,
                            });
                        }
                    }
                    st.phase = .tail;
                    continue;
                }

                // 打开下一层目录：独立 arena，emit 完立即释放。
                if (st.layer == null) {
                    const item = st.queue.data[st.queue_head];
                    st.queue_head += 1;
                    if (item.level > PROPFIND_MAX_DEPTH) {
                        st.truncated = true;
                        continue;
                    }
                    st.depth_hit = @max(st.depth_hit, item.level);
                    var arena = std.heap.ArenaAllocator.init(st.app.alloc);
                    const r = st.app.resolve(item.vpath) orelse {
                        arena.deinit();
                        continue;
                    };
                    var dctx = driver.Ctx{ .alloc = arena.allocator(), .tag = r.mount.mount_path };
                    const objs = r.mount.driver.list(&dctx, r.rel) catch {
                        arena.deinit();
                        continue;
                    };
                    st.layer = .{
                        .arena = arena,
                        .objs = objs,
                        .vpath = try st.arena.dupe(u8, item.vpath),
                        .level = item.level,
                    };
                    continue;
                }

                var layer = &st.layer.?;
                if (layer.idx >= layer.objs.len) {
                    layer.arena.deinit(); // 该层所有 list/href/date 分配一次性归还
                    st.layer = null;
                    continue;
                }

                const o = layer.objs[layer.idx];
                layer.idx += 1;

                // 每条记录的 href/httpDate/escape 挂在 layer.arena，随该层释放；
                // 只有最终 XML 字节拷进 st.pend（请求 arena，单条 ~KB）。
                const child_vpath = try urlmod.joinPath(layer.arena.allocator(), layer.vpath, o.name);
                try writeObjEntry(layer.arena.allocator(), &st.pend, child_vpath, o);
                st.entries += 1;

                if (o.is_dir) {
                    if (st.entries + st.queue.len - st.queue_head < PROPFIND_MAX_ENTRIES and
                        layer.level < PROPFIND_MAX_DEPTH)
                    {
                        const vp = try st.arena.dupe(u8, child_vpath);
                        try st.queue.append(.{ .vpath = vp, .level = layer.level + 1 });
                    } else {
                        st.truncated = true;
                    }
                }
            },
        }
    }
    return n;
}

fn infinityCleanup(ctx: *anyopaque) void {
    const st: *InfinityState = @ptrCast(@alignCast(ctx));
    if (st.layer) |*l| {
        l.arena.deinit();
        st.layer = null;
    }
}

/// The virtual root shows one entry per mount, exactly like `/api/fs/list`
/// with path "/". If the only mount is "/", its contents are listed directly.
fn writeRootChildren(app: *App, a: std.mem.Allocator, out: *Buf, depth: Depth) !void {
    // T6：mounts 可能仍在后台发布中 —— 取一次快照，后面 walkDir 也用同一份。
    const mounts = app.mountsSnapshot();
    var has_root = false;
    var has_other = false;
    for (mounts) |m| {
        if (eql(u8, m.mount_path, "/")) has_root = true else has_other = true;
    }
    if (has_root and !has_other) {
        try walkDir(app, a, out, "/", depth);
        return;
    }
    for (mounts) |m| {
        if (eql(u8, m.mount_path, "/")) continue;
        const name = std.mem.trim(u8, m.mount_path, "/");
        const cv = try std.fmt.allocPrint(a, "/{s}", .{name});
        try writeObjEntry(a, out, cv, .{ .name = name, .is_dir = true });
    }
}

/// Append `<D:response>` entries for every child of `vpath` (one directory
/// deep for `Depth.one`, recursively for `Depth.infinity`).
fn walkDir(app: *App, a: std.mem.Allocator, out: *Buf, vpath: []const u8, depth: Depth) !void {
    const r = app.resolve(vpath) orelse return;
    var ctx = driver.Ctx{ .alloc = a, .tag = r.mount.mount_path };
    const objs = r.mount.driver.list(&ctx, r.rel) catch return;
    for (objs) |o| {
        const cv = try urlmod.joinPath(a, vpath, o.name);
        try writeObjEntry(a, out, cv, o);
        if (depth == .infinity and o.is_dir) {
            try walkDir(app, a, out, cv, depth);
        }
    }
}

fn writeColEntry(a: std.mem.Allocator, out: *Buf, vpath: []const u8, name: []const u8) !void {
    // Go `handlePropfind`（webdav.go:778-781）：集合的 href 以 "/" 结尾
    // （根目录除外）。缺这个斜杠时部分客户端会把目录当成文件去 GET，
    // 拿到 405 后报「读取失败」。
    const href = try davHref(a, vpath, true);
    try out.print("  <D:response>\n    <D:href>{s}</D:href>\n", .{href});
    try out.append("    <D:propstat>\n      <D:prop>\n        <D:resourcetype><D:collection/></D:resourcetype>\n");
    const mod = cookiejar.httpDate(a, 0) catch "Thu, 01 Jan 1970 00:00:00 GMT";
    try out.print("        <D:getlastmodified>{s}</D:getlastmodified>\n", .{mod});
    try out.append("        <D:displayname>");
    try xmlEscape(out, name);
    try out.append("</D:displayname>\n      </D:prop>\n      <D:status>HTTP/1.1 200 OK</D:status>\n    </D:propstat>\n  </D:response>\n");
}

fn writeObjEntry(a: std.mem.Allocator, out: *Buf, vpath: []const u8, o: model.Obj) !void {
    const href = try davHref(a, vpath, o.is_dir);
    try out.print("  <D:response>\n    <D:href>{s}</D:href>\n", .{href});
    try out.append("    <D:propstat>\n      <D:prop>\n");
    if (o.is_dir) {
        try out.append("        <D:resourcetype><D:collection/></D:resourcetype>\n");
    } else {
        try out.append("        <D:resourcetype/>\n");
        try out.print("        <D:getcontentlength>{d}</D:getcontentlength>\n", .{o.size});
        try out.print("        <D:getcontenttype>{s}</D:getcontenttype>\n", .{download_mod.mimeFor(o.name)});
    }
    const mod = cookiejar.httpDate(a, o.modified) catch "Thu, 01 Jan 1970 00:00:00 GMT";
    try out.print("        <D:getlastmodified>{s}</D:getlastmodified>\n", .{mod});
    try out.append("        <D:displayname>");
    try xmlEscape(out, o.name);
    try out.append("</D:displayname>\n      </D:prop>\n      <D:status>HTTP/1.1 200 OK</D:status>\n    </D:propstat>\n  </D:response>\n");
}

// ---------------------------------------------------------------------------
// GET / HEAD
// ---------------------------------------------------------------------------

fn getOrHead(app: *App, req: *http.Request, res: *http.Response, is_head: bool) !void {
    const a = req.arena;
    const vpath = vpathOf(req.path);
    const r = app.resolve(vpath) orelse return webdavStatus(res, 404);
    var ctx = driver.Ctx{ .alloc = a, .tag = r.mount.mount_path };
    // Go `handleGetHeadPost`（webdav.go:242-245）：fs.Get 出错**一律** 404
    // （不区分「不存在」还是「驱动炸了」）。
    const f = r.mount.driver.details(&ctx, r.rel) catch return webdavStatus(res, 404);

    // Go webdav.go:246-253 —— 目录不是 404 而是按方法分：
    //   HEAD → 200 + `Content-Type: httpd/unix-directory` + `Content-Length: 0`
    //   （客户端靠这个判定「这是个目录，别下载」）
    //   GET/POST → 405
    // 以前本实现两种都回 404「is a directory」，浏览器挂载与 rclone 的
    // 目录嗅探因此拿到的是「不存在」而不是「不能下载」。
    if (f.is_dir) {
        if (is_head) {
            try res.set("Content-Type", "httpd/unix-directory");
            try res.set("Content-Length", "0");
            return;
        }
        return webdavStatus(res, 405);
    }

    // Go `handleGetHeadPost`（webdav.go:255-272）的两个存储级策略。它们决定
    // 的是"要不要 302 出去"，所以必须在 link / 本地 / 远程分支**之前**判定。
    //
    // ⚠ A05 的 WebDAV 半边（2026-10-18 实证，STATUS §41.6）：Go 两处都传
    //   `model.LinkArgs{Header: r.Header}`（webdav.go:257 与 :274）。**必须**
    //   把请求头交给驱动 —— 115 的直链签名是 **User-Agent 绑定**的：同一个
    //   URL 用生成时的 UA 取 = 200，换任何别的 UA = 403 `invalid signature`
    //   （设备上 Go/Zig 双侧受控实验证实）。此前 WebDAV 三处 link 都没传
    //   headers ⇒ 驱动拿到空 UA（downurl 用空 UA 签）⇒ 回源时链接头里没有
    //   UA、客户端默认 UA 补上 ⇒ 签名对不上 ⇒ **115 的 WebDAV 下载恒 403**。
    const policy = r.mount.storage.webdav_policy;
    var target: ?[]const u8 = null;
    if (download_mod.isWebdavPolicy(policy, "302_redirect")) {
        // 302 直链：不回源、不通流量，交给客户端自己去取。
        // ⚠ `link` 必须按 `redirect=true` 取：部分驱动（189/夸克）在
        // redirect 模式下才会给出可外链的那一份 URL。
        const lk = r.mount.driver.link(&ctx, r.rel, .{
            .redirect = true,
            .headers = req.headers,
        }) catch {
            return webdavStatus(res, 500);
        };
        target = lk.url;
    } else if (download_mod.isWebdavPolicy(policy, "use_proxy_url")) {
        // 302 到存储配置的 `down_proxy_url`。
        // Go `server/webdav/webdav.go:266-272`：
        //   if storage.GetStorage().WebdavProxyURL() {
        //     if url := common.GenerateDownProxyURL(...); url != "" {
        //       w.Header().Set("Cache-Control", "max-age=0, no-cache, no-store, must-revalidate")
        //       http.Redirect(w, r, url, 302); return } }
        // —— 空串（没配 down_proxy_url）就**落到下面的 native 转发**，不 500。
        //
        // ⚠ 必须调 api 层那一份忠实实现，不能在这里另拼：此前这份副本有
        // 三处与上游不符 —— ① 用 `app.jwt_secret` 签名，而 `/p/`、`/d/` 的
        // 验签走 `signKey()`（`zig.token` 优先）⇒ 两把钥匙不同，302 出去的
        // `?sign=` 必然 SignInvalid 401；② expire 硬编码 0，上游读
        // `link_expiration`；③ 编码用 `.path` 宽集，上游是 `EncodePath(true)`。
        const u = try auth_mod.generateDownProxyURL(app, a, &r.mount.storage, vpath);
        if (u.len > 0) {
            try res.set("Cache-Control", "max-age=0, no-cache, no-store, must-revalidate");
            target = u;
        }
    }
    if (target) |t| {
        try res.redirect(t, 302);
        return;
    }

    // Go webdav.go:274-278：link 失败 → 500。
    const lk = r.mount.driver.link(&ctx, r.rel, .{
        .redirect = false,
        .headers = req.headers,
    }) catch |e| {
        log.warn("webdav: link {s}: {s}", .{ vpath, @errorName(e) });
        return webdavStatus(res, 500);
    };

    const total: u64 = if (lk.local_path) |_|
        lk.local_size
    else if (lk.text) |t|
        t.len
    else
        @intCast(@max(f.size, 0));

    // 本地文件 / 内存文本 ⇒ 走 Go `common.Proxy` 里 **link 带 RangeReader**
    // 的那个分支：`attachHeader` + `net.ServeHTTP`，也就是有
    // Etag / Last-Modified / 条件请求 / Range（206+416）。
    // 远程直链 ⇒ 透明代理分支（上游头原样透传，不设 Etag）。
    if (lk.local_path != null or lk.text != null) {
        const ct: []const u8 = if (lk.text != null) "text/plain; charset=utf-8" else download_mod.mimeFor(f.name);
        const gate = try download_mod.preconditionGate(req, res, a, f, total, ct);
        if (gate.done) return;
        try res.set("Accept-Ranges", "bytes");

        const r0: download_mod.ParsedRange = if (req.header("Range")) |rh| download_mod.parseRange(rh, total) else .ignore;
        switch (if (gate.ignore_range) download_mod.ParsedRange.ignore else r0) {
            .unsatisfiable => {
                res.setStatus(416);
                try res.set("Content-Range", try std.fmt.allocPrint(a, "bytes */{d}", .{total}));
                return;
            },
            .valid => |rg| {
                if (rg.start >= total) {
                    res.setStatus(416);
                    try res.set("Content-Range", try std.fmt.allocPrint(a, "bytes */{d}", .{total}));
                    return;
                }
                res.setStatus(206);
                try res.set("Content-Range", try std.fmt.allocPrint(a, "bytes {d}-{d}/{d}", .{ rg.start, rg.end, total }));
                if (lk.local_path) |lp| {
                    const file = std.Io.Dir.cwd().openFile(rt.io(), lp, .{}) catch {
                        log.warn("webdav: open {s}: not found", .{lp});
                        return webdavStatus(res, 500);
                    };
                    download_mod.streamRange(res, a, file, rg.start, rg.end) catch return webdavStatus(res, 500);
                } else if (lk.text) |txt| {
                    try res.write(txt[rg.start .. rg.end + 1]);
                }
                return;
            },
            .ignore => {},
        }
        if (lk.local_path) |lp| {
            const file = std.Io.Dir.cwd().openFile(rt.io(), lp, .{}) catch {
                log.warn("webdav: open {s}: not found", .{lp});
                return webdavStatus(res, 500);
            };
            res.sendFile(file, total);
        } else if (lk.text) |txt| {
            try res.write(txt);
        }
        return;
    }

    // ---- 远程：透明代理（Go `common.Proxy` 的 `maps.Copy` + C-D 分支）----
    // 流式回源：只拿响应头就返回，正文由 `res.stream` 逐块从上游拉取。
    // ⚠️ 以前这里用 `pclient.send`（整份响应先进内存再写 socket）：
    //   1.2 GB 视频的 GET 在 512 MB 光猫上先把 256 MiB 上限的 Buf 翻倍
    //   （arena 不释放旧块）→ OOM → `panic_on_oom=1` 整机重启；而且首字节
    //   要等整份响应缓冲完，客户端表现为挂死 60 秒 0 字节。Range 透传也不
    //   能幸免：上游忽略 Range 回 200 时同样全量缓冲。
    //
    // Range 语义与 `/p/`（download.zig::handleDownload）对齐：解析客户端
    // Range；不可满足直接 416；有效区间归一化后透传上游。上游真回 206 时
    // 原样透传；上游忽略 Range 回 200 时由本端跳过 + 截断，流式切出窗口。
    const range_result: download_mod.ParsedRange = if (req.header("Range")) |rh|
        download_mod.parseRange(rh, total)
    else
        .ignore;
    if (range_result == .unsatisfiable) {
        res.setStatus(416);
        try res.set("Accept-Ranges", "bytes");
        try res.set("Content-Range", try std.fmt.allocPrint(a, "bytes */{d}", .{total}));
        return;
    }
    const range: ?download_mod.RangeBounds = switch (range_result) {
        .valid => |rg| rg,
        else => null,
    };

    const pclient = app.proxyClient();
    var hdrs = List(model.Header).init(a);
    for (lk.header) |h| try hdrs.append(h);
    if (range) |rg| {
        // 与 `/p/` 一致发归一化区间；原来是原样透传，但对本端切片而言
        // bytes=start-end 更可控（suffix range 已由 parseRange 换算）。
        try hdrs.append(.{ .name = "Range", .value = try std.fmt.allocPrint(a, "bytes={d}-{d}", .{ rg.start, rg.end }) });
    }

    const up = pclient.openStream(a, .{
        // Go `net.RequestHttp(ctx, r.Method, ...)`：方法照抄（HEAD 就是 HEAD），
        // 拿到响应后 `if r.Method == HEAD { return nil }` 不发正文。
        .method = req.method,
        .url = lk.url,
        .headers = hdrs.slice(),
        // N02：回源跟随 3xx，CDN 用 302 转边缘节点，不跟随就变 502。
        .follow_redirects = true,
        // 共享池不记 cookie：Cookie 已由驱动放进 lk.header（Go 同款无 Jar）。
        .use_cookies = false,
    }) catch |e| {
        log.warn("webdav: proxy {s}: {s}", .{ lk.url, @errorName(e) });
        return webdavStatus(res, 500);
    };
    if (up.status >= 300) {
        // Go：RequestHttp 对 4xx/5xx 返回 error（HttpStatusCodeError），
        // handleGetHeadPost 把它展开成真实状态码 → 客户端看到的就是上游的
        // 403/404，正文是状态码文本。以前这里统一压成 502，夸克 cookie 过期
        // 时用户在 WebDAV 里只看到「Bad Gateway」，排查方向被完全误导。
        const st = up.status;
        up.close();
        return webdavStatus(res, st);
    }

    res.setStatus(up.status);
    // 上游忽略 Range 回 200 全量时由本端切片；上游真回 206 时 slice=null，
    // 上游自己的 Content-Range 随头原样透传。
    const Slice = struct { start: u64, len: u64 };
    var slice: ?Slice = null;
    if (up.status == 200) {
        if (range) |rg| {
            const end_ex = @min(rg.end + 1, total);
            slice = .{ .start = rg.start, .len = end_ex - rg.start };
        }
    }
    // HEAD 透传上游声明的大小（对应 Go `maps.Copy` 后 net/http 抑制正文但保留
    // 头里的 Content-Length）。切片时改为声明窗口大小，与 GET 的 206 一致。
    // 下面循环一律跳过 Content-Length 由响应层统一输出，若不在这里补回，
    // 客户端只会看到 0。
    if (is_head) {
        if (slice) |s| {
            try res.set("Content-Length", try std.fmt.allocPrint(a, "{d}", .{s.len}));
        } else if (up.header("Content-Length")) |cl| try res.set("Content-Length", cl);
    }
    for (up.headers) |h| {
        // 跳过逐跳头 + 交给响应层计算的 Content-Length；Set-Cookie 对齐
        // Go `RequestHttp` 的 `res.Header.Del("set-cookie")`（上游 CDN 的
        // cookie 不该借我们的域下发）。
        if (std.ascii.eqlIgnoreCase(h.name, "Content-Length")) continue;
        if (std.ascii.eqlIgnoreCase(h.name, "Connection")) continue;
        if (std.ascii.eqlIgnoreCase(h.name, "Transfer-Encoding")) continue;
        if (std.ascii.eqlIgnoreCase(h.name, "Keep-Alive")) continue;
        if (std.ascii.eqlIgnoreCase(h.name, "Set-Cookie")) continue;
        res.set(h.name, h.value) catch continue;
    }
    // C-D 在透传后设置（覆盖上游同名头）：WebDAV 的 GET 也是下载语义。
    // ⚠ 与本地分支相反，这里**不**自己补 `Accept-Ranges`：透明代理的语义是
    //   "上游说什么就是什么"，上游带了就透传过来（koofr 等 WebDAV 上游会
    //   带），上游没带就不带 —— 与 Go 的 `maps.Copy` 一致。
    try res.set("Content-Disposition", try download_mod.contentDisposition(a, f.name));
    if (slice) |s| {
        res.setStatus(206);
        try res.set("Content-Range", try std.fmt.allocPrint(a, "bytes {d}-{d}/{d}", .{ s.start, s.start + s.len - 1, total }));
    }

    if (is_head) {
        up.close();
        return;
    }

    // 下游 chunked（len = null）：上游给什么就边收边转，内存恒定 ~16 KiB。
    const pctx = try a.create(ProxyStream);
    pctx.* = .{ .up = up };
    if (slice) |s| {
        pctx.skip = s.start;
        pctx.remaining = s.len;
    }
    res.stream = .{ .ctx = pctx, .read = proxyStreamRead, .len = null, .cleanup = proxyStreamCleanup };
}

/// 上游流式响应 → 本端 `res.stream`；可选跳过/截断一段（上游忽略 Range 时
/// 由本端切出请求窗口，语义与 `/p/` 的 ProxyStream 一致），内存恒定。
const ProxyStream = struct {
    up: *client_mod.Stream,
    skip: u64 = 0,
    remaining: ?u64 = null,
};

fn proxyStreamRead(ctx: *anyopaque, out: []u8) anyerror!usize {
    const ps: *ProxyStream = @ptrCast(@alignCast(ctx));
    while (ps.skip > 0) {
        var scratch: [16 * 1024]u8 = undefined;
        const want: usize = @intCast(@min(ps.skip, scratch.len));
        const n = try ps.up.read(scratch[0..want]);
        if (n == 0) {
            ps.up.close();
            return 0;
        }
        ps.skip -= n;
    }
    var want = out.len;
    if (ps.remaining) |*rem| {
        if (rem.* == 0) {
            ps.up.close();
            return 0;
        }
        want = @min(want, @as(usize, @intCast(rem.*)));
    }
    const n = try ps.up.read(out[0..want]);
    if (n == 0) {
        ps.up.close();
        return 0;
    }
    if (ps.remaining) |*rem| rem.* -= n;
    return n;
}

fn proxyStreamCleanup(ctx: *anyopaque) void {
    const ps: *ProxyStream = @ptrCast(@alignCast(ctx));
    ps.up.close();
}

// ---------------------------------------------------------------------------
// PUT / MKCOL / DELETE
// ---------------------------------------------------------------------------

/// Go `handlePut`（server/webdav/webdav.go:339-424）。
///
/// 三条与旧实现不同的语义：
///  1. **状态码恒为 201**（不管目标是新建还是覆盖）。旧实现按 RFC 给了
///     204/201 两种，看上去更"正确"，但上游就只有 201 —— 而某些客户端
///     （含 rclone 的 WebDAV 后端）把 204 当成"没写进去"而报同步失败。
///  2. **不做条件请求**（If-Match / If-None-Match）。上游 webdav.go:358 有
///     明确的 TODO 说还没支持；强行 412 会让"存在才更新"语义的客户端写不进
///     去 —— 而上游此时是直接覆盖。
///  3. **写完必回 ETag**：stat 不到新对象时，退回用请求自带的
///     `X-OC-Mtime`（或当前时间）+ `Content-Length` 拼（webdav.go:414-417）。
fn put(app: *App, req: *http.Request, res: *http.Response) !void {
    const a = req.arena;
    const vpath = vpathOf(req.path);
    // Go handlePut:351 —— 根路径不能 PUT。
    if (eql(u8, vpath, "/")) return webdavStatus(res, 405);
    const r = app.resolve(vpath) orelse {
        // 父目录不存在（fs.PutDirectly 失败）⇒ 405，与上游一致。
        return webdavStatus(res, 405);
    };
    var ctx = driver.Ctx{ .alloc = a, .tag = r.mount.mount_path };

    // 上游是"先写、写失败才 405"。这里提前挡掉目录目标：覆盖一个集合没有
    // 意义，状态码与上游一致，还省掉一次注定失败的上传（云盘侧可能是几 MB
    // 的上行流量）。
    if (r.mount.driver.details(&ctx, r.rel)) |f| {
        if (f.is_dir) {
            res.setStatus(405);
            try res.set("Content-Length", "0");
            return;
        }
    } else |_| {}

    // DAV PUT 的 Content-Type 优先取客户端自己发的（浏览器/rclone 会带真实
    // 类型），没带再从文件名推断 —— Go 侧等价物是 FileStreamer.GetMimetype()
    // 被 webdav 驱动的 Put callback 设成 Content-Type
    // （drivers/webdav/driver.go:117-119；此前本工程一个 CT 都不发，
    // AUDIT_2026-10-18-drivers.md §4-P1-2）。
    var src = req.body.source();
    src.mime = req.header("Content-Type") orelse download_mod.mimeFor(std.fs.path.basename(r.rel));
    r.mount.driver.put(&ctx, r.rel, src) catch {
        return webdavStatus(res, 405);
    };
    res.setStatus(201);
    // ETag：优先写后 stat 的真实值；stat 不到就退回请求推导值。
    // 头名用 Go 的大小写 `Etag`（`w.Header().Set("Etag", etag)`）—— 有些
    // 客户端（含 litmus）对大小写敏感。
    if (r.mount.driver.details(&ctx, r.rel)) |nf| {
        try res.set("Etag", try download_mod.etagFor(a, nf, @intCast(@max(nf.size, 0))));
    } else |_| {
        const size = req.body.len();
        const mtime = headerUnix(req, "X-OC-Mtime") orelse rt.nowSeconds();
        try res.set("Etag", try std.fmt.allocPrint(a, "\"{x}-{x}\"", .{ mtime, size }));
    }
}

/// 解析 `X-OC-Mtime` / `X-OC-Ctime`（ownCloud 系客户端用来带 mtime 的私有头，
/// Go `webdav/util.go:20-36`）。解析失败时 Go 会打一条 warn 并用 `time.Now()`，
/// 这里同样返回 null 让调用方回落。
fn headerUnix(req: *http.Request, name: []const u8) ?i64 {
    const v = req.header(name) orelse return null;
    return std.fmt.parseInt(i64, std.mem.trim(u8, v, " \t"), 10) catch null;
}

/// Go `handleMkcol`（webdav.go:426-479）。
fn mkcol(app: *App, req: *http.Request, res: *http.Response) !void {
    const a = req.arena;
    const vpath = vpathOf(req.path);
    const r = app.resolve(vpath) orelse return webdavStatus(res, 405);
    var ctx = driver.Ctx{ .alloc = a, .tag = r.mount.mount_path };
    // RFC 4918 §9.3.1：目标**已存在**（文件或目录都算）⇒ 405。
    // 旧实现只对目录挡 405，对同名文件会试图 makeDir，把驱动的错误再兜成
    // 502 —— 而协议上这是"URL 已被映射"，就是 405。
    if (r.mount.driver.details(&ctx, r.rel)) |_| {
        res.setStatus(405);
        try res.set("Content-Length", "0");
        return;
    } else |_| {}
    // RFC 4918 §9.3.1：父集合不存在 ⇒ 409（服务器不得自动创建中间层）。
    if (parentMissing(app, a, vpath)) return webdavStatus(res, 409);

    r.mount.driver.makeDir(&ctx, r.rel) catch return webdavStatus(res, 409);
    res.setStatus(201);
    try res.set("Content-Length", "0");
}

/// 父路径是否不可解析 / 不存在。虚拟根的父级视为存在。
fn parentMissing(app: *App, a: std.mem.Allocator, vpath: []const u8) bool {
    const parent = urlmod.parentPath(vpath);
    if (eql(u8, parent, "/") or parent.len == 0) return false;
    const pr = app.resolve(parent) orelse return true;
    var ctx = driver.Ctx{ .alloc = a, .tag = pr.mount.mount_path };
    const pf = pr.mount.driver.details(&ctx, pr.rel) catch return true;
    return !pf.is_dir;
}

/// Go `handleDelete`（webdav.go:293-337）：先 stat（不存在 ⇒ 404），
/// 再删（失败 ⇒ 405），成功 204。
fn delete(app: *App, req: *http.Request, res: *http.Response) !void {
    const a = req.arena;
    const vpath = vpathOf(req.path);
    const r = app.resolve(vpath) orelse return webdavStatus(res, 404);
    var ctx = driver.Ctx{ .alloc = a, .tag = r.mount.mount_path };
    const f = r.mount.driver.details(&ctx, r.rel) catch return webdavStatus(res, 404);
    r.mount.driver.remove(&ctx, r.rel, f.is_dir) catch return webdavStatus(res, 405);
    res.setStatus(204);
}

// ---------------------------------------------------------------------------
// MOVE / COPY
// ---------------------------------------------------------------------------

/// Go `handleCopyMove`（webdav.go:481-509）的公共前置段：取 Destination 头、
/// 剥前缀、再做两个 RFC 4918 的硬校验。失败时响应已经写好，返回 null。
fn copyMovePaths(app: *App, req: *http.Request, res: *http.Response, a: std.mem.Allocator) !?struct { src: []const u8, dst: []const u8 } {
    _ = app;
    const src = vpathOf(req.path);
    // 缺 Destination ⇒ 400（Go:482-485）
    const dest_hdr = req.header("Destination") orelse {
        try webdavStatus(res, 400);
        return null;
    };
    // 解析不出路径（不是本机的 URL / 不含 /dav 前缀）⇒ 400
    const dst = (try destVpath(a, dest_hdr)) orelse {
        try webdavStatus(res, 400);
        return null;
    };
    // Go:504-509 —— 目标为空 ⇒ 502；**目标 == 源 ⇒ 403**（不是 204 成功）。
    // 旧实现把"移到自己身上"当成 204 空操作返回，而协议上这是被禁止的。
    if (dst.len == 0) {
        try webdavStatus(res, 502);
        return null;
    }
    if (eql(u8, dst, src)) {
        try webdavStatus(res, 403);
        return null;
    }
    return .{ .src = src, .dst = dst };
}

/// Go `handleCopyMove` + `moveFiles`（webdav/file.go:35-74）。
fn move(app: *App, req: *http.Request, res: *http.Response) !void {
    const a = req.arena;
    const cm = (try copyMovePaths(app, req, res, a)) orelse return;
    const sr = app.resolve(cm.src) orelse return webdavStatus(res, 404);
    const dr = app.resolve(cm.dst) orelse return webdavStatus(res, 404);
    // ⚠ 已知偏离：上游 `fs.Move` 走任务系统，跨存储也能搬；本工程没有任务
    //  系统，driver 的 move/rename 只在同存储内有效，跨存储只能 502 说明。
    if (sr.mount != dr.mount) {
        res.setStatus(502);
        try res.set("Content-Type", "text/plain; charset=utf-8");
        try res.write("cross-storage move not supported");
        return;
    }

    var ctx = driver.Ctx{ .alloc = a, .tag = sr.mount.mount_path };
    const src_parent = urlmod.parentPath(sr.rel);
    const dst_parent = urlmod.parentPath(dr.rel);
    const src_name = urlmod.baseName(sr.rel);
    const dst_name = urlmod.baseName(dr.rel);

    // 与 Go `moveFiles`（file.go:58-68）同构：同目录 ⇒ 直接改名；
    // 跨目录 ⇒ 先 move 到目标目录，名字不同再补一次 rename。
    if (eql(u8, src_parent, dst_parent)) {
        sr.mount.driver.rename(&ctx, sr.rel, dst_name) catch {
            log.warn("webdav: move {s}: failed", .{cm.src});
            return webdavStatus(res, 500);
        };
    } else {
        sr.mount.driver.move(&ctx, sr.rel, dst_parent) catch {
            log.warn("webdav: move {s}: failed", .{cm.src});
            return webdavStatus(res, 500);
        };
        if (!eql(u8, src_name, dst_name)) {
            const moved_rel = try urlmod.joinPath(a, dst_parent, src_name);
            sr.mount.driver.rename(&ctx, moved_rel, dst_name) catch {
                log.warn("webdav: rename {s}: failed", .{moved_rel});
                return webdavStatus(res, 500);
            };
        }
    }
    // Go moveFiles 结尾：`return http.StatusCreated` —— 恒 201。
    res.setStatus(201);
}

/// Go `handleCopyMove` + `copyFiles`（webdav/file.go:80-107）。
fn copy(app: *App, req: *http.Request, res: *http.Response) !void {
    const a = req.arena;
    const cm = (try copyMovePaths(app, req, res, a)) orelse return;
    const sr = app.resolve(cm.src) orelse return webdavStatus(res, 404);
    const dr = app.resolve(cm.dst) orelse return webdavStatus(res, 404);

    var sctx = driver.Ctx{ .alloc = a, .tag = sr.mount.mount_path };
    const f = sr.mount.driver.details(&sctx, sr.rel) catch return webdavStatus(res, 404);
    // ⚠ 已知偏离：上游 `fs.Copy` 递归拷贝整个集合。本工程的 HTTP 客户端是
    //  整体缓冲式的（`client.send` 一次拿全量），递归拷贝整棵树会把整棵树的
    //  内容同时压进内存，所以只对单个文件实现；目录明确回 501 让客户端自己
    //  逐条 COPY（rclone/Cyberduck 都会这么做），而不是悄悄少拷一半。
    if (f.is_dir) {
        res.setStatus(501);
        try res.set("Content-Type", "text/plain; charset=utf-8");
        try res.write("Not Implemented");
        return;
    }
    const lk = sr.mount.driver.link(&sctx, sr.rel, .{
        .redirect = false,
        .headers = req.headers,
    }) catch {
        return webdavStatus(res, 500);
    };
    // 本地文件源走 FileSource（按偏移读盘，不占内存），不受 proxy 闸限制吗？
    // 闸保留在本地分支上以兼容既有契约（AUDIT #5：显式设了上限时先 507）。
    // 远程源不再走"整份下载进内存"：小文件（<=8 MiB）仍可整份缓冲以支持
    // 乱序/并发读取的驱动；大文件改为流式 Source（顺序读，内存恒定）。
    if (lk.local_path != null and app.proxy_cap_bytes > 0 and f.size > 0 and
        @as(u64, @intCast(f.size)) > app.proxy_cap_bytes)
    {
        log.warn("webdav: copy {s}: {d} bytes over zig.max_proxy_body_mb", .{ cm.src, f.size });
        res.setStatus(507);
        try res.set("Content-Type", "text/plain; charset=utf-8");
        try res.write("Insufficient Storage: file exceeds zig.max_proxy_body_mb; copy in smaller pieces or raise the setting");
        return;
    }

    // 跨存储是允许的（本实现是"下载 + 上传"，不依赖驱动的 move/rename，
    // 这一点反而比只支持同存储的 MOVE 更接近上游）。
    var dctx = driver.Ctx{ .alloc = a, .tag = dr.mount.mount_path };

    if (lk.local_path) |lp| {
        const file = std.Io.Dir.cwd().openFile(rt.io(), lp, .{}) catch {
            log.warn("webdav: copy open {s}: failed", .{lp});
            return webdavStatus(res, 500);
        };
        defer file.close(rt.io());
        const fs = try a.create(FileSource);
        fs.* = .{ .file = file, .len = @intCast(@max(lk.local_size, 0)) };
        dr.mount.driver.put(&dctx, dr.rel, fs.source()) catch |e| {
            log.warn("webdav: copy put {s}: {s}", .{ cm.dst, @errorName(e) });
            return webdavStatus(res, 500);
        };
        res.setStatus(201);
        return;
    }
    if (lk.text) |txt| {
        const ss = try a.create(ConstSliceSource);
        ss.* = .{ .data = txt };
        dr.mount.driver.put(&dctx, dr.rel, ss.source()) catch |e| {
            log.warn("webdav: copy put {s}: {s}", .{ cm.dst, @errorName(e) });
            return webdavStatus(res, 500);
        };
        res.setStatus(201);
        return;
    }

    const size_u64: u64 = if (f.size > 0) @intCast(f.size) else 0;
    if (size_u64 <= COPY_STREAM_THRESHOLD) {
        // 小文件整份缓冲：兼容按任意偏移并行读 source 的驱动。
        const data = fetchBytes(app, a, lk) catch |e| {
            log.warn("webdav: copy fetch {s}: {s}", .{ cm.src, @errorName(e) });
            return webdavStatus(res, 500);
        };
        const src_mem = memSource(&data);
        dr.mount.driver.put(&dctx, dr.rel, src_mem) catch |e| {
            log.warn("webdav: copy put {s}: {s}", .{ cm.dst, @errorName(e) });
            return webdavStatus(res, 500);
        };
    } else {
        // 大文件：上游 GET 流式 → 顺序 Source，交给驱动的 put 流式上传。
        // 只支持顺序读的 Source（偏移回退返回 NotSeekable）；189pc 的
        // streamUpload 正是按片顺序读，1.2 GiB/4.3 GiB 不再需要整份进内存。
        const pclient = app.proxyClient();
        const up = pclient.openStream(a, .{
            .method = "GET",
            .url = lk.url,
            .headers = lk.header,
            .follow_redirects = true,
            .use_cookies = false,
        }) catch |e| {
            log.warn("webdav: copy upstream {s}: {s}", .{ lk.url, @errorName(e) });
            return webdavStatus(res, 500);
        };
        defer up.close();
        if (up.status != 200 and up.status != 206) {
            log.warn("webdav: copy upstream {s}: status {d}", .{ lk.url, up.status });
            return webdavStatus(res, 500);
        }
        const hs = try a.create(HttpSource);
        hs.* = .{ .stream = up, .len = size_u64 };
        dr.mount.driver.put(&dctx, dr.rel, hs.source()) catch |e| {
            log.warn("webdav: copy put {s}: {s}", .{ cm.dst, @errorName(e) });
            return webdavStatus(res, 500);
        };
    }
    // Go copyFiles 结尾：`return http.StatusCreated` —— 恒 201。
    res.setStatus(201);
}

/// 远程源 COPY 超过此大小就走流式 Source；小于它整份缓冲，兼容并发/乱序
/// 读 source 的驱动。8 MiB 在 512 MiB 设备上峰值可控（~12 MiB）。
const COPY_STREAM_THRESHOLD: u64 = 8 * 1024 * 1024;

/// 本地文件 Source：位置读，随机访问安全，不占整份内存。
const FileSource = struct {
    file: std.Io.File,
    len: u64,

    fn size(ptr: *anyopaque) i64 {
        const s: *FileSource = @ptrCast(@alignCast(ptr));
        return @intCast(s.len);
    }
    fn readAt(ptr: *anyopaque, offset: u64, buf: []u8) anyerror!usize {
        const s: *FileSource = @ptrCast(@alignCast(ptr));
        if (offset >= s.len) return 0;
        const n: usize = @intCast(@min(@as(u64, buf.len), s.len - offset));
        if (n == 0) return 0;
        return std.Io.File.readPositionalAll(s.file, rt.io(), buf[0..n], offset) catch |e| return e;
    }
    const vtable = model.Source.VTable{ .size = size, .readAt = readAt };
    fn source(self: *FileSource) model.Source {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }
};

/// 内存常量切片 Source（Strm 的 .strm 文本链接）。
const ConstSliceSource = struct {
    data: []const u8,

    fn size(ptr: *anyopaque) i64 {
        const s: *ConstSliceSource = @ptrCast(@alignCast(ptr));
        return @intCast(s.data.len);
    }
    fn readAt(ptr: *anyopaque, offset: u64, buf: []u8) anyerror!usize {
        const s: *ConstSliceSource = @ptrCast(@alignCast(ptr));
        if (offset >= s.data.len) return 0;
        const n: usize = @intCast(@min(@as(u64, buf.len), s.data.len - offset));
        if (n == 0) return 0;
        @memcpy(buf[0..n], s.data[@intCast(offset)..][0..n]);
        return n;
    }
    const vtable = model.Source.VTable{ .size = size, .readAt = readAt };
    fn source(self: *ConstSliceSource) model.Source {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }
};

/// 上游 HTTP 流 → 顺序 `model.Source`。支持向前跳过（驱动按顺序读），
/// 回退返回 `NotSeekable`；用互斥锁保证并发 worker 不会同时动 stream。
const HttpSource = struct {
    stream: *client_mod.Stream,
    len: u64,
    pos: u64 = 0,
    mu: std.Io.Mutex = .init,

    fn size(ptr: *anyopaque) i64 {
        const s: *HttpSource = @ptrCast(@alignCast(ptr));
        return @intCast(s.len);
    }
    fn readAt(ptr: *anyopaque, offset: u64, buf: []u8) anyerror!usize {
        const s: *HttpSource = @ptrCast(@alignCast(ptr));
        const io = rt.io();
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        if (offset < s.pos) return error.NotSeekable;
        while (s.pos < offset) {
            var scratch: [16 * 1024]u8 = undefined;
            const want: usize = @intCast(@min(offset - s.pos, scratch.len));
            const n = try s.stream.read(scratch[0..want]);
            if (n == 0) return 0;
            s.pos += n;
        }
        if (offset >= s.len) return 0;
        const limit: usize = @intCast(@min(@as(u64, buf.len), s.len - offset));
        if (limit == 0) return 0;
        const n = try s.stream.read(buf[0..limit]);
        s.pos += n;
        return n;
    }
    const vtable = model.Source.VTable{ .size = size, .readAt = readAt };
    fn source(self: *HttpSource) model.Source {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }
};

/// Read a link's bytes into memory. Used by COPY (and would be by a future
/// ranged GET). Local files are read straight off disk; remote links are
/// fetched through the shared proxy pool (AUDIT #4).
fn fetchBytes(app: *App, a: std.mem.Allocator, lk: model.Link) ![]u8 {
    if (lk.local_path) |lp| {
        const file = std.Io.Dir.cwd().openFile(rt.io(), lp, .{}) catch return error.CannotOpen;
        defer file.close(rt.io());
        const buf = try a.alloc(u8, @intCast(lk.local_size));
        var got: usize = 0;
        while (got < buf.len) {
            const n = try std.Io.File.readPositionalAll(file, rt.io(), buf[got..], got);
            if (n == 0) return error.UnexpectedEof;
            got += n;
        }
        return buf;
    }
    const pclient = app.proxyClient();
    const up = try pclient.send(a, .{ .method = "GET", .url = lk.url, .headers = lk.header, .use_cookies = false });
    if (up.status != 200) return error.UpstreamError;
    return try a.dupe(u8, up.body);
}

fn memSource(data: *const []u8) model.Source {
    return .{ .ptr = @ptrCast(@constCast(data)), .vtable = &mem_source_vtable };
}

const mem_source_vtable = model.Source.VTable{
    .size = struct {
        fn f(ptr: *anyopaque) i64 {
            const d: *const []u8 = @ptrCast(@alignCast(ptr));
            return @intCast(d.len);
        }
    }.f,
    .readAt = struct {
        fn f(ptr: *anyopaque, offset: u64, buf: []u8) anyerror!usize {
            const d: *const []u8 = @ptrCast(@alignCast(ptr));
            if (offset >= d.len) return 0;
            const n = @min(buf.len, d.len - offset);
            @memcpy(buf[0..n], d.*[offset..][0..n]);
            return n;
        }
    }.f,
};

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn vpathOf(rp: []const u8) []const u8 {
    if (eql(u8, rp, "/dav")) return "/";
    if (std.mem.startsWith(u8, rp, "/dav/")) return rp[4..]; // "/dav/" -> "/"
    return rp;
}

fn davHref(alloc: std.mem.Allocator, vpath: []const u8, is_dir: bool) ![]u8 {
    const enc = try urlmod.encode(alloc, vpath, .path);
    // AUDIT-2026-11-27 #2：`.path` 编码集按 RFC 3986 保留 `&` 与 `'`
    // （url.zig 的 needsEscape），但 `&` 对 XML 是保留字 —— 文件名含 `&`
    // 时（"Tom & Jerry.mp4"）href 会产出非良构 XML，严格解析器（部分
    // Java/Python WebDAV 客户端）直接把整个 PROPFIND 判为解析失败。
    // `displayname` 一直走 xmlEscape，href 此前漏了。编码已把 `<`/`>`/`"`
    // 转成 %XX，这里统一再过一遍 xmlEscape 兜底（也防将来编码集变动）。
    var b = Buf.init(alloc);
    try b.append("/dav");
    try xmlEscape(&b, enc);
    // 与 Go 一致：集合补尾斜杠，根（"/"）不补。
    if (is_dir and !eql(u8, vpath, "/")) try b.appendByte('/');
    return b.toOwned();
}

fn destVpath(a: std.mem.Allocator, dest: []const u8) !?[]u8 {
    var path = dest;
    if (std.mem.startsWith(u8, dest, "http://") or std.mem.startsWith(u8, dest, "https://")) {
        const after = std.mem.indexOf(u8, dest, "://").? + 3;
        const slash = std.mem.indexOfScalar(u8, dest[after..], '/') orelse return null;
        path = dest[after + slash ..];
    }
    if (eql(u8, path, "/dav")) return try a.dupe(u8, "/");
    if (std.mem.startsWith(u8, path, "/dav/")) path = path[4..];
    // 路径语义：`+` 是字面加号（同 `http.zig` 的请求路径解码）。
    return urlmod.decodePath(a, path) catch null;
}

/// Go `parseDepth`（webdav.go:881-891）：只认 "0" / "1" / "infinity"，
/// 其它一律非法（invalidDepth）。不带头时返回 null 让调用方用默认的
/// infinity。
fn parseDepth(h: ?[]const u8) ?Depth {
    const d = h orelse return .infinity;
    if (eql(u8, d, "0")) return .zero;
    if (eql(u8, d, "1")) return .one;
    if (eql(u8, d, "infinity")) return .infinity;
    return null;
}

fn xmlEscape(out: *Buf, s: []const u8) !void {
    for (s) |c| switch (c) {
        '&' => try out.append("&amp;"),
        '<' => try out.append("&lt;"),
        '>' => try out.append("&gt;"),
        '"' => try out.append("&quot;"),
        '\'' => try out.append("&apos;"),
        else => try out.appendByte(c),
    };
}

/// Go `ServeHTTP`（server/webdav/webdav.go:94-98）的收尾：
/// `w.WriteHeader(status); w.Write([]byte(StatusText(status)))`。
///
/// 也就是说 WebDAV 的错误响应体**就是状态码文本**（"Not Found" /
/// "Method Not Allowed"…），不是自定义文案 —— 绝大多数 WebDAV 客户端只看
/// 状态码，但少数（含 litmus 测试套件）会比对这段文本。以前这里写的是
/// "not found"、"is a directory"、"upstream error" 之类自造文案。
fn webdavStatus(res: *http.Response, status: u16) !void {
    res.setStatus(status);
    try res.set("Content-Type", "text/plain; charset=utf-8");
    try res.write(http.statusText(status));
}

/// Go `WebDAVAuth`（server/webdav.go:91-93）：`c.Status(401)` + Abort —— **正文
/// 为空**，且 `WWW-Authenticate` 的 realm 是固定小写 "openlist"（不随管理员
/// 用户名变化）。以前这里发的是 `Basic realm="OpenList"` 加一句正文，两头都不对。
fn rejectBasic(res: *http.Response) !void {
    res.setStatus(401);
    try res.set("WWW-Authenticate", "Basic realm=\"openlist\"");
}

/// `checkBasic` 的三种结果。区分 `.missing` 与 `.invalid` 是**安全要求**，不是
/// 风格问题：只有后者才记一次失败（见 `handle` 里的说明）。
const BasicResult = enum { ok, missing, invalid };

fn checkBasic(app: *App, req: *http.Request) !BasicResult {
    if (app.admin_hash.len == 0) return .invalid; // setup not done
    const h = req.header("Authorization") orelse return .missing;
    if (h.len < 6 or !std.ascii.eqlIgnoreCase(h[0..6], "Basic ")) return .missing;
    const b64 = h[6..];
    const dec = std.base64.standard.Decoder;
    const buf = try req.arena.alloc(u8, dec.calcSizeForSlice(b64) catch return .invalid);
    dec.decode(buf, b64) catch return .invalid;
    const colon = std.mem.indexOfScalar(u8, buf, ':') orelse return .invalid;
    const user = buf[0..colon];
    const pass = buf[colon + 1 ..];
    if (!eql(u8, user, app.admin_user)) return .invalid;
    // Same derivation as /api/auth/login: StaticHash first, then the salted
    // HashPwd. `admin_salt` empty (older configs / test doubles) would make
    // twoHashPwd disagree with however the hash was produced, so require it.
    if (app.admin_salt.len == 0) return .invalid;
    const expect = auth_mod.twoHashPwd(req.arena, pass, app.admin_salt) catch return .invalid;
    return if (ctEqual(expect, app.admin_hash)) .ok else .invalid;
}

fn ctEqual(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) {
        var acc: u8 = @intCast(a.len ^ b.len);
        for (a) |c| acc |= c;
        for (b) |c| acc |= c;
        return false;
    }
    var acc: u8 = 0;
    for (a, b) |x, y| acc |= x ^ y;
    return acc == 0;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "vpathOf strips the /dav prefix" {
    try testing.expectEqualStrings("/", vpathOf("/dav"));
    try testing.expectEqualStrings("/", vpathOf("/dav/"));
    try testing.expectEqualStrings("/Movies", vpathOf("/dav/Movies"));
    try testing.expectEqualStrings("/Movies/a b.mp4", vpathOf("/dav/Movies/a b.mp4"));
}

test "destVpath parses absolute and path Destination headers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("/x/y", (try destVpath(a, "http://host:5244/dav/x/y")).?);
    try testing.expectEqualStrings("/x", (try destVpath(a, "/dav/x")).?);
    try testing.expectEqualStrings("/", (try destVpath(a, "/dav")).?);
}

test "xmlEscape covers the five predefined entities" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b = Buf.init(arena.allocator());
    try xmlEscape(&b, "<a&b'c\"d>");
    try testing.expectEqualStrings("&lt;a&amp;b&apos;c&quot;d&gt;", b.slice());
}

test "AUDIT 2026-11-27 #2: href escapes '&' so PROPFIND stays well-formed XML" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `.path` 编码集按 RFC 3986 保留 `&`，但 href 是 XML 元素内容 —— 必须是
    // &amp;。修复前文件名含 & 的条目让整个目录列表在严格解析器下直接报错。
    const f = try davHref(a, "/local/Tom & Jerry.mp4", false);
    try testing.expectEqualStrings("/dav/local/Tom%20&amp;%20Jerry.mp4", f);
    const d = try davHref(a, "/local/a & b", true);
    try testing.expectEqualStrings("/dav/local/a%20&amp;%20b/", d);

    // 整条 response 渲染出来再喂给真解析器：非良构 XML 在这一步就会炸。
    var out = Buf.init(a);
    try out.append("<D:multistatus xmlns:D=\"DAV:\">");
    try writeObjEntry(a, &out, "/local/Tom & Jerry.mp4", .{ .name = "Tom & Jerry.mp4", .size = 1 });
    try out.append("</D:multistatus>");
    _ = try @import("util/xml.zig").parse(a, out.slice());
}

test "AUDIT 2026-11-27 #5: COPY over zig.max_proxy_body_mb is 507 before any fetch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    defer auth_mod.authThrottleReset();

    var app = try mkApp(a);
    // Stub 的 details 对文件恒报 size=10；闸值压到 5 ⇒ 进 fetchBytes 之前就
    // 507（修复前会把 2 GiB 级文件整份读进内存 —— fetchBytes 无上限 alloc）。
    app.proxy_cap_bytes = 5;

    var hs = [_]model.Header{
        .{ .name = "Authorization", .value = "Basic YWRtaW46cGFzcw==" },
        .{ .name = "Destination", .value = "/dav/v/b.txt" },
    };
    var req = http.Request{ .arena = a, .method = "COPY", .path = "/dav/v/a.txt", .target = "/dav/v/a.txt", .headers = &hs };
    var res = http.Response.init(a);
    try handle(&app, &req, &res);
    try testing.expectEqual(@as(u16, 507), res.status);
    try testing.expect(std.mem.indexOf(u8, res.buf.slice(), "zig.max_proxy_body_mb") != null);

    // 闸值 0（不限）时不在此截断：会走到 link/fetch —— Stub 的 local_path
    // 指向不存在的 /tmp/x，结果 500；这里只断言「不是 507」，保持跨平台。
    app.proxy_cap_bytes = 0;
    var req2 = http.Request{ .arena = a, .method = "COPY", .path = "/dav/v/a.txt", .target = "/dav/v/a.txt", .headers = &hs };
    var res2 = http.Response.init(a);
    try handle(&app, &req2, &res2);
    try testing.expect(res2.status != 507);
}

test "webdav: PROPFIND requires auth and lists a mounted directory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try mkApp(a);

    // No credential -> 401.
    var req = http.Request{ .arena = a, .method = "PROPFIND", .path = "/dav/v", .target = "/dav/v" };
    var res = http.Response.init(a);
    try handle(&app, &req, &res);
    try testing.expectEqual(@as(u16, 401), res.status);

    // With Basic auth + Depth 1 -> 207 multistatus containing both children.
    //
    // 必须显式带 Depth:1 才走本测试断言的缓冲路径；不带 Depth 按上游语义是
    // infinity，现在走流式 + 深度预算（见上面的 infinity 回归测试）。
    var req2 = http.Request{ .arena = a, .method = "PROPFIND", .path = "/dav/v", .target = "/dav/v" };
    var hs = [_]model.Header{
        .{ .name = "Authorization", .value = "Basic YWRtaW46cGFzcw==" },
        .{ .name = "Depth", .value = "1" },
    };
    req2.headers = &hs;
    var res2 = http.Response.init(a);
    try handle(&app, &req2, &res2);
    try testing.expectEqual(@as(u16, 207), res2.status);
    const body = res2.buf.slice();
    try testing.expect(std.mem.indexOf(u8, body, "<D:multistatus") != null);
    try testing.expect(std.mem.indexOf(u8, body, "a.txt") != null);
    try testing.expect(std.mem.indexOf(u8, body, "sub") != null);
    try testing.expect(std.mem.indexOf(u8, body, "getcontentlength") != null);
    // 集合的 href 必须以 "/" 结尾（Go handlePropfind:778-781）
    try testing.expect(std.mem.indexOf(u8, body, "<D:href>/dav/v/sub/</D:href>") != null);
    try testing.expect(std.mem.indexOf(u8, body, "<D:href>/dav/v/a.txt</D:href>") != null);
}

test "webdav: infinity is streamed (not materialised) and respects depth budget" {
    // INCIDENT 2026-12-17 回归：infinity 必须走 res.stream（chunked），且
    // 不能把整棵树物化到请求 arena。Stub 的 list 对任意路径都返回同样的
    // 两个孩子（其中一个还是目录）—— 旧实现会无限递归直到 OOM；新实现
    // 靠 PROPFIND_MAX_DEPTH 截断，并在 XML 里留标记。
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try mkApp(a);
    var hs = [_]model.Header{
        .{ .name = "Authorization", .value = "Basic YWRtaW46cGFzcw==" },
        .{ .name = "Depth", .value = "infinity" },
    };
    var req = http.Request{ .arena = a, .method = "PROPFIND", .path = "/dav/v", .target = "/dav/v", .headers = &hs };
    var res = http.Response.init(a);
    try handle(&app, &req, &res);

    try testing.expectEqual(@as(u16, 207), res.status);
    // 关键断言：走的是 stream，不是一次性塞满 res.buf。
    try testing.expect(res.stream != null);
    try testing.expect(res.stream.?.len == null); // chunked
    try testing.expectEqual(@as(usize, 0), res.buf.len);

    // 逐 chunk 拉完整个流，验证 XML 良构、有深度截断标记、且终止。
    var all = Buf.init(a);
    var chunk: [64]u8 = undefined;
    var pulls: usize = 0;
    while (true) {
        const got = try res.stream.?.read(res.stream.?.ctx, &chunk);
        if (got == 0) break;
        try all.append(chunk[0..got]);
        pulls += 1;
        try testing.expect(pulls < 5000); // 必须有界终止，不能无限拉
    }
    res.stream.?.cleanup.?(res.stream.?.ctx);

    const body = all.slice();
    try testing.expect(std.mem.indexOf(u8, body, "<?xml") != null);
    try testing.expect(std.mem.indexOf(u8, body, "<D:multistatus") != null);
    try testing.expect(std.mem.indexOf(u8, body, "a.txt") != null);
    try testing.expect(std.mem.indexOf(u8, body, "</D:multistatus>") != null);
    // 达到深度上限 -> 截断标记必须出现（否则是静默截断）。
    try testing.expect(std.mem.indexOf(u8, body, "truncated by server budget") != null);
}

test "webdav: Depth:1 stays buffered and never recurses" {
    // 防护只作用于 infinity；Depth:1 保持原语义（一层、非流式），
    // 这样既有客户端/测试不受影响。
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try mkApp(a);
    var hs = [_]model.Header{
        .{ .name = "Authorization", .value = "Basic YWRtaW46cGFzcw==" },
        .{ .name = "Depth", .value = "1" },
    };
    var req = http.Request{ .arena = a, .method = "PROPFIND", .path = "/dav/v", .target = "/dav/v", .headers = &hs };
    var res = http.Response.init(a);
    try handle(&app, &req, &res);
    try testing.expectEqual(@as(u16, 207), res.status);
    try testing.expect(res.stream == null); // 缓冲路径
    try testing.expect(res.buf.len > 0);
    const body = res.buf.slice();
    try testing.expect(std.mem.indexOf(u8, body, "a.txt") != null);
    try testing.expect(std.mem.indexOf(u8, body, "truncated") == null);
}

test "webdav: OPTIONS advertises DAV 1,2 + MS-Author-Via without auth" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 文件（/v/a.txt → stub 的 details 报"文件"）
    var app = try mkApp(a);
    var req = http.Request{ .arena = a, .method = "OPTIONS", .path = "/dav/v/a.txt", .target = "/dav/v/a.txt" };
    var res = http.Response.init(a);
    try handle(&app, &req, &res);
    try testing.expectEqual(@as(u16, 200), res.status);
    try testing.expectEqualStrings("1, 2", hdr(&res, "DAV").?);
    try testing.expectEqualStrings("DAV", hdr(&res, "MS-Author-Via").?);
    try testing.expectEqualStrings(
        "OPTIONS, LOCK, GET, HEAD, POST, DELETE, PROPPATCH, COPY, MOVE, UNLOCK, PROPFIND, PUT",
        hdr(&res, "Allow").?,
    );

    // 目录（/v → stub 的 details("/") 报"集合"）
    var req2 = http.Request{ .arena = a, .method = "OPTIONS", .path = "/dav/v", .target = "/dav/v" };
    var res2 = http.Response.init(a);
    try handle(&app, &req2, &res2);
    try testing.expectEqualStrings(
        "OPTIONS, LOCK, DELETE, PROPPATCH, COPY, MOVE, UNLOCK, PROPFIND",
        hdr(&res2, "Allow").?,
    );
}

test "webdav: 401 uses Go's lowercase realm and an empty body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try mkApp(a);
    var req = http.Request{ .arena = a, .method = "PROPFIND", .path = "/dav/v", .target = "/dav/v" };
    var res = http.Response.init(a);
    try handle(&app, &req, &res);
    try testing.expectEqual(@as(u16, 401), res.status);
    try testing.expectEqualStrings("Basic realm=\"openlist\"", hdr(&res, "WWW-Authenticate").?);
    try testing.expectEqual(@as(usize, 0), res.buf.len);
}

test "webdav: HEAD on a directory is 200 httpd/unix-directory, GET is 405" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try mkApp(a);
    var auth = [_]model.Header{.{ .name = "Authorization", .value = "Basic YWRtaW46cGFzcw==" }};

    var req_h = http.Request{ .arena = a, .method = "HEAD", .path = "/dav/v", .target = "/dav/v", .headers = &auth };
    var res_h = http.Response.init(a);
    try handle(&app, &req_h, &res_h);
    try testing.expectEqual(@as(u16, 200), res_h.status);
    try testing.expectEqualStrings("httpd/unix-directory", hdr(&res_h, "Content-Type").?);
    try testing.expectEqualStrings("0", hdr(&res_h, "Content-Length").?);

    var req_g = http.Request{ .arena = a, .method = "GET", .path = "/dav/v", .target = "/dav/v", .headers = &auth };
    var res_g = http.Response.init(a);
    try handle(&app, &req_g, &res_g);
    try testing.expectEqual(@as(u16, 405), res_g.status);
    try testing.expectEqualStrings("Method Not Allowed", res_g.buf.slice());
}

test "webdav: PROPFIND rejects an invalid Depth with 400" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try mkApp(a);
    var hs = [_]model.Header{
        .{ .name = "Authorization", .value = "Basic YWRtaW46cGFzcw==" },
        .{ .name = "Depth", .value = "2" },
    };
    var req = http.Request{ .arena = a, .method = "PROPFIND", .path = "/dav/v", .target = "/dav/v", .headers = &hs };
    var res = http.Response.init(a);
    try handle(&app, &req, &res);
    try testing.expectEqual(@as(u16, 400), res.status);
    try testing.expectEqualStrings("Bad Request", res.buf.slice());
}

test "webdav: MOVE onto itself is 403 (not 204)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try mkApp(a);
    var hs = [_]model.Header{
        .{ .name = "Authorization", .value = "Basic YWRtaW46cGFzcw==" },
        .{ .name = "Destination", .value = "/dav/v/a.txt" },
    };
    var req = http.Request{ .arena = a, .method = "MOVE", .path = "/dav/v/a.txt", .target = "/dav/v/a.txt", .headers = &hs };
    var res = http.Response.init(a);
    try handle(&app, &req, &res);
    try testing.expectEqual(@as(u16, 403), res.status);
    try testing.expectEqualStrings("Forbidden", res.buf.slice());
}

test "webdav: PUT is always 201 and carries an ETag" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try mkApp(a);
    var auth = [_]model.Header{.{ .name = "Authorization", .value = "Basic YWRtaW46cGFzcw==" }};
    var req = http.Request{
        .arena = a,
        .method = "PUT",
        .path = "/dav/v/new.txt",
        .target = "/dav/v/new.txt",
        .headers = &auth,
        .body = .{ .memory = "hello" },
    };
    var res = http.Response.init(a);
    try handle(&app, &req, &res);
    try testing.expectEqual(@as(u16, 201), res.status);
    // stub 写完后 details 仍然报同一个文件 ⇒ ETag 是 `"<mtime hex>-<size hex>"`。
    try testing.expectEqualStrings("\"0-a\"", hdr(&res, "ETag").?);
}

test "webdav: PUT onto a directory is 405" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try mkApp(a);
    var auth = [_]model.Header{.{ .name = "Authorization", .value = "Basic YWRtaW46cGFzcw==" }};
    var req = http.Request{
        .arena = a,
        .method = "PUT",
        .path = "/dav/v",
        .target = "/dav/v",
        .headers = &auth,
        .body = .{ .memory = "hello" },
    };
    var res = http.Response.init(a);
    try handle(&app, &req, &res);
    try testing.expectEqual(@as(u16, 405), res.status);
}

/// 取响应头（大小写不敏感），测试里用来断言 WebDAV 的三个新头。
fn hdr(res: *http.Response, name: []const u8) ?[]const u8 {
    for (res.headers.slice()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    }
    return null;
}

/// 测试用的 App：一个 Stub 驱动挂在 /v，口令 pass（与既有 PROPFIND 测试同源）。
fn mkApp(a: std.mem.Allocator) !App {
    // ⚠ 驱动对象必须**分配在 arena 上**：返回局部 `Stub` 的地址就是典型的
    // 悬垂指针（mkApp 返回后栈帧失效，ReleaseSmall 下不报错、只是读到垃圾）。
    // 跨函数返回指针一律用分配器 —— 2026-10-16 的夸克 502 就是这么来的。
    const stub = try a.create(Stub);
    stub.* = Stub{};
    const drv = stub.toDriver();
    var mounts = try a.alloc(api.Mount, 1);
    mounts[0] = .{ .storage = .{ .driver = "Stub" }, .driver = drv, .mount_path = "/v", .label = "v" };
    const salt = "0123456789abcdef";
    return .{
        .alloc = a,
        .mounts = mounts,
        .admin_hash = try auth_mod.twoHashPwd(a, "pass", salt),
        .admin_salt = salt,
        .admin_user = "admin",
        .admin_pwd_ts = 0,
        .jwt_secret = "s",
        .site_url = "",
        .cdn = "",
        .token_expires_in_hours = 48,
        .frontend = undefined,
    };
}

/// In-test driver that returns a fixed directory, so PROPFIND can be exercised
/// without any network or config.
const Stub = struct {
    fn vname(_: *anyopaque) []const u8 {
        return "Stub";
    }
    fn vinit(_: *anyopaque, _: *driver.Ctx) !void {}
    fn vdeinit(_: *anyopaque, _: *driver.Ctx) void {}
    fn vlist(_: *anyopaque, ctx: *driver.Ctx, dir: []const u8) ![]model.Obj {
        _ = dir;
        var objs = try ctx.alloc.alloc(model.Obj, 2);
        objs[0] = .{ .name = "a.txt", .size = 10, .is_dir = false, .modified = 1_000_000_000 };
        objs[1] = .{ .name = "sub", .is_dir = true, .modified = 2_000_000_000 };
        return objs;
    }
    fn vdetails(_: *anyopaque, ctx: *driver.Ctx, path: []const u8) !model.File {
        _ = ctx;
        if (eql(u8, path, "/")) return .{ .name = "", .is_dir = true };
        return .{ .name = path, .is_dir = false, .size = 10 };
    }
    fn vlink(_: *anyopaque, _: *driver.Ctx, _: []const u8, _: model.LinkArgs) !model.Link {
        return .{ .local_path = "/tmp/x", .local_size = 10 };
    }
    fn vmakeDir(_: *anyopaque, _: *driver.Ctx, _: []const u8) !void {}
    fn vmove(_: *anyopaque, _: *driver.Ctx, _: []const u8, _: []const u8) !void {}
    fn vrename(_: *anyopaque, _: *driver.Ctx, _: []const u8, _: []const u8) !void {}
    fn vremove(_: *anyopaque, _: *driver.Ctx, _: []const u8, _: bool) !void {}
    fn vput(_: *anyopaque, _: *driver.Ctx, _: []const u8, _: model.Source) !void {}

    const vtable: driver.Driver.VTable = .{
        .name = vname,
        .init = vinit,
        .deinit = vdeinit,
        .list = vlist,
        .details = vdetails,
        .link = vlink,
        .makeDir = vmakeDir,
        .move = vmove,
        .rename = vrename,
        .remove = vremove,
        .put = vput,
        .space = null,
    };

    fn toDriver(self: *Stub) driver.Driver {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }
};

test "webdav: 错凭据计入失败数，到阈值后连正确凭据也 429" {
    // 回归（复核 R1）：这里以前只校验凭据、**不计数**，于是 `/dav` 成了整套
    // 登录限速的后门 —— `curl -u admin:猜 /dav/` 可以无限试，5 次锁定形同
    // 虚设；而且每次失败都跑一遍 `twoHashPwd`，白送一个 CPU 放大面。
    // Go `WebDAVAuth`（server/webdav.go:52-66）是计数的，这里对齐。
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    defer auth_mod.authThrottleReset();

    var app = try mkApp(a);
    const peer = "203.0.113.55";
    var bad = [_]model.Header{.{ .name = "Authorization", .value = "Basic YWRtaW46d3Jvbmc=" }};

    var i: usize = 0;
    while (i < 5) : (i += 1) {
        var req = http.Request{
            .arena = a,
            .method = "PROPFIND",
            .path = "/dav/v",
            .target = "/dav/v",
            .headers = &bad,
            .peer_ip = peer,
        };
        var res = http.Response.init(a);
        try handle(&app, &req, &res);
        try testing.expectEqual(@as(u16, 401), res.status);
    }

    // 第 6 次：锁定期内，**正确**凭据也回 429（与 /api 登录的语义一致）。
    var good = [_]model.Header{.{ .name = "Authorization", .value = "Basic YWRtaW46cGFzcw==" }};
    var req6 = http.Request{
        .arena = a,
        .method = "PROPFIND",
        .path = "/dav/v",
        .target = "/dav/v",
        .headers = &good,
        .peer_ip = peer,
    };
    var res6 = http.Response.init(a);
    try handle(&app, &req6, &res6);
    try testing.expectEqual(@as(u16, 429), res6.status);
    try testing.expectEqual(@as(usize, 0), res6.buf.len); // Go 这里正文为空
}

test "webdav: 不带凭据的 401 不计数（否则任何扫描器都能锁掉管理员）" {
    // Go 只在凭据比对失败时 `LoginCache.Set`（`!ok` 分支直接 401）。不区分
    // 「没带」和「带错」，随手发几个无 Authorization 的 PROPFIND 就能把管理员
    // 锁 5 分钟 —— 比按 IP 分桶之前还糟。
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    defer auth_mod.authThrottleReset();

    var app = try mkApp(a);
    const peer = "203.0.113.56";

    var i: usize = 0;
    while (i < 8) : (i += 1) {
        var req = http.Request{
            .arena = a,
            .method = "PROPFIND",
            .path = "/dav/v",
            .target = "/dav/v",
            .peer_ip = peer,
        };
        var res = http.Response.init(a);
        try handle(&app, &req, &res);
        try testing.expectEqual(@as(u16, 401), res.status); // 一直是 401，不是 429
    }
}
