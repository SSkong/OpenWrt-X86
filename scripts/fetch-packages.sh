#!/usr/bin/env bash
# 第三方软件包引入 —— 全部克隆到 package/custom/<名称>
#
# 顺序：clone_all → patch_vendor → swap_golang → dedupe（dedupe 必须最后）
#   clone_all    幂等克隆；网络抖动重试 3 次，阶段末汇总失败项
#   patch_vendor 对需要修正的上游包做断言式修正（改完必须验到，否则 die）
#   swap_golang  把 feeds 的 golang 换成 sbwml 27.x（Go 1.27.4）——daed 的 go.mod
#                要求 >= 1.27，官方 25.12 的 1.26.9 编不过；换源失败直接 die
#   dedupe       删除 feeds 里与 custom 同名的副本，避免重复定义
#                注意：swap_golang 会跑 feeds install -a 重建链接，所以 dedupe 必须在它之后
#
# 目录名必须等于 PKG_NAME（根 Makefile 无 PKG_NAME 时按目录名回退）。
# 主题 / LuCI 应用多属后者，因此克隆目录名不可随意改动。
set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

enter "${1:-.}"

CLONE_FAILED=()
CLONE_FAIL_COUNT=0

# clone_pkg <目标名> <owner/repo> <分支> [sub]
# 第 4 个参数传 sub = 连子模块一起浅克隆（fchomo 前端依赖 js-md5）。
clone_pkg() {
	local name="$1" repo="$2" branch="$3" want_sub="${4:-}" try=1
	step "${name}  <= ${repo}@${branch}"
	while :; do
		rm -rf "package/custom/${name}"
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
# 阶段 1/3：克隆第三方上游源
# ==============================================================================
clone_all() {
	step "阶段 1/4 克隆第三方上游源"
	ensure_dir package/custom

	# --- DNS / 广告过滤 ---
	# MinimaxFlora/luci-app-adguardhome：PKG_NAME 就是 luci-app-adguardhome，
	# 和官方 feeds 同名。克隆目录用这个名，dedupe 会把官方副本删掉。
	# 原 Arthur97172/luci-app-adguardhome 已无法克隆（2026-12-22 构建失败），换成本仓。
	clone_pkg luci-app-adguardhome     MinimaxFlora/luci-app-adguardhome      main
	clone_pkg mosdns                   sbwml/luci-app-mosdns                  v5       # mosdns + geo2txt + luci-app-mosdns
	# NetForgeCN/luci-app-oxidns：monorepo，根 Makefile 是 luci-app-oxidns，
	# 子目录 oxidns-core 是独立包（内置官方预编译核心 + WebUI + 默认配置）。
	clone_pkg luci-app-oxidns          NetForgeCN/luci-app-oxidns             main
	# smartdns 用 pymumu 原版双仓：核心（含可选 smartdns-ui）+ LuCI 前端。
	# feeds 自带的 smartdns 会被 dedupe 按同名删掉。
	# 上游新版 Build/Compile 已写 CC="$(TARGET_CC)"，无需再加 ccache 引号修正。
	clone_pkg smartdns                 pymumu/openwrt-smartdns                master   # 核心 + smartdns-ui
	clone_pkg luci-app-smartdns        pymumu/luci-app-smartdns               master   # LuCI 前端

	# --- 主题与主题配置（3 套主题，运行时只启用一套）---
	clone_pkg luci-theme-aurora        eamonxg/luci-theme-aurora              master
	clone_pkg luci-app-aurora-config   eamonxg/luci-app-aurora-config         master
	clone_pkg luci-theme-argon         jerrykuku/luci-theme-argon             master
	clone_pkg luci-app-argon-config    jerrykuku/luci-app-argon-config        master
	clone_pkg luci-theme-shadcn        eamonxg/luci-theme-shadcn              main

	# --- 代理 / 穿透 / 组网 ---
	# 这些套件都提供 mihomo 或占用 /usr/bin/mihomo，构建可同时通过，
	# 但开机后会争抢 53 端口与 nft 规则，详见 base.config 的警示。
	# daeuniverse：monorepo，含 honk + dae 两个内核与 luci-app-daeuniverse 面板。
	# honk/dae 的 BTF choice 默认都选 KERNEL_BTF（依赖 KERNEL_DEBUG_INFO_BTF），
	# 内核侧配置见 base.config 的 BPF 一节；不用 vmlinux-btf，避免重编内核抽 BTF。
	clone_pkg daeuniverse              QiuSimons/luci-app-daeuniverse         master   # honk + dae + luci-app-daeuniverse
	clone_pkg easytier                 EasyTier/luci-app-easytier             main     # easytier + easytier-noweb + luci-app-easytier
	clone_pkg nikki                    nikkinikki-org/OpenWrt-nikki           main     # nikki + luci-app-nikki + mihomo-alpha/-meta
	clone_pkg openclash                vernesong/OpenClash                    master   # 包在子目录 luci-app-openclash/
	clone_pkg openwrt-passwall         Openwrt-Passwall/openwrt-passwall      main     # 包在子目录 luci-app-passwall/
	# passwall 的核心依赖（chinadns-ng / dns2socks / tcping 等）在独立的
	# openwrt-passwall-packages 仓库，不在 luci 前端仓库里。缺它会导致
	# package/install 报 "unable to select packages: chinadns-ng (no such package)"。
	clone_pkg passwall-pkgs            Openwrt-Passwall/openwrt-passwall-packages  main  # chinadns-ng + dns2socks + tcping + sing-box + 可选组件
	# homeproxy（immortalwrt 原版，单包仓）：DEPENDS 为 +sing-box +firewall4
	# +kmod-nft-tproxy +ucode-mod-digest。sing-box 不引官方 feeds 的那份，直接用
	# passwall-pkgs 自带的 1.14.6（clash_api / quic / utls / gvisor 默认全开），
	# feeds 里的同名副本由 dedupe 按 PKG_NAME=sing-box 删除。
	clone_pkg luci-app-homeproxy       immortalwrt/homeproxy                  master   # 根 Makefile 已写 PKG_NAME=luci-app-homeproxy
	clone_pkg fchomo                   fcshark-org/openwrt-fchomo             master   sub  # mihomo + luci-app-fchomo；前端含 js-md5 子模块
	clone_pkg zerotier-luci            rabbitrogi/luci-app-zerotier           main     # 核心 zerotier 用官方 feeds

	# --- NAT / P2P / 端口转发 ---
	clone_pkg natmapt                  muink/openwrt-natmapt                  master
	clone_pkg luci-app-natmapt         muink/luci-app-natmapt                 master
	clone_pkg stuntman                 muink/openwrt-stuntman                 master   # stuntman-client/-server

	# --- 系统 / 运维 / 磁盘 ---
	clone_pkg corestatus               Arthur97172/luci-app-corestatus        main
	clone_pkg fileassistant            Arthur97172/luci-app-fileassistant     main
	clone_pkg ledcontrol               Arthur97172/luci-app-ledcontrol        main
	clone_pkg lucky                    sirpdboy/luci-app-lucky                main     # lucky + luci-app-lucky
	clone_pkg netspeedtest             muink/luci-app-netspeedtest            master
	# bandix-plus：核心是 GitHub release 里的预编译二进制（不编 Rust），
	# 依赖 zoneinfo-all / conntrack / iw；前端是同作者的独立仓库。
	clone_pkg bandix-plus              timsaya/openwrt-bandix-plus            main     # 包在子目录 openwrt-bandix-plus/
	clone_pkg luci-app-bandix-plus     timsaya/luci-app-bandix-plus           main     # 包在子目录 luci-app-bandix-plus/
	clone_pkg online-upgrade           Arthur97172/luci-app-online-upgrade    main
	clone_pkg partexp                  sirpdboy/luci-app-partexp              main
	clone_pkg rtp2httpd                stackia/rtp2httpd                      main     # 包在子目录 openwrt-support/
	clone_pkg substore                 Arthur97172/luci-app-substore          main     # 依赖 luci-lua-runtime + luci-compat
	clone_pkg tasks                    Arthur97172/luci-app-tasks             main
	clone_pkg wechatpush               tty228/luci-app-wechatpush             master
	clone_pkg luci-app-vlmcsd          permails/luci-app-vlmcsd               main     # 目录名须=luci-app-vlmcsd：根 Makefile 无 PKG_NAME，包名由 luci.mk 按目录名推导
	clone_pkg apbridge                 SSkong/luci-app-apbridge               main     # 自研：跨子网访问 AP / 光猫
	# ps5autojb：私有 monorepo（根无 Makefile），子目录 ps5-autojb（Rust 核心，
	# 源码取自私有 SSkong/ps5autojb-rs v1.0.11）+ luci-app-ps5-autojb（LuCI 面板）。
	# 私有仓库：workflow 的「配置私有仓库访问」步骤用 secrets.PS5AUTOJB_TOKEN
	# 做 git URL 重写，同时覆盖这里与编译期 PKG_SOURCE_PROTO=git 的源码拉取。
	clone_pkg ps5autojb                 SSkong/luci-app-ps5autojb              main
	clone_pkg wolmon                   my1639963/luci-app-wolmon              main     # src/luci-app-wolmon，下方修相对 include
	clone_pkg openappfilter            destan19/OpenAppFilter                 master   # luci-app-oaf + oaf + open-app-filter
	clone_pkg autocore                 MinimaxFlora/autocore                  openwrt-25.12  # 变体 autocore-arm / autocore-x86，设备配置里分别选

	if [ "$CLONE_FAIL_COUNT" -gt 0 ]; then
		printf 'ERROR: %d 个上游仓库克隆失败（各已重试 3 次）：\n' "$CLONE_FAIL_COUNT" >&2
		printf '  - %s\n' "${CLONE_FAILED[@]}" >&2
		exit 1
	fi
}

# ==============================================================================
# 阶段 2/3：给上游包打本地修正（改完必须验到，否则直接退出）
# ==============================================================================
patch_vendor() {
	step "阶段 2/4 上游包本地修正"

	# ---------- wolmon 相对 include 修正（克隆布局下 ../../luci.mk 指向错误）----------
	WOLMON_MK="package/custom/wolmon/src/luci-app-wolmon/Makefile"
	if [ -f "$WOLMON_MK" ]; then
		if has_text 'include $(TOPDIR)/feeds/luci/luci.mk' "$WOLMON_MK"; then
			sub "wolmon: include 已是绝对路径"
		elif has_text 'include ../../luci.mk' "$WOLMON_MK"; then
			sed -i 's|^include ../../luci.mk$|include $(TOPDIR)/feeds/luci/luci.mk|' "$WOLMON_MK" ||
				die "wolmon Makefile 改写失败: $WOLMON_MK"
			has_text 'include $(TOPDIR)/feeds/luci/luci.mk' "$WOLMON_MK" ||
				die "wolmon: include 改写未生效: $WOLMON_MK"
			sub "wolmon: include 路径已改为绝对路径"
		else
			warn "wolmon: $WOLMON_MK 里既没有 '../../luci.mk' 也没有绝对路径形式，布局可能已变，需人工确认"
		fi
	else
		warn "wolmon: 未找到 $WOLMON_MK，跳过 include 修正"
	fi

	# ---------- vlmcsd：让本包绕开 ccache ----------
	# BASECFLAGS 里有 -DVLMCSD_COMPILER=\"$(notdir $(CC))\"；ccache 会把 CC 变成
	# "ccache <gcc>"，转义引号不构成 shell 引用，第二个词被 gcc 当成源文件。
	# 这个包只有十几个源文件，直接给它不带前缀的编译器。
	VLM_MK="package/custom/luci-app-vlmcsd/vlmcsd/Makefile"
	VLM_MARK='MAKE_FLAGS += CC="$(TARGET_CROSS)gcc"'
	if [ -f "$VLM_MK" ]; then
		if has_text "$VLM_MARK" "$VLM_MK"; then
			sub "vlmcsd: CC 覆盖已存在"
		elif has_text 'define Package/vlmcsd/install' "$VLM_MK"; then
			awk -v mark="$VLM_MARK" '
				/^define Package\/vlmcsd\/install/ {
					print "# 本包把编译器名写进 -DVLMCSD_COMPILER，CC 带空格会被 shell 切词，故绕开 ccache"
					print mark
					print ""
				}
				{ print }
			' "$VLM_MK" > "$VLM_MK.tmp" && mv "$VLM_MK.tmp" "$VLM_MK" ||
				{ rm -f "$VLM_MK.tmp"; die "vlmcsd: 写入 CC 覆盖失败"; }
			has_text "$VLM_MARK" "$VLM_MK" ||
				die "vlmcsd: CC 覆盖没写进去（$VLM_MK）"
			sub "vlmcsd: 已改用不带 ccache 前缀的 CC"
		else
			warn "vlmcsd: $VLM_MK 里找不到 'define Package/vlmcsd/install'，上游结构可能已变"
		fi
	else
		warn "vlmcsd: 未找到 $VLM_MK，跳过 ccache 修正"
	fi

	# ---------- fchomo：把 .prepare.sh 里查 GitHub API 的 latest 换成固定版本 ----------
	# 上游用 curl api.github.com/.../releases/latest 现查 gm / minify 版本。
	# CI runner 出口 IP 共享，未认证配额 60 次/小时；被打满时 latest 为空，
	# 拼出 404 地址，而脚本没有 set -e，会"成功"地产出坏掉的前端。
	FCHOMO_PREP="package/custom/fchomo/luci-app-fchomo/.prepare.sh"
	if [ -f "$FCHOMO_PREP" ]; then
		sed -i -E \
			's|^latest="\$\(curl -L https://api\.github\.com/repos/kpym/gm[^)]*\)"|latest="v0.26.0"|;
			 s|^latest="\$\(curl -L https://api\.github\.com/repos/tdewolff/minify[^)]*\)"|latest="v2.24.25"|' \
			"$FCHOMO_PREP" || die "fchomo: .prepare.sh 改写失败: $FCHOMO_PREP"
		has_line '^latest="v0\.26\.0"' "$FCHOMO_PREP" ||
			die "fchomo: gm 版本未钉死（上游 .prepare.sh 可能已改写，需人工确认）"
		has_line '^latest="v2\.24\.25"' "$FCHOMO_PREP" ||
			die "fchomo: minify 版本未钉死（上游 .prepare.sh 可能已改写，需人工确认）"
		if has_text 'api.github.com' "$FCHOMO_PREP"; then
			warn "fchomo: .prepare.sh 里仍有 api.github.com 调用（可能是上游新增的，需人工确认是否会限流）"
		fi
		sub "fchomo: gm v0.26.0 / minify v2.24.25 已钉死，不再查询 GitHub API"
	else
		warn "fchomo: 未找到 $FCHOMO_PREP，跳过版本钉死"
	fi

	# ---------- oxidns-core：去掉与 luci-app-oxidns 重复的 postinst-init ----------
	# 上游 NetForgeCN/luci-app-oxidns v0.5.x 把 root/usr/libexec/oxidns-postinst-init
	# 放在仓库根（由 luci-app-oxidns 的 root/ overlay 自动打包），oxidns-core/Makefile
	# 里又写了一条 $(INSTALL_BIN) $(CURDIR)/root/... 装同一路径：
	#   1) $(CURDIR) 是 oxidns-core/，文件不在那里 → No such file（12-26 第一轮）；
	#   2) 补进去后两个包都带 /usr/libexec/oxidns-postinst-init → package/install 报
	#      "trying to overwrite usr/libexec/oxidns-postinst-init"（12-26 第二轮）。
	# 该文件本来就由 luci-app-oxidns 提供（oxidns-core 是它的依赖，必然同时装），
	# 所以直接删掉 oxidns-core 里的这条重复安装行；上游修好后本段自动跳过。
	OXID_CORE_MK="package/custom/luci-app-oxidns/oxidns-core/Makefile"
	if [ -f "$OXID_CORE_MK" ]; then
		if grep -qE '^[[:space:]]*\$\(INSTALL_BIN\)[[:space:]]+\$\(CURDIR\)/root/usr/libexec/oxidns-postinst-init' "$OXID_CORE_MK"; then
			sed -i '/^[[:space:]]*\$(INSTALL_BIN)[[:space:]]*\$(CURDIR)\/root\/usr\/libexec\/oxidns-postinst-init/d' "$OXID_CORE_MK" ||
				die "oxidns: 删除 oxidns-core 重复安装行失败"
			if grep -qE '^[[:space:]]*\$\(INSTALL_BIN\).*oxidns-postinst-init' "$OXID_CORE_MK"; then
				die "oxidns: 重复安装行未删干净（$OXID_CORE_MK）"
			fi
			sub "oxidns: 已删除 oxidns-core 里重复安装 oxidns-postinst-init 的行（改由 luci-app-oxidns 提供）"
		else
			sub "oxidns: oxidns-core 无重复 postinst-init 安装行（上游可能已修）"
		fi
	fi
}

# ==============================================================================
# 阶段 3/4：替换 feeds 的 golang（daed 要求 Go >= 1.27）
# ==============================================================================
swap_golang() {
	step "阶段 3/4 替换 feeds 的 golang 为 sbwml 27.x"

	# daeuniverse 的 dae 在无预编译 dae.bin 时会走源码编译（依赖 golang/host），
	# 其 go.mod 要求 go >= 1.27，而官方 25.12 的 golang 是 1.26.9。
	# 之前 kenzok8/openwrt-daede 的 daed 也是因此编译失败（go.mod requires go >= 1.27.0）。
	# sbwml/packages_lang_golang 的 27.x 分支是 Go 1.27.4，满足要求。
	# 这里必须 die 而不是 warn 回退：回退到 1.26.9 就等于白编三小时。
	[ -d feeds/packages/lang/golang ] || die "feeds/packages/lang/golang 不存在，无法换源（daed 需要 Go 1.27）"
	rm -rf feeds/packages/lang/golang
	git clone -q --depth 1 -b 27.x https://github.com/sbwml/packages_lang_golang \
		feeds/packages/lang/golang || die "golang 27.x 换源失败（daed 需要 Go 1.27，不能回退）"

	# 换源后再验一次版本：上游分支若改了版本号，这里能提前拦住
	GO_MK="feeds/packages/lang/golang/golang/Makefile"
	[ -f "$GO_MK" ] || die "golang 换源后找不到 $GO_MK"
	grep -qE '^GO_VERSION_MAJOR_MINOR:=1\.27' "$GO_MK" ||
		die "golang 换源后版本不是 1.27（daed 需要 >= 1.27），请检查 sbwml 27.x 分支"

	# lang/golang 目录重建后，feeds install -a 建的符号链接全部悬空，需重建；
	# 这一步也会重建 package/feeds，所以 dedupe 必须在它之后。
	./scripts/feeds install -a >/dev/null 2>&1 ||
		die "golang 换源后 feeds install -a 失败，链接可能未全部重建"
	sub "golang 已切换为 sbwml 27.x（Go 1.27.4）并重建 feeds 链接"
}

# ==============================================================================
# 阶段 4/4：去重（必须最后一步）
# ==============================================================================
dedupe() {
	step "阶段 4/4 与 custom 同名的 feeds 副本去重"

	# passwall-pkgs 的 smartdns 与我们单独克隆的 pymumu/openwrt-smartdns 同源同版本
	# （都是 PKG_NAME=smartdns），buildroot 会重复定义报错。删掉 passwall-pkgs 那份，
	# 保留单独引入的（base.config 启用的是它）。
	if [ -d package/custom/smartdns ] && [ -d package/custom/passwall-pkgs/smartdns ]; then
		rm -rf package/custom/passwall-pkgs/smartdns
		sub "移除 passwall-pkgs 中重复的 smartdns（保留单独引入的 pymumu 源）"
	fi

	# 取全部 custom 包的 PKG_NAME，根 Makefile 无 PKG_NAME 者按目录名回退。
	hb_names="$(mktemp)" || die "mktemp 失败"
	find package/custom -mindepth 2 -name Makefile 2>/dev/null | while read -r mk; do
		n=$(grep -oE "^PKG_NAME[[:space:]]*:=[[:space:]]*[A-Za-z0-9._+-]+" "$mk" 2>/dev/null | head -1 | sed -E 's/^PKG_NAME[[:space:]]*:=//')
		if [ -n "$n" ]; then echo "$n"; else echo "$mk" | sed -E 's#package/custom/([^/]+)/.*#\1#'; fi
	done | sed '/^$/d' | sort -u > "$hb_names"

	# 我们的 luci-app-adguardhome（MinimaxFlora）与官方 feeds 同名，feeds install -a 会装
	# 一份官方副本，两份同名包在 kconfig 里互相顶掉。这里直接删官方副本和它的中文语言包。
	for _p in luci-app-adguardhome luci-i18n-adguardhome-zh-cn; do
		find feeds -maxdepth 4 -mindepth 2 -type d -name "$_p" -exec rm -rf {} + 2>/dev/null || true
		find package/feeds -maxdepth 2 -name "$_p" -exec rm -rf {} + 2>/dev/null || true
	done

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
swap_golang
dedupe

step "自定义包目录："
find package/custom -maxdepth 1 -mindepth 1 -type d 2>/dev/null | sort
sub "识别到的 Makefile 数：$(find package/custom -name Makefile 2>/dev/null | wc -l)"
