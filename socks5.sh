#!/usr/bin/env bash
#
# AWS 双ENI 多IP SOCKS5 一键搭建 (gost v3) — Amazon Linux 2023
# 自动: IMDS枚举所有ENI私网IP → 每ENI建独立路由表+ip rule(策略路由) → 每IP一个SOCKS5出口
#
set -euo pipefail

#==================== 改这里 ====================
PROXY_USER="${PROXY_USER:-myuser}"
PROXY_PASS="${PROXY_PASS:-ChangeMe123}"
BASE_PORT="${BASE_PORT:-1080}"          # 1080起, 依次+1
GOST_VERSION="${GOST_VERSION:-3.2.6}"   # API取不到时的fallback
#===============================================

[ "$(id -u)" -eq 0 ] || { echo "请用 root 运行: sudo $0"; exit 1; }

case "$(uname -m)" in
  x86_64)  ARCH=amd64 ;;
  aarch64) ARCH=arm64 ;;
  *) echo "不支持的架构: $(uname -m)"; exit 1 ;;
esac

# ---------- IMDSv2 ----------
TOKEN=$(curl -s </dev/null -X PUT "http://169.254.169.254/latest/api/token" \
  -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
imds() { curl -s </dev/null -H "X-aws-ec2-metadata-token: $TOKEN" \
  "http://169.254.169.254/latest/meta-data/$1"; }

# ---------- mac → dev 映射 ----------
declare -A MAC2DEV
for p in /sys/class/net/*/address; do
  d=$(basename "$(dirname "$p")")
  [ "$d" = "lo" ] && continue
  MAC2DEV[$(cat "$p")]=$d
done

# ---------- 枚举 ENI + 私网IP ----------
ORDER=()                # 私网IP顺序(决定端口)
declare -A IP2DEV DEV2TABLE DEV2GW DEV2SUBNET
table=1000
echo "扫描 ENI ..."
for mac in $(imds "network/interfaces/macs/"); do
  mac=${mac%/}
  dev=${MAC2DEV[$mac]:-}
  [ -n "$dev" ] || { echo "  跳过未知 mac $mac"; continue; }
  ips=$(imds "network/interfaces/macs/$mac/local-ipv4s")
  subnet=$(imds "network/interfaces/macs/$mac/subnet-ipv4-cidr-block")
  gw=$(ip route show dev "$dev" 2>/dev/null | awk '/^default/{print $3; exit}')
  [ -n "$gw" ] || gw=$(echo "$subnet" | awk -F'[./]' '{print $1"."$2"."$3".1"}') # 兜底:.1
  DEV2TABLE[$dev]=$table; DEV2GW[$dev]=$gw; DEV2SUBNET[$dev]=$subnet
  echo "  $dev  table=$table  gw=$gw  subnet=$subnet  ips=[$(echo $ips|tr '\n' ' ')]"
  for ip in $ips; do ORDER+=("$ip"); IP2DEV[$ip]=$dev; done
  table=$((table+1))
done
[ "${#ORDER[@]}" -ge 1 ] || { echo "未发现私网IP"; exit 1; }
echo "共 ${#ORDER[@]} 个私网IP → ${#ORDER[@]} 个出口"

# ---------- 生成策略路由脚本 ----------
ROUTING=/usr/local/sbin/socks5-routing.sh
{
  echo '#!/usr/bin/env bash'
  echo 'set -e'
  echo 'sysctl -w net.ipv4.conf.all.rp_filter=2 >/dev/null'
  for dev in "${!DEV2TABLE[@]}"; do
    echo "sysctl -w net.ipv4.conf.${dev}.rp_filter=2 >/dev/null"
  done
  for dev in "${!DEV2TABLE[@]}"; do
    t=${DEV2TABLE[$dev]}; gw=${DEV2GW[$dev]}; sn=${DEV2SUBNET[$dev]}
    echo "ip route flush table $t 2>/dev/null || true"
    echo "ip route add $sn dev $dev scope link src \$(ip -4 -o addr show dev $dev scope global | grep -v secondary | awk '{print \$4}' | cut -d/ -f1 | head -1) table $t"
    echo "ip route add default via $gw dev $dev table $t"
  done
  for ip in "${ORDER[@]}"; do
    dev=${IP2DEV[$ip]}; t=${DEV2TABLE[$dev]}
    echo "ip rule del from $ip 2>/dev/null || true"
    echo "ip rule add from $ip table $t"
  done
} > "$ROUTING"
chmod +x "$ROUTING"

# ---------- 安装 gost ----------
if ! command -v gost >/dev/null 2>&1; then
  echo "下载 gost ($ARCH) ..."
  URL=$(curl -s </dev/null https://api.github.com/repos/go-gost/gost/releases/latest \
        | grep -oE "https://[^\"]+linux_${ARCH}\.tar\.gz" | head -1)
  URL="${URL:-https://github.com/go-gost/gost/releases/download/v${GOST_VERSION}/gost_${GOST_VERSION}_linux_${ARCH}.tar.gz}"
  tmp=$(mktemp -d)
  curl -fsSL </dev/null "$URL" -o "$tmp/g.tar.gz"
  tar xzf "$tmp/g.tar.gz" -C "$tmp"
  install -m 0755 "$tmp/gost" /usr/local/bin/gost
  rm -rf "$tmp"
fi
echo "gost: $(/usr/local/bin/gost -V 2>&1 | head -1)"

# ---------- 策略路由 systemd (oneshot) ----------
cat >/etc/systemd/system/socks5-routing.service <<EOF
[Unit]
Description=SOCKS5 policy routing (multi-ENI source based)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$ROUTING

[Install]
WantedBy=multi-user.target
EOF

# ---------- 清理旧 gost 服务 ----------
systemctl stop 'gost-socks5-*.service' 2>/dev/null || true
rm -f /etc/systemd/system/gost-socks5-*.service

# ---------- 每个私网IP一个 gost 服务 ----------
port=$BASE_PORT
for ip in "${ORDER[@]}"; do
  cat >/etc/systemd/system/gost-socks5-${port}.service <<EOF
[Unit]
Description=gost SOCKS5 (exit via $ip) port $port
After=socks5-routing.service network-online.target
Wants=network-online.target
Requires=socks5-routing.service

[Service]
ExecStart=/usr/local/bin/gost -L "socks5://${PROXY_USER}:${PROXY_PASS}@0.0.0.0:${port}?interface=${ip}"
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
  port=$((port+1))
done

# ---------- 启动 ----------
systemctl daemon-reload
systemctl enable --now socks5-routing.service >/dev/null 2>&1
for f in /etc/systemd/system/gost-socks5-*.service; do
  systemctl enable --now "$(basename "$f" .service)" >/dev/null 2>&1
done

# ---------- 实测出口 ----------
sleep 2
echo
echo "============ 端口 ↔ 出口公网 IP ============"
port=$BASE_PORT
for ip in "${ORDER[@]}"; do
  pub=$(curl -s </dev/null --interface "$ip" --max-time 8 https://checkip.amazonaws.com || echo "失败")
  printf "  端口 %-6s  私网 %-15s →  公网 %s\n" "$port" "$ip" "$pub"
  port=$((port+1))
done
echo "==========================================="
echo "认证: ${PROXY_USER} / ${PROXY_PASS}"
echo "测试: curl -x socks5h://${PROXY_USER}:${PROXY_PASS}@<服务器公网IP>:${BASE_PORT} https://checkip.amazonaws.com"
echo "⚠ AWS安全组放行 TCP ${BASE_PORT}-$((BASE_PORT+${#ORDER[@]}-1)), 来源限制为你的客户端IP!"
