#!/usr/bin/env bash
# ==============================================================================
# 把产物发布到 GitHub Release
#
# 同一版本号会被重复构建，所以这里按「覆盖发布」处理：
#   - Release 不存在 → 创建（GitHub 会同时自动创建 tag）
#   - 已存在         → 更新标题，删掉这次没有产出的旧资产，再覆盖同名资产
# 不删除多余资产的话，改了配置之后再发版，Release 上会同时挂着新旧两批固件，
# 下载的人拿到哪一批全看运气。
#
# 为什么不用 gh release create --verify-tag：那个选项要求 tag 已存在，
# 而本仓库的 workflow 从不推 tag（GITHUB_TOKEN 不能把 ref 指向改过 workflow 的
# commit）。结果就是 gh 报 "tag doesn't exist, aborting"，脚本却继续跑并返回 0，
# Release 静默没发布。改用 REST API 创建 Release，GitHub 会自动建 tag。
#
# 用法：publish-release.sh <tag> <版本号> <产物目录>
# 依赖：gh CLI 已登录（GH_TOKEN）
# ==============================================================================

set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

TAG="${1:?用法: publish-release.sh <tag> <版本号> <产物目录>}"
VER="${2:?用法: publish-release.sh <tag> <版本号> <产物目录>}"
DIST="${3:?用法: publish-release.sh <tag> <版本号> <产物目录>}"

require_dir "$DIST"
count=$(find "$DIST" -maxdepth 1 -type f | wc -l | tr -d ' ')
[ "$count" -gt 0 ] || die "$DIST 里没有文件，拒绝发布空 Release"

# 产物来源的 commit 由调用方给 SOURCE_COMMIT。
# 不能用 GITHUB_SHA：它是 Actions 的保留变量，在 env: 里覆盖会被忽略。
notes="OpenWrt ${VER}，构建自 ${SOURCE_COMMIT:-未知}。
校验和见 sha256sums-<设备>.txt，包清单见 *.manifest。"

# GITHUB_REPOSITORY 在 Actions 里自动提供（owner/repo）；本地调用时从 git remote 推
if [ -n "${GITHUB_REPOSITORY:-}" ]; then
	REPO="$GITHUB_REPOSITORY"
else
	url="$(git remote get-url origin 2>/dev/null || true)"
	REPO="$(printf '%s' "$url" | sed -E 's#.*github\.com[:/]([^/]+/[^/.]+)(\.git)?/?$#\1#')"
	[ -n "$REPO" ] || die "无法确定仓库名，请设置 GITHUB_REPOSITORY"
fi

if gh release view "$TAG" >/dev/null 2>&1; then
	step "更新已有 Release $TAG"

	# 这次不产出的旧资产要清掉。用 -x 精确整行匹配：子串匹配会把
	# xxx.img.gz 和 xxx.img.gz.sha256 当成同一个。
	keep="$(find "$DIST" -maxdepth 1 -type f -printf '%f\n')"
	removed=0
	while read -r name; do
		[ -n "$name" ] || continue
		if ! grep -qxF "$name" <<<"$keep"; then
			echo "  删除过期资产: $name"
			gh release delete-asset "$TAG" "$name" --yes >/dev/null
			removed=$((removed + 1))
		fi
	done < <(gh release view "$TAG" --json assets --jq '.assets[].name')
	sub "清理 $removed 个过期资产"

	# 说明里带着构建来源 commit，每次都刷新
	gh release edit "$TAG" --title "OpenWrt $VER" --notes "$notes" >/dev/null
else
	step "创建 Release $TAG"
	# REST API 创建 Release 时 GitHub 会自动创建同名 tag（指向默认分支）。
	# 不要求 tag 预存在，绕开 --verify-tag 的静默失败。
	payload="$(mktemp)" || die "mktemp 失败"
	python3 - "$payload" "$TAG" "OpenWrt $VER" "$notes" <<'PY'
import json, sys
path, tag, title, notes = sys.argv[1:5]
json.dump({"tag_name": tag, "name": title, "body": notes, "draft": False, "prerelease": False},
          open(path, 'w', encoding='utf-8'), ensure_ascii=False)
PY
	gh api -X POST "repos/${REPO}/releases" --input "$payload" >/dev/null ||
		die "创建 Release $TAG 失败"
	rm -f "$payload"
	sub "Release $TAG 已创建（tag 由 GitHub 自动生成）"
fi

# 只传普通文件。目录（比如 artifact 带进来的子目录）交给 gh 会报
# "read <path>: is a directory"，一条就把整个发布打成失败。
mapfile -t files < <(find "$DIST" -maxdepth 1 -type f | sort)
step "上传 ${#files[@]} 个文件"
# --clobber：同名资产直接覆盖
gh release upload "$TAG" "${files[@]}" --clobber >/dev/null ||
	die "上传资产到 $TAG 失败"

# 校验：Release 必须真的存在且资产数对得上。不能像以前那样失败也返回 0。
url="$(gh release view "$TAG" --json url --jq .url 2>/dev/null)" ||
	die "发布后查不到 Release $TAG"
assets="$(gh release view "$TAG" --json assets --jq '.assets | length' 2>/dev/null)"
[ "$assets" -ge "$count" ] ||
	die "Release $TAG 只有 $assets 个资产，预期至少 $count 个"

step "发布完成"
echo "$url  资产 $assets 个"
