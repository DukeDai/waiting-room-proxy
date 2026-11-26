# Waiting Room — nginx + Redis 实现的排队服务

用 **OpenResty (nginx + ngx_lua)** 和 **Redis** 实现的 Cloudflare Waiting Room 等价服务：
访问量超过后端承载能力时，访客被导入排队页，显示位置与预计等待时间，按配额**有序放行**，
名额释放后**服务端自动递补**（不需要用户手动刷新）。

> 规格合同见 [SPEC.md](SPEC.md)。行为以 SPEC 为准，改代码先改规格。

---

## 1. 架构

```
                       ┌──────────────────────── OpenResty (nginx + Lua) ────────────────────────┐
 访客 ──▶ /app/ ──────▶│ access_by_lua: wr.gate                                              │
                       │   ├─ 旁路规则命中? ──────────────────────────────▶ 直通（不占名额）      │
                       │   ├─ 已有会话? ─── renew(EVAL) ──────────────────▶ 直通（续租）          │
                       │   ├─ 有空位 且 令牌允许? ── admit(EVAL) ──────────▶ 直通（下发 cookie）    │
                       │   └─ 否则 ── 入队(EVAL) ──▶ 302 /_wr/waiting-room                      │
                       └───────────────┬──────────────────────────────────────────────────────────┘
                                       │  单次 EVAL = 单个原子操作
                                       ▼
                       ┌──────────────────────────── Redis ────────────────────────────┐
                       │ sessions(ZSET, score=过期时刻)  queue(ZSET, score=ticket)        │
                       │ queue_ts(ZSET)  seq(Counter)  bucket(HASH 令牌桶)  session:<sid> │
                       └────────────────────────────────────────────────────────────────┘
```

**所有状态都在 Redis**，nginx 节点本身无状态 → 可以直接横向扩多个节点，行为一致。
准入判定收敛到一个 Redis Lua 脚本里，跨节点不会出现"两个节点同时放行超限"的竞态。

## 2. 快速开始

### 2.1 Docker（推荐，最接近生产）

```bash
docker compose up -d --build
curl -i http://127.0.0.1:8080/app/          # 正常应返回 200
open http://127.0.0.1:8080/app/            # 浏览器里看排队页
```

compose 里起的是：`openresty` + `redis`（主）+ `redis-replica`（从）+ `redis-sentinel`（故障转移）。
openresty 通过 Sentinel 取主库地址，主库挂了自动切换。

### 2.2 本地（macOS / Linux）

```bash
brew install openresty redis        # openresty 在 macOS 上要源码编译，约 10 分钟
./scripts/dev_up.sh                 # 起 redis(6399) + openresty(8080)
./scripts/verify_all.sh             # 跑全部测试（引擎 + 功能 + 压测），日志存 verification/
./scripts/dev_down.sh
```

没有 brew 或 brew 不可用时，可以直接源码编译（脚本会自动处理构建细节）：

```bash
brew install pcre2 openssl@3        # 只缺这两个依赖
./scripts/build_openresty.sh        # 编译到 .run/openresty，dev_up.sh 会自动识别
./scripts/verify_all.sh
```

改配置只需改环境变量，dev_up.sh 会重新加载：

```bash
WR_MAX_ACTIVE=20 WR_ADMIT_RATE=2 ./scripts/dev_up.sh
```

### 2.3 单独跑某一组测试

```bash
./scripts/test_engine.sh           # 51 项：纯 Redis，不依赖 nginx
./scripts/test_functional.sh       # 35 项：A1-A12，依赖 openresty
./scripts/test_load.sh             # 并发压测，校验 max_active 不变量
```

改配置只需改环境变量，`dev_up.sh` 会重新加载：

```bash
WR_MAX_ACTIVE=20 WR_ADMIT_RATE=2 ./scripts/dev_up.sh
```

## 3. 接入自己的业务

在 nginx 里把受保护路径挂上 gate 即可，业务代码零改动：

```nginx
location / {
    access_by_lua_block { require("wr.gate").gate() }
    proxy_pass http://your_upstream;
}
```

本仓库的 `conf/nginx.conf` 里 `/app/` 是受保护路径，`listen 8090` 那个 server 块是**演示用的假源站**，
生产环境删掉它、把 `proxy_pass` 指向真实上游即可。

## 4. 配置

全部通过环境变量（nginx `env` 指令透传给 Lua）。

| 变量 | 默认 | 说明 |
|---|---|---|
| `WR_ENABLED` | true | 总开关，`false` 时完全直通 |
| `WR_MAX_ACTIVE` | 100 | 同时放行的最大活跃会话数（核心容量） |
| `WR_ADMIT_RATE` | 10 | 每秒放行速率，0 = 不限速 |
| `WR_BURST` | max(10, rate) | 令牌桶容量（允许的瞬时突发） |
| `WR_SESSION_TTL` | 300 | 放行后会话存活秒数，每次受保护请求自动续期 |
| `WR_PROMO_TTL` | 60 | 被递补但没回来的用户最多占用名额 60 秒，防僵尸名额 |
| `WR_AVG_SESSION` | 300 | 平均会话时长，用于算 ETA |
| `WR_MAX_QUEUE` | 10000 | 队列上限，超出直接 503 |
| `WR_QUEUE_TTL` | 1800 | 排队超时清理秒数 |
| `WR_REAP_INTERVAL` | 5 | 后台回收过期会话/僵尸队列项的间隔秒数 |
| `WR_FAIL_MODE` | open | Redis 故障时 `open`=放行 / `closed`=503 |
| `WR_REDIS_HOST` / `WR_REDIS_PORT` | 127.0.0.1 / 6379 | Redis 直连 |
| `WR_REDIS_PASSWORD` / `WR_REDIS_DB` | 空 / 0 | Redis 认证与库号 |
| `WR_REDIS_SENTINEL_MASTER/HOST/PORT` | 空 | 启用 Sentinel 故障转移 |
| `WR_KEY_PREFIX` | `wr:{wr}` | key 命名空间（hash tag 决定 cluster slot） |
| `WR_SID_COOKIE` | wr_sid | 会话 cookie 名 |
| `WR_BYPASS_HEADER` / `WR_BYPASS_SECRET` | x-wr-bypass / 空 | 内部探针、压测机直通 |
| `WR_BYPASS_IPS` | 空 | 逗号分隔，支持 CIDR（`10.0.0.0/8`） |
| `WR_BYPASS_COOKIES` | 空 | 逗号分隔的 cookie 值白名单 |
| `WR_BYPASS_UA` | 空 | 逗号分隔的正则（如 `bot\\|monitor`） |
| `WR_BIND_IP` | false | 会话绑定客户端 IP（防止 cookie 被盗用） |
| `WR_TRUST_XFF` | false | 是否信任 X-Forwarded-For（只在可信代理后开） |
| `WR_SECURE_COOKIE` | false | cookie 加 Secure（生产 HTTPS 必须开） |
| `WR_POLL_MS` | 3000 | 固定轮询间隔（自适应关闭时生效） |
| `WR_POLL_MIN_MS` | 1000 | 自适应轮询下限 |
| `WR_POLL_MAX_MS` | 10000 | 自适应轮询上限 |
| `WR_POLL_ADAPTIVE` | true | 是否按排队位置动态计算轮询间隔 |
| `WR_HEARTBEAT_INTERVAL` | 10 | 前端心跳间隔（秒），必须 < 超时 |
| `WR_HEARTBEAT_TIMEOUT` | 30 | 超过多少秒无心跳自动出队（秒杀建议 120） |
| `WR_REAP_BATCH` | 1000 | 单次 EVAL 最多清理多少条过期项 |
| `WR_PROMOTE_BATCH` | 500 | 单次 EVAL 最多递补多少人 |
| `WR_PAGE_TITLE` | 正在排队 | 排队页标题 |

## 5. 排队体验：自适应轮询 + 心跳出队

### 5.1 轮询间隔随位置动态变化

排队页不用固定间隔轮询。服务端每次返回状态时直接带上本次该等多久：

```
ratio = (position - 1) / max(queue_len - 1, 1)
poll  = poll_min_ms + ratio × (poll_max_ms - poll_min_ms)
poll  = min(poll, max(poll_min_ms, eta × 1000))    // 不比预计等待更久
```

- 队首 → **1s**，队列末尾 → **10s**，中间线性过渡
- **ETA 上限保护**：快轮到自己时，间隔不会还停在 10 秒
- 队列只剩 1 人 → 1s，不会出现"最后一个人干等 10 秒"

收益（实测）：10 万人排队，固定 3 秒 = 33k QPS 轮询；自适应后等效 QPS 降到 1/3 以下。

### 5.2 心跳与自动出队

**信号来自客户端，判定在服务端。** 服务端在短轮询架构下不持有任何连接，
无法凭空知道浏览器是否还开着页面，所以必须有客户端"报到"：

| 通道 | 频率 | 作用 |
|---|---|---|
| `POST /_wr/heartbeat` | 每 10s | 显式心跳 |
| `GET /_wr/status` | 自适应 1~10s | 轮询本身即"人还在"的证据 |

两个通道共享同一个 `queue_hb` 时间戳，服务端按 `WR_HEARTBEAT_TIMEOUT`（默认 30s）判定：

| 情况 | 结果 |
|---|---|
| 页面关闭（`pagehide` → `sendBeacon('/_wr/release')`） | **立即**出队，不用等 30 秒 |
| JS 卡死 / 断网 / 直接杀进程 | 30 秒无报到 → **自动出队** |
| 正常排队 | 一直保留位置 |
| 已被放行 | 不受心跳超时影响，走 session TTL |

> 想要"服务端自己检测"只有长连接架构成立：排队页改用 SSE/长轮询，nginx 感知 EOF 后
> 立刻出队（即时，不用等 30 秒）。代价是 10 万长连接对 fd 和内存的压力（每连接约 10–20KB）。
> 短轮询架构用"30 秒超时"换掉了这 10 万个长连接。

## 6. 当成 proxy 用（挡在真站前面）

等待室通常就架在业务前面，放行令牌要能双向流动。`conf/nginx.conf` 里已经配好：

```nginx
# 请求方向：把放行令牌交给上游
proxy_set_header X-WR-Session  $cookie_wr_sid;
proxy_set_header X-WR-Admitted 1;

# 响应方向：把令牌暴露出来（首次放行时浏览器还没带 cookie，
# 所以令牌来自 gate 放进 ngx.ctx 的值）
header_filter_by_lua_block {
    local sid = ngx.ctx.wr_sid or ngx.var.cookie_wr_sid
    if sid then ngx.header["X-WR-Session"] = sid end
    ngx.header["X-WR-Admitted"] = "1"
}
```

实测（`scripts/test_token_pass.sh`，11 项断言全过）：

| 环节 | 结果 |
|---|---|
| 放行响应 | `Set-Cookie: wr_sid=…` 和上游自己的 `Set-Cookie: up_sid=…` **同时下发，互不覆盖** |
| 放行响应头 | 带 `X-WR-Session`（首次放行也有）和 `X-WR-Admitted: 1` |
| 下次请求 | 浏览器把**两个 cookie 一起**带回 |
| 上游收到 | `X-WR-Session: <sid>` + `Cookie: wr_sid=…; up_sid=…` |

### 6.1 业务页面的名额续期（最容易踩的坑）

等待页的心跳代码**不在业务页面里**。如果业务页面是纯静态的（用户盯着等开抢、零请求），
或者请求路径没经过 gate，**租约会到期 → 名额被回收 → 用户被挤掉**。

三条续期途径，按推荐顺序：

| 方案 | 做法 | 代价 |
|---|---|---|
| **A（默认，零业务改动）** | gate 挂在整站根路径 `location /`，业务页面的任何请求都续期 | 每个静态资源一次 Redis 往返 |

> **A 方案的实际成本**：静态资源走 CDN 的请求根本到不了 proxy，零成本；
> 剩下没走 CDN 的（logo、分享图这类非 html/js）数量很小，每次一次 EVAL
> （约 0.3ms）。所以**静态资源多的站点选 A 就够了**，不必为了省 Redis 去动业务代码。
| B（省 Redis） | 静态资源放 `location ^~ /static/` 跳过 gate，业务页引入 `wr-keepalive.js` | 业务页面要加一行 JS |
| C（治标） | 把 `WR_SESSION_TTL` 调大 | 名额被僵尸用户占更久 |

`config/wr-keepalive.js`（一行引入，幂等、HttpOnly、不需要读令牌）：

```html
<script src="/wr-keepalive.js" defer></script>
```

它每 15 秒发一次 `/_wr/heartbeat`，标签页重新可见时立刻补一次。

#### 如果 waiting room 被撤掉 / 没部署 / 没启动？

**对业务页零影响**，三种情况都不会坏：

| 情况 | 表现 |
|---|---|
| `/wr-keepalive.js` 文件不存在 | `<script>` 加载失败 → **浏览器只忽略这一个 script 标签**，页面其他 JS 照常运行，控制台一条 404 |
| JS 在但 `/_wr/heartbeat` 不存在 | fetch 404/502 → 被 `.catch` 吞掉 → **无异常、无弹窗** |
| 一直失败 | **内置熔断**：连续失败 3 次就自我关闭（停止上报 + 一条 console.info），不再打扰后端 |

已用 `node scripts/_test_keepalive.js` 固化为回归（8 项断言）。

也就是说：`wr-keepalive.js` 是一次性的、幂等的、**可随时失效**的旁路增强，
它不在关键路径上，waiting room 撤掉后业务照常运行，只是名额不再被自动续期
（那就回到 A 方案：业务请求本身经过 gate 时会续期）。

### 6.2 cookie 与租约必须同时刻到期

浏览器 cookie 的 `Max-Age` 和服务端租约如果不同步，会出现"服务端会话还活着、
浏览器却把 cookie 丢了"→ 用户被当成新访客 → **位置丢失**。

规则：**租约剩余不足一半时才续期，cookie 与服务端同时续**。所以
**Set-Cookie 不是每次请求都发**，只有真正续期时才发。

**四个必须注意的集成坑**

1. **跨域时上游 cookie 会被浏览器拒收** —— 请求 host 是边缘域，上游 `Set-Cookie`
   的 domain 是源站域。要改写：`proxy_cookie_domain app.example.com .example.com;` + `proxy_cookie_path / /;`
2. **SameSite 默认 Lax** —— 跨站跳转的第一跳不带 cookie，已排过队的用户会被当成
   新访客重新排队。生产用 `WR_SAME_SITE=None`（会自动补 `Secure`，否则浏览器拒收）
3. **HttpOnly → JS 读不到 cookie** —— 前端要令牌就读响应头 `X-WR-Session`（跨域需
   `Access-Control-Expose-Headers`）
4. **令牌是排队凭证不是身份凭证** —— 上游可以用它做限流/去重，但不要用它做授权；
   它会出现在响应头里，别打进日志
5. **新增环境变量要同时加进 `conf/nginx.conf` 的 `env` 列表** —— nginx 会清掉
   没在 `env` 白名单里的变量，worker 里 `os.getenv` 拿不到，配置会静默用默认值

### 5.3 识别用户：只用 cookie，不用 IP+UA

访客身份 = `wr_sid` cookie（128 位随机，服务端生成，存 Redis），**唯一判据**。

| 维度 | 参与识别？ | 原因 |
|---|---|---|
| `wr_sid` cookie | ✅ 唯一判据 | 随机、可验证、不会误判 |
| 客户端 IP | ❌ 仅 `WR_BIND_IP=true` 时做**绑定校验**（换 IP 访问 → 403，防 cookie 被盗） | IP 会变（移动网络/NAT 出口），用它识别会把同一人判成两人、丢位置 |
| User-Agent | ❌ 仅记录在 session hash | 可伪造，用它识别会把不同人判成一人、位置串号 |

### 5.4 怎么知道用户还活着：三层保活

**核心语义：保活信号是"请求还在来"，不是"用户在动"。**
用户盯着抢购页等开抢、几分钟不碰鼠标，但他**还在排队**——只要页面开着，
轮询和心跳就持续在发，位置就保留。"用户有没有操作"不参与排队存活判定。

| 层 | 机制 | 覆盖 | 默认 |
|---|---|---|---|
| 立即层 | `pagehide` → `sendBeacon('/_wr/release')` | 正常关页、主动离开 | 即时 |
| 兜底层 | 心跳/轮询超时 | 浏览器被强杀、崩溃、断网、JS 卡死 | 30s（**秒杀建议 120s**） |
| 硬上限层 | 队列位有效期 `queue_ttl` | 前两层都失效 | 1800s（秒杀 30 分钟） |

**三个主动触发**（专治浏览器后台节流）：页面重新可见 → 立刻发心跳 + 立刻刷位置；
用户有交互（pointerdown/keydown/wheel/touch）→ 立刻发心跳；页面隐藏时心跳间隔
自动从 10s 降到 20s，但**绝不停止**。

> 为什么必须这样：Chrome 把隐藏标签页的定时器节流，短则 1 秒、长则**每分钟一次**。
> 心跳超时若设 30 秒，用户切到别的标签页 35 秒就会被误判成"用户已离开"，
> 切回来时位置已经没了。

## 7. 访客旅程（一次请求的完整链路）

`scripts/demo_flow.sh` 会把整条链路跑一遍并打印真实响应：

```
1) 首次访问首页  GET /
   HTTP/1.1 200 OK
   Set-Cookie: wr_sid=73b03173…; Path=/; Max-Age=300; HttpOnly; SameSite=Lax
   Set-Cookie: up_sid=upstream-abc; Path=/; HttpOnly          ← 上游自己的 cookie 也在
   X-WR-Session: 73b03173…
   X-WR-Admitted: 1
   → 直接拿到业务页面，并占掉 1 个名额

2) 名额占满后访问深层页面  GET /product/123?a=1&b=2
   HTTP/1.1 302 Moved Temporarily
   Location: /_wr/waiting-room?u=%2Fproduct%2F123%3Fa%3D1%26b%3D2
   → 302 到排队页，原路径（含 query）原样保留

3) 等待页知道该把你送回哪
   window.__WR__ = { …, "target":"/product/123?a=1&b=2", "poll_ms":1000 }

4) 有名额释放 → 服务端自动递补（用户不用刷新）
   {"state":"admitted","admitted":true,"target":"/product/123?a=1&b=2"}

5) 访客落回他最初请求的页面
   origin 实际收到：path=/product/123?a=1&b=2
                   X-WR-Session: 20bab0ed…
                   Cookie: wr_sid=20bab0ed…
```

**要点**

- 第一次访问任意 URL：有名额 → **直接返回那个真实页面**（不是首页、不是中间页）；
  没名额 → 302 到排队页，**原 URL（含 query）完整保留**。
- 排队期间放行 → **回到他最初请求的那个 URL**，不是某个固定首页。
- 放行是服务端主动递补，**用户不需要手动刷新**。
- 原 URL 保存在排队页的 `u` 参数里，`safe_target` 只允许站内相对路径
  （`//evil.com`、`https://evil.com` 会被拦掉）。

## 8. 接口

| Method | Path | 说明 |
|---|---|---|
| ANY | 受保护路径 | 放行，或 302 到排队页 |
| GET | `/_wr/waiting-room?u=<原路径>` | 排队页 |
| GET | `/_wr/status?u=<原路径>` | JSON：`state`/`position`/`eta`/`admitted`/`active`/`max_active` |
| GET/POST | `/_wr/release` | 主动释放名额（触发队首递补） |
| GET/POST | `/_wr/heartbeat` | 续期 |
| GET | `/__wr/health` | 健康检查（含 Redis 状态），Redis 挂时返回 503 |
| GET | `/__wr/stats` | 运行指标：active / queued / 令牌桶 / 已发号 |

## 9. 关键设计取舍

**为什么用 Redis Lua 而不是多次 Redis 命令？**
准入要同时看"空位数"和"令牌"，还要写队列 + 写会话 + 删队列项。
拆成多条命令会出现竞态：两个 nginx 节点同时看到有空位，同时放行 → 超限。
整个判定放进一个 EVAL，Redis 单线程执行，天然原子。

**为什么名额释放要服务端递补？**
Cloudflare 的排队页是服务端推送的。这里用"释放时立即提升队首 + 排队页轮询兜底"，
保证用户不用手动刷新就能进；轮询只是展示进度和兜底。

**为什么被递补的用户只有 60 秒？**
递补是服务端主动做的，队列里的人可能早就关掉了页面。
如果按完整 TTL 占用名额，就会出现"僵尸名额"把后端卡死。
所以递补先给 60 秒短租约，用户真的回来（轮询或请求受保护路径）后才升级为完整 TTL。

**Redis 挂了怎么办？**
默认 `fail_mode=open`：直接放行。理由是排队系统是保护层，保护层挂了不该把业务也一起拖死。
如果后端比可用性更脆弱（怕被打垮），改成 `closed` 返回 503。

## 10. 与 Cloudflare Waiting Room 的差异

| 能力 | 本实现 | Cloudflare |
|---|---|---|
| 排队 + 位置 + ETA | ✅ | ✅ |
| 容量上限 / 放行速率 | ✅ | ✅ |
| 名额自动递补 | ✅ 服务端主动提升队首 | ✅ |
| 旁路规则（IP/Cookie/UA/Header） | ✅ | ✅ |
| 商业规则 / 产品规则 / 地理定位 | ❌ 仅基础 IP 段 | ✅ |
| 排队页推送（WebSocket/长轮询） | ⚠️ 3 秒轮询 | ✅ 服务端推送 |
| 多机房 / 多区域 | ⚠️ 靠 Redis 共享状态 | ✅ |
| 商业分析 / A/B | ❌ | ✅ |

要做商业规则的话，扩展点很清楚：旁路规则在 `conf/lua/wr/rules.lua`，
准入策略在 `conf/lua/wr/engine.script.lua` 的 `admit` 分支。

## 11. 目录结构

```
conf/
  nginx.conf              OpenResty 主配置
  lua/wr/
    engine.script.lua     ★ Redis 侧原子引擎（唯一真源，可直接 redis-cli --eval 跑）
    engine.lua            引擎加载 + SHA1（EVALSHA）
    config.lua            环境变量配置
    redis.lua             连接 / keepalive / Sentinel
    session.lua           引擎调用与语义映射
    gate.lua              受保护路径的准入闸门
    rules.lua             旁路规则
    api.lua               status / release / heartbeat / health / stats
    page.lua              排队页（HTML + 轮询 JS）
    reaper.lua            后台回收过期会话与僵尸队列项
scripts/
  dev_up.sh / dev_down.sh 本地起停
  build_openresty.sh      没有 brew 时源码编译 OpenResty
  verify_all.sh           一键跑完三个测试套件并归档日志
  test_engine.sh          引擎单元测试
  test_functional.sh      端到端功能测试
  test_load.sh            并发压测
  test_token_pass.sh      proxy 模式的令牌双向传递测试
  demo_flow.sh            访客旅程端到端演示（打印真实响应）
config/seckill.env       秒杀场景配置模板
config/wr-keepalive.js   业务页面续期脚本（纯静态页面靠它保住名额）
  _bench_engine.py        引擎吞吐压测（Redis EVAL，裸 socket）
  _bench_http.py          HTTP 端到端压测（keep-alive 多连接）
  flush.sh                清空 waiting-room 状态
config/seckill.env       秒杀场景配置模板
docker/                   Dockerfile / entrypoint / sentinel 配置
verification/             实测日志（引擎 / 功能 / 压测）
SPEC.md                   规格合同
```

## 12. 验证记录

在本机（macOS arm64，OpenResty 1.31.9.1 + Redis 8.10.2）实测，日志见 `verification/`：

| 套件 | 结果 | 内容 |
|---|---|---|
| 引擎单元测试 `test_engine.sh` | **72 / 72 通过** | 容量上限、FIFO 顺序、release 递补、令牌桶限速、租约到期回收、续期、ETA、队列上限、队列超时、IP 绑定、递补保 IP、轮询补位、**心跳保活与超时出队、分批清理、递补批量上限** |
| 端到端功能测试 `test_functional.sh` | **77 / 77 通过** | A1 旁路、A2/A3 准入与排队、A4 状态接口、A5 释放递补、A6 FIFO、A7 速率限制、A8 并发不超限、A9 租约回收、A10 心跳续期、A11 Redis 宕机降级（open/closed 两种）、A12 跳转安全、**A16 自适应轮询、A17 心跳超时出队、A18 关页退出、A19 秒杀容量、A21 持续上报保活、A22 业务页面续期与 cookie 到期对齐、A23 keepalive 续期、A24 保留原始 URL、A25 放行后落回原页面** |
| 并发压测 `test_load.sh` | **不变量成立** | 500 请求 / 并发 50 / max_active=20 → 精确放行 20、排队 480、0 异常；p50 0.9ms、p95 1.6ms、p99 2.3ms、max 5.1ms |

压测输出（真实日志）：

```
load test: total=500 conc=50 max_active=20
  requests   : 500
  200 admit  : 20
  302 queue  : 480
  other      : 0
  latency ms : p50=0.9 p95=1.6 p99=2.3 max=5.1
  OK: every request was answered, admissions respected max_active
  redis      : active=20 queued=480
```

> 说明：`scripts/build_openresty.sh` 带了两个针对受限环境的补丁（zsh 替代 bash 的 here-document、macOS `sysctlbyname` 读取失败不再致命）。这两个补丁只在受限沙箱里有意义，正常环境直接用官方 Docker 镜像即可。

## 13. 容量与吞吐（10 核机器实测，详见 `verification/capacity-bench.log`）

| 指标 | 实测值 |
|---|---|
| 单 Redis 实例引擎吞吐（纯 EVAL） | **~38,000 QPS**（50 并发，p50 1.14ms / p99 3.65ms） |
| 单 nginx 节点端到端（10 workers） | **~17,500–18,000 QPS**（p50 2.3ms / p99 9.4ms） |
| 队列深度对延迟的影响 | 1k / 10k / 100k 深度下 p50 均为 1.15ms（ZSET 是 O(log N)，**深度不是瓶颈**） |
| 10 万人排队的内存占用 | **~35 MB**（queue zset 11MB + queue_ts zset 12MB + session hash） |
| 批量 reap 最坏延迟 | 10 万过期项积压时单次 EVAL **44ms**（平时 0.08ms），会堵住 Redis 单线程 |

**单机能同时服务的排队人数 = 17,500 × 轮询间隔**：

| 轮询间隔 | 单节点可承载排队人数 |
|---|---|
| 3 秒 | 52,800 |
| 10 秒 | 175,000 |
| 30 秒 | 528,000 |

10 万人排队 × 3 秒轮询 = **33,333 QPS 轮询需求**，单机（17.5k）差近 2 倍，必须横向扩：

- **nginx**：≥3 个节点（所有节点共享同一 Redis，状态全局一致）
- **Redis**：1 个主实例不够（38k 里 33.3k 全是轮询，只剩 4.7k 给准入流量）。最省事的解法是**把 poll 路径做成只读脚本**（不 reap、不 promote、不写），显式路由到 replica；EVAL 是写命令不会自动走从库，这一步必须自己写。
- 或者改**自适应轮询**：位置越靠后间隔越长（`interval = max(3s, position/100)`），10 万人时平均 30 秒 → 3.3k QPS → 单节点就够。

10 万人规模下必须调整的配置：

| 配置 | 值 | 原因 |
|---|---|---|
| `WR_MAX_QUEUE` | ≥ 200000 | 默认 10000，超了直接 503 拒绝新访客（实测：队列满后 /app/ 全部返回 503） |
| `WR_MAX_ACTIVE` | 200–500 | `promote_heads` 一次最多提升 `max_active` 个，设成 10 万会让单次 EVAL 提升 10 万人 → 秒级阻塞 |
| `WR_POLL_MS` | 3000 或自适应 | 决定轮询放大倍数，直接决定节点数 |

## 14. 秒杀场景配置

现成的配置模板：`config/seckill.env`（允许 10 000 人同时进入、队列 20 万）。

```bash
# 关键参数
WR_MAX_ACTIVE=10000        # 秒杀名额
WR_MAX_QUEUE=200000        # 队列上限，超了直接 503
WR_ADMIT_RATE=1000         # 每秒放行 1000 人（按后端消化能力定）
WR_BURST=10000             # 令牌桶容量，允许瞬时突发
WR_SESSION_TTL=600         # 放行后会话存活 10 分钟
WR_QUEUE_TTL=3600          # 排队最多等 1 小时
WR_POLL_MIN_MS=1000        # 队首 1 秒轮询
WR_POLL_MAX_MS=10000       # 队尾 10 秒轮询
WR_HEARTBEAT_INTERVAL=10   # 10 秒一次心跳
WR_HEARTBEAT_TIMEOUT=30    # 30 秒无心跳自动出队
WR_PROMOTE_BATCH=500       # 单次最多递补 500 人（防止一次提 1 万人堵住 Redis）
```

两个必须注意的坑：

- `WR_PROMOTE_BATCH` 不能省。`max_active=10000` 时如果不限批，一次递补可能提升
  上万人，单个 EVAL 会把 Redis 单线程堵住（实测 10 万项批量清理 = 44ms 阻塞）。
- `WR_MAX_QUEUE` 默认只有 10000。队列满了以后新访客**直接 503**（实测确认），
  秒杀必须调到 20 万级别。

## 15. 生产注意事项

- **必须开 `WR_SECURE_COOKIE=true`**（HTTPS 环境），否则 sid cookie 会走明文。
- **`WR_TRUST_XFF` 只在 nginx 前面确实是可信代理时开**，否则客户端可以伪造 IP 绕过旁路和 IP 绑定。
- **`WR_BIND_IP=true` 会误伤 IP 漂移的用户**（手机网络、代理），默认关闭，按业务决定。
- **限速建议再叠一层 `ngx_http_limit_req`** 做 IP 级细粒度保护，两者正交。
- **多节点部署**：所有节点连同一个 Redis（或同一 Sentinel 集群），容量和队列是全局的。
- **监控**：把 `/__wr/stats` 的 `queued` 接告警；`queued` 持续上涨说明后端容量不足或放行速率太低。
- **容量估算**：`WR_MAX_ACTIVE` ≈ 后端能同时承受的活跃会话数；`WR_ADMIT_RATE` ≈ 后端每秒能消化的新会话数。
  两个值都要按后端实测压测定，不要拍脑袋。
