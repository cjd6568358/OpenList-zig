# 事故排查 2026-12-17 —— WebDAV `Depth: infinity` 触发光猫整机重启（OOM）

> **结论（实测复现，非推断）**：用 `Depth: infinity` 对 `/dav/itvsh/backup/SIS/` 发一次 PROPFIND，
> 会让 openlist 进程 RSS 在约 70 秒内从 6.8 MB 单调涨到 181 MB；即便客户端 20 秒超时断开，
> 服务端 handler 仍继续遍历、内存继续涨，最终整机重启（boot_id 改变、uptime 归零）。
> **根因是内存溢出（OOM）**：设备 512 MB 无 swap、`panic_on_oom=1` + 硬件 watchdog，
> OOM 直接触发 kernel panic → watchdog 复位整机，而不是只杀掉 openlist 进程。
>
> **验证方式**：本次为复现级实锤——现场逐秒采样 `/proc/<pid>/status` 的 VmRSS/VmSize、
> `MemAvailable`、boot_id、进程存活；A/B 对照同一 URL 的 `Depth: 1` 与 `Depth: infinity`。
> 所有操作只读（仅 PROPFIND），未发重启命令；重启由被测请求自身触发。

---

## 0. 设备与环境基线

| 项 | 值 | 来源 |
|---|---|---|
| 硬件 | ZTE 131G (DT)，AArch64，kernel 4.1.25 | `dmesg` 头部 |
| 内存 | `MemTotal=524288 kB`（dmesg: "Memory limited to 512MB"），**SwapTotal=0** | `/proc/meminfo` |
| 空闲内存（空闲态） | `MemAvailable≈237 MB` | `/proc/meminfo` |
| OOM 策略 | `panic_on_oom=1`、`overcommit_memory=1`、`oom_dump_tasks=1` | `/proc/sys/vm/*` |
| Watchdog | "Starting Watchdog Timer" / "enable watchdog now" | `dmesg` |
| 生产二进制 | `/opt/apps/openlist/openlist`（1,455,088 B，Nov 28 08:21），`config.zig.json`，端口 15244 | `ps` / `ls -l` |
| 基线 RSS | openlist PID 353，`VmRSS≈6,820 kB`，`VmPeak≈48,304 kB` | `/proc/353/status` |

**关键含义**：`panic_on_oom=1` 表示内核遇到 OOM 不是「杀掉最大进程后继续」，而是直接 panic；
配合硬件 watchdog 与无法下 reboot 命令的光猫，表现为**整机重启**。这解释了为什么用户看到的是
「设备重启」而不是「openlist 进程消失/被 OOM kill」。这也是为什么重启后 `dmesg` 里**没有**
`Out of memory / Killed process` 记录——ring buffer 随重启清空了（见 §4 的限制说明）。

---

## 1. 直接触发的证据：全树 `Depth: infinity` 的内存单调爬升

请求（设备本机 loopback，避开 easytier 隧道大响应被 RST 的干扰）：

```
curl -m 20 -u admin:*** -X PROPFIND -H 'Depth: infinity' \
     http://127.0.0.1:15244/dav/itvsh/backup/SIS/
```

同时在另一个 SSH 会话每 8–10 ms 采样 `VmRSS`。原始轨迹：

| 时刻 | 事件 | VmRSS | VmSize | MemAvailable | uptime |
|---|---|---|---|---|---|
| t0 | 请求发出前 | 6,824 kB | 27,672 kB | 239,784 kB | 652 s |
| +20 s | **curl rc=28 超时，收到 0 字节**（服务端尚未发出任何响应体） | 52,388 kB | 98,716 kB | 221,724 kB | 672 s |
| +35 s | 客户端已断开，handler 仍在跑 | 91,020 kB | 131,164 kB | 208,136 kB | 688 s |
| +45 s | 继续遍历 | 121,644 kB | 179,836 kB | 194,560 kB | 700 s |
| +50 s | — | 143,124 kB | 252,840 kB | 190,044 kB | 712 s |
| +55 s | — | 151,784 kB | 252,840 kB | 183,780 kB | 717 s |
| +60 s | — | 162,840 kB | 252,840 kB | 171,812 kB | 722 s |
| +65 s | — | 173,288 kB | 252,840 kB | 163,104 kB | 727 s |
| +70 s | — | **181,024 kB** | 252,840 kB | 154,216 kB | 732 s |
| +70 s 后 | **SSH 建 channel 超时（`Timeout opening channel`）——设备已失联** | — | — | — | — |

**三个决定性观察**：

1. **内存单调爬升，从不回落**：6.8 → 181 MB，全程无 GC/释放（请求级 arena 只增不减）。
2. **客户端断开后仍在涨**：curl 20 s 就超时退出、`0 bytes received`，但 handler 无任何取消机制，
   继续遍历到 181 MB。这正对应用户观察到的「5s Depth: infinity 请求超时了」。
3. **0 字节收到**：证明 PROPFIND 是**先把整棵目录树的 XML 全量物化到内存缓冲区，最后才写 socket**，
   不是流式发送——所以客户端在服务端干完活之前一个字节都拿不到。

---

## 2. A/B 对照：同一 URL 下 `Depth: 1` vs `Depth: infinity`

URL：`http://127.0.0.1:15244/dav/itvsh/backup/SIS/txt/`（有 3 个嵌套子目录：已读/一般/弃书）。

| Depth | 返回条目数 | 响应字节 | 耗时 | RSS 峰值 |
|---|---|---|---|---|
| `1` | 267 | 191,887 B | 0.39 s | 9,920 kB |
| `infinity` | 642 | 446,183 B | 2.74 s | 12,880 kB |

同一目录，`infinity` 的条目数 = 2.4×、响应体 = 2.3×、耗时 = 7×、RSS 增量 = 3×。
子目录越多、文件越多，递归放大越猛；`SIS/` 根下还包括 `picture/`（11 个子目录）与
`video/`、`game/`，整树展开远超 `txt/` 子树——这就是根目录下 20 s 都跑不完的原因。

---

## 3. 代码根因定位（一手读码）

设备跑的正是 `zig-src` 二进制（`config.zig.json` + `1,455,088 B` 与交叉编译产物同量级）。

1. **`src/webdav.zig:178` + `:828-832`**：`parseDepth` 在**缺少 Depth 头时默认 `.infinity`**
   （对齐 Go 上游），显式 `infinity` 也接受。客户端一个「忘了带 Depth」的 PROPFIND 就触发全树遍历。
2. **`src/webdav.zig:247-257` `walkDir`**：`depth == .infinity` 时对每个子目录**递归**调用自身，
   每层的 `driver.list()` 结果、`davHref` 分配、XML 片段全部挂在同一个 `req.arena` 上。
3. **`src/http.zig:717-719`**：每个请求一个 `ArenaAllocator`，`defer arena.deinit()`——
   只有**请求彻底结束**才释放。递归期间任何中间分配都不会归还。
4. **`src/util/buf.zig:29-37` `Buf.ensure`**：容量翻倍扩容，`alloc/free` 成对；但
   **ArenaAllocator 的 `free` 是 no-op**，所以每次翻倍留下的旧缓冲区（1+2+4+…+N ≈ 2N）
   全部滞留在 arena 里，直到请求结束。响应 XML 越大，浪费近似翻倍。
5. **`src/webdav.zig:185,216,220` + `src/http.zig:385-387`**：`out` 与 `res.buf` 都是同一 arena 上的
   `Buf`，`res.write(out.slice())` 又把整段 XML 复制进 `res.buf`。**峰值内存约为最终 XML 的 3–4 倍**
   （out 的滞留缓冲 + out 本体 + res.buf 本体）。
6. **驱动层整目录进内存**：`itvsh.list`（`src/drivers/itvsh.zig:842`）用 `limit=10000` 一次拉全目录，
   每个 entry 的 name/sign 深拷进 arena；`189CloudPC.getFiles`（`src/drivers/cloud189pc.zig:1547-1589`）
   逐页拉全后一次性 `toOwned()`，name/thumb/md5 全深拷。递归 × 整目录深拷 = 乘性放大。
7. **无上限、无取消**：`PROPFIND` 路径没有响应体大小上限（`max_body`/`max_proxy_body_mb` 只管请求体
   与代理 GET/COPY）、没有深度上限、没有客户端断开检测。客户端超时后服务端继续干活。

**内存放大链**：`Depth:infinity` 递归遍历 → 每层整目录深拷进 arena（只增不减）→
XML 缓冲翻倍且旧块不回收 → 整段再复制进 res.buf → 无上限/无取消 → OOM。

---

## 4. 重启实锤（复现）

| 项 | 触发前 | 触发后（恢复后） |
|---|---|---|
| `boot_id` | `a5cf89d7-4222-4f2d-b437-f00f53aff0f2` | `384f7254-fc50-4553-bb50-efd6b3599aba`（**改变**） |
| uptime | ~735 s | 归零，恢复后 ~105→161 s |
| openlist PID | 353 | 358（**变化**） |
| openlist VmRSS | 181,024 kB（爬升中） | 6,708 kB（正常） |
| SSH 可达性 | — | 约 45 s 建连超时后恢复 |
| 15244 监听 | — | 恢复，`0.0.0.0:15244 LISTEN` |
| 进程数 | — | 1 个，无 `(deleted)` |

**因果紧邻**：RSS 爬到 181 MB / MemAvailable 跌到 154 MB → SSH 建连超时 → 约 45 s 后设备以新
boot_id 回来。时间上紧邻，且唯一变量就是这次 `Depth: infinity` 请求。

**证据边界（诚实说明）**：重启后 `dmesg` 是新 boot 的 ring buffer，旧的 OOM/panic 行已丢失，
因此**没有留下文字版的 "Out of memory: Killed process" 日志**。OOM 判定依据是：
① 逐秒实测的 RSS 单调爬升到 181 MB（+174 MB）且客户端断开仍不停；② `MemAvailable` 同步跌到 154 MB；
③ 512 MB 无 swap；④ `panic_on_oom=1` + watchdog 配置；⑤ 紧随其后的整机重启（boot_id 变化）。
这是复现级的强证据链，但严格说 panic 那一刻的内核日志未能留存。

**排除项**：`dmesg` 里大量 `tokio-rt-worker/meow-vgate: syscall 403` 是 easytier/xray 的既有噪声，
与 openlist（Zig 二进制，非 tokio）无关，且在本次测试前就长期存在，不是触发因素。

---

## 5. 规避与修复建议

**立即可用（客户端侧，无需改代码）**：
- 目录遍历一律用 `Depth: 1` 逐层递归（用户已采用），**不要发 `Depth: infinity`，
  也不要省略 Depth 头**（省略 = infinity）。
- 每次只取一层，可打印进度、可随时中止；单次响应体受控在 KB~百KB 级。

**服务端根治（2026-12-17 已实现，见 §7）**：不全靠客户端自觉——`Depth: infinity` 已改为
**流式 + 逐层 arena + 硬预算**；客户端断开即自然中止；深度/条目超限插 507 标记并告警。

**仍属设备侧、本工程不得擅改**：`panic_on_oom=1` 是光猫宿主内核参数，改为 `0` 可让 OOM 只杀进程
不重启整机，但需用户自行决定。

**运维红线（沿用项目约定）**：不对光猫下重启/停机命令；重启只能由用户发起。本次重启是被测请求
自身触发的副作用，非人工下发。

---

## 7. 服务端修复（2026-12-17 实施）

用户明确要求「不能完全依赖客户端自觉，服务端也要做好防护以及漏洞修复」。已改 `src/webdav.zig`：
`Depth: infinity` 不再走 `walkDir` 整树物化，改走 `propfindInfinity` 流式状态机。

**四项机制**：

1. **流式响应（根治内存物化）**：`res.stream`（`len = null` → chunked），`writeResponse` 每拉一个
   64 KiB chunk 才调用 `infinityRead` 生成一段 XML。首字节立即发出，不再「攒完整棵树再写 socket」。
2. **逐层可释放 arena（消除只增不减）**：每层目录用 `ArenaAllocator.init(app.alloc)`（GPA，可真正
   `free`）跑 `driver.list` 与该层所有 href/date/XML 分配；该层 emit 完立即 `deinit`。请求 arena
   只放状态结构、待办 vpath 拷贝、单条 XML 暂存（~KB）。**内存峰值 ≈ 单个最大目录清单，与树总大小无关**。
3. **客户端断开 = 天然取消**：`writeResponse` 的 `w.writeAll` 在客户端超时/断开时抛错并结束循环，
   `infinityRead` 不再被调用，遍历自然停止——不会出现「客户端走了、服务端还在吃内存」。
   `infinityCleanup` 在 `releaseResponse` 里兜底释放当前层 arena，写失败也不泄漏。
4. **硬预算 + 显式标记（防病态树）**：`PROPFIND_MAX_DEPTH = 32`、`PROPFIND_MAX_ENTRIES = 50_000`。
   超限不再无限展开，而是在 XML 里插入 `<!-- webdav: PROPFIND infinity truncated by server budget;
   use Depth: 1 -->`（合法 XML，客户端可解析）并打 WARN 日志，而不是静默截断。

**兼容性**：`Depth: 0/1` 仍是原缓冲路径（一层，本就有界），既有客户端与测试不受影响；
缺 Depth 头仍按上游语义当 infinity，但现在走受保护的流式路径。

**验证（`zig 0.17.0`，本机 Windows）**：
- `zig build test`：**576 tests，571 passed / 5 skipped / 0 failed**（新增 2 个 WebDAV 回归测试）。
- 新增回归 `webdav: infinity is streamed (not materialised) and respects depth budget`：
  断言走 `res.stream`（chunked、`res.buf` 为空）、逐 chunk 拉完有界终止、XML 良构、深度上限触发
  截断标记。Stub 对任意路径返回子目录，旧实现会无限递归，正是 OOM 结构的最小复现。
- 新增回归 `webdav: Depth:1 stays buffered and never recurses`：钉住兼容路径不变。
- aarch64 交叉编译 `zig build -Dtarget=aarch64-linux-musl -Doptimize=small`：成功，产物
  `zig-out/bin/openlist` = **1,457,432 B**（设备现网 1,455,088 B，+2,344 B）。

**部署状态**：已于 2026-12-17 22:37 部署至设备（见 §8）。**唯一交付路径**为
`tools/build_remote.py`（打包机 10.0.0.4，内含 `ziglib_patch.py` + `ZIG_LIB_DIR`，
576/576 tests、ELF aarch64 stripped、sha256 `413c2b15…`）。此前本机直接 `zig build`
漏设 `ZIG_LIB_DIR` 的产物已作废（会静默丢 ECDSA 套件补丁，见 README 构建节）。
**尚未提交 git**。

---

## 6. 本次操作清单（全部只读/临时）

- SSH 只读采集：`/proc/meminfo`、`/proc/<pid>/status`、`/proc/sys/vm/*`、`dmesg`、`ps`、`config.zig.json`。
- 若干次 `PROPFIND`（`Depth: 1` / `Depth: infinity`）到 loopback `127.0.0.1:15244`，凭据 admin/***。
- 设备 `/tmp` 下的临时采样文件（`exp.sh`、`rss_*.txt`、`resp_*.xml`）随重启清空，无需清理。
- 排查阶段未改代码/配置、未下发 reboot。§7 的修复只改 `src/webdav.zig`（本地工程），
  未部署到设备、未下发任何重启/停机命令、未提交 git。

---

## 8. 部署与真机验证（2026-12-17 22:37）

**产物**：`dist/openlist-aarch64`，1,457,344 B，sha256 `413c2b151d43dde3dddd1eeebd5679d606eead1fab9dc5cd2b2adfdb88cfd64f`，
ELF64 / EM_AARCH64 / statically linked / stripped，由 `tools/build_remote.py` 生成（576/576 tests pass，
ziglib patch 已应用）。与带 `ZIG_LIB_DIR` 本机构建逐字节同 sha；未设 `ZIG_LIB_DIR` 的本机构建是另一个
sha（`27858f04…`），印证了 README 的「唯一交付构建路径」约束。

**留档**：旧二进制（sha256 `62878fdd…`，1,455,088 B）已下载到
`D:/workspace/server/armbian/bin/openlist/openlist`。

**替换流程**：上传至 `/opt/apps/openlist/openlist.new` → chmod 755 + sha256 核对 →
`openlist_start.sh stop`（stop 前核对进程数=1：pid 358）→ `mv -f` → `openlist_start.sh`
（pid 1403，attempt 1 listening 15244）。**设备 uptime 连续（3104→3239 s），未重启设备，仅重启进程。**

**部署后核对**：
- `storage: init finished, 13 mount(s) published` —— 与部署前基线一致（13 个；115 Cloud /
  ThunderExpert 为既有凭据过期 AuthFailed，与本次改动无关）；Quark、UC 初始化无报错。
- RSS 7,040 kB，VmPeak 44,356 kB；`http://127.0.0.1:15244/` wget 返回 0。

**修复真机 A/B（loopback PROPFIND，5 ms 采样 RSS）**：

| 请求 | 响应条目 | 字节 | 耗时 | RSS 峰值 | 说明 |
|---|---|---|---|---|---|
| `txt/` Depth: 1 | 267 | 191,887 | 0.83 s | 10.5 MB | 旧缓冲路径，有界 |
| `txt/` Depth: infinity | 642 | 446,183 | 1.49 s | 9.97 MB | chunked 流式 |
| `SIS/` Depth: infinity | 7,107（40 s 时） | 3,538,944 | curl 超时 28 | **15.36 MB** | chunked 逐块吐出，客户端断开后 RSS 回落到 **7.2 MB** |

对比修复前：同一 `SIS/` infinity 请求单连接 RSS 单调涨到 **181 MB** 并打重启设备；修复后
**峰值 15 MB、断连后回落，uptime 连续**。`MemAvailable` 233 MB。长尾响应来自 itvsh 远程分页延迟，
不是内存问题。测试用 `/tmp` 采样文件已清理。

---

## 9. 部署后进程崩溃排查（2026-12-17 23:34:55，独立缺陷）

**现象**：部署修复版（`413c2b15…`，pid 1403）约 57 分钟后进程消失，设备端口 15244 不在监听。
当时用户正在做 `/itvsh/backup/SIS` 与 `/ecloud_self/硬盘备份/SIS` 的递归 diff（大量 WebDAV 请求）。
**设备未重启**：`boot_id` 仍为 `384f7254-fc50-4553-bb50-efd6b3599aba`（与部署前相同），uptime 连续；
非 OOM，与 §7 的 depth-infinity 内存修复无关。

**证据**：
- `/tmp/openlist.log` 末尾（已留档设备 `/tmp/openlist.crash1403.log` 与本地
  `.temp/openlist_crash_2026-12-17.log`）：
  `[FATAL] signal 11 (SEGV) si_code=2 fault_addr=0x1021078 pid=1403 — restoring default disposition, process will now die`
- 崩溃前有若干 `receiveHead failed: HttpConnectionClosing`（189pc / itvsh），但 `client.send()` 的
  fresh-connection 重试已处理这类错误，**不是崩溃原因**（只是同期日志）。
- 地址分析：`/proc/<pid>/maps` 中 `01000000-01069000 r--p` 为只读段；`fault_addr=0x1021078`
  落在 `.rodata`，`si_code=2` = `SEGV_ACCERR`（写只读页）。
- 用 `strip=false` 临时构建的无符号丢失副本（`.temp/openlist-aarch64-syms`）做符号映射：
  `0x1021078` → `std.Io.Reader.ending_instance.seek`（`ending_instance` 基址 +0x18）。
  `.rodata` 中唯一引用 `ending_instance` 的代码是 `std.http.Client.Response.reader()`
  （`if (!req.method.responseHasBody()) return .ending;`，`.ending = @constCast(&ending_instance)`）；
  我们的 `src/client.zig::readBody` 随后调用 `r.readSliceShort(&chunk)`，其
  `r.seek += copy_len`（即使 copy_len=0 也写回）写只读页 → SIGSEGV。

**触发路径（确定性）**：WebDAV 客户端对**远端存储上的文件**发 `HEAD`
→ `src/webdav.zig::getOrHead` 用 `.method = req.method`（"HEAD"）经 `pclient.send` 回源
→ `sendOnce` 使用 `std.http.Client.request(.HEAD)`，响应后无条件 `readBody`
→ `resp.reader()` 返回只读全局 `ending` → 写 `seek` → 崩溃。
本地/内存文件（`lk.local_path`/`lk.text`）与目录 HEAD 不经过回源，不触发。

**修复**：
1. `src/client.zig::readBody` 入口增加
   `if (!resp.request.method.responseHasBody()) return;`（HEAD/TRACE 响应无正文，绝不调用
   `resp.reader()`），并新增单测
   `readBody skips HEAD responses instead of touching std's read-only ending reader`
   （构造 `.HEAD`/`.TRACE` 的 `std.http.Client.Response`，旧代码会 SIGSEGV，新代码通过）。
2. `src/webdav.zig::getOrHead` 在 HEAD 回源时把上游 `Content-Length` 补回响应头
   （循环里原会跳过 `Content-Length`，否则 HEAD 只看到 0；对齐 Go `maps.Copy` 语义）。

**构建（唯一交付路径）**：`tools/build_remote.py`（paramiko venv python）：
**577/577 tests passed**（含新增回归），交叉产物 `dist/openlist-aarch64`
1,457,520 B，sha256 `0dc0b22044fba01e2a9efee92328cbea2f8bf233a8d4a05c3b2fe71c58523a41`。

**再部署（仅进程重启，未重启设备）**：留档旧件 `/opt/apps/openlist/openlist.413c2b15` →
核对进程数 1（pid 11516）→ `openlist_start.sh stop` → 核对 0 进程/端口关闭 →
`mv` 新件 + 核对 sha256 → `openlist_start.sh`（pid 12098，attempt 1）→
`13 mount(s) published`；`boot_id` 仍 `384f7254…`、uptime 连续；`115 Cloud / ThunderExpert`
仍为既有凭据过期 AuthFailed，与本次无关。

**真机验证**：`curl -s -I -u admin:*** http://127.0.0.1:15244/dav/itvsh/builds/openlist/proxy_3fec9aa.txt`
返回 `HTTP/1.1 200 OK` + `Content-Length: 2457`，进程仍为 pid 12098；日志 00:04:58 出现一次
itvsh `receiveHead failed: HttpConnectionClosing` 后自动重试成功（正是 HEAD 回源路径）。
修复前同一请求会按上述确定性路径让进程 SIGSEGV。

---

## 10. 大文件下载 OOM 重启（2026-12-18 00:45 前后）与流式回源修复

**现象**：用户侧测试 `/dav/itvsh/backup/SIS` 下的 1.2 GB / 4.3 GB 视频（如
`050914_843.mp4`）GET 下载时，服务端挂死 60 秒 0 字节，随后**设备再次重启**
（boot_id `384f7254-fc50-4553-bb50-efd6b3599aba` → `7a1af93a-67dc-4a12-b9e7-853efd6647d0`，
uptime 归零；恢复后 pid 343、`13 mount(s) published`、`MemAvailable` 约 232 MB）。
512 MB 无 swap 且 `panic_on_oom=1`，OOM 即整机重启。

**根因（内存全量缓冲，三处同源）**：
1. `src/webdav.zig::getOrHead` 远端分支与 `src/download.zig::handleDownload` 远端代理分支都用
   `pclient.send(...)`：整份响应先读进请求 arena 的 `Buf` 才往后写。`client.zig::readBody`
   还是**先 `append` 后检查 `limit`**——`Buf.ensure` 容量翻倍 + arena 不释放旧块，实际峰值
   ~2 × 256 MiB，在到达 `error.ResponseTooLarge` 之前就已 OOM；且首字节要等整份响应缓冲完
   ⇒ 客户端表现为 60 秒 0 字节。上游忽略 Range 回 200 全量时（itvsh 实际行为），Range 透传
   也同样命中。`/p/` 的 Range 分支即使想切片，也建立在全量缓冲之上。
2. `webdav.zig::copy` 远端大文件走 `fetchBytes` 整份读入内存，同样会在 512 MB 设备上 OOM。

**修复（全程 ~16 KiB 恒定内存）**：
1. `src/client.zig`：
   - 新增 `Stream` + `openStream()` / `openStreamOnce()`：只读到响应头，正文由 `Stream.read`
     逐块拉取（单次 ≤ 16 KiB，避免慢上游攒满大缓冲导致首字节延迟）；支持
     `.follow_redirects` 循环（301/302/303/307/308，303 及 POST 改 GET）、握手/头阶段重试一次
     `HttpConnectionClosing`；HEAD/TRACE 不调用 `resp.reader()`（沿 §9 修复）；
     `close()` 已读完走 `request.deinit()` 归还连接，未读完/失败走 `forceCloseRequest`
     （`connection.closing=true` + `reader.state=.ready` 后 `deinit`，不排空剩余正文）。
   - `readBody` 改为 `append` **之前**检查 `out.len + n > limit`。
   - `sendRawOnce` 失败清理改为只关闭本连接并 `release`，`dropPooledConnections` 改
     `resize(0)`/`resize(cap)` 仅清空闲连接 —— 不再 `connection_pool.deinit()` 整个池
     （否则会销毁其它请求仍在使用的流式连接）。
2. `src/webdav.zig::getOrHead`：远端 GET/HEAD 改用 `openStream`；GET 正文挂
   `res.stream`（`len = null` → chunked，`ProxyStream` 每次 16 KiB 转发），HEAD 读完头即
   `close()` 并补回 `Content-Length`；非 2xx 仍返回上游状态码。
3. `src/download.zig::handleDownload`：远端代理改用 `openStream` + `ProxyStream{ skip, remaining }`；
   非 200/206 也流式透传状态码与正文；上游对 Range 仍回 200 时，本端**流式跳过** `rg.start`
   并只转发请求窗口，外层补 `206` + `Content-Range`，读够即 `close()` 上游，不缓冲。
4. `src/webdav.zig::copy`：本地/文本分别用 `FileSource` / `ConstSliceSource` 流式 `driver.put`；
   远端 ≤ 8 MiB 仍 `fetchBytes`，> 8 MiB 用 `HttpSource`（严格按递增 offset 顺序读，适配
   现存驱动顺序写的 `put`），不再整份入内存。

**构建**：`zig-src/tools/build_remote.py`（带 paramiko 的 venv python）→ **577/577 tests pass**；
`dist/openlist-aarch64` 1,464,320 B，sha256
`d0d991df7afd9e79fdf4ef8e67665a109124be00be467c0ee2a2d1efc2443fb1`。

**本地流式回归**（`zig-src/.temp/streamtest/test_stream.py`，本机 native `openlist.exe` +
假 WebDAV 上游返回 400 MiB 全零正文、**故意忽略 Range 总回 200**，存储 `web_proxy=true`）：
- `/dav/fake/big.bin`：HEAD `200` + `Content-Length: 419430400` + 0 字节正文；
  GET 完整 `419430400` B，首字节 0.007 s，1.57 s 完成，进程峰值 RSS **5892 KB**（修复前
  200 MiB 就会触发 OOM/TooLarge）；客户端中途断开后服务存活，RSS 5640 KB。
- `/p/fake/big.bin`：GET 完整 `419430400` B，峰值 RSS 5892 KB；
  `Range: bytes=100000000-100002047`（上游回 200 全量）→ 本端 `206`、正文 2048 B、
  `Content-Range: bytes 100000000-100002047/419430400`，0.223 s（流式跳过 100 MB，不缓冲）。

**部署（仅进程重启，未重启设备）**：核对旧进程数 = 1（pid 343）→
`openlist_start.sh stop` → 上传 `tmp/openlist.new`，sha256 核对 `d0d991df…` →
`mv` 替换 → `openlist_start.sh` → pid **865**、`13 mount(s) published`、RSS ~7 MB；
`boot_id` 仍 `7a1af93a-67dc-4a12-b9e7-853efd6647d0`、uptime 连续。

**遗留**：未在生产凭据下重放真机 4.3 GB GET（本地 400 MiB 等价上游回归已覆盖流式/切片/
断开路径）；`zig.max_proxy_body_mb` 现在只约束仍走 `send()` 的缓冲路径，流式代理不再受
256 MiB 限制；未 git commit。

---

## 11. 128/112 对账：下载慢、Range、400、上传 413、COPY/MOVE 500（2026-12-18 22:10–22:25）

用户实测：128 个文件只落地 112，缺的 16 个全是视频。逐条对照 Go 源码与真机实测结论如下。

### 11.1 下载慢（1.2 GB / 440 s）：瓶颈在 itvsh 上游，不在光猫/Go/Zig 代理

**真机实测**（设备本地 curl，2026-12-18 22:19–22:22）：
| 路径 | 结果 |
|---|---|
| 直连 itvsh 下载 URL（`SKY-310-FHD.mp4`，4,290,799,242 B，新 token） | 15 s 下载 35,651,241 B = **2.27 MB/s** |
| 经本机 Zig `/p/`（同一文件，签名 URL） | 15 s = **1.29 MB/s**（首次），10 s = **2.10 MB/s**（复测，进程 CPU 710 jiffies/10 s ≈ 单核 71%） |
| 上游加 `offset=1048576&bufsize=1048576` | 仍回 `Content-Length: 4290799242` 全文件 —— **上游忽略 offset/bufsize**，不能分块并发 |

即 itvsh 云盘单连接上限约 **2–2.3 MB/s**；1.2 GB ÷ 2.3 MB/s ≈ **8.7 分钟**（与用户 440 s 吻合），
4.3 GB ≈ **31 分钟**（超时中止）。千兆局域网与此无关：瓶颈在 WAN 上游，Go 实现拿到的是同一条
上游 URL 和同一份 CDN 限速，**换 Go 不会变快**。

**Go 源码对账**：`server/common/proxy.go:67` 用 `utils.CopyWithBuffer(w, res.Body)`
（`pkg/utils/io.go:289-299`，**64 KiB** `io.CopyBuffer`）；无 `max_proxy_body`、无内置限速
（速率限制只在显式配置的 `StreamMaxClientDownloadSpeed`/`StreamMaxServerDownloadSpeed`）。
Zig 流式路径 16 KiB/次，但本地假上游回归 400 MiB/1.2 s（§10）证明 16 KiB 不是吞吐瓶颈；
真机直连与代理速率同量级（2.27 vs 2.10 MB/s），确认上游限速是主因。

### 11.2 Range 忽略（请求 8 MB 返回整份）

- Go `server/common/proxy.go:53-72` 透明代理：`net.ProcessHeader` 把客户端 `Range` 原样转发，
  `maps.Copy(w.Header(), res.Header)` 后 `CopyWithBuffer` 全量拷贝；**上游忽略 Range 回 200 时
  Go 也不切片**。只有存储开了 `ProxyRange`（`drivers/{139,alias,alist_v3,openlist}/meta.go`）才走
  `internal/stream/util.go:107-117` + `internal/net/util.go:310-324` 的客户端侧 skip/limit；
  itvsh 在 Go 侧没有该开关（Zig 独有驱动）。
- Zig 当前状态：**`/p/` 已修**（§10 的 `ProxyStream{skip,remaining}`）；真机复测
  `Range: bytes=0-8388607` → `206 Partial Content` + 正文 **8,388,608 B** + 正确 `Content-Range`。
  `/dav/` 透明代理仍按 Go 语义原样转发上游 200 整文件（`webdav.zig:681-753`，无切片逻辑）——
  这正是用户看到的现象。若希望 WebDAV 客户端也拿到 206，可把 `/p/` 的 skip/remaining 逻辑
  移植到 `webdav.zig::getOrHead`（会与 Go 透明代理语义有偏差，需明确取舍）。

### 11.3 「愛姉妹」3 个视频 GET 400：itvsh 上游返回，Zig 原样透传

真机复现：`/p/itvsh/backup/SIS/video/愛姉妹+1人の果実+第二夜.RMVB`（106,182,226 B）→
`HTTP/1.1 400`，正文 `{"msg":"upload/download token expired","code":1009}`。
**直接 curl 上游同一 URL**（不经 Zig）也返回同样的 400/1009，证明是 itvsh 侧 token/内容审核拒绝，
不是 Zig 的 URL 编码或代理问题。3 个文件分别为第一/二/三夜（106–116 MB），文件名都含 `+`；
`itvsh.zig::link` 用 `.form` 编码把 `+` 正确写成 `%2B`（`util/url.zig:56-69`），与 Go 的
`url.QueryEscape` 一致。Zig 只是遵循 Go `common.Proxy` 的"上游状态码原样透传"语义
（`webdav.zig:710-717`、`download.zig:605-633`）。

### 11.4 上传 64 MB→201 / 70 MB→413：Zig 独有的 `zig.max_upload_mb`

- Go 源码**没有**任何等价物：`max_upload_mb`、`MaxUploadSize`、`MaxBytesReader`、`413`
  在 Go 代码中零命中；`server/handles/fsup.go` 直接流式转发 body；WebDAV PUT
  （`server/webdav/webdav.go:339-424`）也不做大小闸门。
- Zig：`config.zig:711` 默认 64，`main.zig:203-217` 转成 `max_body = 64 MiB`，
  `http.zig:895` 用 **`n > max_body`** 判定 —— 所以正好 64 MB 放行（201），70 MB 回 413，
  与观测完全一致。
- ⚠ 直接把 `zig.max_upload_mb` 设 0 有风险：`http.zig:1003-1012` 把 >16 MiB 的请求体
  落 `temp_dir`，生产 `temp_dir=/tmp` 是 **tmpfs（220.9 MB，已用 20.2 MB）**，
  512 MB 无 swap + `panic_on_oom=1` 下，大文件会再次把设备打重启。要放开必须先把 spool
  改到闪存目录（`/` 只剩 26.1 MB，也需先清理）或使用分片上传会话落盘。

### 11.5 COPY/MOVE 500 与 Content-Range 覆盖：目标端 189 云盘审核 + 上游同款语义

**设备日志实证**（`/tmp/openlist.log` 01:16–02:57）：
```
[189pc] .../initMultiUpload: AuditErrorCode ... fileName security check not pass
webdav: copy put /ecloud_self/硬盘备份/SIS/txt/...: UpstreamError
[189pc] .../commitMultiUploadFile: InfoSecurityErrorCode ... file md5 is in black list, security check not pass
[189pc] .../renameFile.action: res_code FileAlreadyExists ... newFileName = ROSI_021_002.JPG
webdav: move /ecloud_self/硬盘备份/SIS/picture/ROSI/NO.021/ROSI_021_002.jpg: failed
```
即 COPY/MOVE 的 500 来自**目标端 189CloudPC 的文件名/ MD5 黑名单审核与重名冲突**，不是 Zig
的 copy/move 实现缺陷。Go `server/webdav/file.go:35-74,80-107` 对任何 `fs.Copy`/`fs.Move`/`fs.Rename`
错误也一律回 500，且 `Overwrite` 头在函数里被忽略（源码自带 TODO）——Go 同样如此。

**Content-Range 追加**：Go `handlePut` 从不读取 `Content-Range`，固定覆盖写并返回 201
（`webdav.go:339-424`）；Zig `webdav.zig:785-828` 同样忽略。正确的分片上传入口是会话 API：
Go `server/handles/multipart.go:138-163`（`X-Upload-Id` + `X-Chunk-Index`）与
`server/router.go:216-225`，Zig 对应 `/api/fs/multipart/*`（`X-Upload-Id`/`X-Chunk-Index`，
会话 30 min TTL）；S3 兼容走 `uploadId`/`partNumber`。**但**即使改走分片会话，189 云盘对这 16 个
视频的文件名/MD5 审核仍会拒绝 —— 换传输方式解决不了目标端审核。

### 11.6 结论与可选动作

| 现象 | 归属 | 动作 |
|---|---|---|
| 1.2 GB/440 s、4.3 GB 超时 | itvsh 上游 ~2.3 MB/s 单连接限速 | 无服务端开关可解；Go 同样慢；不要继续调 Zig 缓冲 |
| Range 8 MB 返回整份 | `/dav/` 按 Go 透明代理语义；itvsh 不支持 Range | `/p/` 已可用 206 切片；如需 `/dav/` 也切片需主动偏离 Go |
| 3 个 愛姉妹 400/1009 | itvsh 上游 token/内容审核（直连复现） | 无 Zig 侧修复；上游问题 |
| PUT 70 MB 413 | Zig 独有 64 MiB 闸 | 先解决 spool 落盘，再考虑设 0；Go 无此限制 |
| COPY/MOVE 500 | 189 云盘审核/重名（日志实证），Go 也回 500 | 换目标存储或改文件名/MD5；非 Zig bug |
| Content-Range 覆盖 | Go WebDAV PUT 同款语义 | 用 multipart 会话；但审核仍会拦 |

**未做**：未改生产配置、未改代码、未 git commit；以上均为只读排查与有界实测。

---

## 12. 把 `/p/` 的 Range 切片逻辑移植到 `/dav/`（2026-12-21）

**改动**（仅 `src/webdav.zig::getOrHead` 远程代理分支 + 同文件 `ProxyStream`）：

1. 远程分支先用 `download_mod.parseRange(rh, total)` 解析客户端 `Range`；
   `.unsatisfiable` → `416` + `Content-Range: bytes */total`，与 `/p/` 一致
   （原先 `/dav/` 完全不解析，原样转发给上游）。
2. 透传给上游的 `Range` 改为归一化 `bytes=start-end`（与 `/p/` 同款）；
   suffix range 已由 `parseRange` 按 total 换算。
3. 上游**回 200**（忽略 Range、返回整份）时，本端用 `ProxyStream{skip,remaining}`
   **流式跳过** `rg.start` 并只转发请求窗口，外层补 `206` +
   `Content-Range: bytes start-end/total`；读够即 `close()` 上游，内存恒定。
   上游**真回 206** 时不切片，其 `Content-Range` 等头原样透传（Go 透明代理语义保留）。
4. HEAD + Range 切片时，`Content-Length` 改为窗口长度而非整份文件大小，
   与 GET 的 206 对齐；无 Range 时仍透传上游 `Content-Length`。
5. `webdav.zig::ProxyStream` 增加 `skip`/`remaining`，`proxyStreamRead` 复用 `/p/`
   的丢弃/截断实现（与 `download.zig` 逻辑一致，未抽公共模块以免扩大改动面）。

**验证**：
- 本地 `zig build test`：**572/577 pass（5 skip）**；`tools/build_remote.py`：
  **577/577 tests passed**，产物 1,464,912 B，sha256
  `d966fb7644520385a084a4e47eff0d8f32b21b0fdeee9fe3034f2e4ae5182a0a`。
- 本地集成回归 `zig-src/.temp/streamtest/test_stream.py`（400 MiB 假上游**故意忽略 Range**）：
  `/dav/fake/big.bin` `Range: bytes=100000000-100002047` → **206**、正文 **2048 B**、
  `Content-Range: bytes 100000000-100002047/419430400`（0.283 s）；
  `/dav/` HEAD 同 Range → **206** + `Content-Length: 2048` + 正确 `Content-Range` + 0 正文；
  全量 400 MiB GET 仍 1.52 s、峰值 RSS 5908 KB；`/p/` 测试不受影响；
  客户端中途断开后进程存活、RSS 回落。
- 真机部署：旧 pid 345（计数=1）→ `openlist_start.sh stop` → 上传 `tmp/openlist.new`
  并核对 sha256 `d966fb76…` → `mv` → `openlist_start.sh` → pid **795**，
  `13 mount(s) published`，HTTP 200，RSS 7052 KB；`boot_id` 仍
  `b833d382-7486-4cd3-a56b-514e4b8a778b`、uptime 连续（未重启设备）。
  设备侧未做带凭据的 `/dav/` Range 实测（admin 口令不可得），以本地集成回归覆盖。

**注意**：这是**刻意偏离 Go 透明代理语义**的改动 —— Go `common.Proxy` 在上游忽略
Range 时把整份 200 原样交给客户端；本实现改为在服务端切出 206 窗口。对 WebDAV 客户端
（如 rclone、视频拖动）更友好，且不会增加内存占用。未 git commit。
