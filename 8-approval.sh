#!/bin/bash
###############################################################################
# 8-approval.sh - Multi-party approval workflow (standalone, idempotent)
# Migrated from 4-deploy.sh. Can be run independently:
#   bash 8-approval.sh
# Chain: 待监理审批 --jianli--> 待建设审批 --jianshe--> 待施工审批 --shigong--> 已同意
# mechanism: approval native tag-chain (TagAssignedEvent auto-advances each step).
# A card titled 【审批】xxx with description "fileid=N" starts the flow; the
# background daemon mirrors the current status onto the card title in real time.
###############################################################################

if [[ $UID -ne 0 ]]; then
  echo "[ERROR] Must be root."
  exit 1
fi

CT=nextcloud_app
STEP_TIMEOUT=${STEP_TIMEOUT:-20}
SRC=/root/nc-approval-flow.py
DST=/nextcloud/nc-approval-flow.py
TOK=/nextcloud/.approval_flow_token
CONF=/nextcloud/approval-flow.env
API='http://127.0.0.1'

occ() { timeout "$STEP_TIMEOUT" docker exec -u 33 "$CT" php occ "$@" 2>/dev/null | tr -d '\r'; }
DB_PASS=$(grep -E 'MYSQL_ROOT_PASSWORD' /nextcloud/docker-compose.yml 2>/dev/null \
  | head -1 | sed -E 's/.*MYSQL_ROOT_PASSWORD[:=] *//; s/^["'\'']//; s/["'\'']$//' | tr -d '\r')

echo "[INFO] Waiting for platform initialization to configure approval workflow."
for _i in $(seq 1 90); do
  occ status 2>/dev/null | grep -q 'installed: true' && break
  sleep 1
done

# approval-chain PHP apps (idempotent): deck for board mirror, workflowengine is approval prerequisite
for app in deck workflowengine approval; do
  occ app:enable "$app" >/dev/null 2>&1 || true
done

if [[ ! -s $SRC ]]; then
  echo "[ERROR] Missing $SRC, approval workflow not configured."
  exit 1
fi

echo "[INFO] Deploying multi-party approval workflow (supervision/construction/builder chain)."
install -m 0755 "$SRC" "$DST"

# Shared board/stack + chain. Daemon finds the board by title; these are fallbacks.
cat > "$CONF" <<'AF_CONF_EOF'
USER=admin
BOARD_ID=2
STACK_ID=6
CHAIN=jianli,jianshe,shigong
ENABLED=1
AF_CONF_EOF

# Dedicated app password (idempotent: reuse if present).
if [[ ! -s $TOK ]]; then
  newtok=$(occ user:add-app-password admin --name=approvalflow -n 2>/dev/null \
    | grep -A1 'app password:' | tail -1 | tr -d '\r\n ')
  if [[ -n $newtok ]]; then
    printf '%s\n' "$newtok" > "$TOK"; chmod 600 "$TOK"
  fi
fi
AUTHTOK="admin:$(cat "$TOK" 2>/dev/null)"

# ---- native tag chain: 5 tags (idempotent) ----
# Never hardcode numeric IDs: oc_systemtag ids restart from 1 after reinstall.
TAGAPI="$API/remote.php/dav/systemtags"
ensure_tag() {
  local name=$1 list
  list=$(curl -sS --max-time 10 -u "$AUTHTOK" -H 'Content-Type: application/xml' \
    -X PROPFIND "$TAGAPI/" \
    --data-binary '<?xml version="1.0"?><d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:prop><oc:id/><oc:display-name/></d:prop></d:propfind>' 2>/dev/null)
  if printf '%s' "$list" | grep -qF "$name"; then return 0; fi
  curl -sS --max-time 10 -u "$AUTHTOK" -H 'Content-Type: application/json' \
    -X POST "$TAGAPI" \
    --data-binary "{\"name\":\"$name\",\"userVisible\":true,\"userAssignable\":true,\"canAssign\":true}" \
    -o /dev/null 2>/dev/null
  :
}
echo "[INFO] Creating 5 approval status tags."
ensure_tag '待监理审批'
ensure_tag '待建设审批'
ensure_tag '待施工审批'
ensure_tag '已同意'
ensure_tag '已拒绝'

# Resolve real IDs by name (HEX(name) is locale-independent).
tag_id() {
  local hex
  hex=$(printf '%s' "$1" | od -An -tx1 | tr -d ' \n' | tr 'a-f' 'A-F')
  docker exec nextcloud_mysql sh -c "mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" -N -B nextcloud -e \"SELECT id FROM oc_systemtag WHERE HEX(name)='$hex'\" 2>/dev/null" | tr -d '\r\n '
}
T_JIANLI=$(tag_id '待监理审批')
T_JIANSHE=$(tag_id '待建设审批')
T_SHIGONG=$(tag_id '待施工审批')
T_DONE=$(tag_id '已同意')
T_REJECTED=$(tag_id '已拒绝')
:
if [[ -z $T_JIANLI || -z $T_JIANSHE || -z $T_SHIGONG || -z $T_DONE || -z $T_REJECTED ]]; then
  echo "[ERROR] Failed to resolve approval tag IDs, workflow not configured."
  exit 1
fi

# ---- 3 native chain rules (idempotent, keyed by real pending tag id) ----
RULESAPI="$API/index.php/apps/approval"
rules=$(curl -sS --max-time 10 -u "$AUTHTOK" \
  -H 'OCS-APIREQUEST: true' -H 'Accept: application/json' \
  "$RULESAPI/rules" 2>/dev/null)

make_rule() {
  local pend=$1 appr=$2 rej=$3 approver=$4 desc=$5
  if printf '%s' "$rules" | grep -q "\"tag_pending\":$pend"; then return 0; fi
  local req_args=() i=0 u
  for u in admin jianli jianshe shigong sheji; do
    req_args+=(--data-urlencode "requesters[$i][entityId]=$u" --data-urlencode "requesters[$i][type]=user")
    i=$((i+1))
  done
  curl -sS --max-time 15 -u "$AUTHTOK" -H 'OCS-APIREQUEST: true' \
    -X POST "$RULESAPI/rule" \
    --data-urlencode "tagPending=$pend" --data-urlencode "tagApproved=$appr" \
    --data-urlencode "tagRejected=$rej" \
    --data-urlencode "approvers[0][entityId]=$approver" \
    --data-urlencode 'approvers[0][type]=user' \
    "${req_args[@]}" \
    --data-urlencode "description=$desc" \
    --data-urlencode 'unapproveWhenModified=false' >/dev/null 2>&1
  :
}
echo "[INFO] Creating 3 native approval rules."
make_rule "$T_JIANLI"  "$T_JIANSHE"  "$T_REJECTED" jianli  'step1-jianli'
make_rule "$T_JIANSHE"  "$T_SHIGONG" "$T_REJECTED" jianshe 'step2-jianshe'
make_rule "$T_SHIGONG"  "$T_DONE"    "$T_REJECTED" shigong 'step3-shigong'

# Skill template on host: daemon uses it to auto-install skill for accounts created later.
SKILL_TPL=/nextcloud/approval-skill.md
cat > "$SKILL_TPL" <<'AF_SKILL_EOF' 2>/dev/null
---
name: 发起多方审批流程
description: 当用户要求对某个合同、图纸或文件发起审批流程、走审批、提交多方会签时使用。帮助发起人把文件登记为一条审批流程卡片。
---

# 发起多方审批流程

当用户说"帮我把某文件发起审批流程""这份合同要走会签""提交图纸审批"时执行：

## 流程说明
审批顺序固定：监理单位同意 → 建设单位同意 → 施工单位同意 → 返回发起人"已同意"。
各方在「审批」应用中点"批准"即完成自己那一步，系统自动推进并在看板卡片实时显示状态。

## 你要做的（只需建一张审批卡）
1. 用 files 工具找到用户说的文件，取得它的 fileid（数字 ID）。
2. 用 deck 工具在名为"待会审"的看板建卡：
   - 标题严格为：`【审批】文件名`
   - 描述必须含一行：`fileid=数字`（例如 fileid=250）
3. 回复用户："已发起审批流程，当前等待监理单位同意。"

## 重要
- 标题必须以【审批】开头，描述必须有 fileid= 一行，后台靠这两点识别。
- 你只负责建卡，不要自己点批准、不要改审批规则，后面系统自动流转。
AF_SKILL_EOF
chmod 644 "$SKILL_TPL" 2>/dev/null

# Only install skill for accounts that already exist in the DB. Never pre-create
# data/<uid> for not-yet-created accounts (would cause "file already exists" on
# account creation). New accounts are picked up by the daemon within 10s.
existing_users=$(docker exec nextcloud_mysql mysql -uroot -p"$DB_PASS" -N -B nextcloud \
  -e 'SELECT uid FROM oc_users' 2>/dev/null | tr -d '\r')
echo "[INFO] Distributing approval skill to existing accounts."
SKILL_DIR='Assistant/Context Agent/Skills/发起审批流程'
for u in admin jianli jianshe shigong sheji; do
  printf '%s\n' "$existing_users" | grep -qx "$u" || continue
  base="/var/www/html/data/$u/files"
  docker exec -u 33 "$CT" sh -c "mkdir -p \"$base/$SKILL_DIR\"" 2>/dev/null
  docker exec -i "$CT" sh -c "cat > \"$base/$SKILL_DIR/SKILL.md\"" < "$SKILL_TPL" 2>/dev/null
  docker exec "$CT" sh -c "chown -R 33:33 \"$base/Assistant/Context Agent/Skills\"" 2>/dev/null
  occ files:scan "$u" --path="/$u/files/Assistant" >/dev/null 2>&1
  :
done

# Resident daemon (oneshot + timer, every 10s)
cat > /etc/systemd/system/nc-approval-flow.service <<'AF_SVC_EOF'
[Unit]
Description=Nextcloud multi-party approval board mirror
After=docker.service
Wants=docker.service

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 /nextcloud/nc-approval-flow.py
TimeoutStartSec=60
AF_SVC_EOF
cat > /etc/systemd/system/nc-approval-flow.timer <<'AF_TIMER_EOF'
[Unit]
Description=Run approval flow engine every 10 seconds

[Timer]
OnBootSec=30s
OnUnitActiveSec=10s
AccuracySec=2s
Unit=nc-approval-flow.service
Persistent=false

[Install]
WantedBy=timers.target
AF_TIMER_EOF
systemctl daemon-reload >/dev/null 2>&1
systemctl enable nc-approval-flow.timer >/dev/null 2>&1
systemctl start nc-approval-flow.timer >/dev/null 2>&1
if systemctl is-active --quiet nc-approval-flow.timer; then
  echo "[INFO] Approval board daemon started (sync every 10s)."
else
  echo "[ERROR] Approval board daemon failed to start."
  exit 1
fi

echo "[SUCCESS] Approval workflow configuration completed."
