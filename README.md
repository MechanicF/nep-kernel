# nep-kernel

**为跨境落地机定制的 Debian 内核：BBRv3 + TCP Brutal，一键菜单安装。**

基于 Debian 官方 6.12 内核，集成 BBRv3 补丁集与 TCP Brutal 拥塞控制，
专为 sing-box / mihomo / xray 落地场景调校。精简配置，内核包约 21MB，
Debian 安全更新后由维护者重编发布（不定期），不依赖任何第三方源。

## 为什么用它

- **BBRv3**：Debian 官方只有 BBRv1。v3 在高丢包、浅缓冲的跨境链路上
  带宽估计更准、pacing 更稳，晚高峰不轻易被误判降速。默认启用。
- **TCP Brutal**：定速发送拥塞控制，配合 sing-box multiplex 使用，
  跨境高丢包链路也能把带宽吃满。默认不启用、绝不设为系统默认，
  只有显式配置的连接才走 Brutal，普通流量不受影响。
- **精简但不阉割**：裁掉用不上的驱动与调试功能，同时保留 UEFI/vfat、
  常见网卡（virtio / e1000 / 8139）、磁盘（virtio / SATA / NVMe）、
  文件系统（ext4 / xfs / btrfs）、MD/DM、键盘等保险模块，
  换商家、进 VNC 应急都不抓瞎。
- **装坏可回滚**：试启动机制，panic 类失败自动退回旧内核；
  卡死（emergency mode 等）用面板硬重启，试启动项一次性、
  旧内核锚定为默认，不会死循环。旧内核始终保留在 GRUB 菜单里。
- **自动测速配 Brutal**：菜单内置测速，按实测带宽 × 0.9~0.95
  生成 sing-box 配置片段，不用手算参数。

## 一键安装

```bash
curl -q -fsSL "https://raw.githubusercontent.com/MechanicF/nep-kernel/main/get.sh" | sudo bash
sudo nep-kernel
```

菜单式操作：状态查看、安装/更新内核、Brutal 测速应用、zram 等。
安装时从 GitHub Releases 下载内核 deb 并自动校验 sha256。

没装 curl 的新机器先跑：`apt update -y && apt install curl -y`

国内下载慢/失败时走离线路径：本机浏览器从
[Releases](https://github.com/MechanicF/nep-kernel/releases/latest)
下载 `.deb` 和 `.deb.sha256`，scp 到服务器后
`sudo nep-kernel install ./linux-image-*-nep3_*_amd64.deb`（同名 sha256 自动校验）。

## 适用范围

- Debian 13 (trixie) / amd64
- KVM 虚拟机（virtio 网卡/磁盘最佳，SATA/NVMe/e1000 亦可）
- 1–8 核小内存云服务器
- BIOS 与 UEFI 启动均可

**不要装**：物理机、LXC/OpenVZ 容器（容器换不了内核）、
非 Debian 13 系统。安装脚本会做环境预检，不符合条件会拒绝并说明原因。

## Brutal 说明

Brutal 是定速发送：按配置的速率发包、无视丢包退避，
只适合 sing-box 等支持 multiplex + Brutal 的程序在跨境链路上使用。
速率配太高会打爆链路，配太低浪费带宽——用菜单里的自动测速生成参数，
不要拍脑袋填。普通 TCP 连接不要走 Brutal。

## 自己编译

```bash
git clone https://github.com/MechanicF/nep-kernel.git
cd nep-kernel
./build.sh
```

需要 Debian linux-source-6.12 源码包；`build.sh` 会打补丁、套用
`config-nep2`、做关键配置断言（BBR/Brutal/VFAT 等缺一即拒编），
产物在 `build-work/`。GitHub Actions 亦可自动构建并发 Release。

## 更新与回滚

- 更新：`sudo nep-kernel` 菜单选更新，或等新 Release 后重跑安装
- 回滚：GRUB 菜单选旧内核启动即可；试启动失败会自动回滚
- 卸载：装回官方内核并设为默认，`dpkg --purge linux-image-<nep版本>`，
  再还原 grub 配置（备份在 `/etc/nep-kernel/grub.bak.*`）后 `update-grub`

## 免责声明

自用内核，开源分享。装之前确认机器有控制台/VNC 可用、
重要数据有备份。因使用本内核造成的失联或数据损失，作者不负责。
