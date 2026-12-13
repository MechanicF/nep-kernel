# nep-kernel

1–2C 代理服务器特化内核 v2（`-nep2`），基于 Debian linux-source-6.12
（6.12.121 实测）cloud config 精简 + BBRv3 + TCP Brutal 内建。

用途：sing-box / mihomo / xray 代理机，virtio 云服务器。

## 特化项

- NR_CPUS 8192 -> 2，关 NUMA，HZ 250 -> 1000，MK8 CPU 调优
- 关 DEBUG_INFO / FTRACE / KPROBES / 透明大页（PERF_EVENTS 保留 =y）
- 砍 ATA/NVMe/USB/声卡/无线/蓝牙/物理网卡/显卡驱动/KVM host/异类协议和文件系统
  （SCSI 保留：virtio-scsi 根盘需要）
- **BBRv3**：XanMod linux-patches `linux-6.11.y-xanmod/net/tcp/bbr3` 19 个补丁
  （`patches/bbr3/`），`tcp_bbr` 即 BBRv3，默认拥塞 bbr + fq
- **TCP Brutal v2.0.2 内建**（apernet/tcp-brutal，`patches/tcp-brutal/`）：
  `CONFIG_TCP_CONG_BRUTAL=y`，per-socket 启用，不能设为系统默认；
  可用算法 reno / bbr(v3) / cubic / brutal
- UDP 优化 sysctl（udp rmem/wmem_min 16384、rmem/wmem_max 16M、
  netdev_max_backlog 10000 等，install.sh 写入）
- 编译 `-O3 -mtune=znver3`（`KCFLAGS` 可覆盖）
- 内置 virtio-blk、virtio-scsi（`SCSI+BLK_DEV_SD+SCSI_VIRTIO=y`，狗云
  `/dev/sda1` 实测需要，砍了重启找不到根盘）、virtio-net、ext4、BBR、fq、
  TUN、nftables/conntrack；WireGuard/zram/HTB 模块（HTB 限速需要，勿砍）
- config-nep2：=y 1599，=m 817

实测（Ciallo 1C/1.9G，6.12.121-nep2）：启动 ~5.1s（基线 7.0s），模块 30
（基线 74），Slab 68M -> 42M，MemAvailable ~1718M，下载 96–99 MB/s，
性能不掉。狗云 2C 同内核（nep2s 变体）实测正常。

注意：只适合 virtio + ext4 云服务器（NR_CPUS=2，>2 核只用 2 核），物理机
可能没网。安装保留旧内核回滚。

## 文件

- `config-nep2` — v2 特化内核配置（`config-nep1c` 为 v1 历史配置，不再使用）
- `patches/bbr3/` — BBRv3 补丁系列（19 个，来源见 `patches/README.md`）
- `patches/tcp-brutal/` — TCP Brutal v2.0.2 源码 + `integrate.sh` 内建集成
- `build.sh` — 本地/CI 编译：打 BBRv3 补丁 + 集成 Brutal + config-nep2，
  olddefconfig 后断言 `CONFIG_TCP_CONG_BRUTAL=y`/`CONFIG_TCP_CONG_BBR=y`，
  不满足直接报错退出（不会静默编出无 Brutal 的内核）；产物 deb + SHA256SUMS
- `trim.sh` — 从 Debian cloud config 精简到 config-nep2 基线的脚本（参考，
  路径参数化：`trim.sh [源码目录] [baseline config]`）
- `get.sh` — 一键入口：下载 install.sh 装为 `nep-kernel` 命令并打开菜单
- `install.sh` — 菜单式交互 + 一键安装 + Brutal 自动测速 + zram 压缩内存 swap（见下）
- `.github/workflows/build.yml` — GitHub Actions 手动触发编译：从
  deb.debian.org trixie 索引解析当前 linux-source-6.12 版本（不硬编码），
  跑 build.sh，解包 deb 验证 config 里 brutal/bbr/htb，产物 deb+SHA256SUMS
  上传 artifact

## 编译

GitHub Actions：Actions 页手动 Run workflow，完成后下载 artifact 里的 deb。

本地 (Debian 13)：

```bash
sudo apt install linux-source-6.12 build-essential bc bison flex libssl-dev \
  libelf-dev libdw-dev dwarves rsync kmod cpio debhelper dpkg-dev
./build.sh        # 产物 build-work/*.deb + build-work/SHA256SUMS
# 可覆盖：KCFLAGS="-O2" LOCALVERSION=-nep2 JOBS=4 ./build.sh
# 源码树已打补丁时跳过打补丁；重来：rm -rf build-work
```

## 安装

推荐用 install.sh（根盘驱动检查 + 保留旧内核回滚，见下）。手动：

```bash
sha256sum -c SHA256SUMS
sudo dpkg -i linux-image-*-nep2_*.deb
sudo update-grub
sudo reboot
```

回滚：grub 菜单选旧内核。

## 一键菜单（推荐）

```bash
bash <(curl -q -fsSL "https://raw.githubusercontent.com/MechanicF/nep-kernel/main/get.sh?$(date +%s)")
```

get.sh 把 install.sh 下载装为 `/usr/local/sbin/nep-kernel`（校验 shebang/
标记/`bash -n` 后才安装），然后打开编号菜单：1 状态 / 2 装内核 /
3 confirm 试启动 / 4 Brutal 测速 / 5 zram 开 / 6 zram 关 / 7 帮助 / 0 退出。
之后随时 `sudo nep-kernel` 进菜单，`sudo nep-kernel status` 等子命令照常可用。
不想装命令也可以直接跑菜单：`bash <(curl -q -fsSL https://raw.githubusercontent.com/MechanicF/nep-kernel/main/install.sh)`。
无参数非交互运行不会自动装内核（除非显式 `ASSUME_YES=1` 或设了 `DEB_URL`），
`curl | bash` 不会误装。固定版本：`NEP_KERNEL_REF=<commit-sha>`。

## install.sh 一键安装 + Brutal 自动测速

```bash
sudo ./install.sh          # 菜单（终端里）；或 ./install.sh menu
# 1) 装内核（本地 deb / URL / GitHub Release 自动找；保留旧内核 grub 回滚）
sudo ./install.sh ./linux-image-*-nep2_*.deb
sudo reboot
# 2) 重启后自动测速并应用 Brutal 参数
sudo ./install.sh brutal
# 可选：直接写进 sing-box 配置（自动备份）
sudo ./install.sh brutal --apply-sing-box /etc/sing-box/config.json
./install.sh status
# 3) zram 压缩内存 swap（默认内存 50%、zstd，systemd 持久化）
sudo ./install.sh zram
sudo ./install.sh zram --size-percent 50 --algo zstd   # 可调
sudo ./install.sh zram --disable                       # 关闭并移除持久化
```

- 测速：Cloudflare 3 轮，每轮下行 1GB + 上行 1GB（共约 6GB 流量，流量紧的机器可用 `--size-mb N` 缩小）。CF 单请求有上限（实测 2026-12-13：`__down` ≥100MB 返回 403、`__up` 1GB 返回 413 且长单连接上传会被限速），所以 1GB 拆成顺序 50MB 分片、按总字节/总时间聚合，测的是持续速率而非短时峰值。下行取三轮最大值 × 0.9；上行 `up_mbps = min(tc 限速上限 cap, 上行实测最大值) × 0.95`（只贴 cap 会在 cap 高于真实上行时超发：狗云 cap 1052 vs 实测 ~688 曾生成 999；只用测速中位 × 0.9 又会压慢约 30%）；无 tc 上限时上行最大值 × 0.9。下行源不可用时用上行估算并警告，可 `--up-mbps/--down-mbps` 手动覆盖。
- Brutal 是 per-socket 参数，**不能设为系统默认拥塞**（无参数会限到 ~1Mbps）；脚本保持默认 bbr(v3)+fq，把测速结果写到 `/etc/nep-kernel/brutal.env` 和 `brutal-sing-box.json`（sing-box `multiplex.brutal`，per-connection，只适合 mux）。
- Ciallo 实测（2026-12-13）：50MB 测速下行 max 792 / 上行 max 310，应用 up=294 / down=712Mbps；改 1GB 分片测速后下行三轮 724/688/599、上行 244/245/250，应用 up=237 / down=651Mbps——持续速率比 50MB 峰值低约 1–2 成，参数更保守不超发。英国机 CstoneCloud（300M 口）50MB 为 266/266 → up/down=239；1GB 为下行 max 277 / 上行 max 214 → up=192 / down=249Mbps。同条件交替 Python 上传 30MB：brutal@342 为 282/273Mbps，BBRv3 为 239/243Mbps。

- 安装前根盘驱动检查：脚本识别根盘类型/驱动（virtio-blk `/dev/vd*`、virtio-scsi `/dev/sd*`、NVMe、Xen、MMC）和根文件系统，读 deb 内 `/boot/config-*` 核对对应驱动是否内建（`=y`），缺了直接拒绝安装（物理 ATA/SCSI、未知类型则警告确认）。狗云教训：只查“有 virtio 设备”拦不住 virtio-scsi 根盘 + 砍 SCSI 的内核。

- zram（小内存 VPS）：`install.sh zram` 默认开内存 50% 的 zstd 压缩 swap
  （`nep-zram.service` 开机按 MemTotal 重建，内存扩容自动跟随；优先级 100，
  已有磁盘 swap 保留不动、作低优先级兜底），并写 sysctl
  `vm.swappiness=100`、`vm.page-cluster=0`。不用时几乎不占内存，内存紧时
  冷页先压缩进 RAM 而不是挤掉 page cache 或落盘。重跑幂等；改大小/算法时
  若 zram 里有页在用会拒绝 swapoff（`FORCE=1` 强行）。实测 2026-12-13：
  Ciallo（1.9G）开 967.9M、狗云（3.9G）开 1.9G，均为 zstd，xray/meridian
  等服务不受影响，`systemctl restart nep-zram` 重建正常。
