#!/usr/bin/env bash
# 第三方软件包引入 —— 当前为空，等待按需重新添加
#
# 基底保持纯净：官方 OpenWrt 25.12 + LuCI + SONiC fullcone 补丁。
# 要引入第三方包时：
#   1. 在 clone_all() 里加一行  clone_pkg <目录名> <owner/repo> <分支> [sub]
#      （第 4 个参数传 sub 表示连子模块一起浅克隆）
#   2. 在 config/base.config 的「第三方软件包」一节加对应 CONFIG_PACKAGE_...=y
#   3. 若上游包需要本地修正，在 patch_vendor() 里加断言式修正（改完必须验到）
#
# 阶段顺序：clone_all → patch_vendor → dedupe。dedupe 必须最后，它会删除 feeds
# 里与 package/custom 同名的副本，避免 buildroot 收集阶段重复定义报错。
# 原先为 helloworld / fchomo 等包准备的工具链换源（golang / node）已一并清空，
# 新包确有需要时再单独添加。
set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

enter "${1:-.}"

CLONE_FAILED=()
CLONE_FAIL_COUNT=0

# clone_pkg <目标名> <owner/repo> <分支> [sub]
# 目录名应等于上游 Makefile 的 PKG_NAME（根 Makefile 无 PKG_NAME 时按目录名回退）。
# 网络抖动很常见，失败重试 3 次；仍失败只记名字，由 clone_all 在阶段末汇总退出。
clone_pkg() {
	local name="$1" repo="$2" branch="$3" want_sub="${4:-}" try=1
	step "${name}  <= ${repo}@${branch}"
	while :; do
		rm -rf "package/custom/${name}"
		# ${want_sub:+…} 不加引号，靠分词展开成两个独立参数；sub 之外的值一律忽略
		if git clone -q --depth 1 --single-branch ${want_sub:+--recurse-submodules --shallow-submodules} \
			-b "$branch" "https://github.com/${repo}.git" "package/custom/${name}" 2>/dev/null; then
			rm -rf "package/custom/${name}/.github" "package/custom/${name}/.git"
			return 0
		fi
		[ "$try" -ge 3 ] && break
		try=$((try + 1))
		sleep 5
	done
	printf '  ✗ 克隆失败（已重试 3 次）: %s@%s\n' "$repo" "$branch" >&2
	CLONE_FAILED+=("${repo}@${branch}")
	CLONE_FAIL_COUNT=$((CLONE_FAIL_COUNT + 1))
	return 1
}

# ==============================================================================
# 阶段 1/3：克隆第三方上游源（当前为空）
# ==============================================================================
clone_all() {
	step "阶段 1/3 克隆第三方上游源"
	ensure_dir package/custom

	# 在此按需添加，例如：
	#   clone_pkg luci-app-xxx  owner/repo  main
	#   clone_pkg mihomo       owner/repo  master  sub

	if [ "$CLONE_FAIL_COUNT" -gt 0 ]; then
		printf 'ERROR: %d 个上游仓库克隆失败（各已重试 3 次）：\n' "$CLONE_FAIL_COUNT" >&2
		printf '  - %s\n' "${CLONE_FAILED[@]}" >&2
		exit 1
	fi
}

# ==============================================================================
# 阶段 2/3：上游包本地修正（当前为空）
# 加修正时沿用原来的约定：改完必须验到，断言失败直接 die，不静默放过。
# ==============================================================================
patch_vendor() {
	step "阶段 2/3 第三方包本地修正（当前无）"
}

# ==============================================================================
# 阶段 3/3：去重（必须最后一步）
# 删除 feeds 源码树与 package/feeds 符号链接中与 package/custom 同名的副本。
# ==============================================================================
dedupe() {
	step "阶段 3/3 与 custom 同名的 feeds 副本去重"
	[ -d package/custom ] || return 0

	hb_names="$(mktemp)" || die "mktemp 失败"
	find package/custom -mindepth 2 -name Makefile 2>/dev/null | while read -r mk; do
		n=$(grep -oE "^PKG_NAME[[:space:]]*:=[[:space:]]*[A-Za-z0-9._+-]+" "$mk" 2>/dev/null | head -1 | sed -E 's/^PKG_NAME[[:space:]]*:=//')
		if [ -n "$n" ]; then echo "$n"; else echo "$mk" | sed -E 's#package/custom/([^/]+)/.*#\1#'; fi
	done | sed '/^$/d' | sort -u > "$hb_names"

	removed=0
	while read -r n; do
		[ -n "$n" ] || continue
		for d in $(find feeds -maxdepth 3 -mindepth 2 -type d -name "$n" 2>/dev/null); do
			rm -rf "$d"; removed=$((removed + 1))
		done
		for l in $(find package/feeds -maxdepth 2 -name "$n" 2>/dev/null); do
			rm -rf "$l"; removed=$((removed + 1))
		done
	done < "$hb_names"
	rm -f "$hb_names"
	sub "移除 feeds 中与 custom 同名的副本 ${removed} 处"
}

clone_all
patch_vendor
dedupe

step "自定义包目录："
find package/custom -maxdepth 1 -mindepth 1 -type d 2>/dev/null | sort
sub "识别到的 Makefile 数：$(find package/custom -name Makefile 2>/dev/null | wc -l)"
