# openlist-zig 长期记忆（2026-11-05 精简）

## 项目

- `D:\workspace\OpenList-zig` = Go 上游（`drivers/ server/ internal/ pkg/ main.go`）+ Zig 移植（`zig-src/src`）；**交付以 Zig 为主**，Go 树是**唯一上游事实来源**（别去 GitHub 拉）。
- 前端走 `cdn` 或 `dist_dir`，都不配 ⇒ 占位页；`public/dist/` 只有 README ⇒ **仓库内无前端产物，加不了 UI 控件**。
- 根目录整洁铁律：只允许上游文件 + `zig-src/ .github/ .workbuddy-ai/`。

## 驱动（15 存储 / 14 挂载，均有单测）

local/webdav/strm、itvsh；189 个人(`189Cloud`)/家庭(`189CloudPC`)；123(`123Pan`)、quark+UC、115、aliyun、wopan（未真机）；迅雷 `Thunder`/`ThunderExpert`/`ThunderWeb`（`/thunder` 长期 errored，**日常用 `/thunderweb`**）；123Open/QuarkOpen/115Open = 编译期可选。
- **`factory.key` 逐字节等于 Go `driver.Config.Name`**，不设别名；中文展示名来自 bundle 的 109 条映射，`label` 只进启动日志。
- `pan123`/`quarkuc`/`itvsh` 上游 Copy 即 NotSupport ⇒ `.copy=null`（有测试钉住）。
- 可选驱动用 `opted()` 而非 `has()`；`-Ddrivers=` 只传 Zig 文件名。**addition_schema 键 = Go json tag**；select 的 `options` 必须是逗号字符串。
- **迅雷网页版**（`zig-src/docs/THUNDER_WEB_RE_2026-10-20.md`）：`captcha_sign="1."+15 轮 md5(prev+salt)`，盐表随发版变 ⇒ `tools/thunder_web_sign_harness.js` 重取；refresh_token **不轮换**，`4126` 真因是多实例并发 refresh；登录 4 步纯 HTTP（SSO cid `XW5SkOhLDjnOZP7J` + PKCE S256）。
- **WoPan refresh_token 一次性轮换**：只能由驱动刷（成功即 `save()` 落盘），外部探针刷一次就消费掉必丢。115/WoPan 依赖仓库外 SDK ⇒ 只能真实 API 回归。令牌 `zig-src/tools/creds.local.json`（gitignored 0600）。
- 迅雷 S3 必须 virtual-hosted；登录限频别在循环里重建存储。189 个人云 list 有秒级最终一致性延迟（家庭云无）。
- **BaiduNetdisk / Onedrive 暂不移植**（10-16 明确）；重启信号 = 用户说「百度网盘也要」。

## 构建

- Zig 0.17.0：`C:\Program Files\zig-x86_64-windows-0.17.0\zig.exe`；**基线 551 pass + 4 skip**（`zig-src` 下跑，一律带 `--summary all`，判据 `N pass, M skip`；末尾 `failed command` + 退出码 0 是误导，属正常）。
- 必须：① `tools/ziglib_patch.py "<toolchain>/lib" C:/zigcache/olz-ziglib`（`grep -c "openlist-zig patch"` = 2）；② **`ZIG_LIB_DIR=C:/zigcache/olz-ziglib`**（`--zig-lib-dir` 0.17 不认）；③ cache → `C:/zigcache/olz`。
- **🔴 裸调 `zig build`（漏 ZIG_LIB_DIR）= 静默丢 TLS 补丁**：部署后 Quark/UC 消失（14→12）。**最终判据：部署后 grep `mount(s) published` = 14**（尺寸判据会失效）。
- 单测一律 `std.testing.allocator`；D 盘满会假报 NoSpaceLeft/泄漏，写盘只写 `/tmp`。
- **Zig 0.17 坑**：裸 `assert`→`std.debug.assert`；`**` 数组重复非法；新方法必须放进 struct；`_ = self;` 在 self 已用时编译错误。
- **CLI**：`openlist version` / `-v`；裸 positional 必须 `.json` 结尾，否则 `unknown command` + exit 2；输出走 stderr。
- 打包机 `10.0.0.4`（`tools/build_remote.py`）。`remote.py`：远端命令作单个带引号参数、绝对路径、`--put` 去前导斜杠；**经 SSH 的远程删除/移动被 sandbox 拦截** ⇒ 需用户手动。

## ★ 用户硬要求（不得以简化/体积/困难跳过）

- **Go 配置必须无缝迁移**（`tools/import_go_config.py` 无损版）；**允许 SQLite（C 桥接）、无 1MB 体积上限、交叉编译不是 Zig 弱项**。
- **核心算法逐函数对齐 Go，不得自创**：`TwoHashPwd` 双层加盐 + `StaticHashSalt="https://github.com/alist-org/alist"`、签名、JWT claim、时间格式。
- 不支持的驱动/端点给**明确可查询**的理由（进 `zig-src/docs/STATUS.md`），不静默丢弃。

## WebDAV 遍历铁律（2026-12-17 实锤）

- **绝不对 WebDAV 发 `Depth: infinity`，也别省略 Depth 头（省略=infinity）**——会触发 openlist 递归全树、
  RSS 单调涨到 181MB 并把整机打重启（复现见 `zig-src/docs/INCIDENT_2026-12-17-webdav-depth-infinity-oom.md`）。
  目录差异/遍历一律 `Depth: 1` 逐层递归。
- 光猫 512MB 无 swap、`panic_on_oom=1`+watchdog ⇒ OOM 直接整机重启而非只杀进程；重启后 dmesg 无 OOM 行（ring buffer 清空）。
- 生产二进制实测路径 `/opt/apps/openlist/openlist`（非 MEMORY 旧记的 `/opt/armbian/bin/...`），config `/opt/apps/openlist/config.zig.json`，端口 15244。
- **2026-12-18 修：WebDAV HEAD 回源 SIGSEGV**——std `Response.reader()` 对 HEAD/TRACE 返回只读全局
  `ending_instance`，`client.zig::readBody` 调 `readSliceShort` 写 `seek` 踩 `.rodata`（fault_addr
  0x1021078, si_code=2）。`readBody` 的 `!resp.request.method.responseHasBody()` 早退不可删；详见
  `INCIDENT_2026-12-17-webdav-depth-infinity-oom.md` §9。

## 真机铁律（光猫 192.168.1.1:10022，测试只在 `/tmp/olz`）

- **绝不碰** `/opt/sq/openlist`、Go 的 `config.json`/`data.db`；**绝不用子串筛进程**（10-15 误杀过生产），只按 pidfile / `--port <n>`。
- **生产**：`/opt/armbian/bin/openlist/openlist server --config .../config.zig.json`，日志 `/tmp/openlist.log`，端口仅 **15244**；启停 `/opt/script/openlist_start.sh [stop]`；**无看门狗**。
- **🔴 绝不对光猫下重启/停机命令**（无 `reboot`；`ubus call system reboot` 会杀 easytier/xray 却不完成）。**重启只有用户能发起**。
- **重启生产前必须数进程**（遍历 `/proc/*/exe`）——必须 1 个且不带 `(deleted)`（10-20 曾 3 个抢 15244 写坏 config）。
- `/tmp` = tmpfs **220.9 MB**；`temp_dir=/tmp/cache` 同属 tmpfs。日志稳态 ≈0–1 行/分，细节用 `--log-level debug`。
- SSH cwd `/root` ⇒ 绝对路径；起后台服务必须 `< /dev/null`；busybox 无 `curl`/`pkill`/`setsid`、`wget` 无 `--header`；本机 `tools/deploy_device.py` 跑不了（paramiko）⇒ `scp` + `chmod 755` + `nohup ./openlist ... --port 15399`（免密）。
- **留档**：`/opt/armbian/...`→`D:/workspace/server/armbian/...`；`/opt/script`、`/opt/apps`、`/root`→`D:/workspace/server/f4610u/...`；只留最新。改运行中脚本：put 到**同盘** `/opt/script/<name>.new` → `sh -n` → `mv -f`（不能从 /tmp mv）。换二进制：`openlist.new` → `chmod 755` → stop → `mv -f` → start。

## ★ 前端走 CDN，绝不在设备养前端副本

- **quark/UC TLS 失败 = 缺 ECDSA 套件补丁**（非 CA）：Zig 0.17 std 只 offer ECDHE-RSA ⇒ 必须 offer c02b/c02c/cca9（改 `tls/Client.zig` 四处）。**症状静默**：`TlsInitializationFailed`、14→12、服务照常 200。
- **Zig 0.17 std resolv.conf bug**：`HostName.zig` 遇文末无换行报 `EndOfStream` ⇒ 全部外网 `ResolvConfParseFailed`；确保 `/etc/resolv.conf` 末尾有 `\n`。
- `zig.cdn_fallbacks` 逐个重试 2 次；`RawIndex` 要带出实际生效的 cdn 覆盖 `site.cdn`；`registry.npmmirror.com` 专拦 .html（451）⇒ 不能做外壳源。

## 血的教训（踩过的坑）

1. 手拼 JSON：`Buf.append` 不转义，只有 `Buf.print` 转义 `{{}}` ⇒ 严格 JSON 测试兜底。
2. 内联 `<script>` 不解 HTML 实体 ⇒ `&amp;&amp;` 语法错整段不执行；改前端至少 `node --check`（`tools/check_builtin_js.py` 已接 build 第 0 步）。
3. 契约字段 bug 光看状态码发现不了：`/api/me` 曾缺 `sso_id`/`allow_ldap`/`otp`、多 `otp_secret` ⇒ 登录转圈；逐字段对 Go struct tag，`permission` = `0x71FF`。
4. catch 里的 `try` 会跳过配对 unlock ⇒ 死锁；catch 里一律 `_ = f() catch |e| {...}`。
5. 临时目录生命周期必须长过会写它的配置对象；`driver.ProgressFn` 是 0–100 百分比；`addition` 是字符串不是对象。
6. 路由白名单：`handle()` 只放行已知前缀进 `handleAuthed`，加端点必须同步改。
7. 架构：每请求一个 ArenaAllocator（`http.zig:622`）；`Client` 每实例一把全局锁（`client.zig:159`）；`model.Obj` 无 ID ⇒ 189 靠路径逐段翻页找 ID。
8. busybox ash 的 `trap 'cmd' INT TERM` 跑完会从中断处继续循环 ⇒ trap 里必须显式 `exit`。
9. **协议实现只用一个客户端验证 = 必然漏**：每加一层协议至少两套独立实现回归（pscp 只发 CHANNEL_EOF，OpenSSH 自己发 CLOSE）。
10. **`Transport.readPacket` 返回分配块 +5 的子切片，不能直接 free** ⇒ 用 `readPacketOwned`/`OwnedPacket.deinit`。
11. **「验证假通过」三连**：`timeout`/`env` 套在 Git Bash 的 pscp 前静默不执行；paramiko rekey 计数改实例属性无效；造数据 `bytes(range(256))*(kib//256+1)` ⇒ 512 KiB 只生成 768 B。**生成数据必须 assert 钉死长度**。
12. **512MB 光猫 `panic_on_oom=1`：远端正文绝不整份入内存**。代理/下载/COPY 必须走 `client.openStream` + `res.stream`（16 KiB 恒定缓冲）；`readBody` 先查 limit 再 append（arena 不释放旧块，Buf 翻倍≈2×）；未读完的流关闭走 `forceCloseRequest`（closing+ready，不 drain）。
13. **生产环境事实（2026-12-18 实测）**：itvsh 云盘单连接仅 ~2.3 MB/s（直连/经 Zig 同量级），忽略 Range/offset/bufsize —— 大视频慢不是 LAN 或 Go/Zig 代理的锅；189CloudPC 目标端按文件名/ MD5 黑名单审核（日志 `AuditErrorCode`/`InfoSecurityErrorCode`），导致 COPY/MOVE 500；`zig.max_upload_mb=64` 是 Zig 独有闸门（Go 无），但 >16MiB body 落 `/tmp` tmpfs，放开前必须换落盘目录。

## 边界与 API 契约

- **刻意不做**：分享 / SSH 公钥 / webauthn / 2FA / LDAP / 多用户·SQLite·SSO / 搜索索引 / 离线下载 / S3·FTP·MCP 服务。中心思想：单管理员管整个存储。
- **Zig 特有**：itvsh 驱动、CDN fallback、`@zig-setup`、`zig.*` 配置块、编译期驱动白名单、内置页首装面板。
- **分片上传**（STATUS §57/§58）：`/api/fs/multipart/*` 全实现，`multipart_enabled=true`；`mp_*` 四槽位（189pc 直传零落盘），其余回退（落 `temp_dir` 稀疏文件）；`mp_begin` 回写生效片大小；会话 30min TTL；日志 `multipart: init ... direct=true/false`。
- **`zig.max_upload_mb`（默认 64 MiB）**：>4 MiB 请求体落 `temp_dir`（生产 tmpfs 吃 RAM）⇒ 大文件 OOM；超限回真实 413 JSON；0 = 恢复 8 GiB。WebDAV PUT 同用；分片 pwrite 撞 `NoSpaceLeft/DiskQuota` ⇒ 会话判死 + 413。
- **`/api/*` 未注册路径 = 真实 501 JSON**（`not implemented: <METHOD> <PATH>`，刻意偏差 Go 的 200+HTML），**不能用 `res.jsonError`**；`/api/` 之外仍是 200+shell / 405。调试可用 `config.zig.json` 的 `zig.token` 当 `Authorization`。
- **登录限速（`api.zig` `LoginThrottle`）**：按对端 IP 分桶（64 桶 LRU，`util/peeraddr.zig`，Windows 恒 null ⇒ 全局桶）；HTTP 登录 / WebDAV `/dav` / SSH 三处共用；**「没带凭据」不计数**；锁定期内每次尝试续期。**上游事实**：Go HTTP 登录用 `ClientIP()`（纯 IP）、FTP 用 `RemoteAddr()`（带端口）、上游 SFTP 无 `LoginCache` —— 别再说「上游用 IP:端口」。11-01 真机验过同 IP 跨协议共用（换目的地址⇒换来源 IP；`--sftp-ssh` 只绑 127.0.0.1 ⇒ `ssh -L` + pscp 当第二客户端）。

## SFTP 服务端（11-01 收尾）

- 分层：`sftp/protocol.zig`（v3）+ `session.zig`（句柄/路径归一）+ `handler.zig`（两个窄接口 `Resolver`/`Fetcher` 便于纯单测）+ `ssh.zig`（curve25519 + ssh-ed25519 + aes128-ctr + hmac-sha2-256）+ `channel.zig`（RFC 4254/4252）+ `sftp_wire.zig`。
- 断点续传 `preloadExisting`；`size_known` 判据 `size > 0`，**已知大小的上游短读必须回 FAILURE**（只有 `size_known==false` 才当 EOF，否则静默截断）；续传时 `details().size <= 0` 一律拒绝；服务端主动 rekey（`sftp.rekey_mb` 默认 1024，KEX 期间包进 Stash）；host key 0600。
- 收尾必须按 RFC 4254 §5.3 **双向 CLOSE**（只发 EOF+CLOSE 就关 socket ⇒ Winsock RST ⇒ psftp quit 随机 abort），`closeChannel` 幂等（STATUS §60.38）。
- 回归：`tools/sftp_ssh_e2e.py`（双向 rekey/续传/3 MiB 完整性）、`tools/sftp_interop.py`（psftp/WinSCP/rclone 逐字节比对，全 SKIP 时退出码 2）。
- `--sftp-plain` **已删除**（用户决定），连带删 `servePlain`/`connThread`/`serveStream` + `tools/sftp_probe.py`。**不做前端开关**（无前端产物 + `setting/save` 写 `zig.*` 而 SFTP 读 `sftp.*` + 监听器无 stop 句柄）。

## 文档与留档

- 权威待办 `zig-src/TODO.md`（只放未做项）；编年 `zig-src/docs/STATUS.md`；驱动审计 `docs/AUDIT_2026-10-18-drivers.md`。
- 分片上传真机验收 `tools/multipart_upload.py`（Git Bash 给 `--path` 加 `MSYS_NO_PATHCONV=1`）。
- **pan115 fixture 铁律**：`src/drivers/115list_fixture.json` 必须入库；真机原文 `115list_sample.json` 永不入库。
- 磁盘紧张是老问题；npm pack 的 23MB 前端包用完立刻删。
