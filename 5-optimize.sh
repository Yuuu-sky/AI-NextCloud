#!/bin/bash
#
require_filled() {
  local name=$1 val=$2
  if [[ -z $val || $val == *'<FILL IN'* ]]; then
    echo "[ERROR] ${name} is not filled in, script exited." >&2
    exit 1
  fi
}
NC_AI_WORKER_SH="/usr/local/sbin/nc-ai-worker.sh"  # Persistent worker script (fixed)

if [[ $UID -ne 0 ]]; then
  echo "[ERROR] Must be root."
  exit 1
fi

#优化软件安装源
#docker exec --user root nextcloud_app sed -i 's/deb.debian.org/mirrors.tuna.tsinghua.edu.cn/g' /etc/apt/sources.list.d/debian.sources
#docker exec --user root nextcloud_app sed -i 's/security.debian.org/mirrors.tuna.tsinghua.edu.cn/g' /etc/apt/sources.list.d/debian.sources
#docker exec --user root nextcloud_app apt update


NC_CT=${NC_CT:-nextcloud_app}
NC_TP_WORKERS=${NC_TP_WORKERS:-${NC_WORKERS:-4}}   
NC_BG_WORKERS=${NC_BG_WORKERS:-2}                  
NC_WORKER_TIMEOUT=${NC_WORKER_TIMEOUT:-60}         

mkdir -p /usr/local/sbin /etc/default
cat > /etc/default/nc-ai-worker <<EOF
NC_CT=$NC_CT
NC_TP_WORKERS=$NC_TP_WORKERS
NC_BG_WORKERS=$NC_BG_WORKERS
NC_WORKER_TIMEOUT=$NC_WORKER_TIMEOUT
EOF


cat > "$NC_AI_WORKER_SH" <<'EOS'
#!/bin/bash
# 参数：tp1..tpN（taskprocessing:worker）/ bg1..bgN（background-job:worker）
. /etc/default/nc-ai-worker 2>/dev/null
spec=${1:-tp1}
kind=${spec:0:2}
CT=${NC_CT:-nextcloud_app}
TMO=${NC_WORKER_TIMEOUT:-60}
LOG=/var/log/nc-ai-worker.log
case "$kind" in
  tp) occargs="taskprocessing:worker -t $TMO -i 1" ;;
  bg) occargs="background-job:worker -t $TMO -i 1" ;;
  *) printf '%s unknown worker kind: %s\n' "$(date '+%F %T')" "$spec" >> "$LOG"; exit 1 ;;
esac
child=""
stop() { [[ -n $child ]] && kill "$child" 2>/dev/null; exit 0; }
trap stop TERM INT
while true; do
  # 容器重启 / 未启动时 docker exec 立即失败，1 秒后重试，无需人工干预
  docker exec -u 33 "$CT" php occ $occargs >> "$LOG" 2>&1 &
  child=$!
  wait "$child"
  child=""
  sleep 1
done
EOS
chmod a+x "$NC_AI_WORKER_SH"

# 清掉旧脚本残留的无效 worker（宿主机侧 + 容器内）
pkill -f "background:queue:worker" 2>/dev/null
docker exec -u root "$NC_CT" sh -c 'pkill -f "php occ [b]ackground:queue:worker"; pkill -f "php occ [t]askprocessing:worker"; pkill -f "php occ [b]ackground-job:worker"' >/dev/null 2>&1 || true

# cron：只保留兜底 + 每日预览生成；systemd 环境下 worker 由 Restart=always 守护
cat > /var/spool/cron/root <<EOF
* * * * * docker exec --user www-data $NC_CT php cron.php >/dev/null 2>&1
01 04 * * * docker exec --user www-data $NC_CT php occ preview:generate-all -vvv >/dev/null 2>&1
EOF
chmod 600 /var/spool/cron/root
# 明确切到系统 cron 模式，避免网页端提示「后台任务未使用 cron」
docker exec -u 33 "$NC_CT" php occ background:cron >/dev/null 2>&1 || true
systemctl enable --now crond >/dev/null 2>&1 || service crond start >/dev/null 2>&1 || true

SPECS=()
for i in $(seq 1 "$NC_TP_WORKERS"); do SPECS+=("tp$i"); done
for i in $(seq 1 "$NC_BG_WORKERS"); do SPECS+=("bg$i"); done

if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
  cat > /etc/systemd/system/nc-ai-worker@.service <<EOS
[Unit]
Description=Nextcloud realtime AI worker %i
After=docker.service
Wants=docker.service
StartLimitIntervalSec=0

[Service]
Type=simple
EnvironmentFile=/etc/default/nc-ai-worker
ExecStart=$NC_AI_WORKER_SH %i
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOS
  systemctl daemon-reload
  # 先停掉全部模板实例，再按当前数量启用；调大/调小 worker 数都不会残留旧进程
  for u in $(systemctl list-units --all --no-legend 'nc-ai-worker@*.service' 2>/dev/null | awk '{print $1}'); do
    systemctl disable --now "$u" >/dev/null 2>&1
  done
  UNITS=()
  for s in "${SPECS[@]}"; do UNITS+=("nc-ai-worker@$s.service"); done
  # 一次调用让 systemd 并行拉起全部实例，比逐个 restart 快
  systemctl enable "${UNITS[@]}" >/dev/null 2>&1
  systemctl restart "${UNITS[@]}" >/dev/null 2>&1
  WORKER_GUARD=systemd
else
  # 无 systemd 时：PID 文件 + 看门狗（rc.local 开机自启，cron 每分钟兜底）
  cat > /usr/local/sbin/nc-ai-worker-ctl.sh <<'EOS'
#!/bin/bash
. /etc/default/nc-ai-worker 2>/dev/null
exec 9>/run/nc-ai-worker.lock 2>/dev/null || exec 9>/tmp/nc-ai-worker.lock
flock -n 9 || exit 0
TP=${NC_TP_WORKERS:-4}
BG=${NC_BG_WORKERS:-2}
S=/usr/local/sbin/nc-ai-worker.sh
for kind in tp bg; do
  want=$TP; [[ $kind == bg ]] && want=$BG
  for i in $(seq 1 "$want"); do
    spec="$kind$i"
    pidf="/run/nc-ai-worker-$spec.pid"
    pid=$(cat "$pidf" 2>/dev/null)
    [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null && continue
    nohup "$S" "$spec" >>/var/log/nc-ai-worker.log 2>&1 &
    echo $! > "$pidf"
  done
done
EOS
  chmod a+x /usr/local/sbin/nc-ai-worker-ctl.sh
  sed -i "s|^S=/usr/local/sbin/nc-ai-worker.sh$|S=$NC_AI_WORKER_SH|" /usr/local/sbin/nc-ai-worker-ctl.sh
  pkill -f "$NC_AI_WORKER_SH " 2>/dev/null
  rm -f /run/nc-ai-worker-*.pid
  /usr/local/sbin/nc-ai-worker-ctl.sh
  echo '* * * * * /usr/local/sbin/nc-ai-worker-ctl.sh >/dev/null 2>&1' >> /var/spool/cron/root
  sed -i "/nc-ai-worker-ctl/d" /etc/rc.d/rc.local 2>/dev/null
  echo '/usr/local/sbin/nc-ai-worker-ctl.sh  # nc-ai-worker-ctl' >> /etc/rc.d/rc.local
  chmod +x /etc/rc.d/rc.local 2>/dev/null
  WORKER_GUARD=watchdog
fi

# 固定 sleep 3 改成 0.5s 短轮询：worker 心跳一写入就继续（通常 1-2 秒）
LAST=''
for wi in $(seq 1 10); do
  LAST=$(docker exec -u 33 "$NC_CT" php occ config:app:get core ai.taskprocessing_worker_last_iteration 2>/dev/null | tr -d '\r' | tail -1)
  [[ $LAST =~ ^[0-9]+$ ]] && (( LAST > 0 )) && break
  sleep 0.5
done
if [[ $WORKER_GUARD == systemd ]]; then
  ACTIVE=$(systemctl list-units --no-legend --state=active 'nc-ai-worker@*.service' 2>/dev/null | wc -l)
else
  ACTIVE=$(ls /run/nc-ai-worker-*.pid 2>/dev/null | wc -l)
fi
if [[ $LAST =~ ^[0-9]+$ ]] && (( LAST > 0 )); then
  echo "[INFO] 实时 worker 已运行（$ACTIVE/${#SPECS[@]} 个实例），AI 任务轮询周期 1 秒。"
else
  echo "[WARN] 未读到 worker 心跳，请检查 tail -f /var/log/nc-ai-worker.log"
fi
echo "[INFO] 查状态：systemctl status nc-ai-worker@tp1 ；日志：/var/log/nc-ai-worker.log"

# 一次性批量写入系统配置（NC 35 官方 occ config:import）。
# core/Command/Config/Import.php 实测：{"system":{...}} 走 IConfig::setSystemValues()
# 合并写入，只覆盖列出的键，其余配置保留；原来 30+ 次 docker exec + PHP 启动
# 压缩成 1 次，是本套脚本里最大的一块可省时间。
# 注意：config:import 与 config:system:set 一样，都在 NC 完成网页端初始化后才注册，
# 未初始化时跳过即可（原脚本此时也是静默失败，行为等价）。
NC_CFG_FILE=/nextcloud/nextcloud_app/config/nc-bulk.json
mkdir -p "$(dirname "$NC_CFG_FILE")"
cat > "$NC_CFG_FILE" <<'NCJSON'
{
  "system": {
    "default_phone_region": "CN",
    "default_language": "zh_CN",
    "force_language": "zh_CN",
    "default_locale": "zh",
    "logtimezone": "Asia/Shanghai",
    "defaultapp": "files",
    "knowledgebaseenabled": "false",
    "loglevel": "2",
    "filesystem_check_changes": "true",
    "enable_previews": "true",
    "preview_concurrency_all": "128",
    "preview_concurrency_new": "64",
    "preview_max_x": "4096",
    "preview_max_y": "4096",
    "preview_max_filesize_image": "100",
    "preview_max_memory": "1024",
    "session_keepalive": "false",
    "enabledPreviewProviders": [
      "OC\\Preview\\BMP", "OC\\Preview\\GIF", "OC\\Preview\\JPEG",
      "OC\\Preview\\MarkDown", "OC\\Preview\\MP3", "OC\\Preview\\OpenDocument",
      "OC\\Preview\\PNG", "OC\\Preview\\TXT", "OC\\Preview\\XBitmap",
      "OC\\Preview\\HEIC", "OC\\Preview\\Movie", "OC\\Preview\\MSOffice2003",
      "OC\\Preview\\MSOffice2007", "OC\\Preview\\MSOfficeDoc", "OC\\Preview\\PDF",
      "OC\\Preview\\Photoshop", "OC\\Preview\\Postscript", "OC\\Preview\\StarOffice",
      "OC\\Preview\\SVG", "OC\\Preview\\TIFF", "OC\\Preview\\Krita"
    ],
    "auth.bruteforce.protection.enabled": "true",
    "skeletondirectory": "false",
    "updatechecker": "false"
  }
}
NCJSON
chown 33:33 "$NC_CFG_FILE" 2>/dev/null || true
if docker exec -u 33 "$NC_CT" php occ config:import /var/www/html/config/nc-bulk.json >/dev/null 2>&1; then
  echo "[INFO] 系统配置已批量写入（1 次 occ 调用，替代原来的 30+ 次）"
else
  echo "[WARN] 批量写入失败：确认 Nextcloud 已完成网页端初始化后重跑 5-optimize.sh"
fi
docker exec -u 33 "$NC_CT" rm -f /var/www/html/config/nc-bulk.json >/dev/null 2>&1 || true
rm -f "$NC_CFG_FILE"

echo "[SUCCESS] Platform optimization completed."
echo "[INFO] AI 请求由常驻 worker 1 秒轮询实时处理，cron.php 仅作兜底；网页端改地址/模型后 60 秒内生效。"
