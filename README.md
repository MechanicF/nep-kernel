# nep-kernel

1C1G 代理服务器特化内核，基于 Debian linux-source-6.12 (6.12.121) cloud config 精简。

用途：sing-box / mihomo / xray 代理机，virtio 云服务器。

## 特化项

- NR_CPUS 8192 -> 2，关 NUMA，HZ 250 -> 1000
- 关 DEBUG_INFO / FTRACE / KPROBES / PERF / 透明大页
- 砍 ATA/NVMe/USB/声卡/无线/蓝牙/物理网卡/显卡驱动/KVM host/异类协议和文件系统（SCSI 保留：virtio-scsi 根盘需要）
- TCP 拥塞只留 BBR/cubic/reno
- 内置 virtio-blk、virtio-scsi（`SCSI+BLK_DEV_SD+SCSI_VIRTIO=y`，狗云 `/dev/sda1` 实测需要，砍了重启找不到根盘）、virtio-net、ext4、BBR、fq、TUN、nftables/conntrack；WireGuard/zram/HTB 模块
- config: =y 1805 -> 1590，=m 1139 -> ~816

实测 (Ciallo 1C/1.9G)：启动 7.0s -> 5.2s，模块 74 -> 29，Slab 68M -> 42M，性能不掉。

注意：只适合 virtio 云服务器，物理机可能没网。安装保留旧内核回滚。

## 文件

- `config-nep1c` — 特化内核配置
- `trim.sh` — 从 Debian cloud config 精简的脚本（参考）
- `build.sh` — 本地/CI 编译脚本，打包 deb
- `.github/workflows/build.yml` — GitHub Actions 手动触发编译，产物 deb 上传 artifact

## 编译

GitHub Actions：Actions 页手动 Run workflow，完成后下载 artifact 里的 deb。

本地 (Debian 13)：

```bash
sudo apt install linux-source-6.12 build-essential bc bison flex libssl-dev libelf-dev dwarves rsync kmod cpio
./build.sh
```

## 安装

```bash
sudo dpkg -i linux-image-*-nep1c_*.deb
sudo update-grub
sudo reboot
```

回滚：grub 菜单选旧内核。

## v2 (config-nep2)

- BBRv3（XanMod 补丁）、TCP Brutal 内建（per-socket 启用）、UDP 优化、-O3 -mtune=znver3
- 实测启动 5.1s，下载 96-98 MB/s

## install.sh 一键安装 + Brutal 自动测速

```bash
# 1) 装内核（本地 deb / URL / GitHub Release 自动找；保留旧内核 grub 回滚）
sudo ./install.sh ./linux-image-*-nep2_*.deb
sudo reboot
# 2) 重启后自动测速并应用 Brutal 参数
sudo ./install.sh brutal
# 可选：直接写进 sing-box 配置（自动备份）
sudo ./install.sh brutal --apply-sing-box /etc/sing-box/config.json
./install.sh status
```

- 测速：Cloudflare 3 轮，下行 50MB 取最大值 × 0.9（100MB 会被 CF 严重低估，Ciallo 实测 59–134 vs 50MB 的 ~780Mbps）；上行取最大值，`up_mbps = min(tc 限速上限, 上行实测最大值) × 0.95`（只贴 cap 会在 cap 高于真实上行时超发：狗云 cap 1052 vs 实测 ~688 生成了 999；只用测速中位 × 0.9 又会压慢约 30%）；无 tc 上限时上行最大值 × 0.9。下行源不可用时用上行估算并警告，可 `--up-mbps/--down-mbps` 手动覆盖。
- Brutal 是 per-socket 参数，**不能设为系统默认拥塞**（无参数会限到 ~1Mbps）；脚本保持默认 bbr(v3)+fq，把测速结果写到 `/etc/nep-kernel/brutal.env` 和 `brutal-sing-box.json`（sing-box `multiplex.brutal`，per-connection，只适合 mux）。
- Ciallo 实测（2026-12-13 修复后）：下行三轮 614/779/715 取 max 779，上行中位 271，tc 上限 360，应用 up=342 / down=701Mbps；同条件交替 Python 上传 30MB：brutal@342 为 282/273Mbps，BBRv3 为 239/243Mbps。

- 安装前根盘驱动检查：脚本识别根盘类型/驱动（virtio-blk `/dev/vd*`、virtio-scsi `/dev/sd*`、NVMe、Xen、MMC）和根文件系统，读 deb 内 `/boot/config-*` 核对对应驱动是否内建（`=y`），缺了直接拒绝安装（物理 ATA/SCSI、未知类型则警告确认）。狗云教训：只查“有 virtio 设备”拦不住 virtio-scsi 根盘 + 砍 SCSI 的内核。
