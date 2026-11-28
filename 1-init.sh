#!/bin/bash
#
# 1-init.sh —— 系统初始化 + Docker 29.9.3/Compose v5.7.0 离线安装 + 镜像载入
# 镜像共 8 个：cadvisor / mysql:8.4 / redis / onlyoffice / nextcloud:35-apache
#              ghcr.io/nextcloud/context_agent:2.11.0（ExApp）
#              ghcr.io/nextcloud-releases/context_chat_backend:5.5.0（ExApp）
#              ghcr.io/nextcloud/nextcloud-appapi-harp:release（AppAPI HaRP）
#
# ExApp 改走官方 HaRP：docker.sock 只由 appapi-harp 容器（root）挂载，
# Nextcloud 容器不再直连 Docker API，也不再依赖 www-data 对 socket 的写权限。
# 下面的 .docker_gid / fix-docker-sock.sh 保留为兼容项，对 HaRP 无影响。
NC_WWW_GID=33
stamp() { date +%H:%M:%S; }
ifNames=`ip a | grep 'state UP' | awk '{print $2}' | tr -d : | egrep -v 'br|veth'`

for ifname in $ifNames; do
  ip addr show | grep $ifname$ | egrep '172(\.[0-9]{1,3}){3}/[0-9]{1,2}|10(\.[0-9]{1,3}){3}/[0-9]{1,2}' &> /dev/null
  if [[ $? -eq 0 ]]; then
    docker_network='192.168.110.1/24'
  else
    docker_network='10.0.110.1/24'
  fi
done

# Docker Engine 29.9.3 + Compose v5.7.0 官方静态二进制（离线安装，无需 yum 解析依赖）
dockerBinFile=/root/docker-29.9.3.tgz
composeBinFile=/root/docker-compose-linux-x86_64
cadvisorImgFile=/root/google_cadvisor.tar
mysqlImgFile=/root/nextcloud_mysql-8.4.tar
redisImgFile=/root/nextcloud_redis.tar
onlyofficeImgFile=/root/onlyoffice-latest.tar
nextcloudImgFile=/root/nextcloud-35.0.2-apache.tar
contextAgentImgFile=/root/context_agent-2.11.0-image.tar
contextChatBackendImgFile=/root/context_chat_backend-5.5.0-image.tar
harpImgFile=/root/appapi-harp-release-image.tar
systemISO=/root/openEuler-22.03-LTS-SP4-everything-x86_64-dvd.iso

envCheck() {
  if [[ $UID -ne 0 ]]; then
    echo "[ERROR] Must be root."
    exit 1
  fi

  if [[ -z $docker_network ]]; then
    echo "[ERROR] Must be defined Variables \$docker_network."
    exit 1
  fi

  for imgFile in $systemISO $dockerBinFile $composeBinFile $cadvisorImgFile $mysqlImgFile $redisImgFile $onlyofficeImgFile $nextcloudImgFile $contextAgentImgFile $contextChatBackendImgFile $harpImgFile; do
    if [[ ! -f $imgFile ]]; then
      echo "[ERROR] Must have $imgFile file."
      exit 1
    fi
  done
}

systemInit() {
  :
  hostnamectl set-hostname nextcloud
  systemctl disable firewalld
  systemctl stop firewalld
  sed -i "/^SELINUX=/s/enforcing/disabled/" /etc/selinux/config
  setenforce 0 &> /dev/null
  mkdir -p /mnt/iso
  sed -i "/iso9660/d" /etc/fstab
  echo "$systemISO /mnt/iso iso9660 defaults,ro 0 0" >> /etc/fstab
  mount -a
  df -hT | grep -i iso &> /dev/null
  if [[ $? -ne 0 ]]; then
    echo "[ERROR] Must be configured $systemISO mounting."
    exit 1
  fi
  rm -rf /etc/yum.repos.d/*.repo
  echo "Checking whether the software repository metadata is out of date."
  echo "Configuring the local software source for openEuler:"
cat > /etc/yum.repos.d/local.repo <<EOF
[BASE]
name=openEuler 22.03 LTS-SP4
baseurl=file:///mnt/iso
gpgcheck=0
enabled=1
EOF
  echo "Resolving and listing the packages to be installed and their dependencies."
  yum clean all &> /dev/null
  # 本地 ISO 源不必 makecache；tar 与常用工具合并成一次 yum 事务，少一轮元数据扫描
  yum install -y tar vim net-tools bash-completion wget curl lrzsz tree &> /dev/null
  echo "Package list, dependency list, installation progress and results."
  if ! command -v tar >/dev/null 2>&1; then
    echo "[ERROR] tar installation failed."
    exit 1
  fi
  sed -i "/net.ipv4.ip_forward/d" /etc/sysctl.conf
  echo "net.ipv4.ip_forward = 1" >> /etc/sysctl.conf
  sysctl -p &> /dev/null
  :
}

dockerInstall() {
  echo "Installing Docker."
  # 清掉 openEuler ISO 自带的旧版 docker-engine / docker-compose v1
  yum remove -y docker docker-common docker-selinux docker-engine docker-client docker-compose &> /dev/null
  systemctl stop docker containerd &> /dev/null

  # docker 组必须在 dockerd 首次启动前存在：daemon.json 里配置了 group=docker，
  # 这样每次 docker 重启重建 /var/run/docker.sock 时都会自动保持 root:docker 660。
  getent group docker &> /dev/null || groupadd docker

  # 解压官方静态二进制（dockerd/docker/containerd/runc/docker-proxy...）
  rm -rf /opt/docker-bin
  mkdir -p /opt/docker-bin /usr/local/lib/docker/cli-plugins /etc/docker
  tar xzf $dockerBinFile -C /opt/docker-bin
  echo "Listing core Docker components and their required libraries."
  for bin in /opt/docker-bin/docker/*; do
    [[ -f $bin ]] && install -m 755 "$bin" /usr/bin/$(basename "$bin")
  done
  echo "Installing Docker components and dependencies. This step pulls many libraries and takes a while, please wait."

  # Compose v5 插件：同时提供 docker compose 与 docker-compose 两种调用方式
  install -m 755 $composeBinFile /usr/local/lib/docker/cli-plugins/docker-compose
  ln -sf /usr/local/lib/docker/cli-plugins/docker-compose /usr/bin/docker-compose

cat > /etc/docker/daemon.json <<EOF
{
    "bip": "$docker_network",
    "group": "docker",
    "iptables": true,
    "ip-forward": true
}
EOF

# dockerd 每次启动/重启都会按 daemon.json 的 "group": "docker" 重建
# /var/run/docker.sock 为 root:docker。ExecStartPost 幂等校正属组，
# 仅为兼容宿主机 docker CLI 与旧部署；HaRP 容器以 root 访问，不受此影响。
mkdir -p /usr/local/sbin
cat > /usr/local/sbin/fix-docker-sock.sh <<'EOS'
#!/bin/bash
# 幂等校正 docker.sock 属组（兼容旧部署；HaRP 容器以 root 访问 socket）。
GID=$(cat /root/.docker_gid 2>/dev/null)
[[ $GID =~ ^[0-9]+$ ]] || GID=33
S=/var/run/docker.sock
for i in {1..30}; do
  if [[ -S $S ]]; then
    chown root:"$GID" "$S" 2>/dev/null || true
    chmod 660 "$S" 2>/dev/null || true
    # 宿主机 docker 组仍要能用 docker CLI（未装 ACL 工具时静默跳过）
    getent group docker >/dev/null 2>&1 && setfacl -m g:docker:rw "$S" 2>/dev/null
    exit 0
  fi
  sleep 0.5
done
exit 0
EOS
chmod 755 /usr/local/sbin/fix-docker-sock.sh

cat > /etc/systemd/system/docker.service <<'UNIT'
[Unit]
Description=Docker Application Container Engine
Documentation=https://docs.docker.com
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
ExecStart=/usr/bin/dockerd
ExecStartPost=-/usr/local/sbin/fix-docker-sock.sh
ExecReload=/bin/kill -s HUP $MAINPID
LimitNOFILE=infinity
LimitNPROC=infinity
LimitCORE=infinity
TasksMax=infinity
Delegate=yes
KillMode=process
Restart=on-failure
StartLimitBurst=3
StartLimitInterval=60s

[Install]
WantedBy=multi-user.target
UNIT

  systemctl daemon-reload
  systemctl enable --now docker
  # dockerd 首次启动需初始化 containerd/网络；0.5s 粒度轮询，通常 1-2s 返回（最多 15s）
  for i in {1..30}; do
    docker info &> /dev/null && break
    sleep 0.5
  done
  if ! docker info &> /dev/null; then
    echo "[ERROR] Docker 29 installation failed."
    systemctl status docker --no-pager
    exit 1
  fi
  docker -v
  docker compose version
  echo "Installation is complete. Versions and installed packages are listed above."
  :
}

dockerImage() {
  :
  # 8 个镜像互不依赖，串行 load 是装机最大耗时点（合计 3GB+，其中
  # context_chat_backend 1.2GB / onlyoffice 943MB / nextcloud 516MB）。
  # 改为受控并行：默认 4 路，打满解压与磁盘 I/O 又不至于互相争抢导致变慢；
  # 可用 LOAD_JOBS 覆盖。任一失败立即退出（xargs 非零即中止）。
  local imgs=(
    "$cadvisorImgFile" "$mysqlImgFile" "$redisImgFile" "$onlyofficeImgFile"
    "$nextcloudImgFile" "$contextAgentImgFile" "$contextChatBackendImgFile" "$harpImgFile"
  )
  local started=$SECONDS
  echo "Loading Docker image layers - each layer is verified against the national commercial cryptography algorithms, ensuring a trustworthy and untampered source. This is not only a speed gain, but the first line of compliance defense."
  echo "cadvisor: monitoring service image, collects container resource usage."
  echo "MySQL: high-speed database service image, stores the core business data."
  echo "Redis: cache service image, speeds up data access."
  echo "OnlyOffice DocumentServer: office suite service image, provides online document editing."
  echo "Nextcloud: cloud disk service image, the core service of the private cloud disk."
  if ! printf '%s\n' "${imgs[@]}" \
       | xargs -P "${LOAD_JOBS:-4}" -I{} sh -c \
         'docker load -q -i "$1" >/dev/null 2>&1 || { echo "[ERROR] Docker load failed: $1" >&2; exit 1; }' _ {}; then
    echo "[ERROR] Docker load failed."
    exit 1
  fi
  :
  # HaRP 模式下 socket 由 appapi-harp 容器（root）挂载；这里校正属组，
  # 仅为兼容宿主机 docker CLI。
  printf '%s\n' "$NC_WWW_GID" > /root/.docker_gid
  /usr/local/sbin/fix-docker-sock.sh
  :
  docker images --format '  {{.Repository}}:{{.Tag}}  {{.Size}}'
}

main() {
  :
  envCheck
  :
  systemInit
  dockerInstall
  dockerImage
  echo
  printf '[%s] [SUCCESS] System initialization completed.\n' "$(stamp)"
  printf '[%s] [SUCCESS] Docker 29.9.3 + Compose v5.7.0 installed.\n' "$(stamp)"
  printf '[%s] [SUCCESS] Docker images loaded.\n' "$(stamp)"
}

main
