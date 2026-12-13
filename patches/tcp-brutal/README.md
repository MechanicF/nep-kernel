# TCP Brutal 内建集成（apernet/tcp-brutal v2.0.2）

上游 https://github.com/apernet/tcp-brutal 是 DKMS 外置模块，无现成 in-tree
kernel patch。本目录放 v2.0.2 源码文件，`build.sh` 调用 `integrate.sh`
把它们内建进内核（NetCup 2026-12-13 实测方式，见 result-v2）。

## 本目录应包含（v2.0.2 tag 原样文件）

- `brutal_cc.c` — 拥塞控制算法主体
- `brutal_sockopt.c` — TCP_BRUTAL_PARAMS 等 sockopt
- `brutal_rules.c` — 规则/限速逻辑
- `brutal.h` — 公共头文件
- `LICENSE` — 上游许可（随源码一并保留）

## integrate.sh 做什么（幂等，可重复跑）

用法：`integrate.sh <kernel-source-dir>`（build.sh 自动调用）

1. 校验上面 4 个源码文件都在，缺了直接报错退出并列出缺失文件。
2. 拷入 `<src>/net/ipv4/`。
3. 在 `net/ipv4/Kconfig` 末尾追加 `config TCP_CONG_BRUTAL`（bool，
   `depends on TCP_CONG_ADVANCED`）。用 bool 而非 tristate：Brutal 必须
   内建（=y），config-nep2 也是 =y，避免编成模块时多文件 module_init 冲突。
4. 在 `net/ipv4/Makefile` 末尾追加复合目标：
   `obj-$(CONFIG_TCP_CONG_BRUTAL) += tcp_brutal.o`，
   `tcp_brutal-y := brutal_cc.o brutal_sockopt.o brutal_rules.o`，
   并给三个 .o 加 `CFLAGS_*.o += -DBRUTAL_HAVE_TSO_SEGS`
   （BBRv3 补丁 0010 引入的 tso_segs API；不加则 Brutal 走旧路径/编不过）。

前置条件：BBRv3 补丁（`../bbr3/`）必须先打，build.sh 已保证顺序。

## 验证（装机后）

```bash
sysctl net.ipv4.tcp_available_congestion_control   # 应含 brutal
# Python socket 设 TCP_CONGESTION=brutal，连接后设 TCP_BRUTAL_PARAMS，
# TCP_BRUTAL_VERSION 应返回 2.0.2（未连接 socket 设 params 返回
# ENOPROTOOPT 属上游预期行为）
```

注意：Brutal 是 per-socket 参数，不能设为系统默认拥塞（无参数会限到
~1Mbps）；默认保持 bbr(v3)+fq，应用层（sing-box multiplex.brutal 等）启用。
