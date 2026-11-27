#!/usr/bin/env bash
# =============================================================================
#  fix-hy2-ipv6.sh —— 专治：多 IPv6 地址下 Hysteria2 / TUIC 节点连不上（QUIC 握手超时）
#
#  症状: 同一台机器，TCP 类节点正常，只有 Hysteria2/TUIC（QUIC）节点用不了；
#        本机有多个 IPv6 地址（如 HE 隧道配了一堆地址）。
#  根因: sing-box 监听 <port>/udp 于 ::，回包时内核按路由挑了另一个 IPv6 当源地址，
#        QUIC 客户端发现“回包源地址 ≠ 连接目标地址”，直接丢包 → 握手超时。
#  修复: 把 IPv6 默认路由的源地址固定为“订阅/客户端文件里节点的那个 IPv6”。
#
#  ★ 节点地址全自动识别：脚本自己读取面板生成的客户端文件
#     (out/sb_share-*.txt、out/sb_client-*.json/.yaml、out/sb_links-all.txt)
#     按 HY2/TUIC 入站的 tag 匹配，不需要你手动找。
#
#  用法:
#    ./fix-hy2-ipv6.sh                交互式（自动识别地址，选持久化方式）
#    ./fix-hy2-ipv6.sh --dry-run      只看诊断和方案，不动系统
#    ./fix-hy2-ipv6.sh --addr <IPv6>  强制指定源地址（覆盖自动识别）
#    ./fix-hy2-ipv6.sh --yes          非交互（配合 --addr）
#    ./fix-hy2-ipv6.sh --undo         撤销本脚本做过的修改
#
#  安全: 只读 sing-box/客户端文件、只“新增”一条路由和持久化规则；不改任何节点配置；
#        修改前自动备份；可 --undo 撤销；重复执行幂等；地址不在本机则拒绝执行。
# =============================================================================
set -uo pipefail

DRY=0; YES=0; UNDO=0; ADDR_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --yes|-y)  YES=1 ;;
    --undo)    UNDO=1 ;;
    --addr)    shift; ADDR_ARG="${1:-}" ;;
    -h|--help) sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "未知参数: $1（-h 查看帮助）"; exit 1 ;;
  esac
  shift
done

R=$'\033[1;31m'; G=$'\033[1;32m'; Y=$'\033[1;33m'; C=$'\033[1;36m'; N=$'\033[0m'
ok()   { printf "%s✓ %s%s\n" "$G" "$*" "$N"; }
warn() { printf "%s! %s%s\n" "$Y" "$*" "$N"; }
bad()  { printf "%s✗ %s%s\n" "$R" "$*" "$N"; }
info() { printf "%s· %s%s\n" "$C" "$*" "$N"; }

[ "$(id -u)" -eq 0 ] || { bad "请用 root 运行: sudo bash $0"; exit 1; }
for c in ip ss python3; do command -v "$c" >/dev/null || { bad "缺少命令: $c"; exit 1; }; done

echo "=============================================="
echo " Hysteria2 / TUIC IPv6 源地址修复工具"
echo "=============================================="

# ---------------------------------------------------------------- 找 sing-box
SBPID=$(pgrep -o -x sing-box 2>/dev/null || true)
if [ -z "$SBPID" ]; then
  bad "没找到正在运行的 sing-box 进程（先启动 sing-box 再跑本脚本）"
  exit 1
fi
ARGS=$(tr '\0' ' ' < "/proc/$SBPID/cmdline")
CONF=""
if [[ "$ARGS" =~ -C[[:space:]]+([^[:space:]]+) ]]; then CONF="${BASH_REMATCH[1]}"
elif [[ "$ARGS" =~ -c[[:space:]]+([^[:space:]]+) ]]; then CONF="${BASH_REMATCH[1]}"
fi
info "sing-box PID=$SBPID 配置=${CONF:-未知}"

# ---------------------------------------------------------------- 解析 QUIC 入站
QUIC_INFO=""
if [ -n "$CONF" ] && { [ -d "$CONF" ] || [ -f "$CONF" ]; }; then
  QUIC_INFO=$(python3 - "$CONF" <<'PY'
import json,glob,os,sys
p=sys.argv[1]; docs=[]
if os.path.isdir(p):
    for f in sorted(glob.glob(os.path.join(p,'*.json'))):
        try: docs.append(json.load(open(f)))
        except Exception: pass
else:
    try: docs=[json.load(open(p))]
    except Exception: docs=[]
for d in docs:
    for ib in d.get('inbounds') or []:
        if ib.get('type') in ('hysteria2','tuic'):
            obfs=(ib.get('obfs') or {}).get('type','-')
            print('|'.join([ib.get('tag','?'), ib.get('type',''), str(ib.get('listen_port','')), str(ib.get('listen','')), obfs, f"{ib.get('up_mbps','-')}/{ib.get('down_mbps','-')}"]))
PY
)
fi

echo
echo "[1] QUIC 入站 (Hysteria2 / TUIC)"
if [ -z "$QUIC_INFO" ]; then
  warn "没解析到 hysteria2/tuic 入站（可能配置路径无法识别）。"
else
  while IFS='|' read -r tag type port listen obfs bw; do
    [ -z "$tag" ] && continue
    : "${listen:-}"
    if ss -H -lun 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$port$"; then
      ok "$tag  [$type]  $port/udp 监听中  obfs=$obfs  带宽=$bw"
    else
      bad "$tag  [$type]  $port/udp 没在监听（先解决这个，再看源地址）"
    fi
  done <<< "$QUIC_INFO"
fi

# ---------------------------------------------------------------- 网络事实
ROUTE=$(ip -6 route show default 2>/dev/null | head -1)
GW=$(awk '{for(i=1;i<=NF;i++) if($i=="via") print $(i+1)}' <<<"$ROUTE")
DEV=$(awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' <<<"$ROUTE")
SRC=$(awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' <<<"$ROUTE")
if [ -z "$DEV" ]; then
  bad "没有 IPv6 默认路由，说明 IPv6 隧道本身没起来，先检查隧道。"
  exit 1
fi
mapfile -t ADDRS < <(ip -6 addr show dev "$DEV" scope global 2>/dev/null | awk '/inet6/{print $2}' | cut -d/ -f1 | grep -v '^fe80' || true)
if [ "${#ADDRS[@]}" -eq 0 ]; then
  bad "设备 $DEV 上没有全局 IPv6 地址"; exit 1
fi

echo
echo "[2] 本机 IPv6 (设备 $DEV)"
i=1
for a in "${ADDRS[@]}"; do
  [ "$a" = "$SRC" ] && echo "   $i) $a   ← 当前默认路由源地址" || echo "   $i) $a"
  i=$((i+1))
done
[ -z "$SRC" ] && warn "默认路由当前【没有】固定源地址"
info "默认路由: $ROUTE"

# ---------------------------------------------------------------- 自动识别节点地址
RESOLVED=$(python3 - "$CONF" <<'PY'
import json,glob,os,re,sys
conf=sys.argv[1] if len(sys.argv)>1 else ''
outdirs=[]
if conf and os.path.isdir(conf):
    d=os.path.join(os.path.dirname(conf),'out')
    if os.path.isdir(d): outdirs.append(d)
for d in ('/etc/sing-box/out','/root/catmi/sing-box/out'):
    if os.path.isdir(d) and d not in outdirs: outdirs.append(d)

tags=[]
def add_tags(doc):
    for ib in doc.get('inbounds') or []:
        if ib.get('type') in ('hysteria2','tuic'):
            tags.append(ib.get('tag',''))
if conf and os.path.isdir(conf):
    for f in sorted(glob.glob(os.path.join(conf,'*.json'))):
        try: add_tags(json.load(open(f)))
        except Exception: pass
elif conf and os.path.isfile(conf):
    try: add_tags(json.load(open(conf)))
    except Exception: pass
tags=[t for t in dict.fromkeys(tags) if t]

def extract_host(raw):
    import ipaddress
    raw=raw.strip()
    if raw.startswith('['):
        return raw[1:raw.index(']')]
    if raw.count(':')==1:
        return raw.rsplit(':',1)[0]
    m=re.match(r'^(.*):(\d{1,5})$',raw)
    if m:
        cand=m.group(1)
        try:
            ipaddress.ip_address(cand); return cand
        except ValueError:
            pass
    try:
        ipaddress.ip_address(raw); return raw
    except ValueError:
        return raw

def host_from_share(text):
    m=re.search(r'(?:hysteria2|hy2|tuic)://[^@\s]*@([^\s?#/]+)', text)
    return extract_host(m.group(1)) if m else None

def find(tag):
    for d in outdirs:
        for f in sorted(glob.glob(os.path.join(d,'sb_share-'+tag+'.txt'))):
            h=host_from_share(open(f,errors='ignore').read())
            if h: return h,f
        for f in sorted(glob.glob(os.path.join(d,'sb_client-'+tag+'.json'))):
            try: doc=json.load(open(f))
            except Exception: continue
            for o in doc.get('outbounds') or []:
                if o.get('server'): return o['server'],f
        for f in sorted(glob.glob(os.path.join(d,'sb_client-'+tag+'.yaml'))):
            for line in open(f,errors='ignore'):
                m=re.match(r'\s*server:\s*(\S+)',line)
                if m: return m.group(1).strip('"\''),f
    for d in outdirs:
        for f in sorted(glob.glob(os.path.join(d,'sb_links-all.txt'))):
            for line in open(f,errors='ignore'):
                if tag and tag in line:
                    h=host_from_share(line)
                    if h: return h,f
        for f in sorted(glob.glob(os.path.join(d,'sb_client-all.json'))):
            try: doc=json.load(open(f))
            except Exception: continue
            for o in doc.get('outbounds') or []:
                if o.get('tag')==tag and o.get('server'): return o['server'],f
    return None,None

for t in tags:
    a,src=find(t)
    print('|'.join([t, a or '', src or '']))
PY
)

echo
echo "[3] 自动识别节点地址（读取面板生成的客户端文件）"
if [ -z "$RESOLVED" ]; then
  warn "没有找到可匹配的客户端文件"
else
  while IFS='|' read -r tag addr srcf; do
    [ -z "$tag" ] && continue
    if [ -n "$addr" ]; then
      ok "$tag → $addr"
      [ -n "$srcf" ] && info "   来源: $srcf"
    else
      warn "$tag → 未找到客户端文件"
    fi
  done <<< "$RESOLVED"
fi

# 候选 IPv6（去重），再过滤出本机真实地址
mapfile -t CANDIDATES < <(echo "$RESOLVED" | awk -F'|' '$2 ~ /:/ {print $2}' | sort -u)
mapfile -t LOCAL_CAND < <(printf '%s\n' "${CANDIDATES[@]}" | grep -Fxf <(printf '%s\n' "${ADDRS[@]}") | sort -u)

V4ONLY=""
if [ "${#CANDIDATES[@]}" -gt 0 ] && [ "${#LOCAL_CAND[@]}" -eq 0 ]; then
  V4ONLY=$(printf '%s\n' "${CANDIDATES[@]}" | grep -v ':' | head -1 || true)
fi

# ---------------------------------------------------------------- 决定地址
echo
echo "[4] 选择源地址"
if [ -n "$ADDR_ARG" ]; then
  ADDR="$ADDR_ARG"
  info "使用 --addr 指定: $ADDR"
elif [ "${#LOCAL_CAND[@]}" -eq 1 ]; then
  ADDR="${LOCAL_CAND[0]}"
  ok "自动确定: $ADDR（来自客户端文件，无需手动选择）"
elif [ "${#LOCAL_CAND[@]}" -gt 1 ]; then
  warn "客户端文件里出现多个本机 IPv6，请选择："
  i=1
  for a in "${LOCAL_CAND[@]}"; do echo "   $i) $a"; i=$((i+1)); done
  read -rp "    输入序号或直接粘贴 IPv6 [默认: ${LOCAL_CAND[0]}]: " CHOICE
  CHOICE="${CHOICE//[[:space:]]/}"
  if [ -z "$CHOICE" ]; then ADDR="${LOCAL_CAND[0]}"
  elif [[ "$CHOICE" =~ ^[0-9]+$ ]]; then
    if [ "$CHOICE" -ge 1 ] && [ "$CHOICE" -le "${#LOCAL_CAND[@]}" ]; then ADDR="${LOCAL_CAND[$((CHOICE-1))]}"
    else bad "序号超出范围"; exit 1; fi
  else ADDR="$CHOICE"; fi
elif [ -n "$V4ONLY" ]; then
  ok "节点地址是 IPv4（$V4ONLY），QUIC 走 IPv4 本来正常，不需要修源地址。"
  exit 0
else
  warn "没能自动识别节点地址，请手动选择本机 IPv6："
  i=1
  for a in "${ADDRS[@]}"; do echo "   $i) $a"; i=$((i+1)); done
  read -rp "    输入序号或直接粘贴 IPv6 [默认: ${ADDRS[0]}]: " CHOICE
  CHOICE="${CHOICE//[[:space:]]/}"
  if [ -z "$CHOICE" ]; then ADDR="${ADDRS[0]}"
  elif [[ "$CHOICE" =~ ^[0-9]+$ ]]; then
    if [ "$CHOICE" -ge 1 ] && [ "$CHOICE" -le "${#ADDRS[@]}" ]; then ADDR="${ADDRS[$((CHOICE-1))]}"
    else bad "序号超出范围"; exit 1; fi
  else ADDR="$CHOICE"; fi
fi

# 防呆：地址必须真的在本机
found=0
for a in "${ADDRS[@]}"; do [ "$a" = "$ADDR" ] && found=1; done
if [ "$found" = 0 ]; then
  bad "$ADDR 不在本机 $DEV 的地址列表里，拒绝执行（防止把机器搞断网）"
  exit 1
fi

# 已是目标状态？
if [ -n "$SRC" ] && [ "$SRC" = "$ADDR" ]; then
  echo
  ok "当前默认路由源地址已经是 $ADDR，与节点地址一致，无需修复。"
  info "如果客户端仍连不上，请看客户端是否有 IPv6、以及端口/防火墙。"
  exit 0
fi

# ---------------------------------------------------------------- 撤销
if [ "$UNDO" = 1 ]; then
  echo
  echo "[撤销] 移除本脚本的持久化规则"
  had=0
  if [ -f /etc/network/interfaces ] && grep -q 'hy2-src-fix' /etc/network/interfaces; then
    cp -a /etc/network/interfaces "/etc/network/interfaces.bak.$(date +%s)"
    sed -i '/hy2-src-fix/d' /etc/network/interfaces && { ok "已从 /etc/network/interfaces 移除"; had=1; }
  fi
  if [ -f /etc/systemd/system/hy2-src-fix.service ]; then
    systemctl disable --now hy2-src-fix.service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/hy2-src-fix.service
    systemctl daemon-reload
    ok "已移除 systemd 服务 hy2-src-fix.service"; had=1
  fi
  ip -6 route replace default via "$GW" dev "$DEV" 2>/dev/null && ok "已把默认路由恢复为不固定源地址"
  [ "$had" = 0 ] && warn "没发现本脚本添加过的持久化规则（可能本来就没加）"
  echo; ok "撤销完成"; exit 0
fi

# ---------------------------------------------------------------- 选择持久化方式
echo
echo "[5] 持久化方式"
P_MODE=""
if [ -f /etc/network/interfaces ] && grep -qE '^[[:space:]]*(auto|iface)[[:space:]]+he-ipv6' /etc/network/interfaces && command -v ifup >/dev/null 2>&1; then
  echo "    1) 写入 ifupdown /etc/network/interfaces 的 he-ipv6 段（推荐，已检测到）"
  echo "    2) systemd oneshot 服务（通用）"
  echo "    3) 只本次生效，重启失效"
  if [ "$YES" = 1 ]; then P_CHOICE=1; else read -rp "    选择 [默认 1]: " P_CHOICE; P_CHOICE="${P_CHOICE:-1}"; fi
  case "$P_CHOICE" in
    1) P_MODE=ifupdown ;;
    2) P_MODE=systemd ;;
    3) P_MODE=runtime ;;
    *) bad "无效选择"; exit 1 ;;
  esac
else
  echo "    1) systemd oneshot 服务（推荐，当前环境未检测到 ifupdown 隧道段）"
  echo "    2) 只本次生效，重启失效"
  if [ "$YES" = 1 ]; then P_CHOICE=1; else read -rp "    选择 [默认 1]: " P_CHOICE; P_CHOICE="${P_CHOICE:-1}"; fi
  case "$P_CHOICE" in
    1) P_MODE=systemd ;;
    2) P_MODE=runtime ;;
    *) bad "无效选择"; exit 1 ;;
  esac
fi

# ---------------------------------------------------------------- 确认
echo
echo "----------------------------------------------"
echo " 将执行:"
echo "   ip -6 route replace default via $GW dev $DEV src $ADDR"
case "$P_MODE" in
  ifupdown) echo "   持久化: 写入 /etc/network/interfaces 的 he-ipv6 段" ;;
  systemd)  echo "   持久化: /etc/systemd/system/hy2-src-fix.service（开机自动执行）" ;;
  runtime)  echo "   持久化: 无（重启失效）" ;;
esac
echo "----------------------------------------------"
if [ "$DRY" = 1 ]; then
  warn "--dry-run 模式：以上操作不会真的执行，退出。"
  exit 0
fi
if [ "$YES" = 0 ]; then
  read -rp "确认执行? (y/N): " C; [[ "$C" =~ ^[yY]$ ]] || { echo "已取消"; exit 0; }
fi

# ---------------------------------------------------------------- 执行
echo
echo "[6] 应用"
if ! ip -6 route replace default via "$GW" dev "$DEV" src "$ADDR"; then
  bad "路由修改失败，退出（未做持久化）"; exit 1
fi
ok "默认路由已固定 src=$ADDR"

case "$P_MODE" in
  ifupdown)
    cp -a /etc/network/interfaces "/etc/network/interfaces.bak.$(date +%s)"
    python3 - "$ADDR" "$GW" "$DEV" <<'PY'
import re,sys
addr,gw,dev=sys.argv[1],sys.argv[2],sys.argv[3]
path='/etc/network/interfaces'
lines=open(path).read().splitlines(True)
line=f"    up ip -6 route replace default via {gw} dev {dev} src {addr} # hy2-src-fix\n"
out=[];i=0;done=False
while i<len(lines):
    l=lines[i]
    if re.match(r'^\s*iface\s+he-ipv6\b',l):
        out.append(l);i+=1
        while i<len(lines) and (lines[i].strip()=='' or lines[i][0].isspace()):
            out.append(lines[i]);i+=1
        j=len(out)
        while j>0 and out[j-1].strip()=='': j-=1
        blanks=out[j:];del out[j:]
        out.append(line);out.extend(blanks)
        done=True;continue
    out.append(l);i+=1
if not done:
    out.append(line)
open(path,'w').write(''.join(out))
PY
    ok "已写入 /etc/network/interfaces（已备份）"
    ;;
  systemd)
    cat > /etc/systemd/system/hy2-src-fix.service <<EOF
[Unit]
Description=Pin IPv6 source address for QUIC (Hysteria2/TUIC) [hy2-src-fix]
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/sbin/ip -6 route replace default via $GW dev $DEV src $ADDR
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    if systemctl enable --now hy2-src-fix.service >/dev/null 2>&1; then
      ok "已安装并启动 systemd 服务 hy2-src-fix.service"
    else
      warn "systemd 服务安装失败（路由已临时生效）"
    fi
    ;;
  runtime) warn "仅本次生效，重启后失效（可重跑本脚本并选持久化）" ;;
esac

# ---------------------------------------------------------------- 验证
echo
echo "[7] 验证"
sleep 1
CUR=$(ip -6 route show default | head -1)
if echo "$CUR" | grep -q "src $ADDR"; then ok "默认路由: $CUR"
else bad "默认路由里没看到 src，请检查: $CUR"; fi
if ip -6 route get 2001:4860:4860::8888 2>/dev/null | grep -q "src $ADDR"; then
  ok "内核对 IPv6 出站选择的源地址 = $ADDR"
else
  warn "route get 结果未显示预期 src（IPv6 出站可能走别的路由）"
fi

echo
echo "=============================================="
ok "修复完成。"
info "现在在客户端断开重连这个 HY2/TUIC 节点即可。"
info "撤销/恢复: sudo bash $0 --undo"
info "如果还不行: 检查客户端是否启用 IPv6、端口/防火墙、以及节点地址是否真的指向本机。"
echo "=============================================="
