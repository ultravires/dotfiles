#!/usr/bin/env bash
# Claude Code 状态栏脚本 —— 实时显示：
#   1) 当前工作目录，以及 git 分支（若该目录受 git 管理）
#   2) 当前会话上下文使用情况（token 占用 / 窗口大小 / 百分比）
#   3) 模型账户余额（仅支持提供余额接口的平台，如 DeepSeek）
#
# 说明：
#   - Claude Code 通过 stdin 传入一段 JSON，其中 cwd / workspace.current_dir
#     为当前工作目录，context_window 字段包含当前会话的实时上下文占用。
#   - 脚本每 ~300ms 去抖调用一次，务必轻量：目录/分支部分只做一次本地
#     `git` 查询；上下文部分零网络、零 token 消耗；余额部分带缓存 +
#     后台刷新，热路径只读缓存文件，不阻塞状态栏。
#   - stdout 的第一行即为状态栏文本；解析失败时输出空行，状态栏自动隐藏。
#   - 各字段带 ANSI 颜色（目录/分支/模型/进度条/余额），设置 NO_COLOR=1 关闭。
#
# 依赖：jq（/usr/bin/jq）、curl（/usr/bin/curl）

set -uo pipefail

# ===================== 配置 =====================
BALANCE_CACHE="$HOME/.claude/statusline-balance.cache"   # 余额缓存文件
BALANCE_LOCK="$HOME/.claude/statusline-balance.lock"     # 刷新互斥锁（目录）
BALANCE_TTL=300      # 余额缓存有效期（秒），到期后后台刷新
LOCK_STALE=60        # 锁残留判定（秒），超过则视为僵死锁并清理

# ===================== 颜色 =====================
# 状态栏以管道方式渲染，不做 tty 判断；设置 NO_COLOR=1 可整体关闭颜色
if [ -n "${NO_COLOR:-}" ]; then
  C_RESET=""; C_DIR=""; C_BRANCH=""; C_MODEL=""; C_DIM=""
  C_OK=""; C_WARN=""; C_BAD=""; C_BAL=""
else
  C_RESET=$'\033[0m'
  C_DIR=$'\033[1;34m'      # 目录：亮蓝
  C_BRANCH=$'\033[35m'     # 分支：品红
  C_MODEL=$'\033[1;36m'    # 模型：亮青
  C_DIM=$'\033[2m'         # 次要信息 / 分隔符：暗淡
  C_OK=$'\033[32m'         # 占用 <50%：绿
  C_WARN=$'\033[33m'       # 占用 50–79%：黄
  C_BAD=$'\033[1;31m'      # 占用 ≥80%：亮红
  C_BAL=$'\033[32m'        # 余额：绿
fi

# ===================== 平台 / 凭据识别 =====================
# 读取 API 基础地址（优先环境变量，回退到 settings.json）
api_base() {
  local b="${ANTHROPIC_BASE_URL:-}"
  [ -n "$b" ] || b="$(jq -r '.env.ANTHROPIC_BASE_URL // empty' "$HOME/.claude/settings.json" 2>/dev/null)"
  printf '%s' "$b"
}

# 读取 API Token（优先环境变量，回退到 settings.json）
api_token() {
  local t="${ANTHROPIC_AUTH_TOKEN:-}"
  [ -n "$t" ] || t="$(jq -r '.env.ANTHROPIC_AUTH_TOKEN // empty' "$HOME/.claude/settings.json" 2>/dev/null)"
  printf '%s' "$t"
}

# 余额查询接口；不支持余额的平台返回空（并非所有模型都有余额）
balance_url() {
  case "$(api_base)" in
    *deepseek*) printf 'https://api.deepseek.com/user/balance' ;;
    *)          printf '' ;;
  esac
}

# 金额格式化：CNY -> ¥，USD -> $，其它 -> "金额 币种"
fmt_balance() {
  case "${2:-CNY}" in
    CNY) printf '¥%s' "$1" ;;
    USD) printf '$%s' "$1" ;;
    *)   printf '%s %s' "$1" "$2" ;;
  esac
}

# ===================== 余额缓存读取 =====================
# 输出格式化后的余额字符串；无缓存则输出空
read_cached_balance() {
  [ -f "$BALANCE_CACHE" ] || { printf ''; return 0; }
  local bal cur
  bal="$(jq -r '.balance // empty' "$BALANCE_CACHE" 2>/dev/null)"
  cur="$(jq -r '.currency // "CNY"' "$BALANCE_CACHE" 2>/dev/null)"
  [ -n "$bal" ] && fmt_balance "$bal" "$cur" || printf ''
}

# 缓存是否仍在有效期内；0=有效 1=过期或缺失
cache_fresh() {
  [ -f "$BALANCE_CACHE" ] || return 1
  local t; t="$(jq -r '.t // 0' "$BALANCE_CACHE" 2>/dev/null)"
  [ -n "$t" ] || return 1
  [ "$(( $(date +%s) - t ))" -lt "$BALANCE_TTL" ] 2>/dev/null
}

# ===================== 余额后台刷新 =====================
refresh_balance() {
  local url token
  url="$(balance_url)"; [ -n "$url" ] || return 0
  token="$(api_token)";  [ -n "$token" ] || return 0

  # 加锁（mkdir 原子）；已加锁则判断是否僵死，必要时清理重试
  if ! mkdir "$BALANCE_LOCK" 2>/dev/null; then
    local now age
    now="$(date +%s)"
    age=$(( now - $(stat -f %m "$BALANCE_LOCK" 2>/dev/null || printf '%s' "$now") ))
    if [ "$age" -gt "$LOCK_STALE" ]; then
      rmdir "$BALANCE_LOCK" 2>/dev/null
      mkdir "$BALANCE_LOCK" 2>/dev/null || return 0
    else
      return 0
    fi
  fi

  # 后台抓取并写缓存（不阻塞状态栏热路径）；完成后释放锁
  (
    resp="$(curl -sS --max-time 5 -H "Authorization: Bearer $token" "$url" 2>/dev/null)" || resp=""
    bal="$(printf '%s' "$resp" | jq -r 'if (.is_available == true) and ((.balance_infos // []) | length > 0) then (.balance_infos[0].total_balance | tostring) else empty end' 2>/dev/null)"
    cur="$(printf '%s' "$resp" | jq -r 'if ((.balance_infos // []) | length > 0) then (.balance_infos[0].currency // "CNY") else "CNY" end' 2>/dev/null)"
    now="$(date +%s)"
    tmp="${BALANCE_CACHE}.$$"
    if [ -n "$bal" ]; then
      # 成功：写入新余额
      printf '{"t":%s,"balance":"%s","currency":"%s"}' "$now" "$bal" "$cur" > "$tmp" 2>/dev/null && mv "$tmp" "$BALANCE_CACHE" 2>/dev/null
    elif [ -f "$BALANCE_CACHE" ]; then
      # 失败：仅刷新时间戳、保留旧余额，避免每个 tick 都重试
      jq --argjson t "$now" '.t = $t' "$BALANCE_CACHE" > "$tmp" 2>/dev/null && mv "$tmp" "$BALANCE_CACHE" 2>/dev/null
    fi
    rmdir "$BALANCE_LOCK" 2>/dev/null
  ) </dev/null >/dev/null 2>&1 &
  disown 2>/dev/null || true
}

# 输出余额展示字符串；无余额（平台不支持 / 未抓到）则输出空
get_balance() {
  [ -n "$(balance_url)" ] || return 0
  local out
  out="$(read_cached_balance)"
  cache_fresh || refresh_balance
  printf '%s' "$out"
}

# ===================== 工作目录 / Git 分支 =====================
# 目录展示：$HOME 简写为 ~；过长时只保留末两级目录
fmt_dir() {
  local d="$1" out
  [ -n "$d" ] || return 0
  case "$d" in
    "$HOME")   out="~" ;;
    "$HOME"/*) out="~${d#"$HOME"}" ;;
    *)         out="$d" ;;
  esac
  if [ "${#out}" -gt 40 ] && [ "${out#*/}" != "$out" ]; then
    local parent="${out%/*}"
    out="…/${parent##*/}/${out##*/}"
  fi
  printf '%s' "$out"
}

# 当前分支；非 git 仓库输出空。detached HEAD 时回退为短 SHA。
# --no-optional-locks 避免与其它 git 操作抢锁。
git_branch() {
  local d="$1" b
  [ -n "$d" ] && [ -d "$d" ] || return 0
  b="$(git --no-optional-locks -C "$d" symbolic-ref --short -q HEAD 2>/dev/null)" \
    || b="$(git --no-optional-locks -C "$d" rev-parse --short HEAD 2>/dev/null)"
  [ -n "$b" ] && printf '%s' "$b"
}

# ===================== 上下文解析 =====================
json="$(cat)"
work_dir="$(jq -r '(.workspace.current_dir // .cwd // .workspace.project_dir // empty)' <<<"$json" 2>/dev/null)"
line="$(jq -er \
  --arg cm "$C_MODEL" --arg cd "$C_DIM" --arg cg "$C_OK" \
  --arg cy "$C_WARN"  --arg cr "$C_BAD"  --arg cz "$C_RESET" '
  def num: if . == null then 0 else tonumber end;

  # token 数量 -> 人类可读（k / M，与 Claude Code 一致使用 1000 进制）
  def human($n):
    if $n >= 1000000 then (((($n / 1000000) * 10) | floor) / 10 | tostring) + "M"
    elif $n >= 1000 then (((($n / 1000) * 10) | floor) / 10 | tostring) + "k"
    else ($n | tostring) end;

  # 重复字符串 n 次（n<=0 时输出空）
  def rep($s; $n): [range(0; (if $n < 0 then 0 else $n end))] | map($s) | join("");

  # 10 格进度条：已用段用占用色，空白段用暗色，末尾统一复位
  def bar($p; $c; $d; $z):
    (($p / 10) | round | if . < 0 then 0 elif . > 10 then 10 else . end) as $n
    | $c + rep("▰"; $n) + $d + rep("▱"; 10 - $n) + $z;

  . as $in
  | (($in.context_window.used_percentage // 0) | num)      as $used
  | (($in.context_window.total_input_tokens // 0) | num)   as $tin
  | (($in.context_window.context_window_size // 0) | num)  as $win
  | ($in.model.display_name // $in.model.id // "")         as $model
  | if $win > 0 then
      # 占用率决定进度条 / 百分比颜色
      (if $used >= 80 then $cr elif $used >= 50 then $cy else $cg end) as $uc
      | [
          ($cm + (if $model != "" then $model else "ctx" end) + $cz),
          bar($used; $uc; $cd; $cz),
          ($uc + (($used | round) | tostring) + "%" + $cz),
          ($cd + human($tin) + "/" + human($win) + $cz)
        ] + (if $used >= 80 then [$cr + "⚠" + $cz] else [] end)
      | join($cd + " · " + $cz)
    else
      empty
    end
' <<<"$json" 2>/dev/null)" || line=""

# 分隔符同样使用暗色
sep="${C_DIM} · ${C_RESET}"

# ===================== 目录 / 分支前缀 =====================
dir_disp="$(fmt_dir "$work_dir")"
branch="$(git_branch "$work_dir")"
prefix=""
if [ -n "$dir_disp" ]; then
  prefix="${C_DIR}${dir_disp}${C_RESET}"
fi
if [ -n "$branch" ]; then
  prefix="${prefix:+$prefix }${C_DIM}⎇${C_RESET} ${C_BRANCH}${branch}${C_RESET}"
fi
if [ -n "$prefix" ] && [ -n "$line" ]; then
  line="${prefix}${sep}${line}"
elif [ -n "$prefix" ]; then
  line="$prefix"
fi

# ===================== 拼接余额 =====================
balance="$(get_balance)"
if [ -n "$balance" ]; then
  line="${line:+$line$sep}${C_BAL}${balance}${C_RESET}"
fi

printf '%s\n' "$line"
