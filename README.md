# OpenClash ARM64 低内存与防泄漏一键部署脚本

专为 **大闪存 + 512MB 级别内存的 ARM64 OpenWrt 路由器**（实测机型：GL.iNet `GL-MT3600BE`，OpenWrt 21.02，`aarch64_cortex-a53`）打造的 OpenClash **裸机全自动安装与深度内存优化脚本**。

在一台刚重置、**尚未安装任何 OpenClash 插件**的路由器上运行一次脚本，即可从 GitHub 官方源站自动完成：
1. 自动补齐系统依赖（含平滑切换 `dnsmasq-full`）并安装最新版官方 `vernesong/OpenClash`；
2. 停用高内存占用的 `.dat` / `Country.mmdb` 与 `fallback` DNS，全面切换为纯 `.mrs` 二进制规则集 + 防泄漏 DNS；
3. 将带有 UPX 压缩壳的默认内核替换为 `MetaCubeX/mihomo` **官方原生未压缩内核**；
4. 向 `/etc/init.d/openclash` 注入 Go 运行时内存控制参数（默认 `GOGC=25` + `GOMEMLIMIT=32MiB`）。

脚本跑完后，你只需自己在 OpenClash 网页端**上传/导入机场订阅并点击「应用配置」**，即可直接以低内存、防 DNS/WebRTC 泄漏状态运行。

---

## 实测效果（GL-MT3600BE，492,824 kB 物理内存）

| 阶段 | `clash` 总物理内存 (`VmRSS`) | 不可回收匿名内存 (`RssAnon`) | 可回收文件映射 (`RssFile`) | 整机可用内存 (`available`) |
| :--- | :--- | :--- | :--- | :--- |
| 优化前（已用 lite 版 `.dat` + 默认 UPX 内核） | `86,780 kB` (~84.7 MB) | `86,508 kB` | `272 kB` | `51,292 kB` (~50.1 MB) |
| 第一、二步（纯 `.mrs` + 防泄漏 DNS + 关 `store-fake-ip`） | `80,944 kB` (~79.0 MB) | `80,840 kB` | `104 kB` | — |
| 第三步 3A（换官方无 UPX 内核 `v1.19.35`） | `60,212 kB` (~58.8 MB) | `27,156 kB` | `33,056 kB` | `109,104 kB` (~106.5 MB) |
| **第三步 3B（`GOGC=25` + `GOMEMLIMIT=32MiB`）** | **`45,388 kB`** (~44.3 MB) | **`11,900 kB`**（↓ ~86%） | `33,488 kB` | **`123,260 kB`**（约 2.4 倍） |

---

## ⚠️ 使用前必读（适用条件与注意事项）

1. **硬件与系统要求**
   - **CPU 架构**：仅限 **`aarch64` / `linux-arm64`**（脚本开头会校验架构，非 ARM64 会直接中止）。
   - **闪存空间**：`/overlay` 可用空间必须 **`>= 80 MB`**（未压缩版官方内核约 `54.7 MB`，脚本会强制检查空间，**严禁强行用于 16MB/32MB/64MB 小闪存路由**）。
   - **固件环境**：已在 OpenWrt 21.02（`fw3` / `iptables`）的 `GL-MT3600BE` 上完整验证；`opkg` 软件源需能正常安装系统依赖（如 `dnsmasq-full`、`ruby`、`ruby-yaml`、`kmod-tun` 等）。
2. **关于 `GOGC=25` 与 `GOMEMLIMIT=32MiB` 的适用范围**
   - 默认参数针对 **轻量规则 + 少节点（无嗅探、无 Smart 内核）** 场景调优，能将 `RssAnon` 压至 ~12 MB。
   - **如果你有上百个节点、数万条规则集或开启了重度规则**：请务必调高内存上限，例如执行时加上 `--gogc 50 --gomemlimit 48MiB`（或 `64MiB`），避免堆上限过低引起高频 GC 抢占 CPU。
   - 对 4 核 `cortex-a53` 设备，若更看重满速吞吐与更低发热，也可选择更均衡的 `--gogc 50 --gomemlimit 32MiB`。
3. **关于策略组名称（默认 `PROXY`）**
   - [`overwrite/mrs-no-geo.conf`](overwrite/mrs-no-geo.conf) 中规则集默认通过策略组 `PROXY` 更新。如果你的订阅主策略组叫其他名字（例如 `节点选择` 或 `Proxy`），运行时请加上 `--proxy-group 你的策略组名`。
4. **关于网络与“双层 Fake-IP”避坑**
   - 裸机执行本脚本时，所有插件、内核与 `.mrs` 文件全部从 **GitHub 官方源站**实时拉取，需要路由器当时已具备访问 GitHub 的网络条件（例如直连可达，或上级路由已开启代理）。
   - **注意**：如果上级路由跑着 OpenClash Fake-IP，下载安装阶段没有问题；但等本机也开启 OpenClash Fake-IP 正式服役后，请在上级路由将本机加入绕过/直连名单（或错开 `fake-ip-range`），避免双层 `198.18.0.1/16` Fake-IP 与 53 端口 DNS 劫持互相冲突。
5. **严禁在网页端点击「更新内核」**
   - OpenClash 网页端自带的内核下载默认为 UPX 压缩版，会再次撑爆 `RssAnon`。以后升级内核请直接运行 `sh optimize.sh --core-only`。
   - 如果你在网页端升级了 OpenClash **插件本体**，`/etc/init.d/openclash` 会被重置，升级后跑一次 `sh optimize.sh --after-upgrade` 即可恢复内存参数。
6. **隐私声明**
   - 本公开仓库**不包含**任何个人订阅链接、节点信息、密码或私人子网规则。

---

## 快速开始（裸机全自动安装 + 优化）

### 1. 在新装好固件的路由器 SSH 中运行

```sh
curl -fsSL https://raw.githubusercontent.com/SunriseJett/OpenWrt-openclash-lowmem/main/optimize.sh -o /tmp/optimize.sh && sh /tmp/optimize.sh
```

如果需要自定义策略组名或放宽 GC 参数（例如主策略组叫 `Proxy`、`GOGC=50`、`GOMEMLIMIT=48MiB`）：

```sh
sh /tmp/optimize.sh --proxy-group Proxy --gogc 50 --gomemlimit 48MiB
```

### 2. 脚本会自动帮你完成哪些事？

1. **安全检查**：核对 `aarch64` 架构、`/overlay >= 80 MB`、系统时间与 `https://api.github.com` 连通性（不用 `ping`，避免上游 Fake-IP 误判）。
2. **集中拉取官方包（先下包再动 DNS）**：从 GitHub Release 拉取最新 `vernesong/OpenClash` `.ipk`、`MetaCubeX/mihomo` 官方无 UPX `linux-arm64` 内核，以及 `private.mrs`、`cn-ip.mrs`、`oc-cn-domain.mrs` 三个二进制规则集。
3. **自动装依赖与插件**：执行 `opkg update`，先预缓存 `dnsmasq-full` 再平滑替换 `dnsmasq`，补齐 `bash / curl / ca-bundle / ip-full / ruby / ruby-yaml / kmod-tun / unzip / luci-compat` 及防火墙组件，最后安装 `luci-app-openclash`。
4. **写入防泄漏与低内存配置**：
   - 将 `private.mrs`、`cn-ip.mrs`、`oc-cn-domain.mrs` 写入 `/etc/openclash/rule_provider/`；
   - 生成并启用覆写模块 `/etc/openclash/overwrite/mrs-no-geo`（并禁用自带 `default` 模块）；
   - 通过 `uci` 关闭 GEO 自动更新、停用所有 `fallback` DNS 条目（不再加载 `Country.mmdb`）、开启 `memconservative`、`find-process-mode=off`、保持 IPv6 代理/DNS 与 UDP 转发（防 IPv6/WebRTC 泄漏）。
5. **换内核与注入内存控制**：先对新内核与 `.mrs` 做 `-t` 冒烟校验，备份原内核至 `/root/clash_meta.upx.bak` 后原子替换；备份 `/etc/init.d/openclash` 至 `/root/openclash.init.bak` 并幂等注入 `GOGC=25` 与 `GOMEMLIMIT=32MiB`。

### 3. 导入订阅并启动

脚本跑完后（如果检测到尚未上传订阅配置，不会强行启动报错）：
1. 打开路由器 OpenClash 网页端 → **「配置订阅」** 或 **「配置管理」**，导入你的机场订阅或上传配置；
2. 如果你有特定的多网段直连需求，可在「覆写设置 → 规则设置 → `*自定义规则`」中自行添加；
3. 点击页面底部 **「应用配置」** 启动 OpenClash。

---

## 命令参数与日常维护速查

如果希望把整套仓库（脚本 + 本地覆写模板 + 测试）克隆或上传到路由器再执行，命令参数如下：

| 命令 | 用途 |
| :--- | :--- |
| `sh optimize.sh`（等价 `--apply`） | 裸机全自动安装 OpenClash 并完成全部优化（可重复执行，幂等安全） |
| `sh optimize.sh --skip-install` | 机器已经装好 OpenClash 插件，仅执行规则/UCI/无 UPX 内核/Go 参数优化 |
| `sh optimize.sh --after-upgrade` | **网页端升级 OpenClash 插件后**，秒级补回被重置的 `GOGC` / `GOMEMLIMIT` |
| `sh optimize.sh --core-only` | 仅升级/替换官方最新无 UPX 压缩内核（可配合 `--core-version v1.19.35`） |
| `sh optimize.sh --check` | 只读状态体检：查看内核版本、是否含 UPX、环境变量、`VmRSS/RssAnon/RssFile` 与 `free -m` |
| `sh optimize.sh --rollback` | 从 `/root/clash_meta.upx.bak` 和 `/root/openclash.init.bak` 一键回滚 |

可用调优选项：
- `--gogc <N>`：Go GC 触发百分比阈值（默认 `25`）
- `--gomemlimit <SIZE>`：Go 堆内存软上限（默认 `32MiB`）
- `--proxy-group <NAME>`：覆写模块中规则集更新所使用的策略组名（默认 `PROXY`）
- `--min-overlay-mb <MB>`：安全空间阈值，默认 `80`
- `--core-version <vX.Y.Z|latest>`：指定 Mihomo 内核版本，默认 `latest`
- `--openclash-version <vX.Y.Z|latest>`：指定 OpenClash 插件版本，默认 `latest`

---

## 优化原理解析

1. **为什么换无 UPX 原生内核能直接砍掉约 59 MB `RssAnon`？**
   - UPX 压缩后的可执行文件虽然磁盘只有 ~12.8 MB，但运行瞬间必须把整个程序解压进匿名内存（`RssAnon`），Linux 内核无法将其作为只读文件页回收；
   - 官方未压缩的 `54.7 MB` 二进制通过 `mmap` 文件映射（`RssFile`）按需加载，不活跃的代码页随时可由内核回收，实测 `RssAnon` 从 `86,508 kB` 降至 `27,156 kB`。
2. **为什么注入 `GOGC=25` + `GOMEMLIMIT=32MiB`？**
   - Go 默认 `GOGC=100` 且无内存软上限，轻载路由器上堆对象不易主动归还；收紧参数后 `RssAnon` 进一步降至 `11,900 kB`。
3. **为什么不直接关掉 OpenClash 的 IPv6 省内存？**
   - 如果路由器给局域网分配了公网 IPv6，单独关闭 OpenClash 的 IPv6 会导致浏览器通过 IPv6 直连海外或暴露本地公网 IPv6（WebRTC 泄漏）。本方案通过禁用 `fallback` DNS 停止加载 `Country.mmdb`，同时保留完整的 IPv6 代理与 `nameserver-policy` 分流，兼顾低内存与防泄漏。

---

## 上线验收清单

导入订阅并点击「应用配置」等待 15 秒后，建议依次核对这 4 项：

1. **内存与环境变量**：在路由器 SSH 运行 `sh optimize.sh --check`（或重用 `/tmp/optimize.sh --check`），确认输出包含 `NO_UPX`、`GOGC=25`、`GOMEMLIMIT=32MiB`、`UCI mrs-no-geo enable: 1`、`UCI 已启用 fallback DNS 数量: 0`。
2. **规则生效检查**：打开 Metacubexd 面板 →「规则」，确认已不再有 `GEOSITE` / `GEOIP`，全部切换为 `RULE-SET`（`private-domain`、`oc-cn-domain`、`cn-ip`）与 `IP-CIDR`。
3. **DNS 泄漏检测**：浏览器访问 `https://browserleaks.com/dns`，确认仅出现海外代理侧 DNS，不出现国内运营商或 `223.5.5.5` / `119.29.29.29`。
4. **WebRTC 泄漏检测**：浏览器访问 `https://ippure.com/` 或 `https://browserleaks.com/webrtc`，确认海外 STUN 出口显示代理节点 IPv4 且无本机公网 IPv6 泄漏到海外检测页。*(注：若个别海外 STUN 被上游直连规则收录，可取消 [`overwrite/mrs-no-geo.conf`](overwrite/mrs-no-geo.conf) 中 `DOMAIN,stun.voip.blackberry.com,PROXY` 的注释。)*

---

## 本地测试（开发校验）

仓库自带基于沙箱模拟环境（Mock `opkg` / `uci` / `curl` / `df` / `uname`）的自动化回归测试，可在 macOS 或 Linux 本地验证语法、防呆检查、幂等性、升级恢复、回滚及隐私脱敏：

```sh
sh tests/test_optimize.sh
```

---

## 开源协议与致谢

- 本仓库脚本与配置文件采用 [MIT License](LICENSE) 开源，仓库本身不分发任何第三方二进制文件。
- **协作与贡献**：本项目由 [SunriseJett](https://github.com/SunriseJett) 主导真机实测与方案落地，并与 **Google Gemini** 协作完成内存瓶颈分析、全自动优化脚本、防泄漏配置及测试套件编写。
- 运行时脚本将从以下上游官方项目实时获取组件，感谢上游作者与社区贡献：
  - [vernesong/OpenClash](https://github.com/vernesong/OpenClash)（MIT License）
  - [MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo)（GPL-3.0 License）
  - [MetaCubeX/meta-rules-dat](https://github.com/MetaCubeX/meta-rules-dat)
