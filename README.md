# nep-kernel

1C1G 代理服务器特化内核，基于 Debian linux-source-6.12 (6.12.121) cloud config 精简。

用途：sing-box / mihomo / xray 代理机，virtio 云服务器。

## 特化项

- NR_CPUS 8192 -> 2，关 NUMA，HZ 250 -> 1000
- 关 DEBUG_INFO / FTRACE / KPROBES / PERF / 透明大页
- 砍 ATA/SCSI/NVMe/USB/声卡/无线/蓝牙/物理网卡/显卡驱动/KVM host/异类协议和文件系统
- TCP 拥塞只留 BBR/cubic/reno
- 内置 virtio-blk/net、ext4、BBR、fq、TUN、nftables/conntrack；WireGuard/zram/HTB 模块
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
