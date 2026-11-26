# SPEC — Waiting Room Service (OpenResty + Redis)

> 版本 v1.0 ｜ 2026-11-26 ｜ 状态：**已实现 + 本地端到端验证通过**
> 本文件是合同。任何行为变更必须先改本文件，再改代码。

## 1. 目标

在 nginx 边缘实现 **Cloudflare Waiting Room 等价能力**：当并发访问超过后端承载能力时，
访客被导入排队页，显示位置与预计等待时间，按配额**有序（FIFO）放行**；名额释放后**自动递补**，
不依赖用户手动刷新。

## 2. v1 非目标

- 跨机房多活 / 双写 / 单元化路由
- 基于用户画像（VIP、付费等级）的优先级队列
- 短信 / 邮件 / Webhook 通知
- 配额计费与后台管理台

## 3. 架构

| 层 | 选型 | 职责 |
|---|---|---|
| 边缘 | OpenResty (nginx + ngx_lua) | 准入判定、排队页渲染、轮询 API、旁路规则 |
| 状态 | Redis（单机 / 主从 + Sentinel） | 唯一权威状态：活跃会话、排队队列、令牌桶、序号 |
| 原子性 | Redis 内 Lua 脚本（单次 EVAL） | 准入/递补/释放/续期全部在一个原子操作内完成，多节点一致 |

**状态全部在 Redis，nginx 本地只做无状态判定** → 可水平扩多个 nginx 节点，行为一致。

### 3.1 Redis 数据模型

所有 key 带同一 hash tag `{wr}`，保证 Redis Cluster 下同 slot（单实例也受益）。

| Key | 类型 | 语义 |
|---|---|---|
| `wr:{wr}:sessions` | ZSET | member=sid, score=**过期时刻(ms)**。即"活跃会话/占用名额" |
| `wr:{wr}:queue` | ZSET | member=sid, score=**ticket(单调递增序号)**。排队 FIFO 序 |
| `wr:{wr}:queue_ts` | ZSET | member=sid, score=入队时刻(ms)。用于排队超时清理 |
| `wr:{wr}:queue_hb` | ZSET | member=sid, score=最后心跳时刻(ms)。用于心跳超时出队 |
| `wr:{wr}:seq` | STRING | ticket 计数器（INCR） |
| `wr:{wr}:bucket` | HASH | 令牌桶：tokens / ts（放行速率限制） |
| `wr:{wr}:session:<sid>` | HASH | 会话元信息 admitted_at / ip / ua，带 TTL |

## 4. 核心语义（必须成立）

### 4.1 准入判定（每个受保护请求）

按顺序执行，命中即终止：

1. **旁路**：命中旁路规则 → 直接放行，不占用名额。
2. **已有会话**：sid 存在于 `sessions` → 续期（expiry = now + TTL）→ 放行，
   **同时刷新浏览器侧 cookie 的 Max-Age**（否则浏览器会在 Max-Age 后丢弃 sid，
   明明服务端会话还活着却又被排队）。
3. **容量检查**：`ZCARD(sessions) < max_active` **且** 令牌桶允许 → 直接准入（发 sid cookie）。
4. **否则入队**：分配 ticket → 302 跳转到排队页 `/_wr/waiting-room?u=<原路径>`。

> 关键约束：名额释放由**服务端递补**（`release` 时立即把队首提名为 admitted），
> 用户不需要手动刷新页面；排队页轮询只是兜底与进度展示。

### 4.2 放行速率

令牌桶（Redis HASH，Lua 原子扣减）：容量 = `burst`，每秒补充 `admit_rate` 个令牌。
**一个令牌 = 一次准入**。速率限制与容量限制是"与"关系，两者都满足才放行。

### 4.3 名额递补与防泄漏

递补是**服务端主动**的，触发点有两个：

- **`release`**：用户主动离开或到达 TTL，立即把队首提名为 admitted。
- **任意排队者轮询/请求受保护路径**：把当前所有空余名额一次性补给队首。
  （租约到期释放的名额同样会被这一步回收，不需要等任何人手动刷新。）

规则：

- 递补只提升 **队首**（FIFO），一次最多提升 `max_active - active` 个，绝不超过上限。
- 提升受令牌桶约束：每个被提升者消耗一个令牌（放行速率同样被限制）。
- 被提升但**从未回来**的用户只占用 `promo_ttl`（默认 60s）——防止"僵尸名额"泄漏。
- 用户真正回来（轮询/受保护请求）后，TTL 升级为完整 `session_ttl`。
- **递补不会篡改排队者绑定的 IP/UA**：入队时记录的 IP 必须保留，
  否则"替别人触发递补的那次请求"的 IP 会写进别人的会话里，破坏 IP 绑定。
- 会话到期由 `sessions` ZSET 的 score 惰性清理 + 后台 reaper 双重回收。

### 4.4 自适应轮询间隔（排队越靠前，轮询越快）

排队页不再用固定间隔轮询。服务端在每次 `/_wr/status` 响应里直接返回本次的
`poll_ms`，前端按它调度下一次请求：

```
ratio = (position - 1) / max(queue_len - 1, 1)        -- 在队列中的相对位置，0=队首
poll  = poll_min_ms + ratio × (poll_max_ms - poll_min_ms)
poll  = min(poll, max(poll_min_ms, eta × 1000))        -- 不比预计等待更久
poll  = clamp(poll, poll_min_ms, poll_max_ms)
```

- 默认区间 **1s ~ 10s**（`WR_POLL_MIN_MS` / `WR_POLL_MAX_MS`）。
- 队首 → 1s；队列末尾 → 10s；中间按比例线性过渡。
- **ETA 上限保护**：如果轮到自己只剩 3 秒，间隔不会还是 10 秒，否则会错过放行。
- 队列只剩 1 人时 ratio=0 → 1s，不会出现"最后一个人要等 10 秒"的荒唐情况。

意义：10 万排队 × 固定 3 秒 = 33k QPS 轮询压力；自适应后大部分人（位置靠后）
把间隔拉到 10 秒，等效 QPS 降到 1/3 以下，**单机可承载排队人数从 5.3 万升到 50 万量级**。

### 4.5 心跳与自动出队

排队中的访客靠心跳证明自己还在页面上。

**信号从哪来？** 服务端**无法凭空知道**一个浏览器是否还开着页面（短轮询架构下
服务端不持有任何连接），所以"心跳"必须是**客户端发起的请求**，服务端只负责
**记录时间戳 + 按超时判定**。具体分工：

| 角色 | 做什么 |
|---|---|
| 客户端（waiting page） | 周期性地发请求来"报到"，这是**信号的来源** |
| 服务端 | 把每次报到的时刻写进 `queue_hb`，并按超时把没报到的清出队列 |

报到有**两个通道**，共享同一个 `queue_hb` 时间戳：

| 通道 | 频率 | 说明 |
|---|---|---|
| `POST /_wr/heartbeat` | 每 `WR_HEARTBEAT_INTERVAL`（默认 10s）一次 | 显式心跳 |
| `GET /_wr/status` | 自适应 1s ~ 10s（见 4.4） | 轮询本身即"人还在"的证据 |

两个通道等价：只要用户在排队页上，页面就一定在发请求；页面关了/JS 卡了/断网了，
两个通道同时停止 → 30 秒后服务端判定出队。

| 事件 | 效果 |
|---|---|
| 入队 | 写入 `queue_hb`（心跳时间 = 入队时间） |
| 收到 heartbeat 或 status 轮询 | 刷新 `queue_hb` |
| 超过 `WR_HEARTBEAT_TIMEOUT`（默认 30s）无任何报到 | **自动从队列移除**（不是释放名额，是退出排队） |
| 用户关闭排队页（`pagehide` → `sendBeacon('/_wr/release')`） | **立即**从队列移除，不用等 30 秒 |
| 已被放行 | **不受心跳超时影响**，走 session TTL 续期 |

> 如果要"服务端自己检测"，只有长连接架构才成立：排队页改用 SSE/长轮询保持连接，
> nginx 感知 EOF 后立刻把该访客出队（出队是即时的，不用等 30 秒）。
> 代价是 10 万长连接对 nginx 的 fd 和内存压力（每连接约 10–20 KB）。
> 短轮询架构（本实现）用"30 秒超时"换掉了这 10 万个长连接。

**关页上报是"尽力而为"，不是保证。** `navigator.sendBeacon` 在这些情况下**不会送达**：
浏览器进程被强杀（强制退出/崩溃/被系统回收）、断网、浏览器丢弃卸载阶段的请求。
所以关页上报只负责"正常关页时秒级出队"这一层体验，**真正的保证是 30 秒心跳超时**。

上报链路做了三重降级（都打到同一个幂等接口，重复调用无害）：
`sendBeacon` → `fetch(keepalive: true)` → `new Image().src`（GET）。
另外 `pagehide` 事件要判断 `event.persisted`：页面被放进 bfcache（后退缓存）时
**不代表用户离开**，这时不能释放队列位置，否则用户后退回来位置就没了。

- 心跳间隔必须显著小于超时（默认 10s vs 30s，留 2 次丢失余量）。
- 放行跳转时前端置标志位，**避免刚被放行就被自己的 pagehide 请求释放掉名额**。
- 心跳超时的清理必须**分批**（`WR_REAP_BATCH`），否则大量积压会在单次 EVAL 里
  阻塞 Redis 单线程（10 万条实测 44ms，见 `verification/capacity-bench.log`）。

### 4.6 识别逻辑：只用 cookie，不用 IP+UA

**访客身份 = `wr_sid` cookie**（128 位随机 hex，服务端生成，存 Redis）。这是唯一的判据。

| 维度 | 是否参与识别 | 原因 |
|---|---|---|
| `wr_sid` cookie | ✅ **唯一判据** | 随机、服务端可验证、不会误判 |
| 客户端 IP | ❌（仅 `WR_BIND_IP=true` 时做**绑定校验**） | IP 会变（移动网络、NAT 出口）；用它识别会把同一人判成两人（丢位置） |
| User-Agent | ❌（仅记录在 session hash 里） | 可伪造；用它识别会把不同人判成一人（位置串号） |

IP 绑定的语义是**校验**而非**识别*：已放行的会话如果换了 IP 来访问，判定为
`ip_mismatch` → 403（防 cookie 被盗用）。默认关闭，因为移动网络会误伤。

### 4.7 三层保活：怎么知道用户还活着

**核心语义：保活信号是"请求还在来"，不是"用户在动"。**
用户盯着抢购页等开抢、几分钟不碰鼠标，但他**还在排队**——只要页面开着，
轮询和心跳就持续在发，位置就保留。"用户有没有操作"不参与排队存活判定。

| 层 | 机制 | 覆盖 | 默认值 |
|---|---|---|---|
| 立即层 | `pagehide` → `sendBeacon('/_wr/release')` | 正常关页、主动离开 | 即时 |
| 兜底层 | 心跳/轮询超时 | 浏览器被强杀、崩溃、断网、JS 卡死 | 30s（秒杀建议 120s） |
| 硬上限层 | 队列位有效期 `queue_ttl` | 前两层都失效（极端情况） | 1800s（秒杀 30 分钟） |

**三个主动触发**（解决浏览器后台节流）：

- 页面重新可见（`visibilitychange` → visible）：立刻发一次心跳 + 立刻刷新位置
- 用户有交互（pointerdown / keydown / wheel / touchstart）：立刻发一次心跳（5 秒节流）
- 页面隐藏时：心跳间隔自动从 10s 降到 20s，**但绝不停止**

> 为什么必须这样：Chrome 会把隐藏标签页的定时器节流，短则 1 秒、长则**每分钟一次**。
> 如果心跳间隔是 30 秒，用户切到别的标签页 35 秒就会被误判为"用户已离开"，
> 等他切回来时位置已经没了。后台降频 + 回来立刻补一次心跳，让"页面还开着"
> 和"用户还有操作"两条路都能保住位置。

### 4.8 预计等待时间（ETA）

`eta = ceil(max( ahead / admit_rate , ahead × avg_session / max_active ))`
——取"速率瓶颈"与"容量瓶颈"中更慢者。`avg_session` 默认 300s。

### 4.9 作为 proxy 挡在真站前面时的令牌传递

等待页通常就架在真实业务前面。放行令牌需要**双向流动**：

**请求方向（浏览器 → nginx → 上游）**
```nginx
proxy_set_header X-WR-Session  $cookie_wr_sid;   # 放行令牌
proxy_set_header X-WR-Admitted 1;                 # 明确告知上游"此人已放行"
```

**响应方向（nginx → 浏览器 → 上游自己的响应）**
```nginx
header_filter_by_lua_block {
    -- 首次放行时浏览器还没带 cookie，所以令牌来自 gate 放进 ngx.ctx 的值
    local sid = ngx.ctx.wr_sid or ngx.var.cookie_wr_sid
    if sid then ngx.header["X-WR-Session"] = sid end
    ngx.header["X-WR-Admitted"] = "1"
}
```

实测行为（`scripts/test_token_pass.sh` 固化）：

| 环节 | 结果 |
|---|---|
| 放行响应 | 同时含 `Set-Cookie: wr_sid=…`（等待室）和 `Set-Cookie: up_sid=…`（上游自己的）—— **互不覆盖** |
| 放行响应头 | 含 `X-WR-Session`（首次放行也有）与 `X-WR-Admitted: 1` |
| 下一次请求 | 浏览器把**两个 cookie 一起**带回 |
| 上游收到 | `X-WR-Session: <sid>`、`Cookie: wr_sid=…; up_sid=…` |

**集成注意事项**

1. **跨域时上游的 cookie 会被浏览器拒收**：请求的 host 是边缘域，而上游 `Set-Cookie`
   的 domain 是源站域 → 浏览器认为它属于别的域。要改写：
   ```nginx
   proxy_cookie_domain app.example.com .example.com;
   proxy_cookie_path / /;
   ```
2. **SameSite**：默认 `Lax`。跨站跳转（外部链接点进来）**第一跳不带 cookie**，
   已排过队的用户会被当成新访客重新排队。生产环境用 `WR_SAME_SITE=None`
   （会自动附加 `Secure`，否则浏览器拒收）。
3. **HttpOnly**：JS 读不到 cookie。前端要令牌就走响应头 `X-WR-Session`
   （同源可直接读；跨域需 `Access-Control-Expose-Headers`）。
4. **安全边界**：`X-WR-Session` 是**排队凭证，不是身份凭证**。
   上游可以用它做限流/优先级/去重，但**不要用它做授权**。
5. 令牌本身不是秘密的攻击面（随机 128 位、只用于排队资格），
   但它会出现在响应头里，因此**不要在日志里打印 `X-WR-Session`**。

### 4.10 名额续期：谁负责让名额活着

排队里的位置和已放行的名额，续期来源不同：

| 阶段 | 谁续期 | 怎么续 |
|---|---|---|
| **排队中** | 等待页 | 心跳 + 自适应轮询（都刷新 `queue_hb`） |
| **已放行** | ① 业务请求经过 gate ② 业务页引入 `config/wr-keepalive.js` ③ 等待页的心跳接口 | ① 走 gate 的每个请求 ② 独立心跳 ③ 同上 |

**默认配置把 gate 挂在整站根路径**（`location /`），所以业务页面的任何请求都会续期，
**业务代码零改动**。代价是每个静态资源也要一次 Redis 往返——静态资源多的话，
把它们挪到 `location ^~ /static/` 跳过 gate，并用 `wr-keepalive.js` 兜底续期。

**纯静态页面（用户盯着等开抢、没有任何请求）必须靠 `wr-keepalive.js`**：
一行 `<script src="/wr-keepalive.js" defer></script>`，
它每 15 秒发一次 `/_wr/heartbeat`（幂等、HttpOnly、不需要读令牌）。

#### cookie 的下发与到期对齐

浏览器 cookie 的 `Max-Age` 和服务端租约必须**同时刻到期**，否则会出现：
服务端会话还活着、浏览器却把 cookie 丢了 → 用户下次请求被当成新访客 → **位置丢失**。

规则：**租约剩余不足一半时才续期，且 cookie 与服务端同时续**。

| 时刻 | 服务端租约 | 浏览器 cookie | 行为 |
|---|---|---|---|
| t=0 准入 | 到期 t=300 | Max-Age=300 → 到期 t=300 | 对齐 ✓ |
| t=100 请求（剩余 200 > 150） | 不变，仍是 t=300 | **不下发 Set-Cookie** | 对齐 ✓ |
| t=200 请求（剩余 100 < 150） | 延长到 t=500 | 下发 Set-Cookie，Max-Age=300 → t=500 | 对齐 ✓ |

所以 **Set-Cookie 不是每次请求都发**：只有真正续期时才发，响应头更干净，
动态页面也不会因为多一个 Set-Cookie 而无法被缓存。

#### 什么时候下发 cookie

| 场景 | 行为 |
|---|---|
| 第一次访问（没有 cookie） | 生成 sid → 准入或入队时下发（`Path=/`，同域全站有效） |
| 有 cookie 且会话有效 | **只在续期时**重新下发（见上表） |
| 有 cookie 但会话已失效 | 复用**同一个 sid** 重新排队（不换 id，位置连续） |

### 4.11 降级（Redis 故障）

| `WR_FAIL_MODE` | 行为 | 理由 |
|---|---|---|
| `open`（默认） | Redis 不可用 → **直接放行** | 可用性优先：排队系统不能拖垮业务 |
| `closed` | Redis 不可用 → 503 | 严格保护后端场景 |

两种模式下都写 error log 并暴露在 `/__wr/health`。

## 5. 接口

| Method | Path | 说明 |
|---|---|---|
| ANY | 受保护路径（默认 `/app/`） | 走 `wr.gate`：放行或 302 到排队页 |
| GET | `/_wr/waiting-room` | 排队页（HTML，自动轮询） |
| GET | `/_wr/status` | JSON：state / position / eta / admitted / active / max_active |
| GET/POST | `/_wr/release` | 主动释放名额（触发队首递补） |
| GET/POST | `/_wr/heartbeat` | 会话续期（返回剩余 TTL 秒） |
| GET | `/__wr/health` | 健康检查（含 Redis 状态） |
| GET | `/__wr/stats` | 运行指标（active / queued / 令牌桶） |

## 6. 旁路规则（按序匹配）

1. `WR_BYPASS_HEADER` 头值 == `WR_BYPASS_SECRET`（内部探针 / 压测）
2. 客户端 IP 命中 `WR_BYPASS_IPS`（支持 CIDR，IPv4 掩码计算 + IPv6 精确匹配）
3. cookie `wr_bypass` 值命中 `WR_BYPASS_COOKIES`
4. User-Agent 命中 `WR_BYPASS_UA`（正则，逗号分隔）
5. `WR_BIND_IP=true` 时，已放行会话的 IP 必须与建会话时一致，不一致直接 403

## 7. 配置（全部环境变量）

| 变量 | 默认 | 说明 |
|---|---|---|
| `WR_ENABLED` | true | 总开关 |
| `WR_MAX_ACTIVE` | 100 | 同时放行的最大活跃会话数 |
| `WR_ADMIT_RATE` | 10 | 每秒放行速率（0 = 不限速） |
| `WR_BURST` | max(10, rate) | 令牌桶容量 |
| `WR_SESSION_TTL` | 300 | 放行后会话存活秒数 |
| `WR_PROMO_TTL` | 60 | 被递补但未回访时的保底占用秒数 |
| `WR_AVG_SESSION` | 300 | 平均会话时长，用于 ETA |
| `WR_MAX_QUEUE` | 10000 | 队列上限，超出返回 503 |
| `WR_QUEUE_TTL` | 1800 | 排队超时清理秒数 |
| `WR_REAP_INTERVAL` | 5 | 后台回收过期会话/僵尸队列项的间隔秒数 |
| `WR_FAIL_MODE` | open | Redis 故障时 open / closed |
| `WR_REDIS_HOST/PORT/PASSWORD/DB` | 127.0.0.1 / 6379 | Redis 连接 |
| `WR_REDIS_SENTINEL_MASTER/HOST/PORT` | 空 | 启用 Sentinel 自动故障转移 |
| `WR_KEY_PREFIX` | `wr:{wr}` | key 命名空间 |
| `WR_SID_COOKIE` | wr_sid | 会话 cookie 名 |
| `WR_BYPASS_HEADER/SECRET/IPS/COOKIES/UA` | 空 | 旁路规则 |
| `WR_BIND_IP` | false | 会话是否绑定 IP |
| `WR_TRUST_XFF` | false | 是否信任 X-Forwarded-For（仅在可信代理后面开） |
| `WR_POLL_MS` | 3000 | 固定轮询间隔（自适应关闭时生效） |
| `WR_POLL_MIN_MS` | 1000 | 自适应轮询下限 |
| `WR_POLL_MAX_MS` | 10000 | 自适应轮询上限 |
| `WR_HEARTBEAT_INTERVAL` | 10 | 前端心跳间隔（秒），必须 < 超时 |
| `WR_HEARTBEAT_TIMEOUT` | 30 | 超过多少秒无心跳自动出队 |
| `WR_REAP_BATCH` | 1000 | 单次 EVAL 最多清理多少条过期项（防阻塞） |
| `WR_PROMOTE_BATCH` | 500 | 单次 EVAL 最多递补多少人（防阻塞） |
| `WR_SECURE_COOKIE` | false | cookie 加 Secure（生产 HTTPS 应开） |
| `WR_WAITING_ROOM_PATH` | `/_wr/waiting-room` | 排队页路径 |

## 8. 验收标准（全部必须通过）

| # | 验收项 | 期望 | 实测 |
|---|---|---|---|
| A1 | 旁路头命中 | 直接 200，不占名额，`ZCARD(sessions)` 不变 | ✅ |
| A2 | 未超容量 | 200 + 下发 sid cookie + sessions +1 | ✅ |
| A3 | 超容量 | 302 到排队页 + 队列 +1 + 位置正确 | ✅ |
| A4 | 排队页状态接口 | JSON 含 position/eta，队列中位置随前面离开递减 | ✅ |
| A5 | release 递补 | 释放后队首**无需手动刷新**即被递补为 admitted | ✅ |
| A6 | FIFO | 多个访客排队位置严格按到达顺序 | ✅ |
| A7 | 速率限制 | `admit_rate=1` 时 1 秒内最多放行 1 个 | ✅ |
| A8 | 名额上限 | 并发压测下 `ZCARD(sessions)` 始终 ≤ `max_active` | ✅ |
| A9 | TTL 回收 | 会话过期后名额自动释放 | ✅ |
| A10 | 心跳续期 | heartbeat 后会话存活时间延长 | ✅ |
| A11 | Redis 宕机 | `fail_mode=open` 时业务仍 200（不放行失败），health 报 503 | ✅ |
| A12 | 跳转安全 | `u` 参数为 `//evil.com` 等外部地址时不跳转外部 | ✅ |
| A13 | cookie 续期 | 续期后浏览器侧 sid cookie 的 Max-Age 同步刷新，不会中途丢失排队身份 | ✅ |
| A14 | 递补保 IP | 被别人触发递补的排队者，会话里仍是**他自己**入队时的 IP | ✅ |
| A15 | 轮询递补 | 租约到期腾出的名额，由任意一个排队者轮询即可被队首填满 |
| A16 | 自适应轮询 | 队首返回 poll_ms≈1000，队尾返回 poll_ms≈10000，中间单调递增 |
| A17 | 心跳保活 | 排队中每 10s 心跳可一直留在队列；停止心跳 30s 后自动出队 |
| A18 | 关页退出 | 关闭排队页触发 release，该访客立即从队列消失 |
| A19 | 分批清理 | 10 万条过期项积压时，单次 EVAL 阻塞被限制在批大小以内 |
| A20 | 秒杀配置 | `max_active=10000` 时并发放行不超上限，队列上限可容纳 20 万人 | ✅ |

实测结果：引擎单元测试 51/51、端到端功能测试 35/35、并发压测不变量成立。
日志见 `verification/`。

## 9. 运维

- **多节点**：所有 nginx 节点连同一 Redis（或同一 Sentinel），行为一致。
- **Redis 高可用**：主从 + Sentinel，主库故障自动切换；节点侧连接失败走降级路径。
- **扩展限流**：可叠加 `ngx_http_limit_req` 做更细的 IP 级保护，与本服务正交。
- **观测**：`/__wr/stats` 可直接接监控；error log 中 `wr:` 前缀为全部降级/异常事件。
