#!/usr/bin/env bash
# 校验一次运行是否覆盖了全部预期仓库。
#
# 背景：Finalize 过去只看 needs.backup.result，某个分片在 Setup 阶段失败时
# 不会产生 manifest/failed 文件，Release 却照常发布，正文还写着“全部成功”。
# 本脚本按预期清单核对 manifest.tsv + failed.tsv，把没有任何结果的仓库补进
# failed.tsv，供 report.sh / summary.sh / alert.sh 使用；调用方据此把 Release
# 标为 pre-release 并让运行失败。
#
# 用法：bash scripts/completeness.sh
#
# 环境变量：
#   WORKSPACE        工作目录（默认当前目录）
#   EXPECTED_MODE    shardmap（默认，读 SHARD_MAP）| shallow（从清单取 #shallow 仓库）
#   SHARD_MAP        shardmap 路径（默认 $WORKSPACE/shardmap.tsv）
#   LIST_FILE        清单（默认 $WORKSPACE/back_ck_url.txt，shallow 模式用）
#   SHARD_TOTAL      分片总数（默认 6）
#   INPUT_LIMIT      workflow_dispatch 的 limit；>0 时不要求覆盖全量
#   INPUT_FILTER     workflow_dispatch 的 filter；非空时不要求覆盖全量
#   MANIFEST_FILE    默认 $WORKSPACE/manifest.tsv
#   FAILED_FILE      默认 $WORKSPACE/failed.tsv
#   COMPLETENESS_OUT 默认 $WORKSPACE/completeness.txt
#
# 输出：
#   completeness.txt   mode / expected / covered / missing / failed / missing_shards
#   $GITHUB_OUTPUT     incomplete=0|1、failed=N、expected=N、missing=N
set -Eeuo pipefail
export LC_ALL=C

WORKSPACE=${WORKSPACE:-$(pwd)}
EXPECTED_MODE=${EXPECTED_MODE:-shardmap}
SHARD_MAP=${SHARD_MAP:-$WORKSPACE/shardmap.tsv}
LIST_FILE=${LIST_FILE:-$WORKSPACE/back_ck_url.txt}
SHARD_TOTAL=${SHARD_TOTAL:-6}
INPUT_LIMIT=${INPUT_LIMIT:-0}
INPUT_FILTER=${INPUT_FILTER:-}
MANIFEST=${MANIFEST_FILE:-$WORKSPACE/manifest.tsv}
FAILED=${FAILED_FILE:-$WORKSPACE/failed.tsv}
OUT=${COMPLETENESS_OUT:-$WORKSPACE/completeness.txt}

[[ $SHARD_TOTAL =~ ^[1-9][0-9]*$ ]] || SHARD_TOTAL=1
[[ $INPUT_LIMIT =~ ^[0-9]+$ ]] || INPUT_LIMIT=0
[[ -f $MANIFEST ]] || printf 'repo\turl\tasset\tbytes\tsha256\tcommit\tbacked_up_at\n' > "$MANIFEST"
[[ -f $FAILED ]] || : > "$FAILED"

emit() {
  [[ -n ${GITHUB_OUTPUT:-} ]] && printf '%s\n' "$1" >> "$GITHUB_OUTPUT"
  return 0
}

count_failed() {
  awk 'NF>=1 && $1!=""' "$FAILED" | wc -l | tr -d ' '
}

write_out() {
  local mode=$1 expected=$2 covered=$3 missing=$4 failed=$5 shards=${6:-} incomplete=0
  if (( missing > 0 )) || [[ $mode == unverified ]]; then
    incomplete=1
  fi
  {
    printf 'mode=%s\n' "$mode"
    printf 'expected=%s\n' "$expected"
    printf 'covered=%s\n' "$covered"
    printf 'missing=%s\n' "$missing"
    printf 'failed=%s\n' "$failed"
    printf 'missing_shards=%s\n' "$shards"
    printf 'generated_at=%s\n' "$(date -u +%FT%TZ)"
  } > "$OUT"
  emit "incomplete=$incomplete"
  emit "failed=$failed"
  emit "expected=$expected"
  emit "missing=$missing"
}

failed=$(count_failed)

# 手动子集运行（limit/filter）只处理部分清单，不做全量覆盖校验。
if (( INPUT_LIMIT > 0 )) || [[ -n $INPUT_FILTER ]]; then
  echo "手动子集运行（limit=$INPUT_LIMIT filter=${INPUT_FILTER:-}），跳过全量完整性校验"
  write_out partial 0 0 0 "$failed"
  exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
keys="$tmp/expected.tsv"
: > "$keys"

case $EXPECTED_MODE in
  shardmap)
    if [[ ! -f $SHARD_MAP ]]; then
      echo "::error::shardmap 不存在（$SHARD_MAP），无法校验分片完整性"
      write_out unverified 0 0 0 "$failed"
      exit 0
    fi
    awk -F'\t' '
      NF >= 3 && $1 != "" && $2 != "" && !($1 == "owner" && $2 == "repo") {
        key = tolower($1 "/" $2)
        if (!seen[key]++) printf "%s\t%s/%s\t%s\n", key, $1, $2, $3
      }
    ' "$SHARD_MAP" | sort -t$'\t' -k1,1 > "$keys"
    ;;
  shallow)
    if [[ ! -f $LIST_FILE ]]; then
      echo "::error::清单不存在（$LIST_FILE），无法校验浅克隆仓库完整性"
      write_out unverified 0 0 0 "$failed"
      exit 0
    fi
    : > "$tmp/shallow-raw.tsv"
    i=0
    while IFS= read -r line; do
      shallow=0
      [[ $line == *'#shallow'* ]] && shallow=1
      (( shallow )) || continue
      url=${line%%#*}
      url=${url//[[:space:]]/}
      [[ -z $url ]] && continue
      if [[ $url =~ ^(https?://|git@)github\.com[:/]([^/]+)/(.+)$ ]]; then
        owner=${BASH_REMATCH[2]}
        repo=${BASH_REMATCH[3]%.git}
        repo=${repo%/}
        key=$(printf '%s/%s' "$owner" "$repo" | tr '[:upper:]' '[:lower:]')
        printf '%s\t%s/%s\t%s\n' "$key" "$owner" "$repo" "$(( i % SHARD_TOTAL ))" >> "$tmp/shallow-raw.tsv"
        i=$((i + 1))
      fi
    done < "$LIST_FILE"
    awk -F'\t' '!seen[$1]++' "$tmp/shallow-raw.tsv" | sort -t$'\t' -k1,1 > "$keys"
    ;;
  *)
    echo "::error::未知 EXPECTED_MODE：$EXPECTED_MODE（应为 shardmap 或 shallow）"
    exit 2
    ;;
esac

expected=$(wc -l < "$keys" | tr -d ' ')

{
  awk -F'\t' 'NR>1 && $1!="" {print tolower($1)}' "$MANIFEST"
  awk -F'\t' 'NF>=1 && $1!="" {print tolower($1)}' "$FAILED"
} | sort -u > "$tmp/covered.txt"

covered=$(awk -F'\t' 'NR==FNR {ok[$1]=1; next} ($1 in ok) {c++} END {print c+0}' \
  "$tmp/covered.txt" "$keys")

missing=0
while IFS=$'\t' read -r key orig shard; do
  [[ -z $key ]] && continue
  if ! grep -qxF -- "$key" "$tmp/covered.txt"; then
    printf '%s\t分片 %s 未产生结果（分片任务未完成或结果未上传）\n' "$orig" "$shard" >> "$FAILED"
    missing=$((missing + 1))
  fi
done < "$keys"

# 去重，避免重复运行本脚本时 same repo 被追加多次。
if [[ -s $FAILED ]]; then
  sort -u -o "$FAILED" "$FAILED"
fi
failed=$(count_failed)

missing_shards=""
for ((i = 0; i < SHARD_TOTAL; i++)); do
  if [[ ! -f $WORKSPACE/manifest-shard-$i.tsv && ! -f $WORKSPACE/failed-shard-$i.tsv ]]; then
    missing_shards+="${missing_shards:+,}$i"
  fi
done

echo "完整性校验：预期 $expected 个仓库，已覆盖 $covered，缺失 $missing（缺失分片：${missing_shards:-无}）"
if (( missing > 0 )); then
  echo "::error::本次运行有 $missing 个仓库没有任何结果（已补进 failed.tsv），Release 将按 pre-release 发布"
fi

write_out full "$expected" "$covered" "$missing" "$failed" "$missing_shards"
