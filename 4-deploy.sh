#!/bin/bash
#

require_filled() {
  local name=$1 val=$2
  if [[ -z $val || $val == *'<FILL IN'* ]]; then
    echo "[ERROR] ${name} is not filled in, script exited." >&2
    exit 1
  fi
}
NC_CUSTOM_APPS_DIR="/nextcloud/nextcloud_app/custom_apps"  # App extraction dir (fixed)
NC_EXAPPS_DIR="/nextcloud/nextcloud_app/exapps"            # ExApp info.xml dir (fixed)

# browser-facing URL (needed by notify_push base_endpoint; same detection as 7-deploy-ai.sh)
detect_host_ip() {
  ip -o -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}'
}
hostIP=${hostIP:-$(detect_host_ip)}
[[ -z $hostIP ]] && hostIP=$(hostname -I 2>/dev/null | awk '{print $1}')
if [[ -n $hostIP ]]; then
  NC_URL=${NC_URL:-http://$hostIP}
else
  NC_URL=${NC_URL:-http://localhost}
fi

pluginFiles=(
  /root/onlyoffice-v10.2.1.tar.gz
  /root/calendar-v6.6.5.tar.gz
  /root/files_mindmap-v0.1.5.tar.gz
  /root/notes-v6.1.0.tar.gz
  /root/registration-v3.1.1.tar.gz
  /root/previewgenerator-v5.15.0.tar.gz
  /root/assistant-v4.1.0.tar.gz
  /root/integration_openai-v5.0.0.tar.gz
  /root/context_chat-v5.5.0.tar.gz
  /root/context_agent-v2.11.0.tar.gz
  /root/contacts-v8.9.5.tar.gz
  /root/mail-v5.13.1.tar.gz
  /root/deck-v1.19.2.tar.gz
  /root/spreed-v25.0.7.tar.gz
  /root/approval-v3.3.2.tar.gz
  /root/notify_push-v1.4.2.tar.gz
)

if [[ $UID -ne 0 ]]; then
  echo "[ERROR] Must be root."
  exit 1
fi

for files in "${pluginFiles[@]}"; do
  if [[ ! -f $files ]]; then
    echo "[ERROR] Must have $files File."
    exit 1
  fi
done

echo "[INFO] Deploying ONLYOFFICE DocumentServer for online document editing."
echo "[INFO] Installing Calendar plugin for schedule and meeting sync."

rm -rf "$NC_CUSTOM_APPS_DIR" "$NC_EXAPPS_DIR"
mkdir -p "$NC_CUSTOM_APPS_DIR" "$NC_EXAPPS_DIR"

# 16 个包顶层目录互不重叠，并行度默认取 CPU 核数（上限 8）；
# 机械盘上 4 路已接近带宽上限，SSD 上 8 路可再省 2-5 秒
EXTRACT_JOBS=${EXTRACT_JOBS:-$(nproc 2>/dev/null || echo 4)}
(( EXTRACT_JOBS > 8 )) && EXTRACT_JOBS=8
if ! printf '%s\n' "${pluginFiles[@]}" \
     | xargs -P "$EXTRACT_JOBS" -I{} sh -c \
       'tar xf "$1" -C "$2" || { echo "[ERROR] Extract failed: $1" >&2; exit 1; }' _ {} "$NC_CUSTOM_APPS_DIR"; then
  exit 1
fi
:

# ExApp 注册需要容器内可读的本地 info.xml；exapps/ 不在 apps_paths 中，
# 不会被 Nextcloud 当成 PHP 应用扫描，也不与 custom_apps 的应用壳冲突
for pair in "context_chat_backend-v5.5.0.tar.gz:context_chat_backend" \
            "context_agent-v2.11.0.tar.gz:context_agent"; do
  pkg=${pair%%:*}
  appid=${pair##*:}
  mkdir -p "$NC_EXAPPS_DIR/$appid"
  if ! tar xf "/root/$pkg" -C "$NC_EXAPPS_DIR/"; then
    echo "[ERROR] Extract failed: /root/$pkg"
    exit 1
  fi
  # 兼容顶层目录结构，保证 info.xml 路径统一
  if [[ ! -f "$NC_EXAPPS_DIR/$appid/appinfo/info.xml" ]]; then
    mkdir -p "$NC_EXAPPS_DIR/$appid/appinfo"
    src=$(find "$NC_EXAPPS_DIR" -path "*/$appid/appinfo/info.xml" -print -quit)
    if [[ -n $src && $src != "$NC_EXAPPS_DIR/$appid/appinfo/info.xml" ]]; then
      cp -a "$(dirname "$src")" "$NC_EXAPPS_DIR/$appid/"
    fi
  fi
done
:

# chown 与 chmod 都是纯元数据递归，互不依赖：并行跑省掉一半墙钟时间
chown -R 33:tape "$NC_CUSTOM_APPS_DIR" "$NC_EXAPPS_DIR" &
_chown_pid=$!
chmod -R 777 "$NC_CUSTOM_APPS_DIR" "$NC_EXAPPS_DIR"
wait "$_chown_pid"

# 去掉 -it：非交互/脚本环境下 docker exec -it 会直接失败
# 三条配置合并进同一次 exec：省掉两次 PHP 冷启动（每次约 1-2 秒）
docker exec -u 33 nextcloud_app sh -c '
  php occ config:system:set appstoreenabled --value="false" >/dev/null 2>&1
  php occ config:system:set appstoreurl --value="" >/dev/null 2>&1
  # 允许 Nextcloud 访问本机/内网地址（AppAPI 与 ExApp 容器之间通信必需）
  php occ config:system:set allow_local_remote_servers --value="true" >/dev/null 2>&1
' &> /dev/null

# 去掉多余的 down：down 会删掉全部容器，ONLYOFFICE Docs 10 冷启动要 2-3 分钟，
# 这正是「脚本跑完了功能还没就绪」的主因。up -d 幂等：compose 没变就不重建，
# 变了才重建受影响的服务；反代 conf 与时区在下方重新写入即可。
docker compose -f /nextcloud/docker-compose.yml up -d &> /dev/null

###############################################################################
# AppAPI HaRP：把 Nextcloud 的 /exapps/ 反向代理到 appapi-harp:8780
###############################################################################
# 【位置】必须在 compose up -d 之后（若发生重建）：重建会换新容器，
#   写进 /etc/apache2 的配置会随旧容器一起消失。conf 源文件放在 bind mount 卷里，
#   每次重跑本脚本幂等重写；所以「重跑 2-install.sh 后必须重跑 4-deploy.sh」。
# 【依据】HaRP README 的 Apache 示例；ProxyTimeout 1800 是 context_chat_backend
#   这类慢 ExApp 需要的（对齐 HaRP 的 HP_TIMEOUT_SERVER）。
# 【安全】写完先 configtest，不通过就降级（老 Apache 不认 upgrade=websocket），
#   仍不通过就 a2disconf 回滚，绝不让整站 Apache 起不来。
HARP_CONF_SRC=/nextcloud/nextcloud_app/appapi-harp-proxy.conf

write_harp_conf() {
  local extra="$1"
  if [[ -n $extra ]]; then
    printf 'ProxyPass /exapps/ http://appapi-harp:8780/exapps/ %s\n' "$extra" > "$HARP_CONF_SRC"
  else
    printf 'ProxyPass /exapps/ http://appapi-harp:8780/exapps/\n' > "$HARP_CONF_SRC"
  fi
  cat >> "$HARP_CONF_SRC" <<'HARPEOF'
ProxyPassReverse /exapps/ http://appapi-harp:8780/exapps/
ProxyTimeout 1800
HARPEOF
  # notify_push：push server 跑在 nextcloud_app 容器内 127.0.0.1:7867，
  # 浏览器需要经 Apache 的 /push/ 反代连 websocket。与 /exapps/ 共用同一份
  # conf，重跑本脚本幂等重写；升级/降级 websocket 参数与 /exapps/ 保持一致。
  printf 'ProxyPass /push/ http://127.0.0.1:7867/ %s\n' "$extra" >> "$HARP_CONF_SRC"
  printf 'ProxyPassReverse /push/ http://127.0.0.1:7867/\n' >> "$HARP_CONF_SRC"
}

apply_harp_conf() {
  docker exec -u root nextcloud_app sh -c '
    command -v a2enmod >/dev/null 2>&1 || exit 3
    a2enmod proxy proxy_http proxy_wstunnel >/dev/null 2>&1 || a2enmod proxy proxy_http >/dev/null 2>&1
    cp /var/www/html/appapi-harp-proxy.conf /etc/apache2/conf-available/appapi-harp.conf || exit 4
    a2enconf appapi-harp >/dev/null 2>&1 || exit 5
    apache2ctl configtest >/dev/null 2>&1 || apachectl configtest >/dev/null 2>&1
  '
}

if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx nextcloud_app; then
  write_harp_conf 'upgrade=websocket'
  if apply_harp_conf; then
    docker exec -u root nextcloud_app sh -c 'apache2ctl -k graceful 2>/dev/null || apachectl -k graceful' >/dev/null 2>&1 || true
    :
  else
    # Apache < 2.4.47 不认识 upgrade=websocket，退回普通 HTTP 代理
    write_harp_conf ''
    if apply_harp_conf; then
      docker exec -u root nextcloud_app sh -c 'apache2ctl -k graceful 2>/dev/null || apachectl -k graceful' >/dev/null 2>&1 || true
      :
    else
      docker exec -u root nextcloud_app a2disconf appapi-harp >/dev/null 2>&1 || true
      :
    fi
  fi
else
  :
fi

###############################################################################
# 时间同步：容器创建时已由 2-install.sh 的 compose 注入 TZ=Asia/Shanghai
###############################################################################
# 原记录的 `apt install tzdata` 在本离线环境必然失败，且两个镜像都自带
# /usr/share/zoneinfo/Asia/Shanghai；`docker exec -it` 的 -it 也必须去掉。
# 关键提速：时区在容器创建时就注入，这里只做校验，【不再执行
# supervisorctl restart all】—— 那会让 ONLYOFFICE Docs 再冷启动 2-3 分钟，
# 直接破坏「最后一个脚本跑完即可用」。
###############################################################################
:
for ct in nextcloud_app onlyoffice_app; do
  if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$ct"; then
    :
    continue
  fi
  zone=$(docker exec "$ct" date +%Z 2>/dev/null | tr -d '\r')
  if [[ $zone == CST ]]; then
    :
  elif docker exec -u root "$ct" sh -c \
      'ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime && echo "Asia/Shanghai" > /etc/timezone' \
      >/dev/null 2>&1; then
    :
  else
    :
  fi
done

# ---------- 应用启用 ----------
# 审批链相关的 PHP 应用（deck / workflowengine / approval）已迁至 8-approval.sh。
# 其余 AI 应用（assistant / context_chat / talk 等）仍由 7-deploy-ai.sh
# 一次性启用。notify_push 与文件推送自动刷新见本脚本下方的实时刷新段
# （从 7 号迁入，4 号必跑，作为重装后实时刷新的兜底）。
# 离线 embedding 模型包不在本脚本展开：7-deploy-ai.sh 会先实测 LocalAI 的
# /v1/embeddings，可用就不加载本地 GGUF，只有回退离线时才解压 446MB 模型。

CT=nextcloud_app
STEP_TIMEOUT=${STEP_TIMEOUT:-20}
occ() { timeout "$STEP_TIMEOUT" docker exec -u 33 "$CT" php occ "$@" 2>/dev/null | tr -d '\r'; }

echo "[INFO] Waiting for platform initialization..."
# 先等 Nextcloud 完成初始化（admin 环境变量触发镜像自动安装），
# 否则实时刷新（notify_push / filepush）配置会失败。
# 每轮用容器内 status.php 轻量探测（毫秒级，不走 PHP CLI 冷启动），
# 命中后再由下方权威判断确认，避免每轮都付一次 occ 启动开销。
NC_READY=0
for _i in $(seq 1 90); do
  if docker exec "$CT" curl -fsS -m 2 http://127.0.0.1/status.php 2>/dev/null | grep -q '"installed":true'; then
    NC_READY=1
    break
  fi
  sleep 1
done


###############################################################################
# 实时刷新（从 7-deploy-ai.sh 5.6/5.8 原样迁入，字节一致，幂等）
#   notify_push  : websocket 推送服务；/push/ 反代已由上方 write_harp_conf 写好
#   filepush     : 文件推送到我这里时，/apps/files 自动刷新无需手动 F5
# 迁入 4 号的原因：重装时 7 号可能未跑完导致实时刷新丢失；4 号必跑，放这里兜底。
###############################################################################
########## 5.6) 客户端实时推送 notify_push ##########
# 只启用 PHP 应用【不等于】推送可用：还必须在容器内跑 notify_push 二进制、
# 把 /push/ 反代到 127.0.0.1:7867、把 127.0.0.1 加进 trusted_proxies、
# 写入 base_endpoint。缺任一步 self-test 都是 "no push server configured"。
install_notify_push() {
  local BIN=/var/www/html/custom_apps/notify_push/bin/x86_64/notify_push
  local WRAP=/nextcloud/nc-notify-push.sh
  local SVC=/etc/systemd/system/nc-notify-push.service
  local CONF=/nextcloud/nextcloud_app/appapi-harp-proxy.conf
  local st idx tp

  if ! docker exec "$CT" test -x "$BIN" 2>/dev/null; then
    :
    return
  fi

  # 反代兜底：4-deploy.sh 正常会写；若只重跑 7 号（或 conf 被旧版覆盖）这里补齐。
  if [[ -f $CONF ]] && ! grep -q '^ProxyPass /push/' "$CONF"; then
    cat >> "$CONF" <<'NP_PROXY_EOF'
ProxyPass /push/ http://127.0.0.1:7867/ upgrade=websocket
ProxyPassReverse /push/ http://127.0.0.1:7867/
NP_PROXY_EOF
    docker exec -u root "$CT" sh -c '
      cp /var/www/html/appapi-harp-proxy.conf /etc/apache2/conf-available/appapi-harp.conf &&
      (apache2ctl configtest >/dev/null 2>&1 || apachectl configtest >/dev/null 2>&1) &&
      (apache2ctl -k graceful 2>/dev/null || apachectl -k graceful 2>/dev/null)
    ' >/dev/null 2>&1 || :
  fi

  # push server 从容器内回环访问 Apache，必须被当作可信代理，否则 setup 拒绝保存。
  tp=$(occ config:system:get trusted_proxies --output=json 2>/dev/null | tr -d '\r')
  if ! printf '%s' "$tp" | grep -q '127.0.0.1'; then
    idx=$(docker exec -u 33 "$CT" php -r '
      include "/var/www/html/config/config.php";
      $a = $CONFIG["trusted_proxies"] ?? array();
      $i = 0; while (array_key_exists($i, $a)) { $i++; }
      echo $i;
    ' 2>/dev/null | tr -d '\r')
    [[ $idx =~ ^[0-9]+$ ]] || idx=0
    occ config:system:set trusted_proxies "$idx" --value="127.0.0.1" >/dev/null 2>&1
  fi

  # config.php 的 redis host 写成 tcp:// 且带密码，notify_push 自己解析不了，
  # 必须显式给 redis URL；密码从 config.php 动态读取，不写进任何脚本文件。
  cat > "$WRAP" <<'NP_WRAP_EOF'
#!/bin/bash
# 由 7-deploy-ai.sh 生成：从 config.php 动态取 redis 连接串，避免明文密码。
set -u
CT=nextcloud_app
BIN=/var/www/html/custom_apps/notify_push/bin/x86_64/notify_push
RURL=$(docker exec "$CT" php -r '
  include "/var/www/html/config/config.php";
  $r = $CONFIG["redis"];
  $h = preg_replace("#^tcp://#", "", $r["host"]);
  echo "redis://:".rawurlencode($r["password"])."@".$h.":".($r["port"] ?: 6379);
' 2>/dev/null)
if [[ -z $RURL ]]; then
  echo "cannot build redis url" >&2
  sleep 3
  exit 1
fi
# systemd 只能管到宿主机的 docker exec 客户端；容器内的 push 进程不会随
# stop/restart 退出。启动前先清残留，否则 7867 被占 -> bind panic(101)
# -> Restart=always 无限重启循环。
docker exec "$CT" sh -c 'pkill -x notify_push' >/dev/null 2>&1 || true
sleep 1
docker exec -e RUST_LOG=warn "$CT" "$BIN" /var/www/html/config/config.php \
  --port 7867 --bind 127.0.0.1 --nextcloud-url http://127.0.0.1/ \
  --allow-self-signed --redis-url "$RURL" &
child=$!
cleanup() {
  kill "$child" >/dev/null 2>&1 || true
  docker exec "$CT" sh -c 'pkill -x notify_push' >/dev/null 2>&1 || true
  exit 0
}
trap cleanup TERM INT
wait "$child"
NP_WRAP_EOF
  chmod 755 "$WRAP"

  cat > "$SVC" <<'NP_SVC_EOF'
[Unit]
Description=Nextcloud Client Push (notify_push in nextcloud_app)
After=docker.service
Requires=docker.service

[Service]
Type=simple
Restart=always
RestartSec=5
ExecStart=/nextcloud/nc-notify-push.sh

[Install]
WantedBy=multi-user.target
NP_SVC_EOF

  systemctl daemon-reload >/dev/null 2>&1
  systemctl enable nc-notify-push.service >/dev/null 2>&1
  # 只启动一次：restart 对未运行的服务等同 start，避免连续两次拉起。
  systemctl restart nc-notify-push.service >/dev/null 2>&1

  # base_endpoint 必须是浏览器能访问的地址；setup 会再跑一遍自检并保存配置。
  occ config:app:set notify_push base_endpoint --value="$NC_URL/push" >/dev/null 2>&1
  occ notify_push:setup "$NC_URL/push" >/dev/null 2>&1

  st=''
  for _ in {1..10}; do
    st=$(occ notify_push:self-test 2>/dev/null | tr -d '\r')
    printf '%s' "$st" | grep -q 'push server is receiving redis messages' && break
    sleep 2
  done
  if printf '%s' "$st" | grep -q 'push server is receiving redis messages'; then
    :
  else
    :
  fi
}

########## 5.8) 推送给我的文件自动出现（无需手动刷新） ##########
# 根因（实测 2026-11-16 09:07~09:10 浏览器访问日志）：
#   /apps/files/ 页面把 /dist/core-common.js 带 ?v=hash 强缓存，浏览器根本不
#   重新请求，注入到 core-common.js 里的脚本从来没进过浏览器；文件列表数据来自
#   REPORT /remote.php/dav/files/<user>/，notify_push 分享事件不会让 Vue 列表重拉，
#   于是文件已到、页面不 F5 就看不见。
# 两个坑（都实测过，别再踩）：
#   ① text/html 的 gzip 由 PHP 层按 Accept-Encoding 输出，mod_substitute 在压缩流
#      上匹配不到；必须 RequestHeader unset Accept-Encoding，HTML 才能被改写。
#   ② CSP 是 script-src-elem 'strict-dynamic' 'nonce-xxx'，裸插 <script> 会被浏览器
#      静默拦下、连请求都不发；必须复用页面已有脚本标签的 nonce。
# 做法：mod_substitute 挂到 core-common.js 那个带 nonce 的 script 标签后面，插入
#   全新 URL /nc-filepush-rt.js（无版本 hash、响应 no-store，普通 F5 就会加载）。
#   脚本 hook /push/ws：分享/审批类推送立即自动重载页面，其余消息查一次 OCS
#   分享列表；3s 定时比对兜底，pending 机制保证操作结束后补刷。
#   刷新只用 location.reload()：NC35 的 OCA.Files.App.fileList.reload() 调用后
#   不会重拉 REPORT，会把刷新静默吞掉；后台标签也允许自动重载，切回来即见。
#   磁盘上的 core 文件一个字节不动，integrity:check-core 保持干净。
install_filepush_realtime() {
  local URL=/nc-filepush-rt.js
  local SCRIPT=/tmp/nc-filepush-rt.js
  local CONF=/nextcloud/nextcloud_app/appapi-harp-proxy.conf
  local body html ic n_core n_inj seq_ok

  sync_harp_conf_fp() {
    docker exec -u root "$CT" sh -c '
      a2enmod substitute >/dev/null 2>&1 || true
      C=/etc/apache2/conf-available/appapi-harp.conf
      cp "$C" "$C.bak" 2>/dev/null || true
      cp /var/www/html/appapi-harp-proxy.conf "$C"
      if (apache2ctl configtest >/dev/null 2>&1 || apachectl configtest >/dev/null 2>&1); then
        (apache2ctl -k graceful 2>/dev/null || apachectl -k graceful 2>/dev/null) || true
      else
        cp "$C.bak" "$C" 2>/dev/null || true
        exit 1
      fi
    '
  }
  rollback_fp() {
    if [[ -f $CONF ]] && grep -q 'filepush realtime' "$CONF"; then
      sed -i '/# >>> filepush realtime/,/# <<< filepush realtime <<</d' "$CONF"
      sync_harp_conf_fp >/dev/null 2>&1 || true
    fi
  }

  # 清掉旧段（含 core-common.js 注入）或已存在的本段，保证幂等
  if [[ -f $CONF ]] && grep -q 'filepush realtime' "$CONF"; then
    sed -i '/# >>> filepush realtime/,/# <<< filepush realtime <<</d' "$CONF"
  fi

  docker exec -i "$CT" sh -c "cat > '$SCRIPT'" <<'FP_JS_EOF'
/* nc-filepush-rt v3: files pushed to me appear in /apps/files without manual refresh */
(function () {
  'use strict';
  if (window.__ncFilePushRTv2) return;
  window.__ncFilePushRTv2 = 1;
  var sig = null, lastReload = 0, busy = false, pending = false;

  /* 只在触发/被拦时发一条同源 GET，服务器日志可判定链路走到哪一步；平时零请求 */
  function ping(kind) {
    try {
      var i = new Image();
      i.src = '/nc-filepush-rt.js?rt=' + encodeURIComponent(kind) + '&t=' + Date.now();
    } catch (e) {}
  }
  function pageOk() {
    var p = location.pathname;
    if (!/(^|\/)apps\/(files|files_sharing|approval|dashboard)(\/|$)/.test(p)) return false;
    if (/onlyoffice|office|text|viewer|editor/i.test(p)) return false;
    return true;
  }
  function safeNow() {
    /* 后台标签也允许自动刷新：切回来看到的必然是最新列表，用户无需碰键盘。
       只保留"正在输入 / 开着编辑器或弹窗"不打断，pending 会在安全时补刷。 */
    var a = document.activeElement;
    if (a && (a.tagName === 'TEXTAREA' || a.isContentEditable)) return false;
    if (document.querySelector('.modal-mask, .modal--default, .modal-container, #onlyoffice, .onlyoffice')) return false;
    return true;
  }
  /* 只用 location.reload()。NC35 的 OCA.Files.App.fileList.reload() 是遗留接口，
     实测调用后不会重新拉 REPORT，却会被当成刷新成功，导致整页刷新被静默吞掉。 */
  function doRefresh(src) {
    if (busy) { ping('block:busy:' + src); return false; }
    if (Date.now() - lastReload < 6000) { ping('block:cooldown:' + src); return false; }
    if (!pageOk()) { ping('block:page:' + src); return false; }
    if (!safeNow()) { ping('block:safe:' + src); return false; }
    busy = true; lastReload = Date.now(); pending = false;
    ping('reload:' + src);
    try { location.reload(); } catch (e) { busy = false; }
    return true;
  }
  function requestRefresh(src) {
    if (!pageOk() || busy) return;
    pending = true;
    ping('request:' + src);
    doRefresh(src);
  }
  function check(src) {
    if (!pageOk() || busy) return;
    var x = new XMLHttpRequest();
    x.open('GET', '/ocs/v2.php/apps/files_sharing/api/v1/shares?shared_with_me=true&format=json', true);
    x.setRequestHeader('OCS-APIRequest', 'true');
    x.setRequestHeader('Accept', 'application/json');
    x.onload = function () {
      if (x.status !== 200) return;
      try {
        var j = JSON.parse(x.responseText), d = (j && j.ocs && j.ocs.data) || [];
        var arr = Object.prototype.toString.call(d) === '[object Array]'
          ? d : Object.keys(d).map(function (k) { return d[k]; });
        var ids = [], i, n;
        for (i = 0; i < arr.length; i++) {
          n = parseInt(arr[i] && arr[i].id, 10);
          if (n) ids.push(n);
        }
        var s = ids.length + ':' + Math.max.apply(Math, ids.concat([0]));
        if (sig === null) { sig = s; return; }
        if (s !== sig) { sig = s; requestRefresh('ocs'); }
      } catch (e) {}
    };
    x.send();
  }
  /* 事件驱动：notify_push 消息一到就处理；若 ws 在本脚本之前建立则靠 3s OCS 兜底 */
  try {
    var N = window.WebSocket;
    if (N) {
      var W = function (u, p) {
        var ws = (p === undefined) ? new N(u) : new N(u, p);
        try {
          if (String(u).indexOf('/push/') !== -1) {
            ws.addEventListener('message', function (ev) {
              var s = '';
              try { s = String((ev && ev.data) || ''); } catch (e) {}
              if (/share|approval|文件|共享/i.test(s) || s === '') {
                setTimeout(function () { requestRefresh('ws'); }, 250);
              } else {
                setTimeout(function () { check('ws'); }, 250);
              }
            });
          }
        } catch (e) {}
        return ws;
      };
      W.prototype = N.prototype;
      ['CONNECTING', 'OPEN', 'CLOSING', 'CLOSED'].forEach(function (k) { W[k] = N[k]; });
      window.WebSocket = W;
    }
  } catch (e) {}
  function tick() {
    if (pending) doRefresh('pending');
    check('tick');
  }
  function start() { check('start'); setInterval(tick, 3000); }
  document.addEventListener('visibilitychange', function () {
    if (!document.hidden) setTimeout(function () { if (pending) doRefresh('visible'); check('visible'); }, 300);
  });
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', start);
  } else { start(); }
})();
FP_JS_EOF

  if ! docker exec "$CT" grep -q '__ncFilePushRTv2' "$SCRIPT" 2>/dev/null; then
    :
    rollback_fp
    return
  fi

  cat >> "$CONF" <<'FP_APACHE_EOF'
# >>> filepush realtime (7-deploy-ai.sh) >>>
# HTML 页面不 gzip，mod_substitute 才能替换；静态 JS/CSS 仍正常压缩。
# 实测：本环境 text/html 的 gzip 由 PHP 层按 Accept-Encoding 输出，
# 只设 no-gzip 环境变量拦不住，必须把这个请求头摘掉。
SetEnvIfNoCase Request_URI "^/(index\.php/)?(apps|login)" no-gzip=1
RequestHeader unset Accept-Encoding env=no-gzip
Alias /nc-filepush-rt.js /tmp/nc-filepush-rt.js
<Location "/nc-filepush-rt.js">
    Require all granted
    ForceType application/javascript
    Header set Cache-Control "no-store, no-cache, must-revalidate, max-age=0"
    Header unset ETag
</Location>
AddOutputFilterByType SUBSTITUTE text/html
# 两个必须同时满足，否则浏览器一个请求都不会发：
#   ① CSP 是 script-src-elem 'strict-dynamic' 'nonce-xxx'，裸插 <script> 会被拦；
#      用 $2 复用 core-common.js 标签的 nonce 才放行。
#   ② 必须匹配到 core-common.js 标签的闭合 </script> 之后再插！若插在开标签后，
#      注入内容会被当成该 <script> 的 raw-text 内联文本（external src 的内联内容
#      被忽略），浏览器根本不会解析成新脚本——DOM 里看着有标签，其实从未加载。
Substitute "s|(<script[^>]*nonce=\"([^\"]+)\"[^>]*src=\"/dist/core-common\.js[^>]*></script>)|$1<script nonce=\"$2\" defer src=/nc-filepush-rt.js></script>|i"
# <<< filepush realtime <<<
FP_APACHE_EOF

  if ! sync_harp_conf_fp >/dev/null 2>&1; then
    :
    rollback_fp
    return
  fi

  body=$(docker exec "$CT" curl -s -m 8 "http://127.0.0.1$URL" 2>/dev/null | tr -d '\r')
  # 必须带 gzip 校验：浏览器一定发 Accept-Encoding: gzip，压缩过的 HTML 注入不到
  html=$(docker exec "$CT" curl -s -m 10 -H 'Accept-Encoding: gzip' \
         http://127.0.0.1/index.php/login 2>/dev/null | tr -d '\r')
  # 注入标签必须带与页面脚本相同的 nonce，否则 CSP 会让浏览器静默拦下
  n_core=$(printf '%s' "$html" | grep -o '<script[^>]*core-common\.js[^>]*>' | grep -o 'nonce="[^"]*"' | head -1)
  n_inj=$(printf '%s' "$html" | grep -o '<script[^>]*nc-filepush-rt\.js[^>]*>' | grep -o 'nonce="[^"]*"' | head -1)
  # 必须在闭合 </script> 之后，否则会被当成上一个 script 的 raw text 永远不加载
  seq_ok=$(printf '%s' "$html" | grep -c 'core-common\.js[^>]*></script><script[^>]*nc-filepush-rt\.js' || true)
  if printf '%s' "$body" | grep -q '__ncFilePushRTv2' && \
     printf '%s' "$html" | grep -q "$URL" && \
     [[ -n $n_core && $n_core == "$n_inj" && ${seq_ok:-0} -ge 1 ]]; then
    :
  else
    :
    rollback_fp
    return
  fi
  # 本环境 core 完整性检查本来就有 EXTRA_FILE（exapps/context_chat_backend/*
  # 是 AppAPI ExApp 部署产物，属既有基线）；只关心真正的文件校验异常。
  # 该检查要对全部 core 文件逐字节哈希，实测 20-40 秒，结果不参与任何判断，
  # 默认跳过；需要复核时用 VERIFY_INTEGRITY=1 跑本脚本。
  if [[ ${VERIFY_INTEGRITY:-0} == 1 ]]; then
    ic=$(timeout 40 docker exec -u 33 "$CT" php occ integrity:check-core 2>/dev/null | tr -d '\r' | grep -iE 'INVALID_HASH|FILE_MISSING|core-common\.js' | head -3)
    :
  fi
  :
}

if [[ $NC_READY -eq 1 ]] || occ status 2>/dev/null | grep -q 'installed: true'; then
  install_notify_push
  install_filepush_realtime
else
  :
fi

echo "[INFO] Extension installation completed."
echo "[SUCCESS] Extension function installation completed."
:
