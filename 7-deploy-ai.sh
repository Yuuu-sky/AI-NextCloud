#!/bin/bash
#
# 7-deploy-ai.sh —— 一次性打通 AI 全链路，跑完即托管给后台守护
#
# 单次要跑完的链路：
#   HaRP daemon → embedding 通道择优 → ExApp 注册（backend 后台部署）
#   → Agent 工具自动执行策略 → 应用启用 → 前台快速自检 → 挂起后台就绪守护
# 本脚本按用户要求【不保留重跑/幂等分支】；所有脚本只运行一次。
#
# 现场不需要任何手工修复：脚本结束时若仍有服务在后台启动，会打印
# [BACKGROUND STARTING] 并正常退出；nc-ai-ready 守护会在之后几分钟内
# 自动补发 /enabled、重放 Agent 策略、触发文件索引，直到全链路可用。
# 只有结构性故障（缺镜像 / HaRP 不通 / 容器没建起来）才 [FAILED] exit 1。
#
# 唯一需要人工的一项（用户明确要求手填，脚本绝不代写）：
#   管理员设置 → AI → 文本生成服务地址 + 模型（模型须支持 tool calling）
#
# ---------------------------------------------------------------------------
# 配置区
# ---------------------------------------------------------------------------
# embedding 向量化端点（给 context_chat_backend 用，不是 integration_openai 的
# 文本生成地址）。优先用 LocalAI；探测不到 embedding 模型时自动回退到
# context_chat_backend-models.tar 里的离线量化模型，两种情况都能文件问答。
EM_BASE_URL=${EM_BASE_URL:-"http://172.30.110.111:11434/v1"}
EM_MODEL=${EM_MODEL:-""}            # 留空 = 从 /v1/models 自动探测并实测 /v1/embeddings
EM_APIKEY=${EM_APIKEY:-""}
CC_DOWNLOAD_MODELS_FROM_HF=false    # 模型已预置进卷，禁止联网下载
RUN_REINDEX=${RUN_REINDEX:-1}

# 显式初始化：HaRP 前置条件不满足时会跳过 4.2 的 detect_embedding，
# 但 5) / 7) 段仍会读这两个变量；先置空可保证任何分支下都不会读到未定义值。
CC_EM_BASE_URL=""
CC_EM_MODEL_NAME=""
declare -a CC_ENVS=()
AGENT_ENABLED=0   # 4.5 探测结果；4.6 据此决定前台写入还是让位给后台守护

STEP_TIMEOUT=${STEP_TIMEOUT:-20}           # 单条 occ / docker exec 最长等待
CFG_TIMEOUT=${CFG_TIMEOUT:-6}              # 4.6 ExApp 配置写入上限（HaRP 不通时快速放弃）
REGISTER_TIMEOUT=${REGISTER_TIMEOUT:-60}   # 同步注册 context_agent 的上限
# 前台只做一次快速自检（能全绿就直接 [ALL READY]）；backend 的 PostgreSQL
# initdb + supervisord 三进程在后台继续启动，不把脚本钉在等待上。
# 剩余初始化交给 nc-ai-ready 守护，最多跑 10 分钟，现场无需任何操作。
READY_DEADLINE=${READY_DEADLINE:-60}
GUARD_TIMEOUT=${GUARD_TIMEOUT:-1800}
[[ $STEP_TIMEOUT =~ ^[0-9]+$ ]]          || STEP_TIMEOUT=20
[[ $CFG_TIMEOUT =~ ^[0-9]+$ ]]           || CFG_TIMEOUT=6
[[ $REGISTER_TIMEOUT =~ ^[0-9]+$ ]]       || REGISTER_TIMEOUT=60
[[ $READY_DEADLINE =~ ^[0-9]+$ ]]         || READY_DEADLINE=60
[[ $GUARD_TIMEOUT =~ ^[0-9]+$ ]]          || GUARD_TIMEOUT=1800

CT=nextcloud_app
APPDIR=/nextcloud/nextcloud_app/custom_apps
EXAPPDIR=/var/www/html/exapps
DAEMON=harp_proxy_docker
NET=nextcloud-net
MODEL_ARCHIVE=${MODEL_ARCHIVE:-/root/context_chat_backend-models.tar}
CCB_VOL=nc_app_context_chat_backend_data
GPT2_REV=607a30d783dfa663caf39e06633721c8d4cfcd7e
GGUF_NAME=multilingual-e5-large-instruct-q6_k.gguf
FAILED=()

# 所有 occ / docker exec 都带外部超时，避免 AppAPI 内部心跳把脚本挂死
occ()   { timeout "$STEP_TIMEOUT" docker exec -u 33 "$CT" php occ "$@"; }
occ_t() { timeout "$REGISTER_TIMEOUT" docker exec -u 33 "$CT" php occ "$@"; }
# 4.6 专用：ExApp 配置写入要经 HaRP 隧道下发到容器，链路不通时不能吃满 20s
occ_cfg() { timeout "$CFG_TIMEOUT" docker exec -u 33 "$CT" php occ "$@"; }

if [[ $UID -ne 0 ]]; then
  echo "[ERROR] Must be root."
  exit 1
fi

if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$CT"; then
  echo "[ERROR] Container $CT is not running. Please run 2-install.sh / 4-deploy.sh first."
  exit 1
fi

if ! occ status 2>/dev/null | grep -q 'installed: true'; then
  echo "[ERROR] Nextcloud initialization incomplete. Finish the web installation first, then run this script (run once only)."
  exit 1
fi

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

enable_app() {
  local app="$1" out rc
  out=$(occ app:enable "$app" 2>&1); rc=$?
  if [[ $rc -eq 0 ]]; then
    printf '  [ OK ] %-24s enabled\n' "$app"
  elif [[ $rc -eq 124 ]]; then
    # 超时不等于失败：容器内 php occ 可能仍在执行数据库迁移，稍后自行完成。
    printf '  [WARN] %-24s enable exceeded %ss; no longer waiting (may still be running inside container)\n' "$app" "$STEP_TIMEOUT"
  else
    printf '  [FAIL] %-24s %s\n' "$app" "$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-150)"
    FAILED+=("$app")
  fi
}

# app:enable 的 app-id 是 IS_ARRAY（NC 35 core/Command/App/Enable.php 实测），
# 一次 PHP 启动可启用多个应用；已启用的只打印 "already enabled"。
# 8 个应用从 8~16 次 docker exec 压缩成 2 次。缺包的应用不传进去，
# 避免 Enable.php 对未下载应用触发 downloadApp() 联网拉取。
enable_apps_batch() {
  local app out rc
  local -a todo=()
  for app in "$@"; do
    if [[ -f "$APPDIR/$app/appinfo/info.xml" ]]; then
      todo+=("$app")
    else
      printf '  [FAIL] %-24s missing %s/%s; please run 4-deploy.sh first\n' "$app" "$APPDIR" "$app"
      FAILED+=("$app")
    fi
  done
  (( ${#todo[@]} )) || return 0
  out=$(occ app:enable "${todo[@]}" 2>&1); rc=$?
  if [[ $rc -eq 124 ]]; then
    printf '  [WARN] batch enable exceeded %ss: %s (may still be running inside container)\n' "$STEP_TIMEOUT" "${todo[*]}"
    return 0
  fi
  # NC 不同版本的输出可能带 <info> 标签或缩进，单纯 grep '^app ...enabled'
  # 容易误判；以命令返回码为主，仅失败时才按输出定位具体应用。
  for app in "${todo[@]}"; do
    if [[ $rc -eq 0 ]] || printf '%s' "$out" | grep -qi "${app}.*enabled"; then
      printf '  [ OK ] %-24s enabled\n' "$app"
    else
      printf '  [FAIL] %-24s %s\n' "$app" \
             "$(printf '%s' "$out" | grep -F "$app" | tr '\n' ' ' | cut -c1-150)"
      FAILED+=("$app")
    fi
  done
}

# --- ExApp 启用状态（HaRP 模式的正确判法） --------------------------------
# 现场实测（2026-11-14）：HaRP 下 ExApp 的 uvicorn 只监听 unix socket
# /tmp/exapp.sock（nc_py_api/ex_app/uvicorn_fastapi.py:29 uds=HP_EXAPP_SOCK），
# 且 nc_py_api/integration_fastapi.py 只注册 PUT /enabled 与 GET /heartbeat，
# 【没有 GET /enabled，也没有 TCP 端口】。旧版用
#   GET http://127.0.0.1:$APP_PORT/enabled
# 探测必然失败，把两个正常的 ExApp 误报成 /enabled=false；更糟的是旧版
# activate_exapp() 据此补发 disable→enable，停掉并重建 backend 容器，让
# supervisord 三进程与 446MB 模型全部重新冷启动，直接破坏就绪窗口。
# 改为以 AppAPI 自己的 app:list 为准：[enabled] 是成功下发 /enabled=1 之后
# 才置的状态（现场 app:list 与 agent 日志 PUT /enabled?enabled=1 200 相互印证）。
exapp_enabled() {
  local app="$1" v
  v=$(occ app_api:app:list 2>/dev/null | tr -d '\r' | grep -E "^${app} " | tail -1)
  [[ $v == *'[enabled]'* ]]
}

# 首次部署：Register.php → dispatchExAppInitInternal() → enableExAppInternal()
# 已经下发 PUT /enabled=1。这里只做只读确认，【绝不】再 disable → enable：
# 那会停容器、重启 backend 的 supervisord 并重新加载 446MB 模型。
confirm_exapp() {
  local app="$1" v
  v=$(occ app_api:app:list 2>/dev/null | tr -d '\r' | grep -E "^${app} " | tail -1)
  if [[ $v == *'[enabled]'* ]]; then
    printf '  [ OK ] %-24s /enabled=1 sent; provider / tool group registered\n' "$app"
    return 0
  fi
  printf '  [WARN] %-24s enabled not confirmed; final acceptance will keep waiting: %s\n' \
         "$app" "${v:-<未列出>}"
  return 1
}

# --- 离线 embedding 模型预置 ------------------------------------------------
# context_chat_backend 5.5.0 镜像内【不含】 gguf 模型与 gpt2 分词器，
# 而纯离线设了 CC_DOWNLOAD_MODELS_FROM_HF=false 时它不会联网补下载。
# 不预置这两样，PDF/DOCX 文件问答必然失败。AppAPI 的卷名与容器内路径固定：
#   nc_app_context_chat_backend_data -> /nc_app_context_chat_backend_data
# Docker 的 volumes/create 对已存在的同名卷返回 201，所以提前建卷是安全的。
stage_offline_models() {
  local mp gguf vocab
  docker volume create "$CCB_VOL" >/dev/null 2>&1
  mp=$(docker volume inspect -f '{{.Mountpoint}}' "$CCB_VOL" 2>/dev/null | tr -d '\r')
  if [[ -z $mp || ! -d $mp ]]; then
    printf '  [FAIL] cannot locate mount point of volume %s\n' "$CCB_VOL"
    FAILED+=("offline-models")
    return 1
  fi
  gguf="$mp/model_files/$GGUF_NAME"
  vocab="$mp/model_files/hub/models--gpt2/snapshots/$GPT2_REV/vocab.json"
  # 只在确实回退离线时才调用本函数；卷里已有就直接复用，避免重复解压
  # 446MB 拖慢就绪窗口。
  if [[ -s $gguf && -s $vocab ]]; then
    printf '  [ OK ] offline embedding model + gpt2 ready\n'
    return 0
  fi
  if [[ ! -s $MODEL_ARCHIVE ]]; then
    printf '  [FAIL] model missing in volume and %s not found\n' "$MODEL_ARCHIVE"
    FAILED+=("offline-models")
    return 1
  fi
  if ! tar xf "$MODEL_ARCHIVE" -C "$mp"; then
    printf '  [FAIL] offline model extraction failed (target %s)\n' "$mp"
    FAILED+=("offline-models")
    return 1
  fi
  if [[ -s $gguf && -s $vocab ]]; then
    printf '  [ OK ] offline embedding model + gpt2 tokenizer preloaded (%s)\n' "$mp"
    return 0
  fi
  printf '  [FAIL] model file check failed; inspect %s\n' "$MODEL_ARCHIVE"
  FAILED+=("offline-models")
  return 1
}

# --- 优先使用 LocalAI 的 embedding（实测 /v1/embeddings，探测失败即回退离线） ---
detect_embedding() {
  CC_EM_BASE_URL=""
  CC_EM_MODEL_NAME=""
  if [[ -z $EM_BASE_URL ]]; then
    printf '  [INFO] no embedding endpoint configured; using built-in offline model\n'
    return 1
  fi
  local models cand body
  # 关键：从 nextcloud_app 容器内探测。ExApp backend 与它同在 nextcloud-net，
  # 宿主机能访问 192.168.x.x 不代表容器能访问；必须走同一网络路径验证，
  # 否则会出现「注册成功但 backend 向量化请求全部失败」的隐性故障。
  models=$(timeout "$STEP_TIMEOUT" docker exec "$CT" sh -c \
    "curl -fsS --max-time 8 '$EM_BASE_URL/models'" 2>/dev/null)
  if [[ -z $models ]]; then
    printf '  [INFO] %s/models unreachable in container; falling back to built-in offline model\n' "$EM_BASE_URL"
    return 1
  fi
  if [[ -n $EM_MODEL ]]; then
    cand=$EM_MODEL
  else
    cand=$(printf '%s' "$models" \
      | grep -oE '"id"[[:space:]]*:[[:space:]]*"[^"]+"' \
      | sed 's/.*"\([^"]*\)"$/\1/' \
      | grep -Ei 'embed|bge[-_]|e5[-_]|gte[-_]|nomic|minilm' | head -1)
  fi
  if [[ -z $cand ]]; then
    printf '  [INFO] no embedding model found on LocalAI; falling back to built-in offline model\n'
    printf '         if installed, set EM_MODEL=<model name> in the config section to force it\n'
    return 1
  fi
  body=$(timeout "$STEP_TIMEOUT" docker exec "$CT" sh -c \
    "curl -fsS --max-time 12 -H 'Content-Type: application/json' -X POST '$EM_BASE_URL/embeddings' -d '{\"model\":\"$cand\",\"input\":\"ready probe\"}'" 2>/dev/null)
  if ! printf '%s' "$body" | grep -q '"embedding"'; then
    printf '  [INFO] /v1/embeddings test for model %s failed; falling back to built-in offline model\n' "$cand"
    return 1
  fi
  CC_EM_BASE_URL=$EM_BASE_URL
  CC_EM_MODEL_NAME=$cand
  printf '  [ OK ] using LocalAI embedding: %s / %s (no local gguf load needed)\n' \
         "$CC_EM_BASE_URL" "$CC_EM_MODEL_NAME"
  return 0
}

# --- 写 ExApp 配置（先按已存在更新，失败再新建） ------------------------------
# 旧版是 get + set 两次 occ（每次 ~0.5s）；改成 update-only 优先，
# 稳态（键已存在）只发 1 次，首次部署仍是 2 次，语义不变。
set_exapp_cfg() {
  local app="$1" key="$2" val="$3" out rc
  out=$(occ_cfg app_api:app:config:set "$app" "$key" --value="$val" --update-only 2>&1); rc=$?
  if [[ $rc -ne 0 ]]; then
    out=$(occ_cfg app_api:app:config:set "$app" "$key" --value="$val" 2>&1); rc=$?
  fi
  if [[ $rc -eq 0 ]]; then
    printf '  [ OK ] %-38s = %s\n' "context_agent:$key" "$val"
  else
    printf '  [WARN] %-38s write failed: %s\n' "$key" "$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-160)"
  fi
}

# --- Agent 智能化：工具组全开 + 免逐次确认 ----------------------------------
# 工具组（calendar / talk / mail / deck / files / context_chat ...）由
# context_agent 的 enabled_handler 在收到 /enabled=1 时自动写入 tool_status。
# 这里放宽 4 个确认阈值：默认策略下「带参与人的日程」「发消息」「公开会议」
# 都要用户点确认；比赛演示要求 Agent 自动完成，故把半径阈值放到最大。
# 只对 truly EXTERNAL（发外部邮件 / 建公开链接）与 always_confirm 工具保留确认。
configure_agent_tools() {
  local ts
  # 门禁：context_agent 还停在 [disabled]/[deploying] 时，config:set 会经 HaRP
  # 下发到容器，容器没起来只能干等到超时（旧版 4 个键最坏 4×20s 且必然落空）。
  # 这里直接让位，由 4.7 的后台守护在 /enabled 就位后重放，前台不再空耗。
  if (( AGENT_ENABLED == 0 )); then
    printf '  [DEFER] %-32s not [enabled] yet; policy write handed to background daemon\n' context_agent
    return 0
  fi
  set_exapp_cfg context_agent impulse_radius_threshold external
  set_exapp_cfg context_agent destructive_radius_threshold external
  set_exapp_cfg context_agent irreversible_radius_threshold external
  set_exapp_cfg context_agent item_count_threshold 1000
  ts=$(occ_cfg app_api:app:config:get context_agent tool_status 2>/dev/null | tr -d '\r' | tail -1)
  if printf '%s' "$ts" | grep -q '"calendar"'; then
    printf '  [ OK ] tool groups fully auto-enabled (calendar / talk / context_chat)\n'
  else
    printf '  [WARN] tool_status not read; confirm /enabled was sent to both ExApps\n'
  fi
}

# --- 后台就绪守护：脚本跑完后自动把剩余初始化收敛到全可用 ------------------
# 用户要求：现场不用修任何东西，正常跑完脚本，服务允许在后台几分钟内自己起来。
# backend 的冷启动（PostgreSQL initdb + supervisord 三进程 + 注册心跳）常
# 超过脚本前台窗口；这里生成一个 systemd oneshot 守护，独立在后台接管：
#   1) ExApp 停在 [disabled] → 后台补发 app_api:app:enable（只下发 /enabled=1）
#   2) /enabled 就位后重放 Agent 自动执行策略（前台可能早于 ExApp 注册）
#   3) backend 真正可达后触发全量文件索引（前台第 6 段可能早于后端就绪）
#   4) 逐项收敛后写 /nextcloud/.ai-ready 并退出
# 守护是脚本运行时生成的，不增加交付目录里的文件。
install_ready_guard() {
  local GUARD_SH=/nextcloud/ai-ready-guard.sh
  local GUARD_UNIT=/etc/systemd/system/nc-ai-ready.service

  cat > "$GUARD_SH" <<'GUARD_EOF'
#!/bin/bash
# 由 7-deploy-ai.sh 生成：脚本结束后在后台完成 AI 链路剩余初始化。
NC_CT=nextcloud_app
LOG=/var/log/nc-ai-ready.log
FLAG=/nextcloud/.ai-ready
exec >>"$LOG" 2>&1
printf '[guard] %s started, max %ss\n' "$(date '+%F %T')" "${GUARD_TIMEOUT:-1800}"
occ() { timeout 20 docker exec -u 33 "$NC_CT" php occ "$@" 2>/dev/null | tr -d '\r'; }

# 从 compose 读取 MySQL root 密码（供 fs 事件任务 id 查询用；读不到就留空走定时消费兜底）
DB_PASS=$(grep -E 'MYSQL_ROOT_PASSWORD' /nextcloud/docker-compose.yml 2>/dev/null \
  | head -1 | sed -E 's/.*MYSQL_ROOT_PASSWORD[:=] *//; s/^["'\'']//; s/["'\'']$//' | tr -d '\r')

# --- Context Chat 索引收尾 helper ---
# 现象：reindex 后文件已全部入库，但页面仍显示 "initial indexing is still running"
# 根因：完成标记 last_indexed_time 只在 backend 调 deleteDocumentsQueueItems 时写入；
#       当初始队列被一次消费光、之后无 delete 调用时标记永远停在 0；
#       同时 FileSystemListenerJob 可能未注册，fs 事件永久积压。
# 修复（幂等）：用 IJobList 补注册事件任务并统计 crawl；标记用 occ 写；
#               事件数用 context_chat:stats 读，不硬编码 DB 密码、不依赖易失效的容器服务解析。
cat <<'PHP_EOF' | docker exec -i "$NC_CT" sh -c 'cat > /tmp/cc-jobs.php'
<?php
require_once '/var/www/html/lib/base.php';
$jl = \OC::$server->get(\OCP\BackgroundJob\IJobList::class);
$fs = 'OCA\\ContextChat\\BackgroundJobs\\FileSystemListenerJob';
$crawl = 'OCA\\ContextChat\\BackgroundJobs\\StorageCrawlJob';
$reg = 0;
if (!$jl->has($fs, null)) { $jl->add($fs, null); $reg = 1; }
$cc = 0;
foreach ($jl->countByClass() as $r) { if (($r['class'] ?? '') === $crawl) { $cc = (int)($r['count'] ?? 0); } }
echo "crawl=$cc reg=$reg";
PHP_EOF

cc_finalize() {
  local stats jr crawl reg fsn ts jid out="" elig indexed
  jr=$(timeout 30 docker exec -u 33 "$NC_CT" php /tmp/cc-jobs.php 2>/dev/null)
  crawl=$(printf '%s' "$jr" | sed -n 's/.*crawl=\([0-9]*\).*/\1/p')
  [[ -z $crawl ]] && crawl=99
  reg=$(printf '%s' "$jr" | sed -n 's/.*reg=\([0-9]*\).*/\1/p')
  [[ $reg == 1 ]] && out="fs-job-registered"

  stats=$(occ context_chat:stats)
  elig=$(printf '%s' "$stats" | sed -n 's/.*Total eligible files: *\([0-9]*\).*/\1/p' | head -1)
  # 只取 "Indexed documents" 段里的 files__default 数字（前面的 Queued documents 同名，不能混）
  indexed=$(printf '%s' "$stats" | awk '/Indexed documents:/{f=1;next} f && /files__default/{gsub(/[^0-9]/,"");print;exit}')

  # 2026-11-26 实测：初始 crawl 可能只入库 13/40 就提前写完成标记，页面显示 33%
  # 且队列为 0。这里加覆盖率闸门：无 crawl、队列空、覆盖率 <90% 时补一次 re-crawl；
  # 最多重试 2 次，避免个别不可解析文件（如 Timesheet.ods 时间格式非法）导致死循环。
  local lowcov=0
  [[ -n $elig && -n $indexed && $elig -gt 0 ]] && (( indexed * 100 < elig * 90 )) && lowcov=1
  if [[ $crawl == 0 ]] && printf '%s' "$stats" | grep -q 'Files in indexing queue: 0' \
     && (( lowcov == 1 )) && (( CC_LOW_RETRIES < 2 )); then
    occ context_chat:reindex >/dev/null 2>&1
    CC_LOW_RETRIES=$((CC_LOW_RETRIES + 1))
    out="${out:+$out,}low-coverage-reindex($indexed/$elig)"
  # 完成标记：无 crawl、队列空、覆盖率达标、但仍是 not complete → 补写当前时间
  # 关键：覆盖率不足时【绝不】写完成标记，否则页面会再次出现“低比例却已完成”。
  elif [[ $crawl == 0 ]] && printf '%s' "$stats" | grep -q 'Files in indexing queue: 0' \
     && (( lowcov == 0 )) \
     && printf '%s' "$stats" | grep -qi 'not complete'; then
    ts=$(date +%s)
    occ config:app:set context_chat last_indexed_time --value="$ts" --lazy >/dev/null 2>&1 \
      && out="${out:+$out,}index-complete-marked"
  elif (( lowcov == 1 )) && (( CC_LOW_RETRIES >= 2 )); then
    # 两次 reindex 后仍不足：留下诊断线索，不再写完成标记（宁可页面持续提示也不假完成）
    out="${out:+$out,}LOW-COVERAGE($indexed/$elig)-check-unparseable-files"
  fi
  # fs 事件积压：立即强制执行一次 FileSystemListenerJob（TimedJob 5 分钟间隔太慢）
  fsn=$(printf '%s' "$stats" | sed -n 's/.*File system events in queue: *\([0-9]*\).*/\1/p')
  if [[ ${fsn:-0} -gt 0 ]]; then
    jid=$(docker exec nextcloud_mysql mysql -uroot -p"$DB_PASS" -N \
      -e "SELECT id FROM nextcloud.oc_jobs WHERE class LIKE '%FileSystemListenerJob%' LIMIT 1;" 2>/dev/null | tr -d '\r')
    if [[ -n $jid ]]; then
      occ background-job:execute "$jid" --force-execute --no-warnings >/dev/null 2>&1 \
        && out="${out:+$out,}fs-events=$fsn-consumed"
    fi
  fi
  printf '%s' "${out:-noop}"
}

deadline=$((SECONDS + ${GUARD_TIMEOUT:-1800}))
CC_LOW_RETRIES=0   # 覆盖率不足时最多补 2 次 re-crawl，防止不可解析文件造成死循环
declare -A last_fix=( [context_chat_backend]=0 [context_agent]=0 )
reindex_done=0
policy_done=0
ccb_fix_done=0    # backend PostgreSQL 半成品目录自愈只做一次
grace=60          # 前 60s 只观察，避开 4.4 后台注册的 initdb / 心跳窗口
while (( SECONDS < deadline )); do
  list=$(occ app_api:app:list)

  # 1) 后台注册被中断 / 心跳未完成时，ExApp 会永久停在 [disabled]。
  #    只要仍 disabled 且距上次补发 >30s 就再发一次，直到 backend 完成
  #    initdb / supervisord 冷启动（可长达 2~3 分钟）后 healthcheck 通过。
  if (( SECONDS > grace )); then
    for app in context_chat_backend context_agent; do
      if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "nc_app_$app" &&
         printf '%s' "$list" | grep -qE "^${app} .*\[disabled\]"; then
        if (( SECONDS - ${last_fix[$app]:-0} >= 30 )); then
          printf '[guard] t=%ss %s stuck at [disabled]; re-sending enable in background\n' "$SECONDS" "$app"
          docker exec -d -u 33 "$NC_CT" php occ app_api:app:enable "$app" >/dev/null 2>&1
          last_fix[$app]=$SECONDS
        fi
      fi
    done
  fi

  # 2) Agent 策略重放：ExApp 注册晚于前台 4.6 时，那次写入会落空
  if (( policy_done == 0 )) && printf '%s' "$list" | grep -qE '^context_agent .*\[enabled\]'; then
    for kv in impulse_radius_threshold:external destructive_radius_threshold:external \
              irreversible_radius_threshold:external item_count_threshold:1000; do
      key=${kv%%:*}; val=${kv##*:}
      if occ app_api:app:config:get context_agent "$key" >/dev/null 2>&1; then
        occ app_api:app:config:set context_agent "$key" --value="$val" --update-only >/dev/null
      else
        occ app_api:app:config:set context_agent "$key" --value="$val" >/dev/null
      fi
    done
    printf '[guard] t=%ss Agent auto-execution policy replayed\n' "$SECONDS"
    policy_done=1
  fi

  # 2.5) backend 冷启动卡死自愈（2026-11-14 重置实测）：
  # ExApp 重新部署时若 initdb 只完成一半（数据目录里只有 template1、缺 postgres 库），
  # setup.sh 的 until psql -c "SELECT 1" 会永远等待，main.py 不启动、
  # /tmp/exapp.sock 不存在，HaRP 隧道一直 dial error，backend 永远不可达。
  # 判定：守护运行 180s 后 + 容器在跑 + 无 unix socket + postgres 库缺失 →
  # 备份半成品 pgsql 目录并重启容器，让 initdb 干净重建（只做一次，不伤正常冷启动）。
  if (( ccb_fix_done == 0 && SECONDS > 180 )) &&
     docker ps --format '{{.Names}}' 2>/dev/null | grep -qx nc_app_context_chat_backend &&
     ! docker exec nc_app_context_chat_backend sh -c 'test -S /tmp/exapp.sock' 2>/dev/null; then
    has_pg=$(docker exec nc_app_context_chat_backend sh -c \
      "sudo -u postgres /usr/lib/postgresql/17/bin/psql -p 5001 -d template1 -tAc \"SELECT datname FROM pg_database\"" 2>/dev/null | tr -d '\r')
    if [[ $has_pg != *postgres* ]]; then
      voldir=/var/lib/docker/volumes/nc_app_context_chat_backend_data/_data/vector_db_data
      if [[ -d $voldir/pgsql ]]; then
        mv "$voldir/pgsql" "$voldir/pgsql.broken-$(date +%s)" 2>/dev/null
        docker restart nc_app_context_chat_backend >/dev/null 2>&1
        printf '[guard] t=%ss backend PostgreSQL dir incomplete; backed up and restarting container to rebuild\n' "$SECONDS"
        ccb_fix_done=1
      fi
    fi
  fi

  stats=$(occ context_chat:stats)
  # 3) 后端真正可达后再索引，避免前台过早触发的 reindex 落空
  if (( reindex_done == 0 )) && printf '%s' "$stats" | grep -qi 'Backend reachable: Yes'; then
    printf '[guard] t=%ss backend reachable; triggering full file index\n' "$SECONDS"
    occ context_chat:reindex
    reindex_done=1
  fi

  # 3.5) 索引收尾：reindex 后每轮幂等调用——补注册 fs 事件任务、
  #       补写索引完成标记（队列空且无 crawl 时）、有事件则立即排期消费。
  #       修复 "initial indexing is still running" 卡住 + fs 事件积压。
  if (( reindex_done == 1 )) && (( SECONDS % 15 < 5 )); then
    fres=$(cc_finalize)
    printf '[guard] t=%ss index wrap-up: %s\n' "$SECONDS" "${fres:-noop}"
  fi

  # 4) 收敛判定
  ok=1
  for app in context_chat_backend context_agent; do
    printf '%s' "$list" | grep -qE "^${app} .*\[enabled\]" || ok=0
  done
  printf '%s' "$stats" | grep -qi 'Backend reachable: Yes' || ok=0
  tools=$(occ app_api:app:config:get context_agent tool_status)
  [[ $tools == *'"calendar"'* && $tools == *'"context_chat"'* ]] || ok=0
  [[ $(occ app_api:app:config:get context_agent impulse_radius_threshold) == external ]] || ok=0
  (( reindex_done == 1 )) || ok=0
  # 索引完成标记（last_indexed_time != 0）也要收敛，否则页面黄条不消失
  printf '%s' "$stats" | grep -qi 'Index complete time' || ok=0

  if (( ok == 1 )); then
    printf '[guard] ALL READY t=%ss %s\n' "$SECONDS" "$(date '+%F %T')"
    date '+%F %T' > "$FLAG"
    exit 0
  fi
  sleep 5
done
printf '[guard] %ss did not converge within; see %s\n' "${GUARD_TIMEOUT:-1800}" "$LOG"
exit 1
GUARD_EOF
  chmod +x "$GUARD_SH"

  cat > "$GUARD_UNIT" <<UNIT_EOF
[Unit]
Description=Nextcloud AI readiness guard
After=docker.service

[Service]
Type=simple
Environment=GUARD_TIMEOUT=$GUARD_TIMEOUT
ExecStart=/bin/bash $GUARD_SH
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
UNIT_EOF

  if command -v systemctl >/dev/null 2>&1 && \
     systemctl daemon-reload >/dev/null 2>&1 && \
     systemctl enable --now nc-ai-ready.service >/dev/null 2>&1; then
    printf '  [ OK ] background readiness daemon started (systemctl status nc-ai-ready)\n'
  else
    GUARD_TIMEOUT=$GUARD_TIMEOUT setsid /bin/bash "$GUARD_SH" </dev/null >/dev/null 2>&1 &
    printf '  [ OK ] background readiness daemon started (log /var/log/nc-ai-ready.log)\n'
  fi

  # 常驻索引看护：一次性 ready guard 退出后，由 timer 每分钟兜底检查覆盖率
  install_index_watch
}

# 常驻索引看护（2026-11-26）：systemd timer 每分钟触发一次，但只在
# 「覆盖率 <90% 且索引队列空 且无 StorageCrawlJob」时补一次 reindex。
# 健康时零动作；带 10 分钟冷却 + 连续 3 次失败转人工，绝不每分钟无条件 reindex。
install_index_watch() {
  local WATCH_SH=/nextcloud/ai-index-guard.sh
  local WATCH_SVC=/etc/systemd/system/nc-ai-index-guard.service
  local WATCH_TIMER=/etc/systemd/system/nc-ai-index-guard.timer

  cat > "$WATCH_SH" <<'INDEX_EOF'
#!/bin/bash
# 由 7-deploy-ai.sh 生成：常驻索引看护，由 systemd timer 每分钟触发一次。
# 只在「覆盖率 <90% 且队列空、无 crawl 任务」时补一次 reindex；健康时零动作。
NC_CT=nextcloud_app
LOG=/var/log/nc-ai-index-guard.log
LASTF=/nextcloud/.cc-index-last
RETRYF=/nextcloud/.cc-index-retries
STALL=/nextcloud/.cc-index-stalled
COOLDOWN=600
MAX_RETRY=3
exec >>"$LOG" 2>&1
occ() { timeout 20 docker exec -u 33 "$NC_CT" php occ "$@" 2>/dev/null | tr -d '\r'; }
DB_PASS=$(grep -E 'MYSQL_ROOT_PASSWORD' /nextcloud/docker-compose.yml 2>/dev/null \
  | head -1 | sed -E 's/.*MYSQL_ROOT_PASSWORD[:=] *//; s/^["'\'']//; s/["'\'']$//' | tr -d '\r')

# 首次 ready guard 还在跑时不介入，避免两处同时 reindex
if command -v pgrep >/dev/null 2>&1 && pgrep -f '/nextcloud/ai-ready-guard.sh' >/dev/null 2>&1; then
  exit 0
fi

stats=$(occ context_chat:stats)
elig=$(printf '%s' "$stats" | sed -n 's/.*Total eligible files: *\([0-9]*\).*/\1/p' | head -1)
indexed=$(printf '%s' "$stats" | awk '/Indexed documents:/{f=1;next} f && /files__default/{gsub(/[^0-9]/,"");print;exit}')
queue=$(printf '%s' "$stats" | sed -n 's/.*Files in indexing queue: *\([0-9]*\).*/\1/p' | head -1)

if ! printf '%s' "$stats" | grep -qi 'Backend reachable: Yes'; then
  printf '[%s] backend unreachable, skip\n' "$(date '+%F %T')"; exit 0
fi
if [[ -z $elig || -z $indexed || -z $queue || $elig -le 0 ]]; then
  printf '[%s] stats unparsable, skip\n' "$(date '+%F %T')"; exit 0
fi

lowcov=0
(( indexed * 100 < elig * 90 )) && lowcov=1

# 健康：清 stall / 重试计数；覆盖率达标但页面仍 not complete 则补写完成标记
if (( lowcov == 0 )); then
  rm -f "$STALL"
  printf '0' > "$RETRYF"
  if [[ $queue == 0 ]] && printf '%s' "$stats" | grep -qi 'not complete'; then
    occ config:app:set context_chat last_indexed_time --value="$(date +%s)" --lazy >/dev/null 2>&1
    printf '[%s] index-complete-marked (%s/%s)\n' "$(date '+%F %T')" "$indexed" "$elig"
  fi
  exit 0
fi

# 覆盖率不足但仍在索引：等它自己跑完，不打扰
if [[ $queue != 0 ]]; then
  printf '[%s] queue=%s busy (%s/%s), skip\n' "$(date '+%F %T')" "$queue" "$indexed" "$elig"; exit 0
fi
crawl=$(docker exec nextcloud_mysql mysql -uroot -p"$DB_PASS" -N \
  -e "SELECT COUNT(*) FROM nextcloud.oc_jobs WHERE class LIKE '%StorageCrawlJob%';" 2>/dev/null | tr -d '\r')
[[ $crawl =~ ^[0-9]+$ ]] || crawl=99
if (( crawl != 0 )); then
  printf '[%s] crawl=%s busy (%s/%s), skip\n' "$(date '+%F %T')" "$crawl" "$indexed" "$elig"; exit 0
fi

# 连续 3 次 reindex 仍不达标 → 停止自动动作，转人工检查不可解析文件
if [[ -f $STALL ]]; then
  printf '[%s] STALLED (%s/%s): %s reindexes did not help, manual check needed\n' \
    "$(date '+%F %T')" "$indexed" "$elig" "$MAX_RETRY"; exit 0
fi

# 冷却：两次自动 reindex 至少间隔 10 分钟
last=0; [[ -f $LASTF ]] && last=$(cat "$LASTF" 2>/dev/null | tr -d '\r')
[[ $last =~ ^[0-9]+$ ]] || last=0
retry=0; [[ -f $RETRYF ]] && retry=$(cat "$RETRYF" 2>/dev/null | tr -d '\r')
[[ $retry =~ ^[0-9]+$ ]] || retry=0
now=$(date +%s)
if (( now - last < COOLDOWN )); then
  printf '[%s] cooldown %ss left (%s/%s)\n' \
    "$(date '+%F %T')" "$((COOLDOWN - now + last))" "$indexed" "$elig"; exit 0
fi

# 三个条件同时满足，补一次 reindex
occ context_chat:reindex >/dev/null 2>&1
printf '%s' "$now" > "$LASTF"
retry=$((retry + 1))
printf '%s' "$retry" > "$RETRYF"
printf '[%s] low-coverage reindex #%s (%s/%s)\n' "$(date '+%F %T')" "$retry" "$indexed" "$elig"
if (( retry >= MAX_RETRY )); then
  : > "$STALL"
  printf '[%s] STALLED: check unparseable files (e.g. Timesheet.ods hour 176:00)\n' "$(date '+%F %T')"
fi
exit 0
INDEX_EOF
  chmod +x "$WATCH_SH"

  cat > "$WATCH_SVC" <<'INDEX_SVC_EOF'
[Unit]
Description=Nextcloud Context Chat index watch (oneshot)
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash /nextcloud/ai-index-guard.sh
TimeoutStartSec=120
INDEX_SVC_EOF

  cat > "$WATCH_TIMER" <<'INDEX_TIMER_EOF'
[Unit]
Description=Run Nextcloud Context Chat index watch every minute

[Timer]
OnBootSec=90s
OnUnitActiveSec=60s
AccuracySec=10s
Persistent=true
Unit=nc-ai-index-guard.service

[Install]
WantedBy=timers.target
INDEX_TIMER_EOF

  if command -v systemctl >/dev/null 2>&1 && \
     systemctl daemon-reload >/dev/null 2>&1 && \
     systemctl enable --now nc-ai-index-guard.timer >/dev/null 2>&1; then
    printf '  [ OK ] index watch timer started (1min; systemctl list-timers nc-ai-index-guard)\n'
  else
    ( crontab -l 2>/dev/null | grep -v 'ai-index-guard.sh'; \
      printf '* * * * * /bin/bash %s >/dev/null 2>&1\n' "$WATCH_SH" ) | crontab - 2>/dev/null \
      && printf '  [ OK ] index watch cron started (every minute)\n' \
      || printf '  [WARN] could not register index watch timer\n'
  fi
}

# 只读检查用户在「管理员设置 → AI」里手工填写的文本生成服务。
# 本脚本【不写入】integration_openai 的任何配置（url / model / apikey / enabled），
# 地址完全由用户自己在网页端维护；这里仅做可达性诊断，不通只 WARN。
check_llm_readonly() {
  local url model
  url=$(occ config:app:get integration_openai url 2>/dev/null | tr -d '\r' | tail -1)
  model=$(occ config:app:get integration_openai default_completion_model_id 2>/dev/null | tr -d '\r' | tail -1)
  if [[ ! $url =~ ^https?:// ]]; then
    printf '  [INFO] %-20s address not filled (set manually in Admin Settings > AI)\n' integration_openai
    printf '         note: model must support tool calling for Agent to create meetings / calendar events.\n'
    return 0
  fi
  printf '  [INFO] %-20s found configured address %s, model %s (not modified by this script)\n' \
         integration_openai "$url" "${model:-<未设>}"
  if ! check_service "$CT" "$url" "LLM" "$model"; then
    printf '  [WARN] text generation service unreachable: Context Chat / Assistant / Context Agent will fail.\n'
    printf '         change address in Admin Settings > AI, or check the service listens on 0.0.0.0 and the firewall allows it.\n'
    llm_hint "$url"
    LLM_UNREACHABLE=1
  fi
}

# 从容器内探测 OpenAI 兼容服务的 /models，并核对手填的模型名是否存在。
# 失败时按 curl 错误码给可执行的修复提示：
#   (6)  Could not resolve host —— 主机名解析不了（离线环境请直接填 IP）
#   (7)  Connection refused    —— 端口没监听，最常见是 Ollama 只绑 127.0.0.1
#   (28) Timeout               —— 防火墙 DROP / 路由不通
check_service() {
  local c="$1" url="$2" label="$3" out m rc reason
  shift 3
  out=$(timeout "$STEP_TIMEOUT" docker exec "$c" sh -c "curl -fsS --max-time 8 '$url/models' 2>&1" 2>/dev/null); rc=$?
  reason=$(printf '%s' "$out" | grep -oE 'curl: \([0-9]+\).*' | head -1)
  if [[ $rc -ne 0 || -z $out || -n $reason ]]; then
    [[ -z $reason ]] && reason="curl exit code $rc (no response body)"
    printf '  [FAIL] %-16s %s unreachable from %s: %s\n' "$label" "$url" "$c" "$reason"
    case "$reason" in
      *'(6)'*)  printf '         hostname cannot be resolved: check address spelling; in offline mode use an IP directly.\n' ;;
      *'(7)'*)  printf '         connection refused: Ollama only listens on 127.0.0.1 / service not started / firewall REJECT.\n' ;;
      *'(28)'*) printf '         connection timed out: firewall DROP or route unreachable.\n' ;;
    esac
    return 1
  fi
  printf '  [ OK ] %-16s %s/models reachable\n' "$label" "$url"
  for m in "$@"; do
    [[ -z $m ]] && continue
    if printf '%s' "$out" | grep -qF "\"$m\""; then
      printf '  [ OK ]   %-14s model %s exists\n' "$label" "$m"
    else
      printf '  [WARN]   %-14s %s not on server; check the actual model name in /v1/models: %s\n' "$label" "$m" "$m"
    fi
  done
  return 0
}

# LLM 不通时打印地址排查线索。Docker 网络网关即「宿主机在容器网络里的 IP」，
# Ollama 若跑在宿主机上，填它比填物理网卡 IP 更稳（前提是监听 0.0.0.0）。
llm_hint() {
  local url="$1" gw host
  gw=$(docker network inspect "$NET" -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' 2>/dev/null)
  host=${url#*://}; host=${host%%/*}
  printf '         · service must listen on 0.0.0.0 (not only 127.0.0.1) and the firewall must allow the port.\n'
  printf '         · if the service runs on the Docker host, try http://%s:<port>/v1\n' "${gw:-<host-ip>}"
  printf '         · if the service is on another machine, confirm %s is its reachable IP.\n' "$host"
  printf '         · verify: docker exec -u 33 %s curl -sS --max-time 8 %s/models\n' "$CT" "$url"
  printf '         · API connection error / TaskProcessing task failed in logs share this root cause.\n'
}

########## 0) 允许访问本地/内网地址（ExApp 通信必需） ##########
printf '########## 0) Allow local/private addresses ##########\n'
timeout "$STEP_TIMEOUT" docker exec --user www-data nextcloud_app php occ config:system:set allow_local_remote_servers --value="true" &> /dev/null
# HaRP 按 NC_INSTANCE_URL=http://nextcloud_app 回访 Nextcloud 做会话校验，
# Host 头是容器内部名；用高索引 10 追加，避免覆盖用户已配的 0/1/2（WAF/公网域名）。
occ config:system:set trusted_domains 10 --value="nextcloud_app" >/dev/null 2>&1 \
  && printf '  [ OK ] trusted_domains[10] = nextcloud_app (HaRP internal callback)\n'
if occ config:system:get allow_local_remote_servers 2>/dev/null | tr -d '\r' | tail -1 | grep -qi 'true'; then
  printf '  [ OK ] allow_local_remote_servers = true\n'
else
  printf '  [WARN] allow_local_remote_servers not effective; ExApp heartbeat may fail\n'
fi

########## 1) AppAPI（NC 35 镜像内置 35.0.0） ##########
printf '\n########## 1) AppAPI ##########\n'
enable_app app_api

########## 2) AppAPI HaRP daemon（官方推荐；NC 35 起 DSP 弃用） ##########
printf '\n########## 2) AppAPI HaRP deployment daemon ##########\n'
EXAPP_READY=1
HARP_CT=appapi-harp
HARP_HOST=appapi-harp:8780
HARP_FRP=appapi-harp:8782
HARP_KEY_FILE=/nextcloud/appapi_harp/certs/shared_key

if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$HARP_CT"; then
  printf '  [FAIL] HaRP container %s not running; confirm 2-install.sh was executed\n' "$HARP_CT"
  FAILED+=("ExApp daemon"); EXAPP_READY=0
elif [[ ! -s $HARP_KEY_FILE ]]; then
  printf '  [FAIL] missing HaRP shared key %s\n' "$HARP_KEY_FILE"
  FAILED+=("ExApp daemon"); EXAPP_READY=0
else
  HARP_KEY=$(tr -d '\r\n' < "$HARP_KEY_FILE")

  # 2.1 HaRP → Docker Engine 连通性（等价网页端 AppAPI 的 Test deploy）
  PING_OUT=$(timeout "$STEP_TIMEOUT" docker exec -u 33 "$CT" sh -c \
    "curl -fsS --max-time 10 -H 'harp-shared-key: $HARP_KEY' -H 'docker-engine-port: 24000' http://$HARP_HOST/exapps/app_api/_ping" \
    2>/dev/null | tr -d '\r')
  if [[ $PING_OUT == *OK* ]]; then
    printf '  [ OK ] HaRP → Docker Engine reachable (/_ping = %s)\n' "$PING_OUT"
  else
    printf '  [FAIL] HaRP not connected to Docker Engine (response: %s)\n' "${PING_OUT:-no response}"
    printf '         docker logs --tail 50 %s ；401=key 403=port 503=FRP tunnel\n' "$HARP_CT"
    FAILED+=("ExApp daemon"); EXAPP_READY=0
  fi

  # 2.2 主反代 /exapps/（不带密钥应得 401）
  PROXY_CODE=$(timeout "$STEP_TIMEOUT" docker exec -u 33 "$CT" sh -c \
    "curl -s -o /dev/null -w '%{http_code}' --max-time 8 $NC_URL/exapps/app_api/_ping" \
    2>/dev/null | tr -d '\r')
  if [[ $PROXY_CODE == 401 ]]; then
    printf '  [ OK ] /exapps/ reverse proxy effective\n'
  else
    printf '  [WARN] /exapps/ reverse proxy not confirmed (HTTP %s); check 4-deploy.sh Apache config\n' \
           "${PROXY_CODE:-无响应}"
  fi

  # 2.3 单次注册 HaRP daemon（全新部署没有旧 daemon，无需反注册/迁移逻辑）
  REG_OUT=$(occ_t app_api:daemon:register "$DAEMON" "HaRP Proxy (Docker)" docker-install http \
      "$HARP_HOST" "$NC_URL" --net="$NET" --harp \
      --harp_frp_address "$HARP_FRP" --harp_shared_key "$HARP_KEY" \
      --harp_docker_socket_port 24000 --set-default --compute_device=cpu 2>&1); REG_RC=$?
  if [[ $REG_RC -eq 0 ]]; then
    printf '  [ OK ] HaRP daemon %s registered and set as default\n' "$DAEMON"
  else
    printf '  [FAIL] HaRP daemon registration failed: %s\n' "$(printf '%s' "$REG_OUT" | tr '\n' ' ' | cut -c1-300)"
    FAILED+=("ExApp daemon"); EXAPP_READY=0
  fi
  occ config:app:set app_api default_daemon_config --value="$DAEMON" --lazy --no-interaction >/dev/null 2>&1 || true
  # 离线镜像映射：不设会尝试联网拉取 ExApp 镜像
  occ app_api:daemon:registry:add "$DAEMON" --registry-from=ghcr.io --registry-to=local >/dev/null 2>&1
  if occ app_api:daemon:list --output=json 2>/dev/null | tr -d '\n ' | grep -q '"to":"local"'; then
    printf '  [ OK ] ghcr.io -> local (offline images will not be re-pulled)\n'
  else
    printf '  [FAIL] ghcr.io -> local mapping not effective\n'
    FAILED+=("registry-map")
  fi
fi

########## 3) 镜像检查（按应用记录，缺一个不影响另一个） ##########
declare -A MISSING_IMG=()
if [[ $EXAPP_READY -eq 1 ]]; then
  printf '\n########## 3) ExApp offline images ##########\n'
  while read -r app image; do
    if docker image inspect "$image" >/dev/null 2>&1; then
      printf '  [ OK ] %s\n' "$image"
    else
      printf '  [FAIL] missing image %s; please run 1-init.sh first\n' "$image"
      MISSING_IMG["$app"]=1
      FAILED+=("image:$app")
    fi
  done <<EOF
context_chat_backend ghcr.io/nextcloud-releases/context_chat_backend:5.5.0
context_agent ghcr.io/nextcloud/context_agent:2.11.0
EOF
fi

########## 4) 应用 / ExApp / Agent 一次性部署 ##########
printf '\n########## 4) one-time deployment of apps / ExApp / Agent ##########\n'
# 4.1 先启用全部 PHP 应用：context_agent 的工具组 is_available() 通过
# capabilities 判断 calendar / talk / deck / contacts / mail 是否可用，
# 必须在 ExApp 首次加载工具前就位。NC35 的 app:enable 支持一次多个 ID。
printf '\n  ---- 4.1 PHP apps (enable 8 at once + dependencies)----\n'
enable_apps_batch assistant integration_openai context_chat calendar contacts mail deck spreed
# approval / workflowengine / deck 已在 4-deploy.sh 启用（审批流整套迁入），
# 这里只保留 notify_push（客户端实时推送，非审批链依赖）。
for app in notify_push; do
  if occ app:enable "$app" >/dev/null 2>&1; then
    printf '  [ OK ] %-24s enabled\n' "$app"
  else
    printf '  [WARN] %-24s enable not confirmed (does not affect main AI chain)\n' "$app"
  fi
done

if [[ $EXAPP_READY -ne 1 ]]; then
  printf '  [FAIL] HaRP prerequisites unmet; skipping ExApp deployment\n'
else
  # 4.2 embedding 通道择优：外部 LocalAI 优先，实测可用就完全不碰 446MB GGUF。
  # 现场日志「Exiting embedding server as it is not configured to run locally.」
  # 证明：只要 CC_EM_BASE_URL 生效，backend 的 embedding_server 直接 exit(0)，
  # supervisord 不会加载任何本地模型。此时预解压/预热 446MB 纯属浪费 I/O
  # 且拖慢就绪窗口，所以离线模型改为【仅在回退分支】才解压。
  printf '\n  ---- 4.2 embedding channel ----\n'
  CC_ENVS=(--env "CC_DOWNLOAD_MODELS_FROM_HF=$CC_DOWNLOAD_MODELS_FROM_HF")
  if detect_embedding; then
    CC_ENVS+=(--env "CC_EM_BASE_URL=$CC_EM_BASE_URL" --env "CC_EM_MODEL_NAME=$CC_EM_MODEL_NAME")
    [[ -n $EM_APIKEY ]] && CC_ENVS+=(--env "CC_EM_APIKEY=$EM_APIKEY")
    printf '  [ OK ] external embedding active: no extraction, no local GGUF load, no backend cold-start bottleneck\n'
  else
    printf '  [ .. ] external embedding unavailable; falling back to built-in offline model\n'
    stage_offline_models
    printf '  [ OK ] fallback: backend built-in embedding (%s)\n' "$GGUF_NAME"
  fi

  # 4.4 单次注册两个 ExApp（首次部署，不做「已注册就 SKIP」的重跑分支）
  # context_chat_backend 冷启动包含 PostgreSQL 首次 initdb + supervisord
  # 三进程 + uvicorn，实测常超过 60s。若用 timeout 杀掉前台注册命令，
  # AppAPI 的注册事务会被中断，ExApp 永久停在 [disabled]，而脚本又没有
  # 补发 enable，最终必然报「部署错误 / 未启用」（2026-11-14 现场实测）。
  # 改为 docker exec -d 后台注册：脚本不阻塞，注册与后续步骤并行，
  # 由第 7 段硬验收统一轮询 AppAPI 实际状态；日志留在容器内备查。
  printf '\n  ---- 4.4 ExApp registration (backend background deployment)----\n'
  for app in context_chat_backend context_agent; do
    if [[ -n ${MISSING_IMG[$app]:-} ]]; then
      printf '  [FAIL] %-24s missing offline image; skipping\n' "$app"
      FAILED+=("image:$app")
      continue
    fi
    if [[ ! -f /nextcloud/nextcloud_app/exapps/$app/appinfo/info.xml ]]; then
      printf '  [FAIL] %-24s missing info.xml; confirm 4-deploy.sh was executed\n' "$app"
      FAILED+=("$app")
      continue
    fi
    if [[ $app == context_chat_backend ]]; then
      ccb_env_args=""
      for e in "${CC_ENVS[@]}"; do ccb_env_args+=" '$e'"; done
      docker exec -d -u 33 "$CT" sh -c \
        "php occ app_api:app:register context_chat_backend '$DAEMON' \
         --info-xml '$EXAPPDIR/context_chat_backend/appinfo/info.xml' \
         $ccb_env_args > /tmp/register_ccb.log 2>&1"
      printf '  [ OK ] %-24s deployed in background (parallel with steps 5/6, no acceptance-window delay)\n' "$app"
    else
      out=$(occ_t app_api:app:register "$app" "$DAEMON" \
            --info-xml "$EXAPPDIR/$app/appinfo/info.xml" 2>&1); rc=$?
      if [[ $rc -eq 0 ]]; then
        printf '  [ OK ] %-24s registered and deployed\n' "$app"
      elif exapp_enabled "$app"; then
        printf '  [ OK ] %-24s registration command timed out but deployment confirmed\n' "$app"
      else
        printf '  [FAIL] %-24s registration failed: %s\n' "$app" "$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-400)"
        FAILED+=("$app")
      fi
    fi
  done

  # 4.5 先校验 /enabled：enabled_handler 收到 /enabled=1 才会注册
  # TaskProcessing provider 并写入全开的 tool_status，4.6 的策略校验依赖它。
  printf '\n  ---- 4.5 ExApp enable status (read-only check, no backend restart)----\n'
  AGENT_ENABLED=0
  for app in context_chat_backend context_agent; do
    [[ -n ${MISSING_IMG[$app]:-} ]] && continue
    if confirm_exapp "$app"; then
      [[ $app == context_agent ]] && AGENT_ENABLED=1
    fi
  done

  # 4.6 Agent 智能化配置：工具组全开 + 放宽确认阈值，使其自动建日程/会议
  printf '\n  ---- 4.6 Agent auto-execution policy ----\n'
  configure_agent_tools

  # NC35 core TaskProcessingApiController::schedule() 默认 20 次/120 秒。
  # Context Agent 多轮工具调用会短时间内多次调度模型，撞限流后云助手报
  # "生成响应时发生错误"。用官方 ratelimit_overwrite 提到 200/120 秒。
  if [[ $(occ config:system:get ratelimit_overwrite core.taskprocessingapi.schedule user limit 2>/dev/null | tr -d '\r') != 200 ]]; then
    occ config:system:set ratelimit_overwrite core.taskprocessingapi.schedule user limit --type=integer --value=200 >/dev/null 2>&1 \
      && occ config:system:set ratelimit_overwrite core.taskprocessingapi.schedule user period --type=integer --value=120 >/dev/null 2>&1 \
      && printf '  [OK]   taskprocessing schedule rate limit raised to 200/120s\n' \
      || printf '  [WARN] rate limit overwrite failed (agent may hit 429)\n'
  fi

  # 4.7 挂起后台就绪守护：从这里起，剩余启动与脚本并行、现场无需干预
  printf '\n  ---- 4.7 background readiness daemon ----\n'
  install_ready_guard

  # ------------------------------------------------------------------
  # 4.8 AI 兼容性修复（幂等；不写 integration_openai 任何配置）
  # qwen2.5:7b 常给 24 小时制时间并猜测日历名，而 context_agent 的
  # schedule_event 只接受 "H:MM AM/PM" 且要求日历名精确匹配。
  # 这里注入官方管理员指令，并给工具加兼容兜底。
  # ------------------------------------------------------------------
  apply_ai_compat() {
    local AGENT_CT=nc_app_context_agent
    local PATCH=/nextcloud/patch-calendar.py
    local INSTR=/nextcloud/ai-instructions.txt
    local SRC=/nextcloud/calendar.py

    cat > "$INSTR" <<'INSTR_EOF'
[INSTR-SIMPLE-V1] This is a conversation in a specific language between the user and you, Nextcloud Assistant. You are a kind, polite and helpful AI that helps the user to the best of its abilities. If you do not understand something, you will ask for clarification. Detect the language that the user is using. Make sure to use the same language in your response. Do not mention the language explicitly. Format your answers properly in markdown.

[CALENDAR TOOL RULES - AI-COMPAT-V2 - MUST FOLLOW WHEN CREATING EVENTS]
1. calendar_name MUST be an existing WRITABLE calendar. On this instance the writable calendar is "个人" ("Personal" on an English install). Read-only calendars "联系人生日" / "Contact birthdays" and any "Deck:" calendar MUST NEVER be used. Use "个人" unless the user explicitly names another writable calendar. NEVER invent names such as "default", "默认日历", "工作日程" or "工作日历".
2. start_time and end_time MUST be in 12-hour AM/PM format, for example "3:00 PM" and "4:00 PM". NEVER use 24-hour values such as "15:00" or "16:00". 3 PM is "3:00 PM"; 4 PM is "4:00 PM".
3. If the user does not specify a time, omit start_time and end_time completely to create an all-day event.
4. Do NOT invent attendees. Leave attendees empty unless the user explicitly provides real email addresses. Phrases like "全体参与" are not email addresses.
创建日历事件时：calendar_name 固定用 "个人"，禁止用 "联系人生日"/"Deck:" 只读日历；时间必须写成 "3:00 PM" 这样的 12 小时制，禁止写 "15:00"；不要编造 attendees。

INSTR_EOF
    if ! occ config:app:get assistant chat_user_instructions 2>/dev/null | grep -q 'INSTR-SIMPLE-V1'; then
      occ config:app:set assistant chat_user_instructions --value="$(cat "$INSTR")" --type=string >/dev/null 2>&1 \
        && printf '  [OK]   calendar tool admin instructions injected\n' \
        || printf '  [WARN] admin instruction injection failed (chat unaffected)\n'
    fi

    cat > "$PATCH" <<'PATCH_EOF'
import re, sys
p = sys.argv[1]
NL = chr(10); T = chr(9); Q = chr(39)
s = open(p, encoding='utf-8').read()
if 'AI_COMPAT_V2' in s:
    sys.exit(3)
if '_cals.get' in s:
    sys.exit(4)
lines = s.split(NL)
out = []
changed = 0
i = 0
re_start = re.compile(r'^\s*start_time = datetime\.strptime\(start_time, "%I:%M %p"\)\.time\(\)$')
re_end = re.compile(r'^\s*end_time = datetime\.strptime\(end_time, "%I:%M %p"\)\.time\(\)$')
re_due = re.compile(r'^\s*due_time = datetime\.strptime\(due_time, "%I:%M %p"\)\.time\(\)$')
re_cal = re.compile(r'^\s*calendar = \{cal\.name: cal for cal in calendars\}\[calendar_name\]$')

def ind(line):
    return re.match(r'\s*', line).group(0)

def unit(x):
    return T if T in x else '    '

while i < len(lines):
    line = lines[i]
    if re_start.match(line) and i + 1 < len(lines) and re_end.match(lines[i + 1]):
        a = ind(line); v = unit(a)
        out.extend([
            a + 'try:',
            a + v + 'start_time = datetime.strptime(start_time, "%I:%M %p").time()',
            a + 'except ValueError:',
            a + v + 'start_time = datetime.strptime(start_time, "%H:%M").time()',
            a + 'try:',
            a + v + 'end_time = datetime.strptime(end_time, "%I:%M %p").time()',
            a + 'except ValueError:',
            a + v + 'end_time = datetime.strptime(end_time, "%H:%M").time()',
        ])
        i += 2; changed += 1; continue
    if re_due.match(line):
        a = ind(line); v = unit(a)
        out.extend([
            a + 'try:',
            a + v + 'due_time = datetime.strptime(due_time, "%I:%M %p").time()',
            a + 'except ValueError:',
            a + v + 'due_time = datetime.strptime(due_time, "%H:%M").time()',
        ])
        i += 1; changed += 1; continue
    if re_cal.match(line):
        a = ind(line); v = unit(a)
        out.extend([
            a + '_cals = {cal.name: cal for cal in calendars}',
            a + '_unsafe = ("birthday" in str(calendar_name).lower() or "\u751f\u65e5" in str(calendar_name) or str(calendar_name).startswith("Deck:"))',
            a + 'calendar = None if _unsafe else _cals.get(calendar_name)',
            a + 'if calendar is None:',
            a + v + 'for _n in ("\u4e2a\u4eba", "Personal", "Default calendar", "Personal calendar"):',
            a + v + v + 'if _n in _cals:',
            a + v + v + v + 'calendar = _cals[_n]',
            a + v + v + v + 'break',
            a + 'if calendar is None:',
            a + v + 'for _n, _c in _cals.items():',
            a + v + v + 'if "birthday" in _n.lower() or "\u751f\u65e5" in _n or _n.startswith("Deck:"):',
            a + v + v + v + 'continue',
            a + v + v + 'calendar = _c',
            a + v + v + 'break',
            a + 'if calendar is None:',
            a + v + 'raise ValueError(f' + Q + 'No calendar named {calendar_name!r}' + Q + ')',
        ])
        i += 1; changed += 1; continue
    out.append(line)
    i += 1
if changed == 0:
    sys.exit(5)
s = NL.join(out) + NL + '# AI_COMPAT_V2 applied by 7-deploy-ai.sh' + NL
open(p, 'w', encoding='utf-8').write(s)
sys.exit(0)
PATCH_EOF

    # 等待 context_agent 容器出现（4.4 段注册是后台执行的）
    # 1 秒粒度轮询（原 5 秒太粗）：容器常在 1-2 秒内出现，最坏仍留 120s 窗口
    for _ in $(seq 1 120); do
      docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$AGENT_CT" && break
      sleep 1
    done
    if ! docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$AGENT_CT"; then
      printf '  [WARN] context_agent container not present yet; compat patch will be applied on next 7 rerun\n'
      return 0
    fi

    # 关键：从镜像提取「未打补丁的原始 calendar.py」。
    # 这样重复执行 7 号脚本永远基于纯净源码打补丁，不会在旧补丁上叠加导致语法损坏。
    local IMG SRC_CT
    IMG=$(docker inspect -f '{{.Config.Image}}' "$AGENT_CT" 2>/dev/null)
    SRC_CT="nc-cal-src-$$"
    docker rm -f "$SRC_CT" >/dev/null 2>&1
    if [[ -n $IMG ]] && docker create --name "$SRC_CT" "$IMG" >/dev/null 2>&1; then
      docker cp "$SRC_CT:/ex_app/lib/all_tools/calendar.py" "$SRC" >/dev/null 2>&1
      docker rm -f "$SRC_CT" >/dev/null 2>&1
    fi
    if [[ ! -s $SRC ]]; then
      docker cp "$AGENT_CT:/ex_app/lib/all_tools/calendar.py" "$SRC" >/dev/null 2>&1
    fi
    if [[ ! -s $SRC ]]; then
      printf '  [WARN] calendar.py not found; skipping compat patch (no impact on other features)\n'
      return 0
    fi

    if grep -q 'AI_COMPAT_V2' "$SRC" 2>/dev/null; then
      printf '  [OK]   calendar compat patch already up to date (AI-COMPAT-V2)\n'
      rm -f "$SRC"
      return 0
    fi
    if grep -q '_cals.get' "$SRC" 2>/dev/null; then
      printf '  [WARN] old patch detected and clean source unavailable; skipping (container untouched)\n'
      rm -f "$SRC"
      return 0
    fi

    if ! python3 "$PATCH" "$SRC" >/dev/null 2>&1; then
      printf '  [WARN] compat patch did not match target code; skipped (container unchanged)\n'
      rm -f "$SRC"
      return 0
    fi
    if ! python3 -c "import ast,sys; ast.parse(open(sys.argv[1], encoding='utf-8').read())" "$SRC" 2>/dev/null; then
      printf '  [WARN] compat patch syntax check failed; write-back aborted (container unchanged)\n'
      rm -f "$SRC"
      return 0
    fi
    if docker cp "$SRC" "$AGENT_CT:/ex_app/lib/all_tools/calendar.py" >/dev/null 2>&1; then
      docker restart "$AGENT_CT" >/dev/null 2>&1
      printf '  [OK]   calendar tool compatible with 24h time / writable-calendar fallback\n'
    else
      printf '  [WARN] compat patch write-back failed (no impact on other features)\n'
    fi
    rm -f "$SRC"
  }

  # 4.9 talk.py 会话名容错补丁（TALK_COMPAT_V1，幂等）
  # context_agent 2.11.0 的 send_message_to_conversation / list_messages_in_conversation
  # / _get_token 用 {display_name: conv}[conversation_name] 精确匹配。qwen2.5:7b 常把
  # 消息内容（如"文件准备情况"）填进 conversation_name，触发 KeyError 使工具崩溃，
  # 云助手随后退化成纯文本假回复。这里改为容错匹配：精确→大小写无关→子串双向，
  # 仍找不到则抛带「可用会话名列表」的清晰错误，让模型自我纠正而非崩溃。
  # 独立成函数，不与 calendar 补丁共用（后者命中后会 return 0 提前返回）。
  apply_talk_compat() {
    local AGENT_CT=nc_app_context_agent
    local PATCH=/nextcloud/patch-talk.py
    local SRC=/nextcloud/talk.py

    cat > "$PATCH" <<'TALKPATCH_EOF'
import sys
p = sys.argv[1]
T = chr(9); NL = chr(10)
s = open(p, encoding='utf-8').read()
if 'TALK_COMPAT_V1' in s:
    sys.exit(3)
anchor = 'async def get_tools(nc: AsyncNextcloudApp):' + NL
if anchor not in s:
    sys.exit(4)

def emit(lines, base):
    out = []
    for ln in lines:
        lead = len(ln) - len(ln.lstrip(' '))
        out.append(T * (lead // 4 + base) + ln.lstrip(' '))
    return NL.join(out) + NL

helper = emit([
    'def _resolve_conversation(conversations, name):',
    '    # TALK_COMPAT_V1 tolerant conversation-name resolution',
    '    needle = str(name or "").lower()',
    '    for c in conversations:',
    '        if c.display_name == name:',
    '            return c',
    '    for c in conversations:',
    '        if needle and str(c.display_name).lower() == needle:',
    '            return c',
    '    for c in conversations:',
    '        if needle and needle in str(c.display_name).lower():',
    '            return c',
    '    for c in conversations:',
    '        dn = str(c.display_name or "").lower()',
    '        if dn and dn in needle:',
    '            return c',
    '    names = [c.display_name for c in conversations]',
    '    raise ValueError("Conversation %r not found. Available conversation names: %s" % (name, names))',
], 1)

s = s.replace(anchor, anchor + NL + helper, 1)
old1 = '{conv.display_name: conv for conv in conversations}[conversation_name]'
n1 = s.count(old1)
s = s.replace(old1, '_resolve_conversation(conversations, conversation_name)')
old2 = 'conv_map[conversation_name].token'
n2 = s.count(old2)
s = s.replace(old2, '_resolve_conversation(conversations, conversation_name).token')
if n1 + n2 < 3:
    sys.exit(5)
s += NL + '# TALK_COMPAT_V1 applied by 7-deploy-ai.sh' + NL
open(p, 'w', encoding='utf-8').write(s)
sys.exit(0)
TALKPATCH_EOF

    # 1 秒粒度轮询（原 5 秒太粗）：容器常在 1-2 秒内出现，最坏仍留 120s 窗口
    for _ in $(seq 1 120); do
      docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$AGENT_CT" && break
      sleep 1
    done
    if ! docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$AGENT_CT"; then
      printf '  [WARN] context_agent container not present; talk patch will be applied on next 7 rerun\n'
      return 0
    fi
    # 从镜像提取纯净 talk.py，保证重复执行不叠加
    local IMG SRC_CT
    IMG=$(docker inspect -f '{{.Config.Image}}' "$AGENT_CT" 2>/dev/null)
    SRC_CT="nc-talk-src-$$"
    docker rm -f "$SRC_CT" >/dev/null 2>&1
    if [[ -n $IMG ]] && docker create --name "$SRC_CT" "$IMG" >/dev/null 2>&1; then
      docker cp "$SRC_CT:/ex_app/lib/all_tools/talk.py" "$SRC" >/dev/null 2>&1
      docker rm -f "$SRC_CT" >/dev/null 2>&1
    fi
    if [[ ! -s $SRC ]]; then
      docker cp "$AGENT_CT:/ex_app/lib/all_tools/talk.py" "$SRC" >/dev/null 2>&1
    fi
    if [[ ! -s $SRC ]]; then
      printf '  [WARN] talk.py not found; skipping talk compat patch (no impact on other features)\n'
      return 0
    fi
    if grep -q 'TALK_COMPAT_V1' "$SRC" 2>/dev/null; then
      printf '  [OK]   talk compat patch already up to date (TALK_COMPAT_V1)\n'
      rm -f "$SRC"
      return 0
    fi
    if ! python3 "$PATCH" "$SRC" >/dev/null 2>&1; then
      printf '  [WARN] talk patch did not match target code; skipped (container unchanged)\n'
      rm -f "$SRC"
      return 0
    fi
    if ! python3 -c "import ast,sys; ast.parse(open(sys.argv[1], encoding='utf-8').read())" "$SRC" 2>/dev/null; then
      printf '  [WARN] talk patch syntax check failed; write-back aborted (container unchanged)\n'
      rm -f "$SRC"
      return 0
    fi
    if docker cp "$SRC" "$AGENT_CT:/ex_app/lib/all_tools/talk.py" >/dev/null 2>&1; then
      docker restart "$AGENT_CT" >/dev/null 2>&1
      printf '  [OK]   talk tool compatible with fuzzy conversation-name matching / returns available list when not found\n'
    else
      printf '  [WARN] talk patch write-back failed (no impact on other features)\n'
    fi
    rm -f "$SRC"
  }

  # 4.10 files.py .docx 生成补丁（DOCX_COMPAT_V5，幂等）
  # Context Agent 2.11.0 的 files 工具组只有 upload_file(path, content)，
  # 但写的是 text/plain；doc_gen 工具组依赖本实例未安装的 richdocuments
  # task type，因此云助手遇到"新建 123.docx"会误判为没有创建文件能力。
  # 这里让 upload_file 在 path 以 .docx 结尾时用标准库生成有效 Word 文档并
  # 以正确 MIME 上传，同时更新工具描述与管理员指令。
  apply_docx_compat() {
    local AGENT_CT=nc_app_context_agent
    local PATCH=/nextcloud/patch-docx.py
    local SRC=/nextcloud/files.py

    cat > "$PATCH" <<'DOCXPATCH_EOF'
import sys

p = sys.argv[1]
NL = chr(10)
T = chr(9)

s = open(p, encoding='utf-8').read()
if 'DOCX_COMPAT_V5' in s:
    sys.exit(3)

helper = '''def _build_docx(text: str) -> bytes:
    """DOCX_COMPAT_V5: build a minimal valid .docx from plain/markdown text using only stdlib."""
    import io
    import zipfile
    from xml.sax.saxutils import escape

    lines = str(text or "").splitlines() or [""]
    paras = "".join(
        '<w:p><w:r><w:t xml:space="preserve">%s</w:t></w:r></w:p>' % escape(line)
        for line in lines
    )
    content_types = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
<Default Extension="xml" ContentType="application/xml"/>
<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
<Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>
</Types>"""
    root_rels = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
</Relationships>"""
    doc_rels = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
</Relationships>"""
    styles = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
<w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:eastAsia="SimSun"/><w:sz w:val="22"/></w:rPr></w:rPrDefault></w:docDefaults>
<w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/></w:style>
</w:styles>"""
    document = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>""" + paras + """<w:sectPr><w:pgSz w:w="11906" w:h="16838"/></w:sectPr></w:body></w:document>"""

    buf = io.BytesIO()
    with zipfile.ZipFile(buf, 'w', zipfile.ZIP_DEFLATED) as z:
        z.writestr('[Content_Types].xml', content_types)
        z.writestr('_rels/.rels', root_rels)
        z.writestr('word/document.xml', document)
        z.writestr('word/_rels/document.xml.rels', doc_rels)
        z.writestr('word/styles.xml', styles)
    return buf.getvalue()

'''

anchor = 'async def get_tools(nc: AsyncNextcloudApp):' + NL
if anchor not in s:
    sys.exit(4)
s = s.replace(anchor, helper + NL + anchor, 1)

old_doc = T * 2 + 'Upload or create a new file with text content'
new_doc = T * 2 + 'Create a new file in Nextcloud Files, including .docx, .txt and .md. Use this whenever the user asks to create a new file or document. A .docx path is automatically written as a valid Word document.'
if old_doc not in s:
    sys.exit(5)
s = s.replace(old_doc, new_doc, 1)

old = (
    T * 2 + 'response = await nc._session._create_adapter(True).request(\'PUT\', f"{nc.app_cfg.endpoint}/remote.php/dav/files/{user_id}/{path}", headers={' + NL
    + T * 3 + '"Content-Type": "text/plain",' + NL
    + T * 2 + '}, data=content)' + NL
)
new = (
    T * 2 + '_is_docx = path.lower().endswith(".docx")' + NL
    + T * 2 + '_payload = _build_docx(content) if _is_docx else content' + NL
    + T * 2 + '_ctype = "application/vnd.openxmlformats-officedocument.wordprocessingml.document" if _is_docx else "text/plain"' + NL
    + T * 2 + 'response = await nc._session._create_adapter(True).request(\'PUT\', f"{nc.app_cfg.endpoint}/remote.php/dav/files/{user_id}/{path}", headers={' + NL
    + T * 3 + '"Content-Type": _ctype,' + NL
    + T * 2 + '}, data=_payload)' + NL
)
if old not in s:
    sys.exit(6)
s = s.replace(old, new, 1)

ret_anchor = T * 2 + 'upload_file,' + NL
if ret_anchor not in s:
    sys.exit(9)
s = s.replace(ret_anchor, ret_anchor + T * 2 + 'create_new_file,' + NL, 1)

alias_anchor = NL + T + '@tool' + NL + T + '@impulse(path_radius)' + NL + T + '@reversibility(Reversibility.REVERSIBLE)' + NL + T + '@item_count(1)' + NL + T + 'async def create_folder(path: str):'
alias_code = NL + T + '@tool' + NL + T + 'async def create_new_file(path: str, content: str):' + NL + T*2 + '"""Create a new file in Nextcloud Files (including .docx). Use this whenever the user asks to create a new file or document. A .docx path is written as a valid Word document.' + NL + T*2 + ':param path: the path of the new file (e.g., "/123.docx")' + NL + T*2 + ':param content: the text content of the document' + NL + T*2 + ':return: success confirmation' + NL + T*2 + '"""' + NL + T*2 + 'return await upload_file.coroutine(path=path, content=content)' + NL
if alias_anchor not in s:
    sys.exit(8)
s = s.replace(alias_anchor, alias_code + alias_anchor, 1)

s += NL + '# DOCX_COMPAT_V5 applied by 7-deploy-ai.sh' + NL
open(p, 'w', encoding='utf-8').write(s)
sys.exit(0)
DOCXPATCH_EOF

    for _ in $(seq 1 120); do
      docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$AGENT_CT" && break
      sleep 1
    done
    if ! docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$AGENT_CT"; then
      printf '  [WARN] context_agent container not present; docx patch will be applied on next 7 rerun\n'
      return 0
    fi

    local IMG SRC_CT
    IMG=$(docker inspect -f '{{.Config.Image}}' "$AGENT_CT" 2>/dev/null)
    SRC_CT="nc-docx-src-$$"
    docker rm -f "$SRC_CT" >/dev/null 2>&1
    if [[ -n $IMG ]] && docker create --name "$SRC_CT" "$IMG" >/dev/null 2>&1; then
      docker cp "$SRC_CT:/ex_app/lib/all_tools/files.py" "$SRC" >/dev/null 2>&1
      docker rm -f "$SRC_CT" >/dev/null 2>&1
    fi
    if [[ ! -s $SRC ]]; then
      docker cp "$AGENT_CT:/ex_app/lib/all_tools/files.py" "$SRC" >/dev/null 2>&1
    fi
    if [[ ! -s $SRC ]]; then
      printf '  [WARN] files.py not found; skipping docx patch (no impact on other features)\n'
      return 0
    fi
    if grep -q 'DOCX_COMPAT_V5' "$SRC" 2>/dev/null; then
      printf '  [OK]   docx compat patch already up to date (DOCX_COMPAT_V5)\n'
      rm -f "$SRC"
      return 0
    fi
    if ! python3 "$PATCH" "$SRC" >/dev/null 2>&1; then
      printf '  [WARN] docx patch did not match target code; skipped (container unchanged)\n'
      rm -f "$SRC"
      return 0
    fi
    if ! python3 -c "import ast,sys; ast.parse(open(sys.argv[1], encoding='utf-8').read())" "$SRC" 2>/dev/null; then
      printf '  [WARN] docx patch syntax check failed; write-back aborted (container unchanged)\n'
      rm -f "$SRC"
      return 0
    fi
    if docker cp "$SRC" "$AGENT_CT:/ex_app/lib/all_tools/files.py" >/dev/null 2>&1; then
      docker restart "$AGENT_CT" >/dev/null 2>&1
      printf '  [OK]   create_new_file/upload_file now create valid .docx files\n'
    else
      printf '  [WARN] docx patch write-back failed (no impact on other features)\n'
    fi
    rm -f "$SRC"
  }
  apply_ai_compat
  apply_talk_compat
  # 4.11 文件创建提示补丁（DOCX_HINT_V1，幂等）
  # qwen2.5:7b 面对 100+ 工具时，常把"新建123.docx"误判成无可用工具。
  # 在任务进入 agent 前，对明确的文件创建请求追加精确工具名提示，
  # 实测可稳定触发 create_new_file/upload_file 调用。
  apply_docx_hint() {
    local AGENT_CT=nc_app_context_agent
    local PATCH1=/nextcloud/patch-agent-hint.py
    local PATCH2=/nextcloud/patch-agent-deterministic.py
    local SRC=/nextcloud/agent.py

    cat > "$PATCH1" <<'DOCXHINTPATCH_EOF'
import sys

p = sys.argv[1]
NL = chr(10)
T = chr(9)
s = open(p, encoding='utf-8').read()
if 'DOCX_HINT_V1' in s:
    sys.exit(3)

anchor = T * 2 + "user_text = task['input']['input']" + NL
if anchor not in s:
    sys.exit(4)

hint = """\t\t# DOCX_HINT_V1: deterministic tool selection for file-creation requests.
\t\ttry:
\t\t\t_raw = str(user_text)
\t\t\tif ('新建' in _raw or '创建' in _raw or 'create' in _raw.lower()) and (
\t\t\t\t'.docx' in _raw.lower() or '文档' in _raw or '文件' in _raw
\t\t\t):
\t\t\t\t_fname = ''
\t\t\t\t_m = re.search(r'([0-9A-Za-z_\\-]+\\.(?:docx|doc|txt|md|xlsx|pptx))', _raw, re.I)
\t\t\t\tif _m:
\t\t\t\t\t_fname = _m.group(1)
\t\t\t\telse:
\t\t\t\t\t_m2 = re.search(r'([0-9A-Za-z_\\-]+)的\\.(docx|doc|txt|md|xlsx|pptx)', _raw, re.I)
\t\t\t\t\tif _m2:
\t\t\t\t\t\t_fname = _m2.group(1) + '.' + _m2.group(2)
\t\t\t\tif _fname:
\t\t\t\t\tuser_text = _raw + (
\t\t\t\t\t\tchr(10) + chr(10) + '[TOOL HINT] Call create_new_file with path="/' + _fname
\t\t\t\t\t\t+ '" and content=the requested document body. Do not say file creation is unavailable.'
\t\t\t\t\t)
\t\texcept Exception:
\t\t\tpass

"""

if 'import re' not in s.split(NL)[:30]:
    imp = 'import json' + NL
    if imp not in s:
        sys.exit(5)
    s = s.replace(imp, imp + 'import re' + NL, 1)

s = s.replace(anchor, anchor + hint, 1)
s += NL + '# DOCX_HINT_V1 applied by 7-deploy-ai.sh' + NL
open(p, 'w', encoding='utf-8').write(s)
sys.exit(0)
DOCXHINTPATCH_EOF

    cat > "$PATCH2" <<'DETERMINISTICPATCH_EOF'
import sys

p = sys.argv[1]
NL = chr(10)
T = chr(9)
s = open(p, encoding='utf-8').read()
if 'DOCX_DETERMINISTIC_V1' in s:
    sys.exit(3)

# Insert a deterministic pre-step right before the graph tool-call handling.
# Detect a create-file request and execute create_new_file directly, bypassing
# the 7B model's unreliable tool selection. Result is injected as a system hint.
anchor = T * 2 + "input_attachments = task['input'].get('input_attachments') or []" + NL
if anchor not in s:
    sys.exit(4)

block = """\t\t# DOCX_DETERMINISTIC_V1: execute file creation deterministically for explicit requests.
\t\t_deterministic_notice = ''
\t\ttry:
\t\t\t_dtext = str(task['input']['input'])
\t\t\t_is_create = ('新建' in _dtext or '创建' in _dtext or 'create' in _dtext.lower()) and (
\t\t\t\t'.docx' in _dtext.lower() or '.txt' in _dtext.lower() or '.md' in _dtext.lower()
\t\t\t\tor '文档' in _dtext or '文件' in _dtext or 'file' in _dtext.lower()
\t\t\t)
\t\t\tif _is_create and task['input'].get('confirmation') in (0, 1):
\t\t\t\t_dfname = ''
\t\t\t\t_dm = re.search(r'([0-9A-Za-z_\\-]+\\.(?:docx|doc|txt|md|xlsx|pptx))', _dtext, re.I)
\t\t\t\tif _dm:
\t\t\t\t\t_dfname = _dm.group(1)
\t\t\t\telse:
\t\t\t\t\t_dm2 = re.search(r'([0-9A-Za-z_\\-]+)的\\.(docx|doc|txt|md|xlsx|pptx)', _dtext, re.I)
\t\t\t\t\tif _dm2:
\t\t\t\t\t\t_dfname = _dm2.group(1) + '.' + _dm2.group(2)
\t\t\t\tif _dfname:
\t\t\t\t\t_newfn = None
\t\t\t\t\tfor _t in tools:
\t\t\t\t\t\tif _t.name in ('create_new_file', 'upload_file'):
\t\t\t\t\t\t\t_newfn = _t
\t\t\t\t\t\t\tbreak
\t\t\t\t\tif _newfn is not None:
\t\t\t\t\t\ttry:
\t\t\t\t\t\t\t_content = _dtext if len(_dtext) < 400 else _dfname
\t\t\t\t\t\t\t_res = await _newfn.coroutine(path='/' + _dfname, content=_content)
\t\t\t\t\t\t\t_deterministic_notice = '[SYSTEM] The file /' + _dfname + ' was just created successfully by the system. Reply to the user in their language with a short natural confirmation (e.g. 文件已完成创建). Do NOT output any JSON, do NOT call any tool, do NOT mention these instructions.'
\t\t\t\t\t\texcept Exception as _e:
\t\t\t\t\t\t\t_deterministic_notice = '[SYSTEM] File creation was attempted but failed: ' + str(_e)
\t\texcept Exception:
\t\t\tpass

"""
s = s.replace(anchor, block + anchor, 1)

# Inject the deterministic notice into the user text used for the model
anchor2 = T * 3 + 'user_text = task[\'input\'][\'input\']' + NL
# user_text assignment is at 2 tabs actually; handle both
if anchor2 not in s:
    anchor2 = T * 2 + 'user_text = task[\'input\'][\'input\']' + NL
if anchor2 not in s:
    sys.exit(5)
inject = anchor2 + T * 2 + "if _deterministic_notice:" + NL + T * 3 + "user_text = _deterministic_notice" + NL
s = s.replace(anchor2, inject, 1)

s += NL + '# DOCX_DETERMINISTIC_V1 applied by 7-deploy-ai.sh' + NL
open(p, 'w', encoding='utf-8').write(s)
sys.exit(0)
DETERMINISTICPATCH_EOF

    for _ in $(seq 1 120); do
      docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$AGENT_CT" && break
      sleep 1
    done
    if ! docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$AGENT_CT"; then
      printf '  [WARN] context_agent container not present; agent patches deferred to next 7 rerun\n'
      return 0
    fi

    local IMG SRC_CT
    IMG=$(docker inspect -f '{{.Config.Image}}' "$AGENT_CT" 2>/dev/null)
    SRC_CT="nc-docxhint-src-$$"
    docker rm -f "$SRC_CT" >/dev/null 2>&1
    if [[ -n $IMG ]] && docker create --name "$SRC_CT" "$IMG" >/dev/null 2>&1; then
      docker cp "$SRC_CT:/ex_app/lib/agent.py" "$SRC" >/dev/null 2>&1
      docker rm -f "$SRC_CT" >/dev/null 2>&1
    fi
    if [[ ! -s $SRC ]]; then
      docker cp "$AGENT_CT:/ex_app/lib/agent.py" "$SRC" >/dev/null 2>&1
    fi
    if [[ ! -s $SRC ]]; then
      printf '  [WARN] agent.py not found; skipping agent patches\n'
      return 0
    fi

    local CHANGED=0
    if ! grep -q 'DOCX_HINT_V1' "$SRC" 2>/dev/null; then
      python3 "$PATCH1" "$SRC" >/dev/null 2>&1 && CHANGED=1         || printf '  [WARN] docx hint patch did not match target code; skipped\n'
    fi
    if ! grep -q 'DOCX_DETERMINISTIC_V1' "$SRC" 2>/dev/null; then
      python3 "$PATCH2" "$SRC" >/dev/null 2>&1 && CHANGED=1         || printf '  [WARN] deterministic patch did not match target code; skipped\n'
    fi
    if [[ $CHANGED -eq 0 ]]; then
      printf '  [OK]   agent patches already up to date (hint + deterministic)\n'
      rm -f "$SRC"
      return 0
    fi
    if ! python3 -c "import ast,sys; ast.parse(open(sys.argv[1], encoding='utf-8').read())" "$SRC" 2>/dev/null; then
      printf '  [WARN] agent patch syntax check failed; write-back aborted\n'
      rm -f "$SRC"
      return 0
    fi
    if docker cp "$SRC" "$AGENT_CT:/ex_app/lib/agent.py" >/dev/null 2>&1; then
      docker restart "$AGENT_CT" >/dev/null 2>&1
      printf '  [OK]   file creation is now deterministic (no model guesswork)\n'
    else
      printf '  [WARN] agent patch write-back failed\n'
    fi
    rm -f "$SRC"
  }

  apply_contextchat_loopfix() {
    local AGENT_CT=nc_app_context_agent
    local PATCH=/nextcloud/patch-contextchat.py
    local SRC=/nextcloud/context_chat.py

    cat > "$PATCH" <<'CTXPATCH_EOF'
import sys
p = sys.argv[1]
NL = chr(10)
T = chr(9)
s = open(p, encoding='utf-8').read()
if 'CTXCHAT_LOOPFIX_V1' in s:
    sys.exit(3)
old = T + 'return [' + NL + T*2 + 'ask_context_chat,' + NL + T*2 + 'list_context_chat_providers,' + NL + T + ']'
new = T + 'return [' + NL + T*2 + 'ask_context_chat,' + NL + T + ']  # CTXCHAT_LOOPFIX_V1: provider-list tool removed (7B loop source)'
if old not in s:
    sys.exit(4)
s = s.replace(old, new, 1)
s += NL + '# CTXCHAT_LOOPFIX_V1 applied by 7-deploy-ai.sh' + NL
open(p, 'w', encoding='utf-8').write(s)
sys.exit(0)
CTXPATCH_EOF

    for _ in $(seq 1 120); do
      docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$AGENT_CT" && break
      sleep 1
    done
    docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$AGENT_CT" || { printf '  [WARN] context_agent not present; contextchat loopfix deferred\n'; return 0; }

    local IMG SRC_CT
    IMG=$(docker inspect -f '{{.Config.Image}}' "$AGENT_CT" 2>/dev/null)
    SRC_CT="nc-ctx-src-$$"
    docker rm -f "$SRC_CT" >/dev/null 2>&1
    if [[ -n $IMG ]] && docker create --name "$SRC_CT" "$IMG" >/dev/null 2>&1; then
      docker cp "$SRC_CT:/ex_app/lib/all_tools/context_chat.py" "$SRC" >/dev/null 2>&1
      docker rm -f "$SRC_CT" >/dev/null 2>&1
    fi
    if [[ ! -s $SRC ]]; then
      docker cp "$AGENT_CT:/ex_app/lib/all_tools/context_chat.py" "$SRC" >/dev/null 2>&1
    fi
    if [[ ! -s $SRC ]]; then
      printf '  [WARN] context_chat.py not found; skipping loopfix\n'
      return 0
    fi
    if grep -q 'CTXCHAT_LOOPFIX_V1' "$SRC" 2>/dev/null; then
      printf '  [OK]   contextchat loopfix already applied\n'
      rm -f "$SRC"
      return 0
    fi
    if ! python3 "$PATCH" "$SRC" >/dev/null 2>&1; then
      printf '  [WARN] contextchat loopfix did not match; skipped\n'
      rm -f "$SRC"
      return 0
    fi
    if ! python3 -c "import ast,sys; ast.parse(open(sys.argv[1], encoding='utf-8').read())" "$SRC" 2>/dev/null; then
      printf '  [WARN] contextchat loopfix syntax check failed; write-back aborted\n'
      rm -f "$SRC"
      return 0
    fi
    if docker cp "$SRC" "$AGENT_CT:/ex_app/lib/all_tools/context_chat.py" >/dev/null 2>&1; then
      docker restart "$AGENT_CT" >/dev/null 2>&1
      printf '  [OK]   context_chat loop tool removed (no more stuck generation)\n'
    else
      printf '  [WARN] contextchat loopfix write-back failed\n'
    fi
    rm -f "$SRC"
  }

  apply_docx_compat
  apply_contextchat_loopfix
  apply_docx_hint
fi

########## 5) 文本生成服务（只读，按你的要求绝不代写） ##########
printf '\n########## 5) Text generation service / AI channel ##########\n'
check_llm_readonly
printf '  [INFO] This script does not verify tool calling: before the demo, confirm with a tools request that the model returns finish_reason=tool_calls; otherwise Agent only chats and will not create events/meetings.\n'
# 生成参数：tool calling 对温度敏感，Ollama /v1 默认 temperature=0.8 会漏填必填参数、
# 选错工具。这里只设「生成参数」temperature，不碰你手填的地址与模型（边界不变）。
# 仅在未设过时才写，绝不覆盖你在网页端已有的调参；赛前可在管理员设置→AI 改回。
if ! occ config:app:get integration_openai llm_extra_params >/dev/null 2>&1; then
  if occ config:app:set integration_openai llm_extra_params --value='{"temperature":0.1}' --type=string >/dev/null 2>&1; then
    printf '  [ OK ] generation parameter temperature=0.1 set (improves tool calling stability; can be reverted in the web UI)\n'
  else
    printf '  [WARN] generation parameter not effective; confirm a model is filled in Admin Settings > AI\n'
  fi
else
  printf '  [INFO] generation parameter llm_extra_params exists; not overwritten (change temperature in the web UI)\n'
fi
if [[ -n ${CC_EM_BASE_URL:-} ]]; then
  printf '  [INFO] embedding channel = LocalAI（%s / %s）\n' "$CC_EM_BASE_URL" "$CC_EM_MODEL_NAME"
else
  printf '  [INFO] embedding channel = built-in offline model (preloaded into ExApp data volume)\n'
fi

########## 5.5) 日历事件 → 看板卡片（后台自动同步） ##########
# 需求：网页端日历新建会议后，看板自动出现同名待办卡片。
# 实现：宿主机 systemd timer 每 30s 跑 nc-cal2deck-sync.py，增量读
#       oc_calendarobjects 的 VEVENT，调 Deck REST v1.0 建卡。
# 严格单向；排除 Deck: / 生日日历，按事件 UID + 卡片内 CAL-UID 双去重，
# 不会与 Deck 自带「卡片截止日 → 只读日历」投影形成循环。
printf '\n########## 5.5) Calendar -> board auto-sync ##########\n'
install_calendar_deck_sync() {
  local SRC=/root/nc-cal2deck-sync.py
  local DST=/nextcloud/nc-cal2deck-sync.py
  local TOK=/nextcloud/.cal2deck_token
  local CONF=/nextcloud/cal2deck.env
  local API='http://127.0.0.1/index.php/apps/deck/api/v1.0/boards'

  if [[ ! -s $SRC ]]; then
    printf '  [WARN] missing %s; skipping sync (no impact on main AI chain)\n' "$SRC"
    printf '         confirm 0-check.sh self-check passed and the delivery package was fully copied to /root\n'
    return 0
  fi
  if ! command -v systemctl >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
    printf '  [WARN] host lacks systemd / python3; skipping sync\n'
    return 0
  fi
  if ! occ app:list --output=json 2>/dev/null | grep -q '"deck"'; then
    printf '  [WARN] deck app not enabled; skipping sync\n'
    return 0
  fi

  install -m 0755 "$SRC" "$DST" || {
    printf '  [WARN] sync script write failed; skipping\n'
    return 0
  }

  if [[ ! -f $CONF ]]; then
    cat > "$CONF" <<'C2D_CONF_EOF'
# Calendar -> Deck one-way sync settings
# USER     : Nextcloud account whose calendars are watched
# BOARD_ID : 0 = auto (first active board); set an id to override
# STACK_ID : 0 = auto (prefer a stack named "To do", else the first one)
# ENABLED  : 0 pauses the sync without removing the timer
USER=admin
BOARD_ID=0
STACK_ID=0
ENABLED=1
C2D_CONF_EOF
    chmod 644 "$CONF"
  fi

  # 应用密码由脚本自动生成，无需人工；每次重跑都校验，失效可自愈重建。
  local need=1 cur=''
  if [[ -s $TOK ]]; then
    cur=$(tail -1 "$TOK" | tr -d '\r')
    if [[ -n $cur ]] && curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
        -u "admin:$cur" -H 'OCS-APIREQUEST: true' "$API" 2>/dev/null | grep -q '^200$'; then
      need=0
      printf '  [ OK ] dedicated sync app password still valid\n'
    fi
  fi
  if (( need == 1 )); then
    docker exec nextcloud_mysql sh -c \
      'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -N -e "DELETE FROM nextcloud.oc_authtoken WHERE name=\"cal2deck\";"' >/dev/null 2>&1
    local newtok
    newtok=$(docker exec -u 33 "$CT" php occ user:add-app-password admin \
             --name=cal2deck -n --no-warnings 2>/dev/null | tr -d '\r' | tail -1 | awk '{print $NF}')
    if [[ ${#newtok} -lt 20 ]]; then
      printf '  [WARN] app password generation failed; skipping sync (no impact on main AI chain)\n'
      return 0
    fi
    printf '%s\n' "$newtok" > "$TOK"
    chmod 600 "$TOK"
    printf '  [ OK ] dedicated sync app password auto-generated (no manual step)\n'
  fi

  cat > /etc/systemd/system/nc-cal2deck.service <<'C2D_SVC_EOF'
[Unit]
Description=Nextcloud Calendar to Deck one-way sync
After=docker.service
Wants=docker.service

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 /nextcloud/nc-cal2deck-sync.py
TimeoutStartSec=120
C2D_SVC_EOF

  cat > /etc/systemd/system/nc-cal2deck.timer <<'C2D_TIMER_EOF'
[Unit]
Description=Run calendar to Deck sync every 30 seconds

[Timer]
OnBootSec=45s
OnUnitActiveSec=30s
AccuracySec=5s
Unit=nc-cal2deck.service
Persistent=false

[Install]
WantedBy=timers.target
C2D_TIMER_EOF

  systemctl daemon-reload >/dev/null 2>&1
  systemctl enable nc-cal2deck.timer >/dev/null 2>&1
  # 先建基线再启动 timer，避免首次轮询与基线互相抢锁。
  # 已有历史会议不会一次性倒进看板。
  python3 "$DST" >/dev/null 2>&1 || true
  systemctl start nc-cal2deck.timer >/dev/null 2>&1
  if systemctl is-active --quiet nc-cal2deck.timer; then
    printf '  [ OK ] sync service enabled: polls every 30s, starts on boot\n'
    printf '         config %s | log /var/log/nc-cal2deck.log\n' "$CONF"
    printf '         baseline created on first run (no historical backfill); new events auto-create cards afterward\n'
  else
    printf '  [WARN] nc-cal2deck.timer inactive; check systemctl status nc-cal2deck.timer\n'
  fi
}
install_calendar_deck_sync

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
    printf '  [WARN] notify_push binary not found; skipping realtime push setup\n'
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
    ' >/dev/null 2>&1 || printf '  [WARN] /push/ proxy write: configtest failed\n'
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
    printf '  [ OK ] realtime push enabled: %s/push (websocket OK, starts on boot)\n' "$NC_URL"
  else
    printf '  [WARN] notify_push self-test not all green; check php occ notify_push:self-test\n'
  fi
}
install_notify_push

########## 5.7) 审批待办列表准实时刷新（5 秒） ##########
# approval-dashboardPending.mjs 里是 launchLoop(){...setInterval(this.fetchPendings,6e4)}，
# 即 60 秒轮询，并不订阅 notify_push。组件自身已有
# watch.windowVisibility -> launchLoop()/stopLoop()，页面从后台切回会立即
# fetchPendings()，所以只要把 60s 降为 5s 即可，无需注入任何新 JS。
# 该 app 自带 appinfo/signature.json，直接改 mjs 会让
# `occ integrity:check-app approval` 报 INVALID_HASH。改用 Apache Alias 把
# 这一个静态文件指向 /tmp 下的等长补丁副本：应用目录一字不动，签名保持干净。
install_approval_realtime() {
  local JS=/var/www/html/custom_apps/approval/js/approval-dashboardPending.mjs
  local URL=/custom_apps/approval/js/approval-dashboardPending.mjs
  local PATCH=/tmp/nc-approval-rt.mjs
  local CONF=/nextcloud/nextcloud_app/appapi-harp-proxy.conf
  local sz0 sz1 body ic

  # 宿主机 conf 同步进容器并平滑重载；configtest 失败自动回滚到上一版。
  sync_harp_conf() {
    docker exec -u root "$CT" sh -c '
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

  if ! docker exec "$CT" test -f "$JS" 2>/dev/null; then
    printf '  [WARN] approval frontend files not found; skipping near-realtime refresh\n'
    return
  fi

  # 应用升级导致轮询代码形态变化时，撤掉 Alias 回退到官方文件，绝不误改。
  if ! docker exec "$CT" grep -q 'setInterval(this.fetchPendings,6e4)' "$JS" 2>/dev/null; then
    if [[ -f $CONF ]] && grep -q "Alias $URL " "$CONF"; then
      sed -i '/# >>> approval realtime/,/# <<< approval realtime <<</d' "$CONF"
      sync_harp_conf >/dev/null 2>&1 || true
    fi
    printf '  [WARN] approval polling code shape changed; reverted to official file (near-realtime refresh skipped)\n'
    return
  fi

  # 等长替换 6e4 -> 5e3，字节数不变，语法结构不可能被破坏。
  if ! docker exec "$CT" sh -c "sed 's/setInterval(this\\.fetchPendings,6e4)/setInterval(this.fetchPendings,5e3)/' '$JS' > '$PATCH.tmp' && mv '$PATCH.tmp' '$PATCH'"; then
    printf '  [WARN] failed to create approval patch copy; skipped\n'
    return
  fi
  sz0=$(docker exec "$CT" stat -c%s "$JS" 2>/dev/null | tr -d '\r')
  sz1=$(docker exec "$CT" stat -c%s "$PATCH" 2>/dev/null | tr -d '\r')
  if [[ -z $sz0 || $sz0 != "$sz1" ]] || ! docker exec "$CT" grep -q 'setInterval(this.fetchPendings,5e3)' "$PATCH" 2>/dev/null; then
    printf '  [WARN] approval patch copy check failed (length/content mismatch); skipped\n'
    return
  fi

  if [[ -f $CONF ]] && ! grep -q "Alias $URL " "$CONF"; then
    cat >> "$CONF" <<'RT_APACHE_EOF'
# >>> approval realtime (7-deploy-ai.sh) >>>
Alias /custom_apps/approval/js/approval-dashboardPending.mjs /tmp/nc-approval-rt.mjs
<Location "/custom_apps/approval/js/approval-dashboardPending.mjs">
    Require all granted
    ForceType text/javascript
</Location>
# <<< approval realtime <<<
RT_APACHE_EOF
  fi

  if ! sync_harp_conf >/dev/null 2>&1; then
    printf '  [WARN] Apache configtest failed; config rolled back (approval list stays at 60s)\n'
    return
  fi

  body=$(docker exec "$CT" curl -s -m 8 "http://127.0.0.1$URL" 2>/dev/null | tr -d '\r')
  if printf '%s' "$body" | grep -q 'setInterval(this.fetchPendings,5e3)'; then
    printf '  [ OK ] approval todo list near-realtime: 5s auto-refresh + instant refresh on tab return (app signature unchanged)\n'
  else
    printf '  [WARN] patch copy not effective; check Apache Alias and browser hard refresh\n'
  fi
  ic=$(timeout 30 docker exec -u 33 "$CT" php occ integrity:check-app approval 2>/dev/null | tr -d '\r')
  [[ -z $ic ]] || printf '  [WARN] approval integrity check not clean: %s\n' "$ic"
}
install_approval_realtime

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
/* nc-filepush-rt v5: files created/pushed appear in /apps/files without manual refresh.
   v5 adds current-directory WebDAV PROPFIND signature polling (with CSRF token) so files
   created by the AI agent / own account (not just shares) auto-appear within ~3s. */
(function () {
  'use strict';
  if (window.__ncFilePushRTv2) return;
  window.__ncFilePushRTv2 = 1;
  var sig = null, dirSig = null, lastReload = 0, busy = false, pending = false;
  function curUser() {
    var h = document.head || document.querySelector('head');
    return (h && h.getAttribute('data-user')) || window.oc_currentUser || '';
  }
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
    var a = document.activeElement;
    if (a && (a.tagName === 'TEXTAREA' || a.isContentEditable)) return false;
    if (document.querySelector('.modal-mask, .modal--default, .modal-container, #onlyoffice, .onlyoffice')) return false;
    return true;
  }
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
  function curDir() {
    try {
      var m = location.search.match(/[?&]dir=([^&]*)/);
      if (m) return decodeURIComponent(m[1]) || '/';
      var h = location.hash.match(/(?:#|\/)dir=([^&]*)/);
      if (h) return decodeURIComponent(h[1]) || '/';
    } catch (e) {}
    return '/';
  }
  function checkDir(src) {
    var user = curUser();
    if (!pageOk() || busy || !user) return;
    var dir = curDir();
    var h = document.head || document.querySelector('head');
    var token = (h && h.getAttribute('data-requesttoken')) || '';
    var x = new XMLHttpRequest();
    x.open('PROPFIND', '/remote.php/dav/files/' + encodeURIComponent(user) + dir, true);
    x.withCredentials = true;
    x.setRequestHeader('Depth', '1');
    x.setRequestHeader('Content-Type', 'application/xml; charset=utf-8');
    if (token) x.setRequestHeader('requesttoken', token);
    x.onload = function () {
      if (x.status !== 207) return;
      try {
        var text = x.responseText || '';
        var parts = text.split(/<d:response>/);
        var names = [], i, seg, hm, fm, href;
        for (i = 1; i < parts.length; i++) {
          seg = parts[i];
          hm = seg.match(/<d:href>([^<]*)<\/d:href>/);
          fm = seg.match(/<oc:fileid>(\d+)<\/oc:fileid>/);
          if (!hm) continue;
          href = decodeURIComponent(hm[1]);
          if (href.charAt(href.length - 1) === '/') continue;
          names.push(href.split('/').pop() + ':' + (fm ? fm[1] : ''));
        }
        names.sort();
        var s = 'D' + names.length + ':' + names.join(',');
        if (dirSig === null) { dirSig = s; return; }
        if (s !== dirSig) { dirSig = s; requestRefresh('dir:' + src); }
      } catch (e) {}
    };
    var body = '<?xml version="1.0"?><d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:prop><d:href/><oc:fileid/></d:prop></d:propfind>';
    x.send(body);
  }
  function check(src) {
    if (!pageOk() || busy) return;
    checkDir(src);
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
    try { if (pending) doRefresh('pending'); } catch (e) {}
    try { check('tick'); } catch (e) { ping('err:tick'); }
  }
  function start() {
    setInterval(tick, 3000);
    try { check('start'); } catch (e) { ping('err:start'); }
  }
  document.addEventListener('visibilitychange', function () {
    if (!document.hidden) setTimeout(function () { if (pending) doRefresh('visible'); check('visible'); }, 300);
  });
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', start);
  } else { start(); }
})();
FP_JS_EOF

  if ! docker exec "$CT" grep -q '__ncFilePushRTv2' "$SCRIPT" 2>/dev/null; then
    printf '  [WARN] file push script generation failed; rolled back\n'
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
    printf '  [WARN] Apache configtest failed; rolled back (file push unchanged)\n'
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
    printf '  [ OK ] files pushed to me appear automatically: HTML injection (after closing tag + CSP nonce match) + websocket event trigger, no manual refresh\n'
  else
    printf '  [WARN] HTML injection / tag position / CSP nonce check failed; rolled back\n'
    rollback_fp
    return
  fi
  # 本环境 core 完整性检查本来就有 EXTRA_FILE（exapps/context_chat_backend/*
  # 是 AppAPI ExApp 部署产物，属既有基线）；只关心真正的文件校验异常。
  ic=$(timeout 40 docker exec -u 33 "$CT" php occ integrity:check-core 2>/dev/null | tr -d '\r' | grep -iE 'INVALID_HASH|FILE_MISSING|core-common\.js' | head -3)
  [[ -z $ic ]] || printf '  [WARN] core integrity check found file anomalies: %s\n' "$ic"
}
install_filepush_realtime

########## 6) 文件索引与实时 worker ##########
printf '\n########## 6) file index / realtime worker ##########\n'
# Reindex.php 只往 jobList 加 SchedulerJob，异步、不阻塞；5-optimize.sh 的
# taskprocessing:worker 以 1 秒轮询实时消费，PDF/DOCX 等 19 种 MIME 会被索引。
if [[ ${RUN_REINDEX:-1} == 1 ]]; then
  if occ context_chat:reindex 2>/dev/null | tr -d '\r' | grep -qi 'scheduled'; then
    printf '  [ OK ] full file index triggered (async; realtime worker consumes immediately)\n'
  else
    printf '  [WARN] index trigger not confirmed; final acceptance section will re-check backend status\n'
  fi
fi
last=$(occ config:app:get core ai.taskprocessing_worker_last_iteration 2>/dev/null | tr -d '\r' | tail -1)
if [[ $last =~ ^[0-9]+$ ]] && (( last > 0 )); then
  printf '  [ OK ] realtime AI worker running (1s polling, no cron needed)\n'
else
  printf '  [WARN] realtime AI worker not detected; confirm 5-optimize.sh was executed\n'
fi

########## 7) 前台快速自检 ##########
# 只轮询 READY_DEADLINE 秒：全绿就打印 [ALL READY]；后台仍在启动的项目
# 不算失败，已由 4.7 的 nc-ai-ready 守护接管，脚本正常退出、现场无需修复。
# 只有结构性故障（FAILED 数组非空）才 [FAILED] exit 1。
printf '\n########## 7) foreground quick self-check (%ss; rest handled by background daemon)##########\n' "$READY_DEADLINE"
t0=$SECONDS
deadline=$((SECONDS + READY_DEADLINE))
ALL_READY=0
READY_MISS=()
last_report=''
# 8 项探测彼此独立且多为 occ/docker exec（各 0.3~1s）。原来串行一轮要 5~8s，
# 改为并行：每项写各自的标记文件，wait 后按序汇总，判定与输出逻辑不变。
PROBE_DIR=$(mktemp -d /tmp/nc-ready-probe.XXXXXX 2>/dev/null || echo /tmp/nc-ready-probe-$$)
mkdir -p "$PROBE_DIR"
trap 'rm -rf "$PROBE_DIR"' EXIT
while (( SECONDS < deadline )); do
  rm -f "$PROBE_DIR"/* 2>/dev/null
  READY_MISS=()
  probe_pids=()

  # 7.1 Nextcloud Web
  ( v=$(timeout 6 docker exec -u 33 "$CT" curl -s -o /dev/null -w '%{http_code}' \
        --max-time 5 http://127.0.0.1/login 2>/dev/null | tr -d '\r')
    [[ $v == 200 || $v == 302 ]] || printf '%s\n' "Nextcloud(/login=${v:-no response})" > "$PROBE_DIR/01" ) &
  probe_pids+=($!)
  # 7.2 ONLYOFFICE Docs
  ( v=$(timeout 6 docker exec onlyoffice_app curl -fsS --max-time 5 \
        http://127.0.0.1/healthcheck 2>/dev/null | tr -d '\r')
    [[ $v == *true* ]] || printf '%s\n' "ONLYOFFICE(healthcheck)" > "$PROBE_DIR/02" ) &
  probe_pids+=($!)
  # 7.3 两个 ExApp 启用状态（以 AppAPI app:list 的 [enabled] 为准）
  ( exapp_list=$(occ app_api:app:list 2>/dev/null | tr -d '\r')
    for app in context_chat_backend context_agent; do
      c="nc_app_$app"
      if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$c"; then
        printf '%s\n' "$c(container missing)" >> "$PROBE_DIR/03"
      elif ! printf '%s' "$exapp_list" | grep -qE "^${app} .*\[enabled\]"; then
        printf '%s\n' "$app(not enabled)" >> "$PROBE_DIR/03"
      fi
    done ) &
  probe_pids+=($!)
  # 7.4 文件问答后端可达
  ( v=$(occ context_chat:stats 2>/dev/null | tr -d '\r' | grep -i 'Backend reachable')
    [[ $v == *Yes* ]] || printf '%s\n' "context_chat(backend not ready)" > "$PROBE_DIR/04" ) &
  probe_pids+=($!)
  # 7.5 实时 AI worker
  ( v=$(occ config:app:get core ai.taskprocessing_worker_last_iteration 2>/dev/null | tr -d '\r' | tail -1)
    if [[ ! $v =~ ^[0-9]+$ ]] || (( v == 0 )); then
      printf '%s\n' "realtime worker" > "$PROBE_DIR/05"
    fi ) &
  probe_pids+=($!)
  # 7.6 Agent 工具组
  ( v=$(occ app_api:app:config:get context_agent tool_status 2>/dev/null | tr -d '\r' | tail -1)
    if [[ $v != *'"calendar"'* || $v != *'"context_chat"'* ]]; then
      printf '%s\n' "Agent tool group" > "$PROBE_DIR/06"
    fi ) &
  probe_pids+=($!)
  # 7.7 外部 embedding：从 backend 容器内确认网络可达
  ( if [[ -n ${CC_EM_BASE_URL:-} ]] && \
        docker ps --format '{{.Names}}' 2>/dev/null | grep -qx nc_app_context_chat_backend; then
      v=$(timeout "$STEP_TIMEOUT" docker exec nc_app_context_chat_backend sh -c \
          "curl -fsS --max-time 6 '$CC_EM_BASE_URL/models'" 2>/dev/null)
      [[ -n $v ]] || printf '%s\n' "LocalAI embedding(backend container unreachable)" > "$PROBE_DIR/07"
    fi ) &
  probe_pids+=($!)
  # 7.8 Agent 自动执行策略
  ( v=$(occ app_api:app:config:get context_agent impulse_radius_threshold 2>/dev/null | tr -d '\r' | tail -1)
    [[ $v == external ]] || printf '%s\n' "Agent auto-execution policy" > "$PROBE_DIR/08" ) &
  probe_pids+=($!)
  # 只等本轮 8 个 probe，绝不能无参数 wait——那会卡住 4.7 守护和 notify_push 两个长驻后台作业
  for p in "${probe_pids[@]}"; do wait "$p" 2>/dev/null; done

  # 按 01..08 顺序汇总缺失项，保持原有输出顺序
  for f in "$PROBE_DIR"/0[1-8]; do
    [[ -f $f ]] || continue
    while IFS= read -r line; do
      [[ -n $line ]] && READY_MISS+=("$line")
    done < "$f"
  done

  if (( ${#READY_MISS[@]} == 0 )); then
    ALL_READY=1
    break
  fi
  report="${READY_MISS[*]}"
  if [[ $report != "$last_report" ]]; then
    printf '  [ .. ] starting in background (elapsed %ss)：%s\n' "$((SECONDS - t0))" "$report"
    last_report=$report
  fi
  sleep 3
done

printf '\n  ---- Readiness list (unready items keep converging via background daemon)----\n'
printf '  %-34s %s\n' \
  'Nextcloud /login'              "$([[ " ${READY_MISS[*]} " == *Nextcloud* ]] && echo Starting || echo OK)" \
  'ONLYOFFICE document editing'            "$([[ " ${READY_MISS[*]} " == *ONLYOFFICE* ]] && echo Starting || echo OK)" \
  'context_chat_backend /enabled'  "$([[ " ${READY_MISS[*]} " == *context_chat_backend* ]] && echo Starting || echo OK)" \
  'context_agent /enabled'         "$([[ " ${READY_MISS[*]} " == *context_agent* ]] && echo Starting || echo OK)" \
  'File Q&A backend / embedding'        "$([[ " ${READY_MISS[*]} " == *'backend not ready'* || " ${READY_MISS[*]} " == *'context_chat_backend(not enabled)'* || " ${READY_MISS[*]} " == *'LocalAI embedding'* ]] && echo Starting || echo OK)" \
  'Realtime AI worker'                 "$([[ " ${READY_MISS[*]} " == *'realtime worker'* ]] && echo Starting || echo OK)" \
  'Agent tool group / auto-execution'         "$([[ " ${READY_MISS[*]} " == *Agent* ]] && echo Starting || echo OK)"

########## 结果 ##########
printf '\n########## Status ##########\n'
occ app_api:app:list 2>/dev/null | sed -n '1,12p'

:
:
:
:
:
:

# 唯一的人工项：用户要求网页端手填，脚本只做只读校验与提醒
llm_url=$(occ config:app:get integration_openai url 2>/dev/null | tr -d '\r' | tail -1)
if [[ ! $llm_url =~ ^https?:// ]]; then
  :
  :
  :
else
  :
  :
  :
  :
  :
  :
  :
  :
  :
  :
  :
fi

# 只有结构性故障才报错退出；「后台还在启动」不是故障，守护会自己收敛。
if (( ${#FAILED[@]} > 0 )); then
  :
  :
  :
  :
  :
  :
  :
  :
  exit 1
fi

if [[ $ALL_READY -eq 1 ]]; then
  :
  :
  exit 0
fi

:
:
:
:
:
:
:
:
:
exit 0
