# patches — 来源与版本

v2 内核 = Debian linux-source-6.12 + 本目录补丁。`build.sh` 自动按顺序应用，缺任何一步都会在 olddefconfig 后的断言处报错退出（不会静默编出 v1）。

## bbr3/ — BBRv3（19 个补丁）

- 来源：XanMod linux-patches 仓库 `linux-6.11.y-xanmod/net/tcp/bbr3/`
  https://github.com/xanmod/linux-patches
- 取自 commit `d7d2584298c39e354f5421e84d8aaf4471123246`（2026-12-13 clone）
- 0001–0019 按文件名顺序 `patch -p1` 应用。实测（NetCup，2026-12-13）应用到
  Debian 6.12.121 全部干净，仅 offset/fuzz，无 .rej。
- 效果：`tcp_bbr` 即 BBRv3（0016 为主补丁），并引入 `tso_segs` /
  `skb_marked_lost` 等 CC API（0010/0006），TCP Brutal 依赖 `tso_segs`。
- 许可：各补丁头内原作者许可（GPL-2.0 为主）。

## tcp-brutal/ — TCP Brutal v2.0.2

- 来源：apernet/tcp-brutal tag `v2.0.2`
  https://github.com/apernet/tcp-brutal/releases/tag/v2.0.2
- 上游是 DKMS 外置模块，没有现成的 in-tree kernel patch，故采用源码内建方式：
  `brutal_cc.c` / `brutal_sockopt.c` / `brutal_rules.c` / `brutal.h` 拷入
  `net/ipv4/`，由 `tcp-brutal/integrate.sh` 接入 Kconfig/Makefile，
  编译加 `-DBRUTAL_HAVE_TSO_SEGS`（适配 BBRv3 的 tso_segs API）。
  细节见 `tcp-brutal/README.md`。
- 效果：`CONFIG_TCP_CONG_BRUTAL=y` 内建，per-socket 启用
  （`TCP_CONGESTION=brutal` + `TCP_BRUTAL_PARAMS`），不能设为系统默认。
