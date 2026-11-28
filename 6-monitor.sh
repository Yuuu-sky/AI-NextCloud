#!/bin/bash
# ===== MANUAL FILL AREA (start) =====
require_filled() {
  local name=$1 val=$2
  if [[ -z $val || $val == *'<FILL IN'* ]]; then
    echo "[ERROR] ${name} is not filled in, script exited." >&2
    exit 1
  fi
}
hostIP=""  # IP 
require_filled hostIP "$hostIP" "Server public IP"
# ===== MANUAL FILL AREA (end) =====
#
# 6-monitor.sh -- background monitor / self-healing (manual-fill edition)
# Manual-fill edition: hostIP must match hostIP in 2-install.sh and hostIP1 in 3-trustdomain.sh.

if [[ $UID -ne 0 ]]; then
  echo "[ERROR] Must be root."
  exit 1
fi

cat > /nextcloud/monitor.sh <<EOF
#!/bin/bash
dockerNetowrkName=nextcloud-net
docker network ls | grep \$dockerNetowrkName &> /dev/null
if [[ \$? -ne 0 ]]; then
  ip addr show | egrep '10.0.110(\.[0-9]{1,3}){1}/[0-9]{1,2}' &> /dev/null
  if [[ \$? -eq 0 ]]; then
    dockerNetowrkSub=10.0.100.0/24
    dockerNetowrkGW=10.0.100.1
  fi

  ip addr show | egrep '192.168.110(\.[0-9]{1,3}){1}/[0-9]{1,2}' &> /dev/null
  if [[ \$? -eq 0 ]]; then
  dockerNetowrkSub=192.168.100.0/24
  dockerNetowrkGW=192.168.100.1
  fi

  docker network create \
  --driver=bridge \
  --subnet=\$dockerNetowrkSub \
  --gateway=\$dockerNetowrkGW \
  \$dockerNetowrkName &> /dev/null
fi

while true; do
  curl -s -I --max-time 3 http://$hostIP/login | grep HTTP/1.1 | grep 200 &> /dev/null
  if [[ \$? -ne 0 ]]; then
    # up -d 幂等：只补拉缺失容器，不再 down 掉整栈（否则 Docs 又要冷启动 2-3 分钟）
    docker compose -f /nextcloud/docker-compose.yml up -d &> /dev/null
  fi

  # cadvisor 是 2018 年镜像，Docker 29 + cgroup v2 下可能无法启动；
  # 允许它单独异常，避免拖着整个平台反复 down/up
  psNum=\$(docker compose -f /nextcloud/docker-compose.yml ps | grep Up | wc -l)
  if [[ \$psNum -lt 4 ]]; then
    # up -d 幂等：只补拉缺失容器，不再 down 掉整栈（否则 Docs 又要冷启动 2-3 分钟）
    docker compose -f /nextcloud/docker-compose.yml up -d &> /dev/null
  fi

  # 只在容器明确处于异常状态时才重启；Docs 10.0 启动约 2-3 分钟，
  # 期间状态为 Up (health: starting)，若按“非 healthy 即重启”会被反复打断而永远起不来
  for containers in nextcloud_app nextcloud_mysql nextcloud_redis onlyoffice_app; do
    docker compose -f /nextcloud/docker-compose.yml ps | grep \$containers | egrep 'unhealthy|Exit|Created' &> /dev/null
    if [[ \$? -eq 0 ]]; then
      docker compose -f /nextcloud/docker-compose.yml restart \$containers &> /dev/null
      sleep 3
    fi
  done
  sleep 10
done
EOF

chmod a+x /nextcloud/monitor.sh
bash /nextcloud/monitor.sh &

#sed -i "/nextcloud/d" /etc/rc.d/rc.local
#cat >> /etc/rc.d/rc.local <<EOF
#bash /nextcloud/monitor.sh &
#EOF
#chmod a+x /etc/rc.d/rc.local
