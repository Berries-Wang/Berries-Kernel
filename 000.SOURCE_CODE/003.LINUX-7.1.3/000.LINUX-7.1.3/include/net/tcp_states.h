/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * INET		An implementation of the TCP/IP protocol suite for the LINUX
 *		operating system.  INET is implemented using the  BSD Socket
 *		interface as the means of communication with the user level.
 *
 *		Definitions for the TCP protocol sk_state field.
 */
#ifndef _LINUX_TCP_STATES_H
#define _LINUX_TCP_STATES_H

/**
 * @brief TCP 连接状态枚举
 *
 * 定义 Linux 内核中 TCP 协议状态机的所有可能状态。
 * 数值从 1 开始，0 保留用于表示无效/未初始化状态。
 *
 * @param TCP_ESTABLISHED    连接已建立：双方可正常收发数据，最常见的稳定状态
 * @param TCP_SYN_SENT       已发送 SYN：主动连接方调用 connect() 后发出 SYN，等待对方 SYN-ACK
 * @param TCP_SYN_RECV       已收到 SYN：被动连接方收到 SYN 后回复 SYN-ACK，等待对方最终 ACK
 * @param TCP_FIN_WAIT1      等待对方 ACK 自己的 FIN：主动关闭方发出 FIN 后进入
 * @param TCP_FIN_WAIT2      等待对方的 FIN：收到对方对自己 FIN 的 ACK 后进入，等待对方也关闭
 * @param TCP_TIME_WAIT      等待 2MSL 后彻底关闭：主动关闭方收到对方 FIN 并回 ACK 后进入，用于确保迟到的报文不会干扰新连接
 * @param TCP_CLOSE          连接关闭：初始状态或连接已彻底终止
 * @param TCP_CLOSE_WAIT     等待本地应用关闭：被动关闭方收到对方 FIN 并回 ACK 后进入，等待本地应用调用 close()
 * @param TCP_LAST_ACK       等待对方对最后 FIN 的 ACK：被动关闭方发出自己的 FIN 后进入
 * @param TCP_LISTEN         监听状态：服务器调用 listen() 后进入，等待客户端连接请求
 * @param TCP_CLOSING        双方同时关闭：双方几乎同时发送 FIN 时的特殊状态， 等待对方对 FIN 的 ACK。现为有效状态
 * @param TCP_NEW_SYN_RECV   新收到 SYN（半连接）：Linux 内核特有优化状态，用于 SYN 队列中尚未完成三次握手的连接
 *                           [待debug]-> 「连接方」向「被连接方」发起TCP连接,「被连接方」收到客户端SYN后,新创建的请求套接字（request_sock）其内部状态被设置为 TCP_NEW_SYN_RECV，而非 TCP_SYN_RECV
 * @param TCP_BOUND_INACTIVE 已绑定但未激活（伪状态）：非真正的 TCP 协议状态， 仅为 inet_diag 诊断工具显示使用
 * @param TCP_MAX_STATES     状态总数：哨兵值，必须放在最后
 */
enum {
	TCP_ESTABLISHED = 1,
	TCP_SYN_SENT,
	TCP_SYN_RECV,
	TCP_FIN_WAIT1,
	TCP_FIN_WAIT2,
	TCP_TIME_WAIT,
	TCP_CLOSE,
	TCP_CLOSE_WAIT,
	TCP_LAST_ACK,
	TCP_LISTEN,
	TCP_CLOSING,	/* Now a valid state */
	TCP_NEW_SYN_RECV,
	TCP_BOUND_INACTIVE, /* Pseudo-state for inet_diag */

	TCP_MAX_STATES	/* Leave at the end! */
};

#define TCP_STATE_MASK	0xF

#define TCP_ACTION_FIN	(1 << TCP_CLOSE)

enum {
	TCPF_ESTABLISHED = (1 << TCP_ESTABLISHED),
	TCPF_SYN_SENT	 = (1 << TCP_SYN_SENT),
	TCPF_SYN_RECV	 = (1 << TCP_SYN_RECV),
	TCPF_FIN_WAIT1	 = (1 << TCP_FIN_WAIT1),
	TCPF_FIN_WAIT2	 = (1 << TCP_FIN_WAIT2),
	TCPF_TIME_WAIT	 = (1 << TCP_TIME_WAIT),
	TCPF_CLOSE	 = (1 << TCP_CLOSE),
	TCPF_CLOSE_WAIT	 = (1 << TCP_CLOSE_WAIT),
	TCPF_LAST_ACK	 = (1 << TCP_LAST_ACK),
	TCPF_LISTEN	 = (1 << TCP_LISTEN),
	TCPF_CLOSING	 = (1 << TCP_CLOSING),
	TCPF_NEW_SYN_RECV = (1 << TCP_NEW_SYN_RECV),
	TCPF_BOUND_INACTIVE = (1 << TCP_BOUND_INACTIVE),
};

#endif	/* _LINUX_TCP_STATES_H */
