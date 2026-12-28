# 芥末链路 · 全互联版（v5.0.0）

> v5 协议：PC 端须先由手机授权才能使用信令；授权后入房不做逐端配对/信任；房间号由信令服务器分配；加入房间必须带房间 Key；应用层不设 P2P 流量大小上限。

## 版本口径对照表

| 维度 | 现值 | 代码位置 | 含义 | 是否进 join wire |
|---|---|---|---|---|
| 客户端身份层版本 `CLIENT_VERSION` / `VERSION` | `5.0.0` | `wasabi-link-pc.js`、`wasabi-link-mobile.js`、`wasabi-id47.js` | P-256（id47）身份通道版本；create/join 帧 `clientVersion`、SDK `version` 导出 | 是 |
| 应用版本 `AppVersion` | `1.00` | 装载器 `模型装载器.ps1`（关于弹窗）；APK `versionName=1.30 / versionCode=266` | 打包/UI 版本，面向用户展示 | 否 |
| 协议基线标签 | `3.3.0-aligned` | `wasabi-link-mobile.js` 的 `PROTOCOL_BASELINE` | 仅历史标签 | 否 |

> `5.0.0` 是新式 `create/join + Key` 房间的客户端身份层/wire 版本。服务端当前 `LINK_MIN_VERSION=4.7.0`，并保留旧 4.7 `join` 的 legacy 房间通道作过渡；新式房间的 PC 端在 create/join 前仍必须先由手机授权，授权后房间内不再做逐端配对/信任。

## 接入线路（线上清单，无内置兜底）

线路表以线上清单为唯一来源：`https://jiemoai.work/api/link-endpoints`（对应后台 `/api/config` 的 `linkEndpoints`，改完即时生效，无需发版）。
客户端打开本页或点「连接」时同步一次，清单按 URL 去重、条数以服务端清单为准；**拉不到清单即清空，不内置兜底**。当前线上提供两条：

- `l1`：`wss://sig.jiemoai.work/link`（主信令）
- `l2`：`wss://jiemoai.work/link`（副信令）
- `l3`：`wss://jiemoai.bond/link` —— 历史代号，仅在后台重新下发时才会出现（当前未启用）。

- 页面只认线路代号（自动 / 线上清单里的任意 id；l1/l2/l3 为既有代号），不接受手填地址；地址/域名不进 DOM、不进日志、不落本地存储。
- 后台新增子域线路无需发版：CSP 已放行 `*.jiemoai.work` / `*.jiemoai.bond`；换用其它根域名仍需同步改 CSP。
- 不读 `服务器列表.json` / `服务器列表.cache.json`（本目录已不再保留该文件）。
> 在装载器里的位置：远程互联已经是「服务地址」的第五种部署方式（单选「远程互联（P2P）」），
> 选中会直接切到这个页面；底部「远程互联」页签也保留，两条路都能进。切回其它方式：点「操作界面」页签再选其它单选。

网站只转发 WebRTC 的 `offer / answer / candidate`，业务数据全部走点对点 DataChannel。
只用默认 STUN 池走 WebRTC 直连；**20261227 起按用户口径已彻底删除 TURN 中继（含装载器「中继」按钮/弹窗、中继配置与 SDK 的 relay 注入），不做任何中继保底**。不解析 SDP。

## 打洞与地址族

默认带一组 STUN 池，不需要调用方再手写：

```js
[
  { urls: 'stun:stun.miwifi.com:3478' },
  { urls: 'stun:stun.chat.bilibili.com:3478' },
  { urls: 'stun:stun.cloudflare.com:3478' },
  { urls: 'stun:stun.l.google.com:19302' }
]
```

- 使用 `iceTransportPolicy: 'all'`，并设置 `iceCandidatePoolSize: 4` 预收集候选。
- 浏览器会同时尝试 host、STUN srflx、prflx；IPv4 与 IPv6 候选都不做过滤，由浏览器按网络自动选择。
- `iceServers` 可以覆盖默认池；传 `false` 可完全关闭 STUN。已不提供 TURN 配置入口（见下节）。
- 对称 NAT、CGNAT、UDP 被封锁的网络可能直连打不通：本插件不再提供中继保底，只会提示「直连不通」，这是 STUN 直连的能力边界。
- 手动 ICE 重启：`restart(peerId)` / `restartAll()`；适合网络切换、Wi-Fi 换 4G 后恢复连接。

## 打洞失败（TURN 中继已删除）

20261227 起按用户口径**彻底删除 TURN 中继，不作为保底**：SDK 不再读取 `options.relay`、不再向 ICE 池注入 `turn:` 条目；装载器远程页不再有「中继」按钮/弹窗，`装载器设置.ini` 也不再读写 `中继地址 / 中继端口 / 中继传输 / 中继用户 / 中继密码`。

- 触发时机不变：`iceConnectionState` 变成 `failed`，或 `checking` 超过 12 秒；每个 peer 每条连接只抛一次 `relay-needed`。
- 事件载荷：`{ peerId, reason }`；`reason` 为 SDK 透传的 ICE 连接状态/失败原因（如 `failed` / 超时）。SDK 不提供 `viaRelay` 字段，也没有 `relay()` 查询方法。
- 远程页收到 `relay-needed` 只在页面内提示「直连不通」（建议同一局域网 / IPv6 后点「重连」），不再弹出中继面板。

## 互联模型

一个房间内的所有端点两两互联，不再区分角色：

- **PC ↔ PC**、**PC ↔ 手机**、**手机 ↔ 手机** 全部自动建立独立 `RTCPeerConnection` 和 DataChannel。
- 后加入的一端主动向房间内所有已有端点发 offer；已有端点只应答。每一对端点只建一条连接。
- 房间数量不设应用层上限；单房间默认最多 20 个端点。`WASABI_MAX_ROOM_PEERS` 是**服务端环境变量**（可调，最小 2）；浏览器/SDK 侧本地常量 `MAX_ROOM_PEERS=20` 仅作本地提示，不注入环境变量、不替代服务端强制上限。满员时新端点收到 1013 `room full`。服务器只保留在线 peer 路由表，不存消息、不落盘；房间号 + Key 记录默认保留 7 天（`WASABI_LINK_ROOM_TTL`，默认 604800 秒），期间空房也能用同一组房间号 + Key 再次加入，到期后失效。

> 单房间 20 个端点是信令服务的保护上限，不是协议限制。真实容量还受 2C2G ECS、nginx 连接数、fd、浏览器可创建的 RTCPeerConnection 数量限制。一个房间 N 个端点会产生 `N(N-1)/2` 条连接，端点很多时请按业务分组开多个房间。

## 接入

```html
<script src="https://jiemoai.work/sdk/wasabi-id47.js"></script>
<script src="https://jiemoai.work/sdk/wasabi-link-pc.js"></script>
<script src="https://jiemoai.work/sdk/wasabi-link-mobile.js"></script>
```

> 必须先加载 `wasabi-id47.js`（设备身份模块），再加载插件；缺少它时 PC 端直接 `ID_FAIL`。

PC 端创建房间：

```js
const pc = WasabiLinkPC.create({
  endpoint: 'wss://jiemoai.work/link',
  action: 'create',
  key: '',               // 留空自动生成（默认 12 位）；也可填 4–32 位 A–Z/0–9
  peerId: 'P1',
  mode: 'mesh'
});
pc.on('joined', m => console.log('房间', m.room, 'Key', m.key || pc.key));
pc.on('peer-open', p => console.log('对端上线', p.peerId));
pc.on('peer-message', m => {
  console.log('来自', m.peerId, m.data);
  pc.sendTo(m.peerId, { ok: true });
});
pc.on('peer-gone', p => console.log('对端离开', p.peerId));
```

手机端加入房间：

```js
const mobile = WasabiLinkMobile.create({
  endpoint: 'wss://jiemoai.work/link',
  action: 'join',
  room: '123456',
  key: 'MYKEY123',
  peerId: 'M1'
});
mobile.on('joined', m => console.log('已进入房间', m.room));
mobile.on('peer-open', p => console.log('对端上线', p.peerId));
mobile.on('peer-message', m => mobile.sendTo(m.peerId, { ack: true }));
mobile.on('peer-gone', p => console.log('对端离开', p.peerId));
```

任一端都可以 `create` 或 `join`；带 `room` 时默认 `join`，不带 `room` 时默认 `create`。创建成功后实例会在断线时自动用 `join` 回到原房间。

## 常用 API

两端都使用同一个 peerId 路由：

- `sendTo(peerId, data)`：发给指定端点，可发给任意 PC 或手机。
- `send(data)`：发给默认端点（首个连接）；多端点场景请用 `sendTo`。
- `broadcast(data)`：发给当前所有已连接端点。
- `sendBinary(peerId?, buf)`：发二进制。
- `peers()`、`peerInfo(peerId)`、`closePeer(peerId)`、`peerId`、`state()`、`isConnected()`。
- `restart(peerId)` / `restartAll()`：ICE 重启并重新协商，用于网络切换后的恢复。
- `iceServers()`：查看当前实际使用的候选服务器列表（带 TURN 时也在里面）。

事件：
- PC：`state`、`joined`、`peer-list`、`peer-join`、`peer`、`peer-ready`、`peer-open`、`peer-message`、`peer-gone`、`peer-close`、`ice-restart`、`relay-needed`、`open`、`close`、`error`。
- 手机：`state`、`joined`、`peer-list`、`peer-join`、`peer`、`peer-ready`、`peer-open`、`peer-message`、`peer-gone`、`peer-close`、`ice-restart`、`open`、`message`、`close`、`disconnected`、`error`。

`peer-open` / `peer-message` / `peer-gone` 都带 `peerId`，不再假设对端一定是 PC 或手机。

## 协议要点

- 身份：设备自持 P-256 密钥对，`id = base32(SHA256(公钥65B)[:15])`（24 字符）；由 `wasabi-id47.js` 生成。
- 创建房间：`{t:"create", magic, role, id, pubkey, ts, nonce, sig, clientVersion:"5.0.0", key?}`，签名载荷 `create|role|id|key|ts|nonce`。服务端分配 8 位字母+数字房间号（字母与数字混搭）；`key` 留空则自动生成 12 位（字母表 `ABCDEFGHJKLMNPQRSTUVWXYZ23456789`）；`joined` 帧只向创建者返回 `key`，服务端只存 key 的哈希。
- 加入房间：`{t:"join", magic, room, key, role, id, pubkey, ts, nonce, sig, clientVersion:"5.0.0"}`，签名载荷 `join|role|id|room|key|ts|nonce`；房间不存在回 `ROOM_NOT_FOUND`，key 不匹配回 `BAD_KEY`（close 4004），缺 key/格式错回 `KEY_REQUIRED`/`KEY_INVALID`。
- PC 授权：PC 端（5.0 create、带 key join 及旧 4.7）必须先被手机授权，才可使用信令；未授权时回 `NOT_PAIRED` + 8 位授权码（`/link/pair/*` 仍用于授权、查询、撤销）；手机端无需此授权。授权后进房取消设备白名单/信任按钮，同房间已建立通道的端点一律互通（mesh）。
- `clientVersion`：PC/手机 create/join 均为 `5.0.0`，SDK 导出 `version` 为 `5.0.0`；服务端当前 `LINK_MIN_VERSION=4.7.0`，旧 4.7 客户端仍可走 legacy 房间（配对/信任），新式房间需要 5.0.0 客户端。PC 端新旧协议都需先由手机授权。
- 新端点加入时服务端给房间内每一对端点各发一条 `peer-ready`；`initiator` 表示收到这条消息的一端是否主动发 offer（后加入端 `true`，已有端点 `false`）。所有角色规则相同。
- 信令：`{t:"sig", to:peerId, data:{type:"offer"|"answer", sdp} | {type:"candidate", candidate}}`；服务端只保留 `type + sdp` 或 `type + candidate`，业务帧 `t:"data"` 返回 `unsupported`。不指定 `to` 时只有房间里恰好还有一个其他端点才自动补目标。
- 离线库转发受 PC ini「允许对端读离线库」开关控制（默认开；关闭时 `/lib/*` 转发回 403，本机页面直连不受影响）。
- P2P 业务数据不设应用层大小上限：DataChannel 单条、分片重组、本地代理响应均取消 MB 级上限；16 KiB 分片仅作传输方式保留。信令 WS 控制帧仍受服务端 32 KiB 保护（只跑 SDP/ICE）。服务端仍保留版本闸门、每 IP 连接/房间/消息速率限流、房间容量（默认 20）、同 room 同设备号顶号、管理员关房；房间号 + Key 记录默认保留 7 天。
- 限流为服务端侧配置（`WASABI_LINK_*` 环境变量）；浏览器/SDK 侧不读取这些变量。

## 兼容

`wasabi-link-pc-hub.js` / `wasabi-link-mobile-hub.js` 是 v2 单 Host 版，保留给旧嵌入。
v5 新房间需要所有客户端都使用 v5 的 id47 + 插件；PC 端进入任何房间前都必须先由手机授权。服务端同时保留旧 4.7 join 的 legacy 房间通道作过渡，旧客户端只能进旧式（配对/信任）房间。
