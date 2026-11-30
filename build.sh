#!/usr/bin/env bash
# chopin 内核一键构建: SukiSU + (可选) SUSFS + (可选) KPM
#
#   ./build.sh                     # 交互选择 SUSFS / KPM 方式
#   KPM_MODE=module ./build.sh     # 跳过交互
#   SUSFS_MODE=0 KPM_MODE=builtin ./build.sh
#   FULL_CLEAN=1 ./build.sh        # 全量重建（默认增量）
#
# 环境变量: KERNEL_DIR OUT_DIR DEFCONFIG TOOLCHAIN_DIR JOBS
#           KPM_MODE=builtin|module  SUSFS_MODE=1|0  FULL_CLEAN=1
#           KPM_REPO KPM_REF KPM_DIR KPM_KO_NAME  SUKISU_REPO SUKISU_REF
#           DROIDSPACES_REPO DROIDSPACES_DIR
set -eu

KERNEL_DIR=${KERNEL_DIR:-$HOME/kernel/chopin}
TOOLCHAIN_DIR=${TOOLCHAIN_DIR:-$HOME/toolchains}
OUT_DIR=${OUT_DIR:-$KERNEL_DIR/out}
DEFCONFIG=${DEFCONFIG:-chopin_defconfig}

KPM_REPO=${KPM_REPO:-https://git.zako.shirkneko.top:20004/shirkneko/SukiSU_KernelPatch_patch.git}
KPM_REF=${KPM_REF:-main}
KPM_DIR=${KPM_DIR:-$KERNEL_DIR/KernelPatchModule}
# 模块模式产出的 .ko 名字（源码里叫 kpm.ko，这里统一改成 KPM_KO_NAME）
KPM_KO_NAME=${KPM_KO_NAME:-KernelPatchModule.ko}

SUKISU_REPO=${SUKISU_REPO:-https://git.zako.shirkneko.top:20004/shirkneko/SukiSU.git}
SUKISU_REF=${SUKISU_REF:-builtin}

DROIDSPACES_REPO=${DROIDSPACES_REPO:-https://github.com/seriaTvT/Droidspaces-OSS}
DROIDSPACES_DIR=${DROIDSPACES_DIR:-$HOME/droidspaces-src}

INCREMENTAL=1
[ "${FULL_CLEAN:-0}" = 1 ] && INCREMENTAL=0

info() { printf '%s\n' "$*"; }
warn() { printf '::warn::%s\n' "$*"; }
die() { printf '::error::%s\n' "$*" >&2; exit 1; }

run() {
	printf '==> %s\n' "$*"
	"$@"
}

run_log() {
	log=$1; shift
	printf '==> %s\n' "$*"
	"$@" 2>&1 | tee "$log"
	return "${PIPESTATUS[0]}"
}

detect_jobs() {
	[ -n "${JOBS:-}" ] && { printf '%s' "$JOBS"; return; }
	mem=$(awk '/^MemAvailable:/ { printf "%.1f", $2/1048576; exit }' /proc/meminfo 2>/dev/null || true)
	[ -n "$mem" ] || mem=8
	cpu=$(nproc 2>/dev/null || echo 4)
	j=$(awk -v m="$mem" 'BEGIN { j = int(m/1.5); if (j < 1) j = 1; print j }')
	[ "$j" -le "$cpu" ] || j=$cpu
	printf '%s' "$j"
}

# ---------------------------------------------------------------- 选择
choose_kpm_mode() {
	case "${KPM_MODE:-}" in
		'' ) ;;
		builtin|1|内建|内置 ) MODE=builtin; return ;;
		module|2|ko|模块 ) MODE=module; return ;;
		* ) die "KPM_MODE 无效: $KPM_MODE（builtin/module）" ;;
	esac
	[ -t 0 ] || die "非交互运行且未设置 KPM_MODE"
	printf '\nKPM 使用方式:\n'
	printf '  1) 内建进 Image        CONFIG_KERNELPATCH_MODULE=y\n'
	printf '  2) 单独生成 %s     CONFIG_KERNELPATCH_MODULE 不设置\n' "$KPM_KO_NAME"
	while :; do
		printf '请选择 [1/2]（默认 1）: '
		ans=; read -r ans || ans=
		case "$ans" in ''|1) MODE=builtin; break ;; 2) MODE=module; break ;; *) info "请输入 1 或 2。" ;; esac
	done
}

choose_susfs_mode() {
	case "${SUSFS_MODE:-}" in
		'' ) ;;
		1|yes|y|true|on|启用|是 ) SUSFS=1; return ;;
		0|no|n|false|off|不启用|否 ) SUSFS=0; return ;;
		* ) die "SUSFS_MODE 无效: $SUSFS_MODE（1/0）" ;;
	esac
	[ -t 0 ] || die "非交互运行且未设置 SUSFS_MODE"
	printf '\n是否启用 SUSFS:\n'
	printf '  1) 启用   CONFIG_KSU_SUSFS=y + CONFIG_KSU_SUSFS_INLINE_HOOK=y\n'
	printf '  0) 禁用   保持原有 CONFIG_KSU_TAMPER_SYSCALL_TABLE=y\n'
	while :; do
		printf '请选择 [1/0]（默认 1）: '
		ans=; read -r ans || ans=
		case "$ans" in ''|1) SUSFS=1; break ;; 0) SUSFS=0; break ;; *) info "请输入 1 或 0。" ;; esac
	done
}

choose_kpm_mode
choose_susfs_mode
info "==> KPM: $MODE"
info "==> SUSFS: $([ "$SUSFS" = 1 ] && echo 启用 || echo 禁用)"

[ -d "$KERNEL_DIR" ] || die "找不到内核目录: $KERNEL_DIR"
cd "$KERNEL_DIR"

export PATH="$TOOLCHAIN_DIR/aosp-clang/bin:$TOOLCHAIN_DIR/gcc-aarch64-4.9/bin:$TOOLCHAIN_DIR/gcc-arm-4.9/bin:$PATH"
export ARCH=arm64
export CLANG_TRIPLE=aarch64-linux-gnu-
export CROSS_COMPILE=aarch64-linux-android-
export CROSS_COMPILE_ARM32=arm-linux-androideabi-
export CROSS_COMPILE_COMPAT=arm-linux-androideabi-
export LD=ld.lld

# ---------------------------------------------------------------- 工具函数
# apply_patch <file> <marker> <desc> 3<<OLD 4<<NEW
# 与 Python 版一致：替换第一次出现的 old（可以是整段，也可以是行内片段）。
# marker 已存在 → 跳过；old 不存在 → 只警告。
apply_patch() {
	file=$1 marker=$2 desc=$3
	if [ ! -f "$file" ]; then
		warn "缺少 $file，跳过（$desc）"
		return 0
	fi
	if grep -qF -- "$marker" "$file"; then
		info "==> $desc: 已存在，跳过"
		return 0
	fi
	o=$(mktemp); n=$(mktemp); t=$(mktemp)
	cat <&3 > "$o"
	cat <&4 > "$n"
	awk -v of="$o" -v nf="$n" -v target="$file" '
		function slurp(f,   s, l, first) {
			first = 1
			while ((getline l < f) > 0) {
				s = (first ? l : s ORS l)
				first = 0
			}
			close(f)
			return s
		}
		BEGIN {
			old = slurp(of); new = slurp(nf); buf = slurp(target)
			p = index(buf, old)
			if (p > 0)
				out = substr(buf, 1, p-1) new substr(buf, p + length(old))
			else
				out = buf
			printf "%s%s", out, ORS
		}' > "$t"
	if grep -qF -- "$marker" "$t"; then
		cat "$t" > "$file"
		info "==> $desc: 已修改 $file"
	else
		warn "$file: 找不到锚点（$desc），跳过"
	fi
	rm -f "$o" "$n" "$t"
}

# sync_repo <path> <url> [ref] [sparse...]
sync_repo() {
	path=$1 url=$2 ref=${3:-}
	if [ $# -ge 3 ]; then shift 3; else shift 2; fi
	if [ -d "$path/.git" ]; then
		info "==> 更新仓库: $path"
		if [ -n "$ref" ]; then
			git -C "$path" fetch -q --depth=1 origin "$ref" || true
		else
			git -C "$path" fetch -q --depth=1 origin || true
		fi
		git -C "$path" reset -q --hard FETCH_HEAD || true
	else
		rm -rf "$path"
		if [ $# -gt 0 ]; then
			if [ -n "$ref" ]; then
				run git clone -q --depth=1 -b "$ref" --filter=blob:none --sparse "$url" "$path"
			else
				run git clone -q --depth=1 --filter=blob:none --sparse "$url" "$path"
			fi
		elif [ -n "$ref" ]; then
			run git clone -q --depth=1 -b "$ref" "$url" "$path"
		else
			run git clone -q --depth=1 "$url" "$path"
		fi
	fi
	[ $# -gt 0 ] || return 0
	run git -C "$path" sparse-checkout set "$@"
}

# ---------------------------------------------------------------- 1. 清理
info "==> 清理工作树"
git reset -q --hard || true

if [ "$INCREMENTAL" = 0 ]; then
	info "==> 全量模式：清理 kconfig 产物"
	rm -rf .config .config.old include/config include/generated \
		arch/arm64/include/generated scripts/kconfig/zconf.tab.c \
		scripts/kconfig/zconf.lex.c scripts/kconfig/zconf.hash.c \
		scripts/kconfig/conf scripts/basic/fixdep
else
	info "==> 增量模式：保留 kconfig 产物"
fi

# ---------------------------------------------------------------- 2. SukiSU
info "==> 集成 SukiSU"
if [ -L drivers/kernelsu ]; then
	rm -f drivers/kernelsu
elif [ -d drivers/kernelsu ]; then
	rm -rf drivers/kernelsu
fi
sync_repo KernelSU "$SUKISU_REPO" "$SUKISU_REF"
info "    提交: $(git -C KernelSU log -1 --format='%h %s')"

apply_patch KernelSU/kernel/kernel_compat.h 'KERNEL_VERSION(4, 14, 0)' "KPM gate 放宽到 4.14" 3<<'OLD' 4<<'NEW'
#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)
#define KSU_CAN_USE_KPM
OLD
#if LINUX_VERSION_CODE >= KERNEL_VERSION(4, 14, 0)
#define KSU_CAN_USE_KPM
NEW

apply_patch KernelSU/kernel/include/prelude.h 'KERNEL_VERSION(4, 14, 0)' "KPM include gate 放宽到 4.14" 3<<'OLD' 4<<'NEW'
#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)
#include <linux/elf.h>
OLD
#if LINUX_VERSION_CODE >= KERNEL_VERSION(4, 14, 0)
#include <linux/elf.h>
NEW

apply_patch KernelSU/kernel/extension/kpm/kpm.c '"SyS_truncate"' "truncate 兼容查找" 3<<'OLD' 4<<'NEW'
        if (!fn) fn = (handler_t)find_kernel_symbol_exact("__arm64_sys_truncate.cfi");
OLD
        if (!fn) fn = (handler_t)find_kernel_symbol_exact("__arm64_sys_truncate.cfi");
        if (!fn) fn = (handler_t)find_kernel_symbol_exact("sys_truncate");
        if (!fn) fn = (handler_t)find_kernel_symbol_exact("SyS_truncate");
NEW

# SUSFS 变体下 preinit 不能被 KSU_CAN_USE_JUMP_LABEL 关掉
if [ "$SUSFS" = 1 ]; then
	apply_patch KernelSU/kernel/preinit/preinit.h '!defined(CONFIG_KSU_SUSFS) && !defined(KSU_CAN_USE_JUMP_LABEL)' "SUSFS preinit gate" 3<<'OLD' 4<<'NEW'
#if !defined(CONFIG_ARM64) || !defined(KSU_CAN_USE_JUMP_LABEL) ||
OLD
#if !defined(CONFIG_ARM64) || \
	(!defined(CONFIG_KSU_SUSFS) && !defined(KSU_CAN_USE_JUMP_LABEL)) ||
NEW
fi

ln -sfn ../KernelSU/kernel drivers/kernelsu
grep -qF 'source "drivers/kernelsu/Kconfig"' drivers/Kconfig \
	|| sed -i '0,/^endmenu/s|^endmenu|source "drivers/kernelsu/Kconfig"\nendmenu|' drivers/Kconfig
grep -qF 'obj-$(CONFIG_KSU) += kernelsu/' drivers/Makefile \
	|| printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> drivers/Makefile
info "==> drivers/kernelsu 已接入"

# ---------------------------------------------------------------- 3. KPM
info "==> 同步 KPM 源码"
sync_repo "$KPM_DIR" "$KPM_REPO" "$KPM_REF" KernelPatchModule
KPM_SRC=$KPM_DIR/KernelPatchModule
[ -f "$KPM_SRC/Kbuild" ] || die "仓库里没有 KernelPatchModule 源码: $KPM_SRC"

apply_patch "$KPM_SRC/kpm_mem.c" '#ifdef CONFIG_MODULES' "4.14 __vmalloc" 3<<'OLD' 4<<'NEW'
	return __vmalloc(size, GFP_KERNEL, PAGE_KERNEL_EXEC);
OLD
#ifdef CONFIG_MODULES
	/* 4.14 __vmalloc() 只有两个参数 */
	return __vmalloc(size, GFP_KERNEL);
#else
	return __vmalloc(size, GFP_KERNEL, PAGE_KERNEL_EXEC);
#endif
NEW

apply_patch "$KPM_SRC/kpm_hook.c" '.inst 0xd503245f' "BTI 指令编码" 3<<'OLD' 4<<'NEW'
"	bti c\n"
OLD
"	.inst 0xd503245f\n"
NEW

apply_patch "$KPM_SRC/kpm_supercall.c" '#ifdef MODULE' "built-in 宿主判定" 3<<'OLD' 4<<'NEW'
		return KPM_SC_HOST_MODULE;
OLD
#ifdef MODULE
		return KPM_SC_HOST_MODULE;
#else
		return KPM_SC_HOST_BOOT_IMAGE;
#endif
NEW

if [ "$MODE" = builtin ]; then
	run sh "$KPM_SRC/install.sh" --symlink --no-config "$KERNEL_DIR"
else
	info "==> 模块模式：不装进 drivers/kpm，稍后单独编 $KPM_KO_NAME"
fi

build_kpm_ko() {
	src=$OUT_DIR/kpm-ko-src
	rm -rf "$src"
	mkdir -p "$src"
	(cd "$KPM_SRC" && tar -cf - --exclude=./out --exclude=./.git --exclude='*.o' \
		--exclude='*.ko' --exclude='*.cmd' --exclude=modules.order \
		--exclude=Module.symvers .) | (cd "$src" && tar -xf -)
	run_log "$OUT_DIR/kpm-ko-build.log" \
		make -j"$JOBS" O="$OUT_DIR" ARCH=arm64 CC="$CC" LD=ld.lld \
		CLANG_TRIPLE=aarch64-linux-gnu- \
		CROSS_COMPILE=aarch64-linux-android- \
		CROSS_COMPILE_ARM32=arm-linux-androideabi- \
		CROSS_COMPILE_COMPAT=arm-linux-androideabi- \
		M="$src" modules
	# 源码里的 Kbuild 决定 .ko 的原始名字，这里统一改成 KPM_KO_NAME
	built=
	for ko in "$src"/*.ko; do
		[ -f "$ko" ] && { built=$ko; break; }
	done
	[ -n "$built" ] || die "没有生成 .ko: $src/*.ko"
	cp -f "$built" "$OUT_DIR/$KPM_KO_NAME"
	info "==> 模块: $OUT_DIR/$KPM_KO_NAME（来自 $(basename "$built")）"
}

# ---------------------------------------------------------------- 4. Droidspaces
info "==> 集成 Droidspaces"
sync_repo "$DROIDSPACES_DIR" "$DROIDSPACES_REPO" "" \
	Documentation/resources/kernel-patches/non-GKI
NON_GKI=$DROIDSPACES_DIR/Documentation/resources/kernel-patches/non-GKI
if [ -d "$NON_GKI" ]; then
	for p in "$NON_GKI"/*.patch; do
		[ -f "$p" ] || continue
		name=$(basename "$p")
		if git apply --reverse --check "$p" >/dev/null 2>&1; then
			info "    已应用: $name"
		elif git apply --check "$p" >/dev/null 2>&1; then
			git apply "$p"
			info "    应用: $name"
		else
			warn "跳过冲突补丁: $name"
		fi
	done
fi

# ---------------------------------------------------------------- 5. defconfig
info "==> 修改 $DEFCONFIG"
DEFCONFIG_PATH=arch/arm64/configs/$DEFCONFIG
[ -f "$DEFCONFIG_PATH" ] || die "找不到 $DEFCONFIG_PATH"

# KPM_LKM 是改名前用的旧符号，一并清掉，避免升级后残留
sed -i -E '/^CONFIG_(KSU|KPM|KERNELPATCH_MODULE|KPM_LKM|KSU_TAMPER_SYSCALL_TABLE|KSU_SUSFS|KSU_SUSFS_INLINE_HOOK)[= ].*/d' "$DEFCONFIG_PATH"
{
	printf '\nCONFIG_KSU=y\nCONFIG_KPM=y\n'
	if [ "$SUSFS" = 1 ]; then
		printf 'CONFIG_KSU_SUSFS=y\nCONFIG_KSU_SUSFS_INLINE_HOOK=y\n'
	else
		printf 'CONFIG_KSU_TAMPER_SYSCALL_TABLE=y\n'
	fi
	if [ "$MODE" = builtin ]; then
		printf 'CONFIG_KERNELPATCH_MODULE=y\n'
	else
		printf '# CONFIG_KERNELPATCH_MODULE is not set\n'
	fi
} >> "$DEFCONFIG_PATH"

if ! grep -qF 'Droidspaces support (non-GKI)' "$DEFCONFIG_PATH"; then
	cat >> "$DEFCONFIG_PATH" <<'EOF'

# ===== Droidspaces support (non-GKI) =====
CONFIG_FHANDLE=y
CONFIG_SYSCTL=y
CONFIG_SYSVIPC=y
CONFIG_POSIX_MQUEUE=y
CONFIG_NAMESPACES=y
CONFIG_PID_NS=y
CONFIG_UTS_NS=y
CONFIG_IPC_NS=y
CONFIG_USER_NS=y
CONFIG_SECCOMP=y
CONFIG_SECCOMP_FILTER=y
CONFIG_CGROUPS=y
CONFIG_CGROUP_DEVICE=y
CONFIG_CGROUP_PIDS=y
CONFIG_MEMCG=y
CONFIG_CGROUP_SCHED=y
CONFIG_FAIR_GROUP_SCHED=y
CONFIG_CGROUP_FREEZER=y
CONFIG_CGROUP_NET_PRIO=y
CONFIG_DEVTMPFS=y
CONFIG_OVERLAY_FS=y
CONFIG_TMPFS_POSIX_ACL=y
CONFIG_TMPFS_XATTR=y
CONFIG_FW_LOADER=y
CONFIG_FW_LOADER_USER_HELPER=y
CONFIG_FW_LOADER_COMPRESS=y
CONFIG_NET_NS=y
CONFIG_VETH=y
CONFIG_BRIDGE=y
CONFIG_NETFILTER=y
CONFIG_BRIDGE_NETFILTER=y
CONFIG_NETFILTER_ADVANCED=y
CONFIG_NF_CONNTRACK=y
CONFIG_IP_NF_IPTABLES=y
CONFIG_IP_NF_FILTER=y
CONFIG_NF_NAT=y
CONFIG_NF_TABLES=y
CONFIG_IP_NF_TARGET_MASQUERADE=y
CONFIG_NETFILTER_XT_TARGET_MASQUERADE=y
CONFIG_NETFILTER_XT_TARGET_TCPMSS=y
CONFIG_NETFILTER_XT_MATCH_ADDRTYPE=y
CONFIG_NF_CONNTRACK_NETLINK=y
CONFIG_NF_NAT_REDIRECT=y
CONFIG_IP_ADVANCED_ROUTER=y
CONFIG_IP_MULTIPLE_TABLES=y
CONFIG_NF_CONNTRACK_IPV4=y
CONFIG_NF_NAT_IPV4=y
CONFIG_IP_NF_NAT=y
# CONFIG_ANDROID_PARANOID_NETWORK is not set
CONFIG_NETFILTER_XT_MATCH_COMMENT=y
CONFIG_NETFILTER_XT_MATCH_STATE=y
CONFIG_NETFILTER_XT_MATCH_CONNTRACK=y
CONFIG_NETFILTER_XT_MATCH_MULTIPORT=y
CONFIG_NETFILTER_XT_MATCH_HL=y
CONFIG_NETFILTER_XT_TARGET_REJECT=y
CONFIG_IP_NF_TARGET_REJECT=y
CONFIG_NETFILTER_XT_TARGET_LOG=y
CONFIG_IP_NF_TARGET_ULOG=y
CONFIG_NETFILTER_XT_MATCH_RECENT=y
CONFIG_NETFILTER_XT_MATCH_LIMIT=y
CONFIG_NETFILTER_XT_MATCH_HASHLIMIT=y
CONFIG_NETFILTER_XT_MATCH_OWNER=y
CONFIG_NETFILTER_XT_MATCH_PKTTYPE=y
CONFIG_NETFILTER_XT_MATCH_MARK=y
CONFIG_NETFILTER_XT_TARGET_MARK=y
CONFIG_IP_SET=y
CONFIG_IP_SET_HASH_IP=y
CONFIG_IP_SET_HASH_NET=y
CONFIG_NETFILTER_XT_SET=y
CONFIG_NETFILTER_NETLINK_QUEUE=y
CONFIG_NETFILTER_NETLINK_LOG=y
CONFIG_NETFILTER_XT_TARGET_NFLOG=y
CONFIG_MACVLAN=y
CONFIG_CFS_BANDWIDTH=y
CONFIG_IP6_NF_NAT=y
CONFIG_IP6_NF_TARGET_MASQUERADE=y
EOF
fi

# ---------------------------------------------------------------- 6. -dirty
[ -f scripts/setlocalversion ] && sed -i 's/-dirty//g' scripts/setlocalversion

# ---------------------------------------------------------------- 7. 编译
[ "$INCREMENTAL" = 0 ] && rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

command -v make >/dev/null 2>&1 || die "找不到 make"
JOBS=$(detect_jobs)
if command -v ccache >/dev/null 2>&1; then
	CC="ccache clang"
	export CCACHE_DIR=${CCACHE_DIR:-$HOME/.ccache}
	export CCACHE_COMPRESS=1
	export CCACHE_BASEDIR=$KERNEL_DIR
	run ccache -M "${CCACHE_MAXSIZE:-20G}" || true
else
	CC=clang
	warn "未检测到 ccache，重复构建不会加速"
fi
info "==> 并行度: -j$JOBS"

MAKE_ARGS=(-j"$JOBS" O="$OUT_DIR" ARCH=arm64 CC="$CC" LD=ld.lld
	CLANG_TRIPLE=aarch64-linux-gnu-
	CROSS_COMPILE=aarch64-linux-android-
	CROSS_COMPILE_ARM32=arm-linux-androideabi-
	CROSS_COMPILE_COMPAT=arm-linux-androideabi-)

run make "${MAKE_ARGS[@]}" "$DEFCONFIG"
run_log "$OUT_DIR/build.log" make "${MAKE_ARGS[@]}" Image dtbs

# ---------------------------------------------------------------- 8. 产物
IMAGE=$OUT_DIR/arch/arm64/boot/Image
[ -f "$IMAGE" ] || die "Image 缺失"

DTB=$OUT_DIR/arch/arm64/boot/dtb
find "$OUT_DIR/arch/arm64/boot/dts" -name '*.dtb' -type f | sort | xargs cat > "$DTB" 2>/dev/null || true
[ -s "$DTB" ] || die "dtb 为空"

KO=
if [ "$MODE" = module ]; then
	build_kpm_ko
	KO=$OUT_DIR/$KPM_KO_NAME
fi

info ""
info "🎉 构建完成"
info "  Image: $IMAGE"
info "  dtb:   $DTB"
if [ "$MODE" = module ]; then
	info "  模块:  $KO"
else
	info "  KPM:   已内建进 Image"
fi
info "  SUSFS: $([ "$SUSFS" = 1 ] && echo 启用 || echo 禁用)"
