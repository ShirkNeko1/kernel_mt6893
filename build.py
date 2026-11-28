#!/usr/bin/env python3
import os
import sys
import subprocess
import shutil
import re
import time

# ============================================================
# 基础配置
# ============================================================
KERNEL_DIR = os.environ.get("KERNEL_DIR", os.path.expanduser("~/kernel/chopin"))
TOOLCHAIN_DIR = os.environ.get("TOOLCHAIN_DIR", os.path.expanduser("~/toolchains"))
OUT_DIR = os.environ.get("OUT_DIR", os.path.join(KERNEL_DIR, "out"))
DEFCONFIG_NAME = "chopin_defconfig"

# KPM runtime source: clone the Codeberg repository, never use a local checkout.
KPM_REPO_URL = os.environ.get(
    "KPM_REPO_URL",
    "https://codeberg.org/ShirkNeko/SukiSU_KernelPatch_patch.git",
)
KPM_REPO_DIR = os.environ.get(
    "KPM_REPO_DIR",
    os.path.expanduser("~/kernel/tool/SukiSU_KernelPatch_patch"),
)
KPM_IN_TREE_DIR = "drivers/kpm"

# 优化：默认增量构建（保留 out，仅让 make 自行判断），FULL_CLEAN=1 可强制全量
INCREMENTAL = os.environ.get("FULL_CLEAN", "0") != "1"

if not os.path.isdir(KERNEL_DIR):
    print(f"::error::找不到内核目录: {KERNEL_DIR}")
    sys.exit(1)
os.chdir(KERNEL_DIR)


# ============================================================
# 优化：根据 CPU/内存自适应并行度，避免 -j32 导致 swap/OOM
# ============================================================
def get_jobs():
    if os.environ.get("JOBS"):
        return max(1, int(os.environ["JOBS"]))
    nproc = os.cpu_count() or 4
    mem_gb = 8.0
    try:
        with open("/proc/meminfo") as f:
            for line in f:
                if line.startswith("MemAvailable:"):
                    mem_gb = int(line.split()[1]) / 1024 / 1024
                    break
    except Exception:
        pass
    # 内核编译每个 job 约预留 1.5GB，避免触发 swap
    mem_jobs = max(1, int(mem_gb / 1.5))
    return max(1, min(nproc, mem_jobs))


JOBS = get_jobs()


# ============================================================
# 辅助函数：实时运行命令
# ============================================================
def run_cmd(cmd, log_file=None, env=None, check=True):
    print(f"==> 执行: {' '.join(cmd) if isinstance(cmd, list) else cmd}")
    try:
        with subprocess.Popen(
            cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, bufsize=1, env=env
        ) as p:
            f_log = open(log_file, "w", encoding="utf-8") if log_file else None
            for line in p.stdout:
                sys.stdout.write(line)
                sys.stdout.flush()
                if f_log:
                    # 优化：日志文件不逐行 flush，交给缓冲，减少系统调用
                    f_log.write(line)
            if f_log:
                f_log.close()
            p.wait()
            if check and p.returncode != 0:
                print(f"::error::命令执行失败，返回码: {p.returncode}")
                sys.exit(1)
            return p.returncode
    except KeyboardInterrupt:
        print("\n::warn::用户强制中断")
        sys.exit(1)


# ============================================================
# 优化：复用已有 git 仓库，fetch/reset 代替每次 clone
# ============================================================
def sync_repo(path, url, branch=None, sparse_paths=None):
    git_dir = os.path.join(path, ".git")
    if os.path.isdir(git_dir):
        print(f"==> 更新已有仓库: {path}")
        args = ["git", "-C", path, "fetch", "--depth=1", "origin"]
        if branch:
            args.append(branch)
        rc = run_cmd(args, env=env, check=False)
        if rc == 0:
            run_cmd(["git", "-C", path, "reset", "--hard", "FETCH_HEAD"], env=env, check=False)
    else:
        if os.path.exists(path):
            shutil.rmtree(path)
        cmd = ["git", "clone", "--depth=1"]
        if branch:
            cmd += ["-b", branch]
        if sparse_paths:
            cmd += ["--filter=blob:none", "--sparse"]
        cmd += [url, path]
        run_cmd(cmd, env=env)
    if sparse_paths:
        # fetch/reset 后重新应用 sparse 规则，确保工作区同步
        run_cmd(["git", "-C", path, "sparse-checkout", "set"] + sparse_paths, env=env)


# ============================================================
# KPM: 4.14 compatibility patch for SukiSU's extension/kpm bridge
# ============================================================
def patch_ksu_kpm():
    """Allow the SukiSU KPM bridge to compile on 4.14.

    Newer SukiSU branches already gate KPM at 3.10+, in which case this
    is a no-op.  Older branches used a 5.10+ gate; open it to 4.14 and
    add the legacy sys_truncate lookup used by 3.10-4.16 kernels.
    """
    compat = "KernelSU/kernel/kernel_compat.h"
    with open(compat, "r") as f:
        text = f.read()
    if "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)\n#define KSU_CAN_USE_KPM" in text:
        text = text.replace(
            "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)\n#define KSU_CAN_USE_KPM",
            "#if LINUX_VERSION_CODE >= KERNEL_VERSION(4, 14, 0)\n#define KSU_CAN_USE_KPM",
            1,
        )
        with open(compat, "w") as f:
            f.write(text)
        print("==> KSU KPM gate opened to 4.14")
    elif "#define KSU_CAN_USE_KPM" not in text:
        print(f"::error::KPM patch anchor missing in {compat}: KSU_CAN_USE_KPM gate")
        sys.exit(1)

    prelude = "KernelSU/kernel/include/prelude.h"
    with open(prelude, "r") as f:
        text = f.read()
    if "../fs/mount.h" not in text:
        old = "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0)\n#include <linux/elf.h>"
        new = "#if LINUX_VERSION_CODE >= KERNEL_VERSION(4, 14, 0)\n#include <linux/elf.h>"
        if old not in text:
            print(f"::error::KPM patch anchor missing in {prelude}: KPM include gate")
            sys.exit(1)
        with open(prelude, "w") as f:
            f.write(text.replace(old, new, 1))
        print("==> KSU KPM prelude gate opened to 4.14")

    kpm_c = "KernelSU/kernel/extension/kpm/kpm.c"
    with open(kpm_c, "r") as f:
        text = f.read()
    if 'find_kernel_symbol_exact("SyS_truncate")' not in text:
        anchor = '        if (!fn) fn = (handler_t)find_kernel_symbol_exact("__arm64_sys_truncate.cfi");\n'
        fallback = anchor + '        if (!fn) fn = (handler_t)find_kernel_symbol_exact("sys_truncate");\n        if (!fn) fn = (handler_t)find_kernel_symbol_exact("SyS_truncate");\n'
        if anchor not in text:
            print(f"::error::KPM patch anchor missing in {kpm_c}: truncate fallback")
            sys.exit(1)
        with open(kpm_c, "w") as f:
            f.write(text.replace(anchor, fallback, 1))
        print("==> KSU truncate fallback added")


# ============================================================
# KPM source compatibility fixes for the checked-out Codeberg tree
# ============================================================
def patch_kpm_source(kpm_root):
    """Patch the fetched kpm-lkm copy for 4.14/clang-12 at build time.

    The Codeberg main branch still carries the 3.10-only executable-vmalloc
    expression and the textual BTI mnemonic.  Patching the cached checkout
    keeps the build reproducible from the remote repository.
    """
    import pathlib

    mem = pathlib.Path(kpm_root) / "kpm-lkm" / "kpm_mem.c"
    with open(mem, "r") as f:
        text = f.read()
    if "#ifdef CONFIG_MODULES" not in text:
        old = "	return __vmalloc(size, GFP_KERNEL, PAGE_KERNEL_EXEC);"
        new = """#ifdef CONFIG_MODULES
	/* 4.14 __vmalloc() takes two arguments. */
	return __vmalloc(size, GFP_KERNEL);
#else
	return __vmalloc(size, GFP_KERNEL, PAGE_KERNEL_EXEC);
#endif"""
        if old not in text:
            print(f"::error::KPM source patch anchor missing in {mem}")
            sys.exit(1)
        with open(mem, "w") as f:
            f.write(text.replace(old, new, 1))
        print("==> kpm_mem.c: 4.14 vmalloc fallback patched")

    hook = pathlib.Path(kpm_root) / "kpm-lkm" / "kpm_hook.c"
    with open(hook, "r") as f:
        text = f.read()
    if '"\tbti c\\n"' in text:
        text = text.replace('"\tbti c\\n"', '"\t.inst 0xd503245f\\n"')
        with open(hook, "w") as f:
            f.write(text)
        print("==> kpm_hook.c: BTI mnemonic encoded for old assemblers")

    supercall = pathlib.Path(kpm_root) / "kpm-lkm" / "kpm_supercall.c"
    with open(supercall, "r") as f:
        text = f.read()
    if "#ifdef MODULE" not in text:
        old = "		return KPM_SC_HOST_MODULE;"
        new = """#ifdef MODULE
		return KPM_SC_HOST_MODULE;
#else
		return KPM_SC_HOST_BOOT_IMAGE;
#endif"""
        if old in text:
            with open(supercall, "w") as f:
                f.write(text.replace(old, new, 1))
            print("==> kpm_supercall.c: built-in host identity patched")


# ============================================================
# 1. 环境变量
# ============================================================
print("==> 配置环境变量...")
env = os.environ.copy()
env["PATH"] = f"{TOOLCHAIN_DIR}/aosp-clang/bin:{TOOLCHAIN_DIR}/gcc-aarch64-4.9/bin:{TOOLCHAIN_DIR}/gcc-arm-4.9/bin:" + env.get("PATH", "")
env["ARCH"] = "arm64"
env["CLANG_TRIPLE"] = "aarch64-linux-gnu-"
env["CROSS_COMPILE"] = "aarch64-linux-android-"
env["CROSS_COMPILE_ARM32"] = "arm-linux-androideabi-"
env["CROSS_COMPILE_COMPAT"] = "arm-linux-androideabi-"
env["LD"] = "ld.lld"

# 优化：ccache 持久化配置，确保重复构建真正命中缓存
HAS_CCACHE = shutil.which("ccache") is not None
CCACHE_DIR = os.environ.get("CCACHE_DIR", os.path.expanduser("~/.ccache"))
CCACHE_MAXSIZE = os.environ.get("CCACHE_MAXSIZE", "20G")
if HAS_CCACHE:
    env["CCACHE_DIR"] = CCACHE_DIR
    env["CCACHE_MAXSIZE"] = CCACHE_MAXSIZE
    env["CCACHE_COMPRESS"] = "1"
    env["CCACHE_BASEDIR"] = KERNEL_DIR
    run_cmd(["ccache", "-M", CCACHE_MAXSIZE], env=env, check=False)
else:
    print("::warn::未检测到 ccache，将直接使用 clang（重复构建不会加速）")

CC_VALUE = "ccache clang" if HAS_CCACHE else "clang"


# ============================================================
# 2. 清理源码树
# ============================================================
print("==> 清理源码树...")
run_cmd(["git", "reset", "--hard"], env=env, check=False)

if not INCREMENTAL:
    print("==> 全量模式：显式清理 kconfig 产物（等价 mrproper，避开 MTK gen4m 报错）")
    for path in [
        ".config", ".config.old",
        "include/config", "include/generated",
        "arch/arm64/include/generated",
        "scripts/kconfig/zconf.tab.c", "scripts/kconfig/zconf.lex.c",
        "scripts/kconfig/zconf.hash.c", "scripts/kconfig/conf",
        "scripts/basic/fixdep",
    ]:
        if os.path.exists(path):
            if os.path.isdir(path):
                shutil.rmtree(path)
            else:
                os.remove(path)
else:
    print("==> 增量模式：跳过 kconfig 产物清理，让 make 自行增量判断")


# ============================================================
# 3. 集成 SukiSU-Ultra
# ============================================================
print("==> 集成 SukiSU-Ultra...")
# 用 lexists 处理悬空符号链接
if os.path.lexists("drivers/kernelsu"):
    if os.path.islink("drivers/kernelsu"):
        os.unlink("drivers/kernelsu")
    else:
        shutil.rmtree("drivers/kernelsu")

sync_repo("KernelSU", "https://codeberg.org/shirkneko/SukiSU.git", branch="builtin")
patch_ksu_kpm()
os.symlink(os.path.abspath("KernelSU/kernel"), os.path.abspath("drivers/kernelsu"))

with open("drivers/Kconfig", "r") as f:
    kconfig = f.read()
if 'source "drivers/kernelsu/Kconfig"' not in kconfig:
    kconfig = kconfig.replace("endmenu", 'source "drivers/kernelsu/Kconfig"\nendmenu')
    with open("drivers/Kconfig", "w") as f:
        f.write(kconfig)

with open("drivers/Makefile", "r") as f:
    makefile = f.read()
if "drivers/kernelsu/" not in makefile:
    makefile += "\nobj-$(CONFIG_KSU) += kernelsu/\n"
    with open("drivers/Makefile", "w") as f:
        f.write(makefile)


# ============================================================
# 3b. 集成 kpm-lkm（4.14 内置 KPM 宿主）
# ============================================================
print("==> 从 Codeberg 同步 KPM 源码...")
sync_repo(KPM_REPO_DIR, KPM_REPO_URL, branch="main", sparse_paths=["kpm-lkm"])
patch_kpm_source(KPM_REPO_DIR)
KPM_SRC_DIR = os.path.join(KPM_REPO_DIR, "kpm-lkm")
if not os.path.isdir(KPM_SRC_DIR):
    print(f"::error::找不到 KPM 源码目录: {KPM_SRC_DIR}")
    sys.exit(1)
if os.path.exists(KPM_IN_TREE_DIR):
    shutil.rmtree(KPM_IN_TREE_DIR)
run_cmd(
    ["sh", os.path.join(KPM_SRC_DIR, "scripts/install-into-tree.sh"), KERNEL_DIR],
    env=env,
)
print(f"==> kpm-lkm 已安装到 {KPM_IN_TREE_DIR}")


# ============================================================
# 4. 集成 Droidspaces 补丁
# ============================================================
print("==> 集成 Droidspaces...")
PATCH_SRC = os.path.expanduser("~/droidspaces-src")
sync_repo(
    PATCH_SRC,
    "https://github.com/seriaTvT/Droidspaces-OSS",
    sparse_paths=["Documentation/resources/kernel-patches/non-GKI"],
)

NON_GKI = os.path.join(PATCH_SRC, "Documentation/resources/kernel-patches/non-GKI")
if os.path.isdir(NON_GKI):
    for patch_file in os.listdir(NON_GKI):
        if not patch_file.endswith(".patch"):
            continue
        patch_path = os.path.join(NON_GKI, patch_file)
        ret = subprocess.run(["git", "apply", "--reverse", "--check", patch_path], capture_output=True, text=True)
        if ret.returncode == 0:
            print(f"  ✅ 已应用: {patch_file}")
            continue
        ret = subprocess.run(["git", "apply", "--check", patch_path], capture_output=True, text=True)
        if ret.returncode == 0:
            subprocess.run(["git", "apply", patch_path])
            print(f"  ✅ 应用成功: {patch_file}")
        else:
            print(f"  ⚠️ 跳过冲突补丁: {patch_file}")


# ============================================================
# 5. 修改 defconfig
# ============================================================
print(f"==> 修改 {DEFCONFIG_NAME}...")
DEFCONFIG_PATH = f"arch/arm64/configs/{DEFCONFIG_NAME}"
if not os.path.exists(DEFCONFIG_PATH):
    print(f"::error::未找到: {DEFCONFIG_PATH}")
    sys.exit(1)

with open(DEFCONFIG_PATH, "r") as f:
    defconfig = f.read()
if not defconfig.endswith("\n"):
    defconfig += "\n"

for key in ["CONFIG_KSU", "CONFIG_KPM", "CONFIG_KSU_TAMPER_SYSCALL_TABLE"]:
    defconfig = re.sub(rf"^{key}[= ].*$", "", defconfig, flags=re.MULTILINE)
defconfig += "CONFIG_KSU=y\nCONFIG_KPM=y\nCONFIG_KPM_LKM=y\nCONFIG_KSU_TAMPER_SYSCALL_TABLE=y\n"

if "Droidspaces support (non-GKI)" not in defconfig:
    defconfig += """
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
"""

with open(DEFCONFIG_PATH, "w") as f:
    f.write(defconfig)


# ============================================================
# 6. 移除 -dirty 后缀
# ============================================================
print("==> 移除 -dirty 后缀...")
setlocalversion = "scripts/setlocalversion"
if os.path.exists(setlocalversion):
    with open(setlocalversion, "r") as f:
        content = f.read()
    with open(setlocalversion, "w") as f:
        f.write(content.replace("-dirty", ""))


# ============================================================
# 7. 清理输出并准备编译
# ============================================================
if INCREMENTAL:
    os.makedirs(OUT_DIR, exist_ok=True)
    print(f"==> 增量模式：保留输出目录 {OUT_DIR}")
else:
    print(f"==> 全量模式：清理输出目录 {OUT_DIR}")
    if os.path.exists(OUT_DIR):
        subprocess.run(["rm", "-rf", OUT_DIR])
    os.makedirs(OUT_DIR, exist_ok=True)

LOG_FILE = os.path.join(OUT_DIR, "build.log")
MAKE_ARGS = [
    "make", f"-j{JOBS}", f"O={OUT_DIR}", "ARCH=arm64", f"CC={CC_VALUE}",
    "CLANG_TRIPLE=aarch64-linux-gnu-",
    "CROSS_COMPILE=aarch64-linux-android-",
    "CROSS_COMPILE_ARM32=arm-linux-androideabi-",
    "CROSS_COMPILE_COMPAT=arm-linux-androideabi-",
    "LD=ld.lld",
]
print(f"==> 并行度: -j{JOBS}（可用 JOBS=N 覆盖）")


# ============================================================
# 8. 编译
# ============================================================
print("==> 生成 defconfig")
run_cmd(MAKE_ARGS + [DEFCONFIG_NAME], env=env)
time.sleep(0.5)

print(f"==> 开始编译 Image dtbs (日志: {LOG_FILE})")
run_cmd(MAKE_ARGS + ["Image", "dtbs"], log_file=LOG_FILE, env=env)


# ============================================================
# 9. 产物合并
# ============================================================
print("==> 校验产物...")
BOOT_DIR = os.path.join(OUT_DIR, "arch/arm64/boot")
IMAGE_PATH = os.path.join(BOOT_DIR, "Image")
DTB_DIR = os.path.join(OUT_DIR, "arch/arm64/boot/dts")
DTB_PATH = os.path.join(BOOT_DIR, "dtb")

if not os.path.exists(IMAGE_PATH):
    print("::error::Image 缺失")
    sys.exit(1)

# 优化：用 copyfileobj 代替逐次 read()/write()
with open(DTB_PATH, "wb") as outfile:
    for root, dirs, files in os.walk(DTB_DIR):
        for file in sorted(files):
            if file.endswith(".dtb"):
                with open(os.path.join(root, file), "rb") as infile:
                    shutil.copyfileobj(infile, outfile)

if os.path.getsize(DTB_PATH) == 0:
    print("::error::dtb 为空")
    sys.exit(1)

print("============================================================")
print("🎉 构建完成！")
print(f"  Image: {IMAGE_PATH}")
print(f"  dtb:   {DTB_PATH}")
print("============================================================")