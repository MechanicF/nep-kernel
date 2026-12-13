# nep-kernel — 1–2C 代理机特化内核

**Debian 6.12 精简内核 + BBRv3 + TCP Brutal + zram，一键菜单安装**

专为 1–2 核小内存 virtio 云服务器（sing-box / mihomo / xray 落地机）裁剪：
砍掉用不上的驱动和调试功能，内建 BBRv3 与 TCP Brutal，装完自动测速
生成 Brutal 参数，还有试启动回滚——装坏了自动退回旧内核，不失联。

> **适用范围（先看这条）**：Debian 13 / amd64 / KVM virtio 云服务器，
> 根盘 virtio-blk 或 virtio-scsi、ext4 文件系统，1–2 核。
> 物理机、NVMe 根盘、>2 核机器、LXC/OpenVZ 容器**不要装**
> （容器换不了内核，物理机可能没网，>2 核只用 2 核）。

---

## 一键安装

### 方式1：快捷命令（推荐）

**如果是新机器（未安装 curl），请先手动执行：**

```bash
apt update -y && apt install curl -y
```

**安装脚本（安装后只需输入 `nep-kernel` 即可运行）：**

```bash
# 安装命令并打开菜单
bash <(curl -q -fsSL "https://raw.githubusercontent.com/MechanicF/nep-kernel/main/get.sh?$(date +%s)")

# 以后直接使用
sudo nep-kernel
```

**优势**：

- 装为 `/usr/local/sbin/nep-kernel`，不用记路径
- 编号菜单，状态/装内核/测速/zram 一目了然
- 下载后校验 shebang/标记/`bash -n` 才安装，不裸跑
- 无参数非交互运行不会误装内核，`curl | bash` 也安全

<details>
<summary>其他安装方式（点击展开）</summary>

### 方式2：在线运行菜单（临时使用）

```bash
bash <(curl -q -fsSL "https://raw.githubusercontent.com/MechanicF/nep-kernel/main/install.sh?$(date +%s)")
```

### 方式3：下载到本地

```bash
wget -O install.sh "https://raw.githubusercontent.com/MechanicF/nep-kernel/main/install.sh?$(date +%s)"
chmod +x install.sh
sudo ./install.sh
```

> 本地下载的脚本不会自动更新；需要新版时重新执行上面的 `wget`，
> 或优先使用方式1。固定版本：`NEP_KERNEL_REF=<commit-sha>`。

</details>

---

## 最佳实践流程（作者推荐）

这是实测多台机器总结出的**推荐**路径，建议按顺序执行：

### 第一步：装内核（菜单 2）

- 菜单选 **2**，给 deb 路径 / https URL，或留空自动找 GitHub Release
- 脚本先做**根盘驱动检查**：读 deb 内 `/boot/config-*` 核对根盘/网卡
  驱动是否内建，缺了直接拒绝——不会装出一个重启找不到根盘的内核
- **试启动**：新内核只在下次重启试一次，旧内核仍是默认；
  panic 后 10 秒自动退回旧内核。**装完必须重启才生效**

### 第二步：确认试启动（菜单 3）

- 重启后 SSH 能连、服务正常，执行菜单 **3**（`nep-kernel confirm`），
  新内核才转为永久默认
- 不确认的话，下次重启会回到旧内核——这是防失联设计，不是 bug

### 第三步：Brutal 测速（菜单 4，核心步骤）

- 菜单选 **4**：Cloudflare 上下行各 1GB × 3 轮测持续速率
  （约 6GB 流量，流量紧的机器可用 `--size-mb N` 缩小）
- 参数自动算好写到 `/etc/nep-kernel/brutal.env`；
  可选直接写进 sing-box 配置（自动备份）
- **注意**：Brutal 是 per-socket 参数，程序要自己设才吃得上
  （sing-box mux 原生支持；xray/nginx/meridian 需魔改，见 FAQ）

### 第四步：开 zram（菜单 5，小内存推荐）

- 默认内存 50%、zstd 压缩 swap，开机自动重建
- 不用时几乎不占内存，内存紧时冷页先压缩进 RAM，
  而不是挤掉 page cache 或落盘

---

## 功能菜单概览

运行 `sudo nep-kernel` 进入菜单，顶部显示当前内核/拥塞算法/zram/Brutal 参数。

| 编号 | 功能名称 | 说明 |
| --- | --- | --- |
| 1 | 查看状态 | 内核版本、拥塞算法、zram、Brutal 参数 |
| 2 | **装内核** | 推荐，根盘检查 + 试启动回滚 |
| 3 | **confirm 试启动** | 重启验证 OK 后转永久默认 |
| 4 | **Brutal 自动测速** | 推荐，1GB×3 轮测持续速率并生成参数 |
| 5 | **zram 开** | 推荐（小内存），50% RAM zstd 压缩 swap |
| 6 | zram 关 | 关闭并移除持久化 |
| 7 | 帮助 | 子命令用法 |
| 0 | 退出 | |

子命令（不用菜单）：

```bash
sudo nep-kernel status
sudo nep-kernel install [--reboot] [deb|https://.../kernel.deb]
sudo nep-kernel confirm
sudo nep-kernel brutal [--size-mb N] [--up-mbps N] [--apply-sing-box cfg]
sudo nep-kernel zram [--size-percent N] [--algo zstd|lz4] [--disable]
```

---

## 核心特性详解

### 1. 特化裁剪（小机专用）

基于 Debian `linux-source-6.12`（6.12.121 实测）cloud config 精简，
不是 XanMod，只借了它的 BBRv3 补丁：

- NR_CPUS 8192 → 2，关 NUMA，HZ 250 → 1000
- 关 DEBUG_INFO / FTRACE / KPROBES / 透明大页
- 砍 ATA/NVMe/USB/声卡/无线/蓝牙/物理网卡/显卡/KVM host/异类协议和文件系统
  （SCSI 保留：virtio-scsi 根盘需要，砍了重启找不到根盘）
- 内建 virtio-blk、virtio-scsi、virtio-net、ext4、BBR、fq、TUN、
  nftables/conntrack；WireGuard/zram/HTB 为模块
- 编译 `-O3 -mtune=znver3`；config `=y` 1599 / `=m` 817

### 2. BBRv3（默认拥塞）

- XanMod `linux-6.11.y-xanmod/net/tcp/bbr3` 19 个补丁（`patches/bbr3/`）
- `tcp_bbr` 即 BBRv3，默认拥塞 bbr + fq，开机即生效，无需调参
- 长距离/丢包链路单流更稳，BBR 塌陷更少

### 3. TCP Brutal 内建 + 自动测速

- apernet/tcp-brutal v2.0.2 内建（`CONFIG_TCP_CONG_BRUTAL=y`），
  可用算法 reno / bbr(v3) / cubic / brutal
- **不能设为系统默认**：无 per-socket 参数会限到 ~1Mbps；
  脚本保持默认 bbr，把测速参数写给 sing-box `multiplex.brutal`
- 测速测的是**持续速率**不是峰值：1GB 拆 50MB 分片聚合
  （CF 单请求有上限），下行取三轮最大 ×0.9，
  上行 `min(tc 限速 cap, 实测最大) ×0.95`，不超发
- 商家标的 G 口听听就好：实测持续速率常比峰值低 1–2 成，
  按 G 口设 Brutal 会超发丢包、反而更慢

### 4. 试启动回滚（远程装内核防失联）

- 装内核不改永久默认：`grub-reboot` 只试一次，`panic=10`
  失败自动退回旧内核，旧内核始终保留
- Secure Boot 开启直接拒绝（内核未签名，装了也起不来）
- deb 支持 sha256 校验（`DEB_SHA256` 或同名 `.sha256` 文件），
  `http://` 明文 URL 直接拒绝
- grub 条目用标题路径 + 回读 grubenv 验证，不信退出码

### 5. zram 压缩内存 swap

- 默认 50% RAM、zstd、优先级 100，已有磁盘 swap 保留作兜底
- `nep-zram.service` 开机按 MemTotal 重建，内存扩容自动跟随
- 重跑幂等；zram 有页在用时拒绝 swapoff（`FORCE=1` 强行）

---

## 实测数据

> 提升主要在轻量和稳定性，吞吐别指望翻倍——线路上限在那摆着。

| 机器 | 对比 | 结果 |
| --- | --- | --- |
| Ciallo 1C/1.9G | 官方 → nep2 | 启动 7.0→5.1s，模块 74→30，Slab 68→42M |
| Ciallo | Brutal@342 vs BBRv3 上传 | 282/273 vs 239/243 Mbps，约 +15% |
| 狗云 2C/4G | 官方 → nep2s | 启动 11.8→9.6s，模块 83→35 |
| 狗云→NetCup 长距 | Brutal vs BBRv3 单流 | 中位 168 vs 123 Mbps，约 +36%，延迟不变 |
| RealtoxMedia | Brutal vs BBRv3 | 中位 +6.3%，主要赢在不塌陷（BBR 曾塌到 74） |

Brutal 参数实测（1GB 测速）：Ciallo up=237/down=651，
英国机（300M 口）up=192/down=249，RealtoxMedia up=362，
Rarecloud up=406（单位 Mbps）。

---

## 编译

### 方式1：GitHub Actions（免费，无需大机器）

仓库 Actions 页手动 Run workflow：自动解析 Debian trixie 当前
`linux-source-6.12` 版本、校验 SHA256、跑 `build.sh`、
解包 deb 断言 `BRUTAL=y`/`BBR=y`，产物 deb + SHA256SUMS
上传 artifact（保留 30 天）。

### 方式2：本地编译（Debian 13）

```bash
sudo apt install linux-source-6.12 build-essential bc bison flex libssl-dev \
  libelf-dev libdw-dev dwarves rsync kmod cpio debhelper dpkg-dev
./build.sh        # 产物 build-work/*.deb + build-work/SHA256SUMS
# 可覆盖：KCFLAGS="-O2" LOCALVERSION=-nep2 JOBS=4 ./build.sh
```

`build.sh` 打 BBRv3 补丁 + 集成 Brutal + config-nep2，
olddefconfig 后断言配置，不满足直接报错——不会静默编出无 Brutal 的内核。

手动安装（不推荐，用菜单）：

```bash
sha256sum -c SHA256SUMS
sudo dpkg -i linux-image-*-nep2_*.deb && sudo update-grub && sudo reboot
# 回滚：grub 菜单选旧内核
```

---

## 常见问题

**Q: 我的机器能装吗？**

A: Debian 13、amd64、KVM、virtio 根盘（vd/sd）+ ext4、1–2 核。
LXC/OpenVZ 容器换不了内核；物理机/NVMe 根盘驱动被裁了，不要装；
>2 核只用 2 核。脚本装前会检查根盘驱动，不符合直接拒绝。

**Q: 装完重启又回旧内核了？**

A: 没跑 confirm。试启动只试一次，验证 OK 后执行
`sudo nep-kernel confirm` 转永久默认。

**Q: Brutal 装了没效果？**

A: Brutal 要程序自己设 socket 参数。sing-box 开 multiplex.brutal
原生支持；xray/nginx/meridian 原版不设，默认走 BBRv3，
需要魔改程序或在 nginx 前加 LD_PRELOAD accept 钩子才吃得上。
只换内核 ≠ 全链路 Brutal。

**Q: 为什么 Brutal 参数比商家标的带宽低这么多？**

A: 参数是实测持续速率。商家 G 口是端口速率，实际共享/限速；
按标称值设会超发 2–3 倍，丢包重传反而更慢。

**Q: apt upgrade 会怎样？**

A: 会装 Debian 官方内核，重启后切回官方，特化丢失。
安全更新要重新编译新版 deb 再装（Actions 可免费编）。

**Q: 线路机（中转机）有必要装吗？**

A: 收益小。转发不终结 TCP，Brutal/BBRv3 主要帮落地机。
线路机保持官方省心，落地机再折腾。

---

## 文件说明

| 文件 | 说明 |
| --- | --- |
| `get.sh` | 一键入口：下载 install.sh 装为 `nep-kernel` 命令并开菜单 |
| `install.sh` | 菜单 + 装内核 + Brutal 测速 + zram |
| `build.sh` | 本地/CI 编译，产物 deb + SHA256SUMS |
| `config-nep2` | v2 特化配置（`config-nep1c` 为 v1 历史，不再使用） |
| `patches/bbr3/` | BBRv3 补丁系列 19 个（来源见 `patches/README.md`） |
| `patches/tcp-brutal/` | TCP Brutal v2.0.2 源码 + 集成脚本 |
| `trim.sh` | 从 Debian cloud config 精简的参考脚本 |
| `.github/workflows/build.yml` | Actions 手动编译 |

---

## 支持项目

如果这个内核对你有帮助，欢迎 Star！

[![GitHub stars](https://img.shields.io/github/stars/MechanicF/nep-kernel?style=social)](https://github.com/MechanicF/nep-kernel)

## Star History

[![Star History Chart](https://api.star-history.com/svg?repos=MechanicF/nep-kernel&type=Date)](https://star-history.com/#MechanicF/nep-kernel&Date)
