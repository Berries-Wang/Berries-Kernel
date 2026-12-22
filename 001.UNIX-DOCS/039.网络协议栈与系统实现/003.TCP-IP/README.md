# TCP-IP

> 源码树:[000.LINUX-7.1.3](../../../000.SOURCE_CODE/003.LINUX-7.1.3/000.LINUX-7.1.3)(本文档系列行号均指此树)

## 目录

| 文档 | 主题 | 关键源文件 |
|-|-|-|
| [000.TCP三次握手与四次挥手-内核代码交互.md](./000.TCP三次握手与四次挥手-内核代码交互.md) | 连接建立/关闭全链路:三种套接字形态、半连接/全连接队列、SYN cookie、TIME_WAIT、状态机 | tcp_input.c, tcp_output.c, tcp_minisocks.c |
| [001.TCP保活机制-Keep-Alive抓包分析与内核实现.md](./001.TCP保活机制-Keep-Alive抓包分析与内核实现.md) | 以一次真实抓包(探测包 + 应答 ACK)串起 keep-alive:先回答为什么需要、内核对哪些连接/在什么情况下发、每 socket 定时器 + 定时器轮的"选中"机制(§2),再拆四个实现面:配置(SO_KEEPALIVE/TCP_KEEPIDLE 等)、`tcp_keepalive_timer`、`tcp_xmit_probe_skb` 构造、对端 `tcp_send_dupack` 兜底;含稳态周期、定时器轮精度、探测失败路径与回环复现实验 | tcp_timer.c, tcp_output.c, tcp_input.c, tcp.h, timer.c |

## 规划中的后续

- 数据传输:`tcp_rcv_established` 快/慢路径、SACK、乱序重排
- 拥塞控制:`tcp_cong.c` + BBR/CUBIC
- 定时器家族:`tcp_timer.c`(RTO/持久/DELAYED ACK;保活定时器已见 001)
