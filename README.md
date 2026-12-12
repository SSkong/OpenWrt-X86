# OpenWrt-X86

从 [`SSkong/OpenWrt-Pure`](https://github.com/SSkong/OpenWrt-Pure) 拆分出来的**单设备**固件构建仓库，只编译 X86。

原仓库保留为归档与源码总仓；三个设备仓库各自独立编译、独立发布 Release，互不干扰 —— 一台失败不会拖累另外两台，也不会把别人的产物从同一个 Release 里删掉。

## 当前基线

- 官方 OpenWrt 25.12.x + LuCI（中文）
- SONiC fullcone NAT 补丁：`patches/fullcone/`，由 `scripts/patch-fullcone.sh` 应用
- **41 个第三方源**，清单见 `scripts/fetch-packages.sh`，启用项见 `config/base.config` 第三节
- 私有插件 `ps5-autojb` + `luci-app-ps5-autojb`（私有仓 `SSkong/luci-app-ps5autojb`）：
  CI 用仓库 secret `PS5AUTOJB_TOKEN` 克隆 feed，并在编译期用它拉取私有 `SSkong/ps5autojb-rs` 源码
  （`ps5-autojb` 是 Rust 核心，`PKG_BUILD_DEPENDS:=rust/host`；`luci-app-ps5-autojb` 是面板）
- dae/daed 需要 BPF 宿主工具链（workflow 已配置）与内核 BTF 选项

> **互斥提醒**：三套主题（aurora / argon / shadcn）会同时装进镜像，运行时只启用一套；
> 代理类套件（clashoo / daede / nikki / openclash / passwall / fchomo）功能高度重叠，
> 构建可同时通过，但开机后会争抢 53 端口与 nft 规则，生产环境请只保留一套。

## 设备参数

| 项 | 值 |
|---|---|
| 设备名 | `x86` |
| target | `x86/64` |
| profile | `generic` |
| 管理 IP | `10.0.0.1` |
| 主机名 | `OpenWrt-X86` |
| 内网网段 | `10.0.0.0/24` |

设备清单的唯一来源是 `config/devices.json`，只含本设备一条。

## 添加第三方包

1. 在 `scripts/fetch-packages.sh` 的 `clone_all()` 里加一行：
   ```bash
   clone_pkg <目录名> <owner/repo> <分支> [sub]
   ```
   `<目录名>` 应等于上游 Makefile 的 `PKG_NAME`；根目录无 Makefile 时按克隆目录名回退。第 4 个参数传 `sub` 表示连子模块一起浅克隆。
2. 在 `config/base.config` 的「三、第三方软件包」一节加 `CONFIG_PACKAGE_<包名>=y`。
3. 若上游包需要本地修正（hash skip、路径改写、postinst 宏等），在 `patch_vendor()` 里加断言式修正：改完必须验到，否则 `die`。
4. 本地跑 `bash scripts/doctor.sh` 做静态自检，再触发 Actions 构建；`scripts/check-packages.sh` 会校验请求的包是否真的进了 `.config`。

> `fetch-packages.sh` 最后的 `dedupe` 会自动删除 feeds 里与 `package/custom` 同名的副本。若新包声明了 `CONFLICTS` 互斥关系，可能还需要显式删掉对应的官方副本。

## 触发构建

Actions → **Build OpenWrt** → **Run workflow**：

| 输入 | 说明 |
|---|---|
| `version` | 留空自动取最新 25.12.x；也可填具体版本如 `25.12.6` |
| `publish` | 默认开，构建完成后发布到本仓库的 `v<版本>` Release |

单设备仓库不需要选设备。push 会触发 **Validate**（`scripts/doctor.sh`），几十秒跑完静态自检。

## 产物

每个构建产出一个 artifact，包含：

- `*-combined-efi.img.gz`（x86）/ `*-sysupgrade.bin`（ARM 设备）
- `*-kernel.bin`（如适用）
- `*.manifest`
- `sha256sums-x86.txt`

`publish` 打开时，`v<版本>` Release 会更新：同名资产覆盖，这次没产出的旧资产删掉。标签不随产物移动 —— `GITHUB_TOKEN` 不允许把 ref 指向改动过 workflow 的 commit；产物来源 commit 写在 Release 说明里。

如果构建成功但发布失败，用 **republish** workflow 把 artifact 取回来重新发布，不必重编。

## 本地复现

```bash
bash scripts/doctor.sh                                   # 静态自检，不需要源码树
bash scripts/fetch-packages.sh openwrt                   # 克隆 41 个第三方包
bash scripts/patch-fullcone.sh openwrt patches/fullcone  # fullcone 补丁
bash scripts/setup-device.sh openwrt x86
bash scripts/check-packages.sh openwrt x86
bash scripts/build.sh openwrt
bash scripts/collect-artifacts.sh openwrt x86 x86/64 out
```

## CI 说明

- **缓存**：工具链（`staging_dir/host*`、`tool*`）、host 工具 stamp、ccache 三层，key 都带源码 commit hash。ccache 上限见 `build.yml` 的 `CCACHE_MAXSIZE`。
- **磁盘**（已知的容量边界）：`maximize-build-space` 从根分区空闲空间拼 LVM 建卷，默认约 22G，其中 4096M 划给了构建期基本用不到的 swap。一次全量构建约占 `build_dir 15~19G + staging 1.5G + dl 2~3G + ccache`，缓存长到 3.9G 后曾把卷写满（原仓库 run `43669471277`）。新仓库缓存从零开始，前几轮没问题；若中途报 `No space left on device`，两个旋钮：`swap-size-mb` 从 4096 降到 256（卷 +3.75G）、`CCACHE_MAXSIZE` 调小。
- **失败定位**：`scripts/build.sh` 失败后只对出错的子目录单线程重跑拿完整报错，诊断包里有 `build.log` / `retry.log` 尾部和资源快照。

## 与原仓库的关系

`scripts/`、`patches/fullcone/`、`config/base.config` 与三个 workflow 派生自原仓库的 `d952f27` 提交。先清空第三方包，再按用户点名的清单重新引入 35 个源（含此前验证过的目录名、子模块与 ccache 修正），并恢复 dae/daed 需要的 BPF 配置；fullcone 补丁与官方源基础配置保持不变。设备专属部分只保留本设备的 `config/x86.config`。以后改公共脚本或补丁，记得同步到另外两个仓库。
