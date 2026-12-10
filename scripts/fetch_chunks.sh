#!/usr/bin/env bash
# =============================================================================
# fetch_chunks.sh
# 在 GitHub Codespaces（或任意 Linux）里把 figshare 大文件【分块下载】，
# 每块下完立刻上传到 GitHub Release，然后删掉本地文件。
# 支持：断点续跑（重跑只下缺的块）、每块 sha256 校验、本次只下 N 块（分批）。
#
# 用法：
#   bash scripts/fetch_chunks.sh --url "https://springernature.figshare.com/ndownloader/files/38249697"
#   bash scripts/fetch_chunks.sh --url "..." --part-mb 1500        # 每块 1500 MB
#   bash scripts/fetch_chunks.sh --url "..." --max-parts 3         # 本次只下 3 块就停
#   bash scripts/fetch_chunks.sh --url "..." --keep                # 下完不删本地（磁盘要够）
#   bash scripts/fetch_chunks.sh --url "..." --no-upload           # 只下载，不上传
#
# 停止后想继续：把同一条命令再跑一遍即可（自动跳过已完成的块）。
# =============================================================================

set -uo pipefail

UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

URL=""
DIR="parts"
PART_MB=1900
PART_BYTES=""
MAX_PARTS=0
UPLOAD=1
KEEP=0
REHASH=0
TAG=""

usage() {
  cat <<'EOF'
用法:
  bash scripts/fetch_chunks.sh --url <直链> [选项]

选项:
  --url, -u     <URL>     要下载的文件直链（必填）
  --dir, -d     <目录>    分块保存目录，默认 parts
  --part-mb, -p <MB>      每块大小，默认 1900（GitHub 单附件上限 2 GB）
  --part-bytes  <字节>    每块字节数（调试用，优先于 --part-mb）
  --max-parts   <N>       本次最多下 N 块就停，0 表示不限（分批下载用）
  --tag         <TAG>     Release 标签，默认按文件名+大小自动生成
  --keep                  下完不删本地副本（默认上传后即删，省磁盘）
  --no-upload             只下载，不上传到 Release
  --rehash                重跑时强制重新计算已存在分块的 sha256
  --help, -h              显示本帮助
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --url|-u)        URL="$2"; shift 2 ;;
    --dir|-d)        DIR="$2"; shift 2 ;;
    --part-mb|-p)    PART_MB="$2"; shift 2 ;;
    --part-bytes)    PART_BYTES="$2"; shift 2 ;;
    --max-parts)     MAX_PARTS="$2"; shift 2 ;;
    --tag)           TAG="$2"; shift 2 ;;
    --keep)          KEEP=1; shift ;;
    --no-upload)     UPLOAD=0; shift ;;
    --rehash)        REHASH=1; shift ;;
    --help|-h)       usage; exit 0 ;;
    *) echo "未知参数：$1"; usage; exit 2 ;;
  esac
done

[ -z "$URL" ] && { echo "缺少 --url"; usage; exit 2; }

human() {
  if command -v numfmt >/dev/null 2>&1; then numfmt --to=iec --suffix=B "$1"; else echo "$1B"; fi
}

sha_of() {   # 用 stdin 计算，避免 GNU coreutils 在路径含反斜杠时加 "\" 前缀
  sha256sum < "$1" | awk '{print $1}'
}

mkdir -p "$DIR"
MANIFEST="$DIR/manifest.txt"

# ---------------------------------------------------------------- 1. 探测大小
echo "== 1/4 探测文件 =="
HDR=$(curl -sSIL --max-time 60 -A "$UA" "$URL" 2>/dev/null || true)
CODE=$(printf '%s\n' "$HDR" | awk '/^HTTP\//{c=$2} END{print c}')
TOTAL=$(printf '%s\n' "$HDR" | awk 'BEGIN{IGNORECASE=1} /^content-length:/{v=$2} END{gsub(/\r/,"",v); print v+0}')

if [ "$CODE" != "200" ] && [ "$CODE" != "206" ]; then
  echo "[错误] 服务器返回 HTTP ${CODE:-无响应}"
  if [ "$CODE" = "403" ]; then
    echo "       figshare 的防火墙拦了 Codespaces 这个出口 IP。"
    echo "       改用 115 离线下载，或用香港云服务器中转（见 LUMIERE下载指南.md）。"
  fi
  exit 1
fi

if [ "${TOTAL:-0}" -le 0 ]; then
  CR=$(curl -sS -o /dev/null -D - --max-time 60 -A "$UA" -r 0-0 "$URL" \
       | awk 'BEGIN{IGNORECASE=1} /^content-range:/{print $NF}' | tr -d '\r')
  TOTAL=${CR##*/}
fi
[ "${TOTAL:-0}" -gt 0 ] || { echo "[错误] 拿不到文件大小"; exit 1; }

if [ -n "$PART_BYTES" ]; then PART="$PART_BYTES"; else PART=$(( PART_MB * 1024 * 1024 )); fi
COUNT=$(( (TOTAL + PART - 1) / PART ))

echo "    地址：$URL"
echo "    大小：$(human "$TOTAL")  ($TOTAL 字节)"
echo "    分块：每块 $(human "$PART")，共 $COUNT 块"

# ---------------------------------------------------------------- 2. Release
if [ -z "$TAG" ]; then
  base=$(basename "${URL%%\?*}"); base=${base:-data}
  TAG="parts-${base}-${TOTAL}"
fi

ASSETS=""
if [ "$UPLOAD" -eq 1 ]; then
  REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)
  if [ -z "$REPO" ]; then
    echo "[提示] 当前目录不是 GitHub 仓库，或 gh 没登录 → 改为只下载、不上传。"
    UPLOAD=0
  fi
fi

if [ "$UPLOAD" -eq 1 ]; then
  echo ""
  echo "== 2/4 准备 Release：$TAG =="
  if gh release view "$TAG" >/dev/null 2>&1; then
    echo "    复用已有 Release"
  else
    gh release create "$TAG" --title "分卷 $TAG" \
      --notes "source: $URL
total_bytes: $TOTAL
part_bytes: $PART
part_count: $COUNT" || { echo "[错误] 创建 Release 失败：检查仓库 Settings→Actions→General→Workflow permissions 是否给了写权限"; exit 1; }
    echo "    已创建 Release"
  fi
  ASSETS=$(gh release view "$TAG" --json assets -q '.assets[].name' 2>/dev/null || true)
else
  echo ""
  echo "== 2/4 跳过上传（--no-upload）=="
fi

# ---------------------------------------------------------------- 3. 清单
declare -A P_SIZE
declare -A P_SHA

if [ -f "$MANIFEST" ]; then
  m_total=$(awk -F= '/^total_bytes=/{print $2}' "$MANIFEST" | head -1)
  m_part=$(awk -F= '/^part_bytes=/{print $2}' "$MANIFEST" | head -1)
  if [ "$m_total" != "$TOTAL" ] || [ "$m_part" != "$PART" ]; then
    echo ""
    echo "[错误] 目录 $DIR 里已有别的任务（文件大小或分块大小不一致）。"
    echo "       换个 --dir，或删掉 $DIR 后重来。"
    exit 1
  fi
  while IFS=$'\t' read -r n s h; do
    [ -z "${n:-}" ] && continue
    n=${n%$'\r'}; s=${s%$'\r'}; h=${h%$'\r'}
    P_SIZE["$n"]="$s"
    P_SHA["$n"]="$h"
  done < <(awk -F'\t' 'NF==3 && $1 !~ /^#/ {print $0}' "$MANIFEST")
fi

# 按块号顺序重写清单（不用 sort，避免某些环境下 sort 输出 CRLF）
save_manifest() {
  {
    echo "# fetch_chunks manifest v1"
    echo "url=$URL"
    echo "total_bytes=$TOTAL"
    echo "part_bytes=$PART"
    echo "part_count=$COUNT"
    local j n
    for (( j=0; j<COUNT; j++ )); do
      n=$(printf "part_%03d.bin" "$j")
      [ -n "${P_SHA[$n]:-}" ] || continue
      printf '%s\t%s\t%s\n' "$n" "${P_SIZE[$n]}" "${P_SHA[$n]}"
    done
  } > "$MANIFEST"
}

asset_exists() {
  printf '%s\n' "$ASSETS" | grep -qx "$1"
}

upload_manifest() {
  [ "$UPLOAD" -eq 1 ] || return 0
  save_manifest
  gh release upload "$TAG" "$MANIFEST" --clobber >/dev/null 2>&1 \
    && echo "    清单 manifest.txt 已更新到 Release" \
    || echo "    [警告] manifest.txt 上传失败（本地 $MANIFEST 还在，合并时可用它）"
}

download_range() {   # $1=start $2=end $3=输出文件
  local start=$1 end=$2 out=$3 try
  local progress=(-sS)
  [ -t 1 ] && progress=(--progress-bar)
  for try in 1 2 3 4 5; do
    rm -f "$out"
    if curl -fL "${progress[@]}" --connect-timeout 30 --max-time 7200 \
            --speed-time 180 --speed-limit 1024 \
            -A "$UA" -r "${start}-${end}" -o "$out" "$URL"; then
      return 0
    fi
    echo "    第 $try 次失败，15 秒后重试..."
    sleep 15
  done
  return 1
}

# ---------------------------------------------------------------- 4. 主循环
echo ""
echo "== 3/4 开始分块下载 =="
NEW=0

for (( i=0; i<COUNT; i++ )); do
  name=$(printf "part_%03d.bin" "$i")
  start=$(( i * PART ))
  end=$(( start + PART - 1 ))
  [ "$end" -ge "$TOTAL" ] && end=$(( TOTAL - 1 ))
  expect=$(( end - start + 1 ))
  path="$DIR/$name"

  if [ -f "$path" ] && [ "$(stat -c%s "$path")" -eq "$expect" ]; then
    # 本地已完整
    if [ "$REHASH" -eq 1 ] || [ -z "${P_SHA[$name]:-}" ]; then
      echo "    校验 $name ..."
      P_SIZE["$name"]="$expect"
      P_SHA["$name"]="$(sha_of "$path")"
      save_manifest
    fi
    echo "[跳过] $name 已存在（$(human "$expect")）"
  else
    # 本地没有，但 Release 上已有 → 视为完成
    if [ "$UPLOAD" -eq 1 ] && asset_exists "$name" && [ -n "${P_SHA[$name]:-}" ]; then
      echo "[跳过] $name 已上传到 Release"
      continue
    fi

    if [ "$MAX_PARTS" -gt 0 ] && [ "$NEW" -ge "$MAX_PARTS" ]; then
      echo ""
      echo "[暂停] 本次已达到 --max-parts $MAX_PARTS 块，剩下的重跑同一条命令继续。"
      save_manifest
      break
    fi

    [ -f "$path" ] && { echo "[提示] $name 大小不对，重新下载"; rm -f "$path"; }

    echo ""
    echo ">>> $name  第 $((i+1))/$COUNT 块  bytes $start-$end  ($(human "$expect"))"
    if ! download_range "$start" "$end" "$path"; then
      echo "[错误] $name 下载失败，已完成的块都保留，重跑可续。"
      save_manifest
      exit 1
    fi

    got=$(stat -c%s "$path")
    if [ "$got" -ne "$expect" ]; then
      echo "[错误] $name 大小不符：期望 $expect，实际 $got"
      echo "       服务器可能不支持 Range（一次返回整个文件），无法分块下载。"
      rm -f "$path"; save_manifest; exit 1
    fi

    P_SIZE["$name"]="$expect"
    P_SHA["$name"]="$(sha_of "$path")"
    save_manifest
    NEW=$(( NEW + 1 ))
    echo "    sha256=${P_SHA[$name]}"
  fi

  if [ "$UPLOAD" -eq 1 ]; then
    if asset_exists "$name"; then
      [ "$KEEP" -eq 0 ] && [ -f "$path" ] && { rm -f "$path"; echo "    已在 Release 上，删除本地副本"; }
    else
      echo "    上传 $name ..."
      if gh release upload "$TAG" "$path" --clobber; then
        ASSETS="${ASSETS}
$name"
        echo "    上传成功"
        upload_manifest
        [ "$KEEP" -eq 0 ] && { rm -f "$path"; echo "    已删除本地副本（省空间）"; }
      else
        echo "    [警告] 上传失败，本地文件保留；重跑会重试上传"
      fi
    fi
  fi

  df -h . 2>/dev/null | tail -1 | awk '{print "    磁盘剩余：" $4}'
done

save_manifest

# ---------------------------------------------------------------- 收尾
echo ""
echo "== 4/4 进度 =="
done_n=${#P_SIZE[@]}
echo "    已完成 $done_n / $COUNT 块"

if [ "$done_n" -ge "$COUNT" ]; then
  echo ""
  echo "=== 全部分块完成 ==="
  if [ "$UPLOAD" -eq 1 ]; then
    upload_manifest
    REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner)
    echo "Release：https://github.com/$REPO/releases/tag/$TAG"
    echo ""
    echo "国内下载（下载时把 github.com 换成镜像前缀，并用 /releases/download/ 路径）："
    echo "  https://ghfast.top/https://github.com/$REPO/releases/download/$TAG/part_000.bin"
    echo ""
    echo "记得把 $MANIFEST 也下载下来，本地合并时要靠它校验。"
  else
    echo "文件都在 $DIR/ 下，需要自己想办法传回本地。"
  fi
else
  echo "还有 $(( COUNT - done_n )) 块没下，重跑同一条命令即可继续。"
fi
