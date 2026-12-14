# ip4 <__be32 表达式>: 把网络序 IPv4 地址打印成 a.b.c.d
define ip4
  set $a = (unsigned int)$arg0
  printf "%u.%u.%u.%u", $a & 0xff, ($a >> 8) & 0xff, ($a >> 16) & 0xff, ($a >> 24) & 0xff
end
# port <__be16 表达式>: 把网络序端口打印成主机序
define port
  set $p = (unsigned int)$arg0
  printf "%u", (($p & 0xff) << 8) | ($p >> 8)
end
# sk4: 打印当前帧里 sk 的 "状态  源地址:源端口 -> 目的地址:目的端口"
define sk4
  set $c = &sk->__sk_common
  printf "sk=%p state=%d ", sk, $c->skc_state
  ip4 $c->skc_rcv_saddr
  printf ":%u -> ", (unsigned int)$c->skc_num
  ip4 $c->skc_daddr
  printf ":"
  port $c->skc_dport
  printf "\n"
end