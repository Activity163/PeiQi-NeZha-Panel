# PeiQi NeZha Panel · 精简版

基于 [哪吒监控 Nezha](https://github.com/nezhahq/nezha) `v2.12.1` 源码定制的个人发行版：保留主机监控、服务拨测、告警通知与日常运维，裁掉外围模块，并把管理前端、Lotus 用户前端、GeoIP 数据和 Swagger 文档全部嵌入同一个 Dashboard 二进制。

镜像由 GitHub Actions 云端构建，部署时只需要一个数据目录和两条容器（Dashboard + Caddy）。

## 保留的核心

- **主机监控**：CPU、内存、Swap、磁盘、网络、负载、GPU、温度、连接数、进程数，在线历史与流量统计。
- **服务拨测**：HTTP、TCP、ICMP Ping、TLS 证书，状态与延迟历史。
- **告警与通知**：告警规则、通知组、Webhook、状态切换与 IP 变更通知。
- **运维能力**：Web 终端、文件管理器、计划任务、触发任务、Agent 配置下发与更新。
- **管理端**：管理员登录、仪表盘、服务器、服务监控、告警、通知、分组、系统设置、在线用户、WAF、数据库维护、Agent 一键安装入口。
- **用户端**：自维护的 Lotus 主题公开状态页，游客访问逻辑保持不变。

## 精简了哪些东西

| 模块 | 精简内容 |
| --- | --- |
| MCP / MCP OAuth | 管理页面、后端控制器与路由移除；精简版 Agent 不再处理 MCP 任务。 |
| PAT（API Token） | 管理页面与签发/管理路由移除，面板认证只保留 JWT 会话。 |
| 普通 OAuth2 登录 | 登录页、资料页入口及后端回调/绑定路由移除。 |
| 成员管理与服务器转移 | 管理页面移除；创建成员、成员列表、服务器转移和批量移动入口移除，定位为单管理员使用。 |
| DDNS | 管理页面与后端路由移除。 |
| NAT | 管理页面、后端路由及 Agent NAT 会话处理移除；安装命令默认 `disable_nat=true`。 |
| 内置备份/恢复 | 管理页面与后端控制器移除，备份策略改为外部定时备份数据目录。 |
| 动态前端管理 | 管理入口与路由移除；用户端固定为内嵌 Lotus 主题，管理端固定为裁剪版。 |

后端精简以移除入口、路由和控制器为主，少量共享模型、运行时与兼容字段仍留在代码里，但不再暴露对应管理入口。GeoIP 数据库替换为有效的 GeoLite2-Country 数据。

配套的 [PeiQi-NeZha-Agent](https://github.com/Activity163/PeiQi-NeZha-Agent) `v2.5.2-lean` 同步移除了 MCP 与 NAT 处理；面板生成的安装命令默认指向自有 Agent 仓库，并带上 `NZ_DISABLE_AUTO_UPDATE=true`、`NZ_DISABLE_NAT=true`。

## 镜像

```text
ghcr.io/activity163/peiqi-nezha-panel:v2.12.1-lean.2
```

- 仅 `linux/amd64`。
- 以官方 `ghcr.io/nezhahq/nezha:v2.12.1` 为运行时层，只替换静态编译的 `/dashboard/app`。
- 二进制静态链接 CGO SQLite，内嵌裁剪版管理前端、Lotus 用户前端、GeoIP 数据库与 Swagger 文档；无需再挂载二进制或前端目录。
- 构建时通过 `-X github.com/nezhahq/nezha/service/singleton.Version=<VERSION>` 注入镜像版本号，管理端 `/api/v1/setting` 显示对应版本而非 `debug`。
- 由 [`.github/workflows/docker-image.yml`](.github/workflows/docker-image.yml) 在 GitHub Actions 中构建并推送 GHCR（先过测试门禁再构建）；`main` 分支提供 `latest` / `main` / `sha-*`，发布 tag `panel-v2.12.1-lean.2` 提供版本 tag。

## 一键安装

适用环境：Debian / Ubuntu，`x86_64`，systemd，root 权限。先把主面板域名的 DNS 指向本机（走 CDN 时确认回源与 WebSocket/gRPC 配置），并放行安全组的 `80`、`443`。`8008` 只监听本机回环，不对外开放。

```bash
curl -fsSL -o /tmp/nezha-install.sh \
  https://raw.githubusercontent.com/Activity163/PeiQi-NeZha-Panel/panel-v2.12.1-lean.2/script/install.sh && \
sudo bash /tmp/nezha-install.sh
```

脚本按状态机执行，而不是顺序堆命令：

```text
检测环境 → 确认参数 → 给出计划并等待确认 → 补装缺失环境
        → 生成并校验配置 → 拉取镜像并启动 → 验证 → 汇报
```

1. **检测**：系统与架构、Docker/Compose、端口占用、已有部署、域名解析。
2. **询问**：主面板域名、可选第二个域名（源站/直连域名）；其余使用合理默认值。
3. **安装缺失环境**：缺 Docker 时从 Docker 官方 apt 仓库安装 Engine 与 Compose 插件；Caddy 始终以 `caddy:2.11.4` 容器运行。安装前先展示计划并请求确认。
4. **生成配置**：在 `/etc/Nezha-Dashboard` 生成 `compose.yaml`、`Caddyfile` 与托管状态；Caddyfile 保留两个域名的 HTTPS、gRPC（`h2c://nezha-dashboard:8008`）、WebSocket/HTTP 分流、真实 IP 透传，并对日志中的 `Client-Secret` 等敏感请求头做删除脱敏。前端使用带内容哈希的静态资源文件名，条件请求头（`If-Modified-Since`/`If-None-Match`）正常透传返回 304。
5. **启动并验证**：拉取 GHCR 镜像后启动 Dashboard 与 Caddy，验证本机 API、内嵌 Lotus 前端以及两个域名的公网 HTTPS。
6. **汇报**：输出访问地址、镜像 tag、安装目录、备份位置、验证结果与常用命令。

全新安装会自动生成 24 位随机初始密码并写入 `/etc/Nezha-Dashboard/.initial-admin-password`（权限 `0600`，仅 root 可读，密码本身不会打印进安装日志）。安装结束后执行 `sudo cat /etc/Nezha-Dashboard/.initial-admin-password` 查看，以 `admin` 登录后**立即修改密码并删除该文件**。初始密码通过 `NZ_INITIAL_ADMIN_PASSWORD` 环境变量仅在数据库 `users` 表为空时注入，已有用户时不会被覆盖；手动部署若未设置该变量则仍兼容默认 `admin / admin`。

之后在后台确认 Agent 接入地址为 `你的主域名:443`，复制面板生成的命令到被监控机安装 Agent。云端预编译 Agent 仅提供 `linux/amd64` 包，安装命令默认面向 Linux x86_64。

### 常用参数

```bash
# 只检测并展示计划，不写文件、不安装、不改容器
sudo bash /tmp/nezha-install.sh --dry-run --domain stats.example.com --origin-domain origin.example.com

# 查看托管安装的状态与容器运行情况
sudo bash /tmp/nezha-install.sh --status

# 无人值守全新安装（自动确认）
sudo bash /tmp/nezha-install.sh --yes --domain stats.example.com --origin-domain origin.example.com

# 可选：指定安装目录或镜像
sudo bash /tmp/nezha-install.sh --dir /opt/Nezha-Dashboard --image ghcr.io/activity163/peiqi-nezha-panel:v2.12.1-lean.2
```

完整选项见 `sudo bash /tmp/nezha-install.sh --help`。可选环境变量：`NEZHA_DOMAIN`、`NEZHA_ORIGIN_DOMAIN`、`NEZHA_INSTALL_DIR`、`NEZHA_IMAGE`、`NEZHA_VERIFY_TIMEOUT`、`NEZHA_LOG_FILE`。

### 幂等、升级与回滚材料

- **重复运行同一命令是安全的**。若配置、镜像 tag、容器与本机 API 都已收敛，脚本只验证并汇报，不重写文件、不重启、不产生备份；若发现配置漂移、容器停止或脚本内置了更新的镜像 tag，则进入更新/修复流程。
- **更新流程**：先拉取目标镜像 → 停止 `nezha-dashboard` → 把 `data` 与现有配置做一致性备份到 `backups/<UTC时间>/data.tar.gz`（附 SHA256）→ 只写入有变化的配置 → 启动并验证。Caddyfile 变化时自动重启 Caddy（单文件挂载更换后仍是旧 inode）。默认保留最近 5 份备份。
- **数据只有一处**：`/etc/Nezha-Dashboard/data`（配置、SQLite、TSDB）。内置备份入口已移除，请继续用外部定时任务备份该目录或脚本生成的备份。
- **不接管手工部署**：如果目标目录已有不是本脚本创建的 Compose、Caddyfile 或数据，脚本在检测阶段直接说明并退出，不覆盖现有文件。当前仍以手工挂载方式运行旧版部署的机器不受影响；需要切换到本镜像时，请先备份数据，再在可控窗口手工调整 Compose。
- **退出码**：`0` 全部验证通过；`1` 执行或本机验证失败；`2` 已部署且本机通过，但公网 HTTPS 验证未在超时时间内通过（通常是 DNS、CDN、云安全组或证书签发尚未就绪，修正后重跑即可）。安装日志默认写入 `/var/log/nezha-install.log`。

## 目录说明

| 路径 | 说明 |
| --- | --- |
| `Dockerfile` | 多阶段构建：静态编译 Dashboard，替换官方运行时镜像中的 `/dashboard/app`。 |
| `.github/workflows/docker-image.yml` | GitHub Actions 构建并推送 GHCR 镜像。 |
| `script/install.sh` | 幂等的一键安装、升级、修复与状态检查脚本。 |
| `cmd/dashboard/admin-dist/` | 随仓库内嵌的裁剪版管理前端产物，由 [PeiQi-NeZha-Admin](https://github.com/Activity163/PeiQi-NeZha-Admin) `main`（本次基线 `8b4daeb0`）构建同步。 |
| `cmd/dashboard/user-dist/` | 随仓库内嵌的 Lotus 用户前端产物，由 [Lotus](https://github.com/Activity163/Lotus) `main`（本次基线 `a046e3a`，带内容哈希文件名、本地 Logo 与 WebP 背景）构建同步。 |
| `cmd/dashboard/docs/` | 为精简后源码重新生成的 Swagger 文档。 |
| `pkg/geoip/geoip.db` | 有效的 GeoIP 数据库。 |

## Agent 与致谢

被监控机使用的精简 Agent 位于 [Activity163/PeiQi-NeZha-Agent](https://github.com/Activity163/PeiQi-NeZha-Agent)，最新精简版为 `v2.5.2-lean`；Linux 安装脚本为 `https://raw.githubusercontent.com/Activity163/PeiQi-NeZha-Agent/main/script/install.sh`。云端 Release 仅提供 `linux/amd64` 预编译包；`script/install.ps1` 保留供自行本地编译 Windows 二进制时参考。

上游项目：[nezhahq/nezha](https://github.com/nezhahq/nezha)、[nezhahq/agent](https://github.com/nezhahq/agent)。Nezha 原项目采用 WTFPL 许可；Lotus 用户前端由自维护的 Lotus 主题构建产物提供。
