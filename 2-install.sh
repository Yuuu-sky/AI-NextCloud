#!/bin/bash
# ===== MANUAL FILL AREA (start) =====
require_filled() {
  local name=$1 val=$2
  if [[ -z $val || $val == *'<FILL IN'* ]]; then
    echo "[ERROR] ${name} is not filled in, script exited." >&2
    exit 1
  fi
}
hostIP=""           #  IP
CADVISORPort=""     
DBPort=""           
REDISPort=""        
ONLYOFFICEPort=""   
NEXTCLOUDPort=""   
require_filled hostIP          "$hostIP"          "Server public IP"
require_filled CADVISORPort    "$CADVISORPort"    "cAdvisor host port"
require_filled DBPort          "$DBPort"          "MySQL host port"
require_filled REDISPort       "$REDISPort"       "Redis host port"
require_filled ONLYOFFICEPort  "$ONLYOFFICEPort"  "ONLYOFFICE host port"
require_filled NEXTCLOUDPort   "$NEXTCLOUDPort"   "Nextcloud host port"
# ===== MANUAL FILL AREA (end) =====
GUSER="admin"
GPASS="china@1234"
DBname="nextcloud"
#
# 版本组合（2026-11 验证）：
#   Docker Engine 29.9.3 + Compose v5.7.0
#   Nextcloud 35.0.2 (PHP 8.5) + MySQL 8.4 LTS + Redis 8.0.2
#   ONLYOFFICE Docs 10.0.0-169 + Nextcloud onlyoffice 连接器 10.2.1

dockerNetowrkName=nextcloud-net

detect_host_ip() {
  ip -o -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}'
}
hostIP=${hostIP:-$(detect_host_ip)}
[[ -z $hostIP ]] && hostIP=$(hostname -I 2>/dev/null | awk '{print $1}')

# ExApp 部署改走官方 HaRP：docker.sock 只挂给 appapi-harp 容器，
# Nextcloud 容器不再直连 Docker API，因此不再需要 .docker_gid / group_add。
# 下面两行仅为兼容旧部署保留，不影响 HaRP。
DOCKER_GID=$(cat /root/.docker_gid 2>/dev/null)
[[ -z $DOCKER_GID ]] && DOCKER_GID=$(stat -c '%g' /var/run/docker.sock 2>/dev/null || echo 0)

ip addr show | egrep '10.0.110(\.[0-9]{1,3}){1}/[0-9]{1,2}' &> /dev/null
if [[ $? -eq 0 ]]; then
  dockerNetowrkSub=10.0.100.0/24
  dockerNetowrkGW=10.0.100.1
fi
ip addr show | egrep '192.168.110(\.[0-9]{1,3}){1}/[0-9]{1,2}' &> /dev/null
if [[ $? -eq 0 ]]; then
  dockerNetowrkSub=192.168.100.0/24
  dockerNetowrkGW=192.168.100.1
fi
# 兜底：IP 不符合上面两种网段时仍保证 compose 有合法子网
[[ -z ${dockerNetowrkSub:-} ]] && dockerNetowrkSub=10.0.100.0/24
[[ -z ${dockerNetowrkGW:-} ]] && dockerNetowrkGW=10.0.100.1

envCheck() {
  if [[ $UID -ne 0 ]]; then
    echo "[ERROR] Must be root."
    exit 1
  fi
  if [[ -z $hostIP ]]; then
    echo "[ERROR] Must be defined Variables \$hostIP."
    exit 1
  fi
}

dockerNetwork() {
  docker network ls | grep $dockerNetowrkName &> /dev/null
  if [[ $? -ne 0 ]]; then
    docker network create \
    --driver=bridge \
    --subnet=$dockerNetowrkSub \
    --gateway=$dockerNetowrkGW \
    $dockerNetowrkName &> /dev/null
  fi
}

deployProject() {
  # 非破坏性：重复执行本脚本只重建 compose 文件并重启容器，保留已有数据。
  # 旧版这里的 `rm -rf /nextcloud` 会在重跑时清空数据库、用户文件、config.php，
  # 导致 Nextcloud 回到未安装的初始化向导；为改 compose 而重跑 2 号脚本时，
  # 所有已完成的部署都会被抹掉。
  mkdir -p /nextcloud/{nextcloud_app,nextcloud_mysql,nextcloud_redis}/data
  mkdir -p /nextcloud/onlyoffice_app/{data,lib,logs}
  # HaRP 共享密钥 + FRP 证书目录：只生成一次，容器重建后复用，
  # 否则已部署的 ExApp 内嵌证书/令牌会与新密钥失配而连不上隧道。
  mkdir -p /nextcloud/appapi_harp/certs
  if [[ ! -s /nextcloud/appapi_harp/certs/shared_key ]]; then
    if command -v openssl >/dev/null 2>&1; then
      openssl rand -hex 32 > /nextcloud/appapi_harp/certs/shared_key 2>/dev/null
    else
      tr -dc 'a-f0-9' < /dev/urandom | head -c 64 > /nextcloud/appapi_harp/certs/shared_key
    fi
  fi
  chmod 600 /nextcloud/appapi_harp/certs/shared_key
cat > /nextcloud/docker-compose.yml <<EOF
services:
  appapi-harp:
    # AppAPI 官方 HaRP 反向代理 / 部署守护进程（NC 32+ 推荐，NC 35 起 DSP 弃用）
    # 8780 = Nextcloud/主反代访问；8782 = ExApp FRP 隧道。两者只在 compose 网络内可达，
    # 不映射到宿主机端口，符合官方「无需暴露端口」的同机部署方式。
    image: ghcr.io/nextcloud/nextcloud-appapi-harp:release
    container_name: appapi-harp
    hostname: appapi-harp
    restart: unless-stopped
    user: "0:0"
    environment:
      - TZ=Asia/Shanghai
      - HP_SHARED_KEY_FILE=/certs/shared_key
      - NC_INSTANCE_URL=http://nextcloud_app
      - HP_TRUSTED_PROXY_IPS=$dockerNetowrkSub
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - /nextcloud/appapi_harp/certs:/certs
    networks:
      - $dockerNetowrkName
  nextcloud_mysql:
    image: mysql:8.4
    container_name: nextcloud_mysql
    hostname: nextcloud_mysql
    restart: always
    environment:
      - TZ=Asia/Shanghai
      - MYSQL_ROOT_PASSWORD=$GPASS
      - MYSQL_DATABASE=$DBname
    networks:
      - $dockerNetowrkName
    volumes:
      - /nextcloud/nextcloud_mysql/data:/var/lib/mysql
    ports:
      - $DBPort:3306
    healthcheck:
      test: mysql -uroot -p$GPASS -e "show databases;" | grep nextcloud || exit 1
      interval: 10s
      timeout: 3s
      retries: 2
      start_period: 30s
  nextcloud_redis:
    image: redis:latest
    container_name: nextcloud_redis
    hostname: nextcloud_redis
    restart: always
    networks:
      - $dockerNetowrkName
    volumes:
      - /nextcloud/nextcloud_redis/data:/data
    ports:
      - $REDISPort:6379
    healthcheck:
      test: redis-cli -p $REDISPort -a $GPASS ping | grep -i PONG || exit 1
      interval: 10s
      timeout: 3s
      retries: 2
      start_period: 3s
    command:
      redis-server --appendonly yes \
        --protected-mode no \
        --always-show-logo yes \
        --requirepass $GPASS \
        --aof-rewrite-incremental-fsync yes \
        --rdb-save-incremental-fsync yes
  onlyoffice_app:
    # 镜像来自 onlyoffice-latest.tar（ONLYOFFICE Docs 10.0.0-169，2026-10 构建）
    image: onlyoffice/documentserver:latest
    container_name: onlyoffice_app
    hostname: onlyoffice_app
    restart: always
    environment:
      # Docs 10.0 起 JWT 默认强制开启且密钥不得为空，必须显式设置
      - TZ=Asia/Shanghai
      - JWT_ENABLED=true
      - JWT_SECRET=$GPASS
    networks:
      - $dockerNetowrkName
    volumes:
      - /nextcloud/onlyoffice_app/data:/var/www/onlyoffice/Data
      - /nextcloud/onlyoffice_app/lib:/var/lib/onlyoffice
      - /nextcloud/onlyoffice_app/logs:/var/log/onlyoffice
    ports:
      - $ONLYOFFICEPort:80
    healthcheck:
      # 10.0 镜像内不含 net-tools/netstat，改用官方 /healthcheck 端点
      test: curl -fsS http://127.0.0.1/healthcheck | grep -q true || exit 1
      interval: 30s
      timeout: 10s
      retries: 5
      start_period: 180s
  nextcloud_app:
    # Nextcloud 35.0.2（Hub 26 Summer），要求 MySQL 8.4/9.7 + PHP 8.3+
    image: nextcloud:35-apache
    container_name: nextcloud_app
    hostname: nextcloud_app
    restart: always
    privileged: true
    # ExApp 改由 appapi-harp 容器经 FRP 隧道部署；Nextcloud 不再挂载 docker.sock。
    environment:
      - TZ=Asia/Shanghai
      - APACHE_BODY_LIMIT=4294967296
      - PHP_MEMORY_LIMIT=-1
      - PHP_UPLOAD_LIMIT=0
      - APACHE_BODY_LIMIT=0
      - TRUSTED_DOMAINS=localhost
      - MYSQL_HOST=nextcloud_mysql
      - MYSQL_PORT=$DBPort
      - MYSQL_DATABASE=$DBname
      - MYSQL_USER=root
      - MYSQL_PASSWORD=$GPASS
      - NEXTCLOUD_ADMIN_USER=$GUSER
      - NEXTCLOUD_ADMIN_PASSWORD=$GPASS
      - REDIS_HOST=nextcloud_redis
      - REDIS_HOST_PORT=$REDISPort
      - REDIS_HOST_PASSWORD=$GPASS
    networks:
      - $dockerNetowrkName
    volumes:
      - /nextcloud/nextcloud_app:/var/www/html
      - /nextcloud/nextcloud_app/data:/var/www/html/data
    # 先起 appapi-harp：Apache 的 ProxyPass 在启动时要能解析 appapi-harp 这个主机名
    depends_on:
      - appapi-harp
      - nextcloud_mysql
      - nextcloud_redis
      - onlyoffice_app
    links:
      - nextcloud_mysql
      - nextcloud_redis
      - onlyoffice_app
    ports:
      - $NEXTCLOUDPort:80
    healthcheck:
      # 35 基础镜像为 php:8.5-apache，改用 HTTP 探测而非 apache2 init 脚本
      test: curl -fsS http://127.0.0.1/login > /dev/null || exit 1
      interval: 30s
      timeout: 10s
      retries: 5
      start_period: 120s
  cadvisor:
    image: google/cadvisor:latest
    container_name: cadvisor
    hostname: cadvisor
    restart: always
    privileged: true
    networks:
      - $dockerNetowrkName
    volumes:
      - /:/rootfs:ro
      - /var/run:/var/run:rw
      - /sys:/sys:ro
      - /var/lib/docker:/var/lib/docker:ro
    ports:
      - $CADVISORPort:8080
    healthcheck:
      test: wget -q -O /dev/null http://127.0.0.1:8080/ || exit 1
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 30s
networks:
  $dockerNetowrkName:
    external: true
EOF

docker compose -f /nextcloud/docker-compose.yml config -q
if [[ $? -eq 0 ]]; then
  docker compose -f /nextcloud/docker-compose.yml down &> /dev/null
  sleep 1
  docker compose -f /nextcloud/docker-compose.yml up -d
  sleep 2
  docker compose -f /nextcloud/docker-compose.yml ps
else
  echo "[WARN] Docker compose File has syntax WARNs."
  exit 1
fi
}

main() {
  envCheck
  dockerNetwork
  deployProject
  echo
  echo "[SUCCESS] Project deploy completed."
}

main
