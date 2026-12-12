#!/usr/bin/env bash
# ==============================================================================
# 编译 OpenWrt，并在失败时把「被 make 吞掉的现场」还原出来
#
# 并行 make 的出错现场经常只剩一行 `ERROR: target/linux failed to build.`，
# 失败子目录内部到底报了什么完全看不到。这里做三件事：
#   1. 编译全程每 5 分钟记一次磁盘/内存曲线（usage.log），ENOSPC / OOM 才有据可查
#   2. 失败时从日志里取「哪个子目录失败的」，只对该子目录单线程重跑（stamp 都在，
#      能直接走到出错点）。报错行可能是 <目录> 也可能是 <目录> [host] 两种形态，
#      后者要重跑 host-compile 而不是 compile。
#   3. 重跑的完整输出写 retry.log，CI 里截尾部作为诊断包
#
# 重跑先 compile 后 install，两段都要看：编译错误在 compile 段，打包/安装错误在
# install 段。嵌套包目录（package/custom/<仓库>/<包>）在顶层 make 里不一定有
# install 目标，报 "No rule to make target" 时退回该目录内直接 make —— make[3]
# 本来就是这么调的，compile 规则必定存在。
#
# 用法：scripts/build.sh <openwrt目录> [日志目录（默认仓库根）]
# 退出码：0 成功 / 1 失败（日志已落在日志目录）
# ==============================================================================

set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

WIN="${1:?用法: build.sh <openwrt目录> [日志目录]}"
LOG="${2:-$ROOT}"
require_dir "$WIN"
ensure_dir "$LOG"

BUILD_LOG="$LOG/build.log"
USAGE_LOG="$LOG/usage.log"
RETRY_LOG="$LOG/retry.log"
# 只保留最近一次重跑的输出，用来判断「顶层没有这个目标」这类一次性结论
STEP_LOG="$LOG/retry-step.log"
enter "$WIN"

# 资源心跳：单独写一个文件，不跟 make 抢 build.log。
# x86 的镜像阶段（vmlinux.debug + rootfs.tar.gz + root.squashfs 同时存在）是整轮
# 构建的磁盘峰值，93G 卷和 15G 内存都在这个点最紧张。
HB_PID=""
heartbeat_start() {
	(
		while :; do
			printf '%s  ' "$(date -u +%H:%M:%S)"
			df -h . | awk 'NR==2{printf "disk used %s / %s (avail %s)  ", $3, $2, $4}'
			free -m 2>/dev/null | awk 'NR==2{printf "mem %sMB / %sMB used", $3, $2}'
			printf '\n'
			sleep 300
		done
	) > "$USAGE_LOG" 2>&1 &
	HB_PID=$!
}

heartbeat_stop() { [ -n "$HB_PID" ] && kill "$HB_PID" 2>/dev/null; return 0; }

resources() {
	echo "----- 资源状况 -----"
	df -h || true
	free -h 2>/dev/null || true
	du -sh build_dir staging_dir dl bin 2>/dev/null || true
	echo "----- 资源曲线（末尾 10 条）-----"
	tail -10 "$USAGE_LOG" 2>/dev/null || true
}

heartbeat_start

# 给编译自身加 timeout，而不是等 GitHub 的 job-level timeout 强杀：
# job 被强杀时 fail-fast，后面的「上传失败诊断包」「保存 ccache」等 if: always()
# 步骤可能来不及跑，日志 blob 也会失效（第七轮 X86 就是这样：跑了 5h54m 撞上
# 355 分钟上限，step 停在 in_progress、没有诊断包、日志取不回来）。
# 320 分钟退出，给 job 留 ~35 分钟做诊断上传与缓存保存；下轮 ccache 命中率
# 97%+，能接着编而不是从头来。可用 BUILD_TIMEOUT_MIN 覆盖。
BUILD_TIMEOUT_MIN="${BUILD_TIMEOUT_MIN:-320}"
# pipefail 已在文件头打开：不加它，tee 会把 make 的失败吞掉
if timeout $(( BUILD_TIMEOUT_MIN * 60 )) make -j$(( $(nproc) + 1 )) 2>&1 | tee "$BUILD_LOG"; then
	heartbeat_stop
	step "编译完成"
	exit 0
fi
heartbeat_stop
# timeout 的退出码是 124：主动告知是超时而非编译错误，便于日志排查
if [ "${PIPESTATUS[0]}" -eq 124 ]; then
	warn "编译达到 ${BUILD_TIMEOUT_MIN} 分钟上限，主动退出以保存诊断包与 ccache"
fi

warn "并行编译失败，单线程重跑失败子目录以拿到完整报错"
resources

# 注意末尾的 || true：找不到匹配时 grep 退出 1，在 set -e 语义下会直接把这一步
# 结束掉，后面「有没有子目录」的分支就跑不到了。
#
# 报错行有两种形态（package/Makefile 与 rules.mk 各吐一种）：
#   ERROR: package/custom/foo failed to build.
#   ERROR: package/feeds/packages/rust [host] failed to build.
# 第二种方括号里是变体名，host 表示失败发生在宿主（host）构建阶段。早先的正则只认
# 第一种，遇到 rust 就匹配不到、退回「整体单线程重跑」——那等于从头再编一遍世界，
# 3600 秒 timeout 一到就被杀，真正的错误反而永远看不到（run 42392767233 就是这样
# 把 rust 的原始报错丢掉的：重跑在 LLVM 1652/3898 处被掐断，只剩 Terminated）。
err_line="$(grep -oE 'ERROR: [^ ]+( \[[A-Za-z_-]+\])? failed to build' "$BUILD_LOG" | tail -1 || true)"
sub_dir="$(awk '{print $2}' <<<"$err_line")"
variant="$(sed -nE 's/^.*\[([A-Za-z_-]+)\].*$/\1/p' <<<"$err_line")"
: > "$RETRY_LOG"

# 一次重跑：输出同进 retry.log（累积）与 retry-step.log（只本次），回显尾部 200 行
retry_once() {
	: > "$STEP_LOG"
	timeout 3600 "$@" 2>&1 | tee -a "$RETRY_LOG" "$STEP_LOG" | tail -200
	return "${PIPESTATUS[0]}"
}

# 顶层目标对包目录是 <dir>/compile、<dir>/install；嵌套包目录在顶层可能没有
# install 规则，那就进目录自己 make —— 必须显式传 TOPDIR，否则 rules.mk 里的
# include $(TOPDIR)/package.mk 会展开成 /package.mk
# 返回值：0 成功 / 2 顶层和目录内都没有这个目标 / 1 拿到真实报错
retry_target() {
	local t="$1"
	retry_once make -j1 V=s "$sub_dir/$t" && return 0
	if grep -q "No rule to make target" "$STEP_LOG"; then
		echo "顶层没有 $sub_dir/$t，改为在该目录内 make" | tee -a "$RETRY_LOG"
		retry_once make -C "$sub_dir" -r -j1 V=s TOPDIR="$PWD" "$t" && return 0
		grep -q "No rule to make target" "$STEP_LOG" && return 2
	fi
	return 1
}

if [ -n "$sub_dir" ]; then
	echo "失败子目录: $sub_dir${variant:+（变体: $variant）}"
	# host 变体失败要去重跑 host-compile，重跑 compile 只会把目标架构那份再编一遍，
	# 根本走不到出错的分支。
	if [ "$variant" = host ]; then
		targets=(host-compile host-install)
	else
		targets=(compile install)
	fi
	for t in "${targets[@]}"; do
		step "重跑 $sub_dir/$t"
		rc=0
		retry_target "$t" || rc=$?
		[ "$rc" -eq 2 ] && continue	# 没这个目标，换下一个
		[ "$rc" -eq 0 ] || break	# 拿到真实报错
	done
elif grep -q 'make\[2\] package/install' "$BUILD_LOG"; then
	# 失败发生在 package/install（打包安装）而不是某个包的 compile：
	# make 在这段把子 make 的输出全吞了，日志里只剩
	#   make[2] package/install
	#   make -r world: build failed
	# 既没有 'ERROR: <子目录> failed to build' 也没有具体报错（第五轮 H68K/BPI-R4
	# 就是这样：诊断包 build-tail.log 只有 make[3] 列表，retry-tail.log 为空）。
	# 这里显式单线程重跑 package/install：此时所有包都已编译完、stamp 都在，
	# 只会重走打包安装逻辑，几分钟内就能拿到真实报错。
	warn "日志显示失败在 package/install 阶段，单线程重跑该目标以拿到完整报错"
	step "重跑 package/install"
	retry_once make -j1 V=s package/install
elif grep -q 'make[2] package/compile' "$BUILD_LOG"; then
	# 其它没有子目录标记的 package 阶段失败：同样只重跑该阶段，不做全量重跑
	warn "日志显示失败在 package/compile 阶段，单线程重跑该目标"
	step "重跑 package/compile"
	retry_once make -j1 V=s package/compile
else
	warn "日志里没有 'ERROR: <子目录> failed to build'，也没有可识别的 package 阶段"
	cat <<'EOM'
不做整体单线程重跑：OpenWrt 全量单线程要数小时，必然先撞上 3600 秒 timeout，
60 分钟后被杀且拿不到任何新信息（这正是 rust [host] 那次丢掉原始报错的原因）。
请直接看失败诊断包里的 build.log。
EOM
fi

echo "----- 重跑后的资源状况 -----"
df -h || true
du -sh build_dir 2>/dev/null || true
exit 1
