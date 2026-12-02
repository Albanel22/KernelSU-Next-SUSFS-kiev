 #!/bin/bash
set -euo pipefail

# =============================================================================
# Route A — KernelSU-Next legacy-susfs-v2 + SuSFS in-tree
# Noyau 4.19 — Motorola One 5G Ace (kiev)
# =============================================================================
KSU_REPO_URL="${KSU_REPO_URL:-https://github.com/sidex15/KernelSU-Next.git}"
KSU_REF="${KSU_REF:-legacy-susfs-v2}"
KSU_COMMIT="${KSU_COMMIT:-d999a2aff11575c6e2f520129ecffb7c6058fb02}"  # vide = HEAD de branche
KERNEL_PIN="${KERNEL_PIN:-9426323c2acd0865fd565a6dd8a9f39f831cbec3}"
SUSFS_STRICT="${SUSFS_STRICT:-1}"     # 1 = arrêt si un hunk SuSFS est rejeté
VER="ksun-legacy-susfs-v2"

: "${GITHUB_WORKSPACE:?GITHUB_WORKSPACE non défini}"
mkdir -p "$GITHUB_WORKSPACE/output"
AUDIT="$GITHUB_WORKSPACE/output/audit-${VER}.txt"; : > "$AUDIT"

sudo apt-get update
sudo apt-get install -y bc bison build-essential ccache flex libelf-dev libssl-dev \
  libncurses-dev gcc-aarch64-linux-gnu gcc-arm-linux-gnueabi clang llvm lld \
  device-tree-compiler zip unzip curl git python3 python3-pip mkbootimg cpio patch wget
pip3 install --quiet gdown
cd "$GITHUB_WORKSPACE"

# ---------- 1. NOYAU ----------
git clone --filter=blob:none --no-checkout -b lineage-23.2 \
  https://github.com/LineageOS/android_kernel_motorola_sm8250.git kernel_sources
cd kernel_sources
git checkout -q "$KERNEL_PIN" || {
  git fetch -q origin '+refs/heads/*:refs/remotes/origin/*'
  git checkout -q "$KERNEL_PIN" || { echo "❌ commit noyau introuvable"; exit 1; }
}
echo "Noyau : $(git rev-parse HEAD)" | tee -a "$AUDIT"

# ---------- 2. DRIVER (fork legacy + SuSFS natif) ----------
rm -rf drivers/kernelsu KernelSU KernelSU-Next
git clone "$KSU_REPO_URL" KernelSU-Next
git -C KernelSU-Next checkout "${KSU_COMMIT:-$KSU_REF}"
ln -sfn ../KernelSU-Next/kernel drivers/kernelsu
grep -q "kernelsu" drivers/Makefile || printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> drivers/Makefile
grep -q 'drivers/kernelsu/Kconfig' drivers/Kconfig || sed -i '/endmenu/i source "drivers/kernelsu/Kconfig"' drivers/Kconfig
{ git -C KernelSU-Next describe --tags --always; git -C KernelSU-Next rev-parse HEAD; } | tee -a "$AUDIT"

# ---------- 2a. PRÉ-VOL : les symboles existent-ils VRAIMENT ? ----------
MISSING=0
for s in ksu_handle_execveat ksu_handle_faccessat ksu_handle_sys_read \
         ksu_vfs_read_hook ksu_handle_stat ksu_handle_sys_reboot; do
  if grep -rq "\b$s\b" drivers/kernelsu/ --include=*.c --include=*.h; then
    echo "  ✅ $s"
  else
    echo "  ❌ $s ABSENT du driver"; MISSING=1
  fi
done 2>&1 | tee -a "$AUDIT"
grep -q "SUSFS_MAGIC" drivers/kernelsu/supercall/supercall.c \
  && echo "  ✅ dispatch SuSFS natif présent" | tee -a "$AUDIT" \
  || { echo "❌ pas de dispatch SuSFS : mauvaise branche"; exit 1; }
[ "$MISSING" = 0 ] || { echo "❌ API driver incompatible : arrêt avant compilation"; exit 1; }

# UAPI (tolère #define ET static const)
UAPI=$(sed -nE 's/.*KERNEL_SU_UAPI_VERSION[^0-9]*([0-9]+).*/\1/p' \
       KernelSU-Next/uapi/supercall.h 2>/dev/null | head -1)
echo "UAPI driver : ${UAPI:?introuvable}" | tee -a "$AUDIT"

# ---------- 3. SuSFS : patch noyau de Jack, SANS rattrapage silencieux ----------
SUSFS_PATCH=/tmp/susfs_patch_to_4.19.patch
if [ -f "$GITHUB_WORKSPACE/patches/susfs_patch_to_4.19.patch" ]; then
  cp "$GITHUB_WORKSPACE/patches/susfs_patch_to_4.19.patch" "$SUSFS_PATCH"
else
  curl -LSsf "https://raw.githubusercontent.com/JackA1ltman/NonGKI_Kernel_Build_2nd/mainline/Patches/Patch/susfs_patch_to_4.19.patch" -o "$SUSFS_PATCH"
fi
echo "sha256 patch : $(sha256sum "$SUSFS_PATCH" | cut -d' ' -f1)" | tee -a "$AUDIT"
patch -p1 --forward < "$SUSFS_PATCH" > /tmp/susfs.log 2>&1 || true

mapfile -t REJS < <(find . -name '*.rej' | sort)
for rej in "${REJS[@]:-}"; do
  [ -n "$rej" ] || continue
  patch -F3 --forward --no-backup-if-mismatch "${rej%.rej}" < "$rej" >/dev/null 2>&1 && rm -f "$rej" || true
done
mkdir -p "$GITHUB_WORKSPACE/output/rejects"
find . -name '*.rej' -exec cp --parents {} "$GITHUB_WORKSPACE/output/rejects/" \; 2>/dev/null || true
NREJ=$(find . -name '*.rej' | wc -l)
echo "rejets restants : $NREJ" | tee -a "$AUDIT"
if [ ! -f fs/susfs.c ] || { [ "$NREJ" -gt 0 ] && [ "$SUSFS_STRICT" = 1 ]; }; then
  echo "❌ SuSFS incomplet ($NREJ rejets) — voir output/rejects/. Abandon." | tee -a "$AUDIT"
  tail -30 /tmp/susfs.log; exit 1
fi
find . -name '*.rej' -delete; find . -name '*.orig' -delete
grep -qE '^obj-\$\(CONFIG_KSU_SUSFS\)\s*\+=\s*susfs\.o' fs/Makefile \
  || echo 'obj-$(CONFIG_KSU_SUSFS) += susfs.o' >> fs/Makefile

# ---------- 4. HOOKS MANUELS (API legacy — validés par ton v2.9) ----------
python3 << 'PYEOF'
import re
def edit(p, fn):
    c = open(p).read(); n = fn(c)
    if n != c: open(p,'w').write(n); print(f"✅ {p}")
    else: print(f"↻ {p} (déjà fait ou motif absent)")

def exec_c(c):
    if 'ksu_handle_execveat' in c: return c
    e = "#ifdef CONFIG_KSU\n__attribute__((hot))\nextern int ksu_handle_execveat(int *fd, struct filename **filename_ptr, void *argv, void *envp, int *flags);\n#endif\n\n"
    c = re.sub(r'(int\s+do_execve\s*\()', e+r'\1', c, count=1)
    call = "#ifdef CONFIG_KSU\n\tksu_handle_execveat((int *)AT_FDCWD, &filename, &argv, &envp, 0);\n#endif\n\t"
    return re.sub(r'(\treturn\s+do_execveat_common\(AT_FDCWD,\s*filename,\s*argv,\s*envp,\s*0\);)', call+r'\1', c, count=1)

def open_c(c):
    if 'ksu_handle_faccessat' in c: return c
    e = "#ifdef CONFIG_KSU\n__attribute__((hot))\nextern int ksu_handle_faccessat(int *dfd, const char __user **filename_user, int *mode, int *flags);\n#endif\n\n"
    c = re.sub(r'(long\s+do_faccessat\s*\()', e+r'\1', c, count=1)
    call = "#ifdef CONFIG_KSU\n\tksu_handle_faccessat(&dfd, &filename, &mode, NULL);\n#endif\n\n\t"
    return re.sub(r'(\tif\s*\(mode\s*&\s*~S_IRWXO\))', call+r'\1', c, count=1)

def rw_c(c):
    if 'ksu_handle_sys_read' in c: return c
    e = "#ifdef CONFIG_KSU\nextern bool ksu_vfs_read_hook __read_mostly;\nextern __attribute__((cold)) int ksu_handle_sys_read(unsigned int fd, char __user **buf_ptr, size_t *count_ptr);\n#endif\n\n"
    m = re.search(r'(SYSCALL_DEFINE3\s*\(\s*read\s*,)', c)
    if not m: return c
    c = c[:m.start()] + e + c[m.start():]
    p = c.find('ssize_t ret = -EBADF;', c.find('SYSCALL_DEFINE3(read,'))
    if p < 0: return c
    p += len('ssize_t ret = -EBADF;')
    call = "\n\n#ifdef CONFIG_KSU\n\tif (unlikely(ksu_vfs_read_hook))\n\t\tksu_handle_sys_read(fd, (char __user **)&buf, &count);\n#endif"
    return c[:p] + call + c[p:]

def stat_c(c):
    if 'ksu_handle_stat' in c: return c
    e = "#ifdef CONFIG_KSU\n__attribute__((hot))\nextern int ksu_handle_stat(int *dfd, const char __user **filename_user, int *flags);\n#endif\n\n"
    c = re.sub(r'(SYSCALL_DEFINE4\s*\(\s*newfstatat)', e+r'\1', c, count=1)
    call = "#ifdef CONFIG_KSU\n\tksu_handle_stat(&dfd, &filename, &flag);\n#endif\n\t"
    return re.sub(r'(\terror\s*=\s*vfs_fstatat\(dfd,\s*filename,\s*&stat,\s*flag\);)', call+r'\1', c, count=1)

def reboot_c(c):
    if 'ksu_handle_sys_reboot' in c: return c
    e = "#ifdef CONFIG_KSU\nextern int ksu_handle_sys_reboot(int magic1, int magic2, unsigned int cmd, void __user **arg);\n#endif\n\n"
    c = re.sub(r'(SYSCALL_DEFINE4\s*\(\s*reboot)', e+r'\1', c, count=1)
    call = "#ifdef CONFIG_KSU\n\tksu_handle_sys_reboot(magic1, magic2, cmd, &arg);\n#endif\n\t"
    return re.sub(r'(/\*\s*We only trust the superuser with rebooting the system\.\s*\*/)', call+r'\1', c, count=1)

def ns_c(c):
    if 'int path_umount(struct path *path, int flags)' in c: return c
    b = '''
#ifdef CONFIG_KSU
static int can_umount(const struct path *path, int flags)
{
	struct mount *mnt = real_mount(path->mnt);
	if (flags & ~(MNT_FORCE | MNT_DETACH | MNT_EXPIRE | UMOUNT_NOFOLLOW)) return -EINVAL;
	if (!may_mount()) return -EPERM;
	if (path->dentry != path->mnt->mnt_root) return -EINVAL;
	if (!check_mnt(mnt)) return -EINVAL;
	if (mnt->mnt.mnt_flags & MNT_LOCKED) return -EINVAL;
	if (flags & MNT_FORCE && !capable(CAP_SYS_ADMIN)) return -EPERM;
	return 0;
}
int path_umount(struct path *path, int flags)
{
	struct mount *mnt = real_mount(path->mnt);
	int ret = can_umount(path, flags);
	if (!ret) ret = do_umount(mnt, flags);
	dput(path->dentry);
	mntput_no_expire(mnt);
	return ret;
}
#endif

'''
    return re.sub(r'(int ksys_umount\(char __user \*name, int flags\))', b+r'\1', c, count=1)

for p, f in [('fs/exec.c',exec_c),('fs/open.c',open_c),('fs/read_write.c',rw_c),
             ('fs/stat.c',stat_c),('kernel/reboot.c',reboot_c),('fs/namespace.c',ns_c)]:
    edit(p, f)
PYEOF

# ---------- 5. MOTOROLA ----------
sed -i 's/if (!check_version(/if (0 \&\& !check_version(/g' kernel/module.c
printf "\n#include <linux/notifier.h>\n#include <linux/module.h>\nstatic BLOCKING_NOTIFIER_HEAD(motorola_panel_notifier_list);\nint panel_register_notifier(struct notifier_block *nb){return blocking_notifier_chain_register(&motorola_panel_notifier_list,nb);}\nEXPORT_SYMBOL(panel_register_notifier);\nint panel_unregister_notifier(struct notifier_block *nb){return blocking_notifier_chain_unregister(&motorola_panel_notifier_list,nb);}\nEXPORT_SYMBOL(panel_unregister_notifier);\nvoid touch_set_state(int state){return;}\nEXPORT_SYMBOL(touch_set_state);\n" >> techpack/display/msm/msm_drv.c

# ---------- 6. CONFIG ----------
export ARCH=arm64 SUBARCH=arm64
export CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi-
mkdir -p out
make O=out LLVM=1 CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 vendor/lito-perf_defconfig
cat >> out/.config <<'CFG'
CONFIG_KSU=y
CONFIG_KSU_MANUAL_HOOK=y
CONFIG_THREAD_INFO_IN_TASK=y
CONFIG_KSU_SUSFS=y
CONFIG_KSU_SUSFS_SUS_PATH=y
CONFIG_KSU_SUSFS_SUS_MOUNT=y
CONFIG_KSU_SUSFS_SUS_KSTAT=y
CONFIG_KSU_SUSFS_TRY_UMOUNT=y
CONFIG_KSU_SUSFS_SUS_MAP=y
CONFIG_KSU_SUSFS_SPOOF_UNAME=y
CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG=y
CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y
CONFIG_KSU_SUSFS_ENABLE_LOG=y
CONFIG_KSU_SUSFS_OPEN_REDIRECT=y
# CONFIG_KSU_SUSFS_SUS_MEMFD is not set
CONFIG_KPROBES=y
CONFIG_KALLSYMS=y
CONFIG_KALLSYMS_ALL=y
CONFIG_SECCOMP=y
CONFIG_SECCOMP_FILTER=y
CFG
make O=out LLVM=1 CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 olddefconfig 2>&1 | tail -5
grep -E "KSU" out/.config | tee -a "$AUDIT"
for o in KSU KSU_MANUAL_HOOK KSU_SUSFS KSU_SUSFS_SUS_MOUNT; do
  grep -q "^CONFIG_${o}=y" out/.config || { echo "❌ CONFIG_$o perdu par olddefconfig"; exit 1; }
done

# ---------- 7. BUILD ----------
set +eo pipefail
make O=out LLVM=1 CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 \
  KCFLAGS="-Wno-unused-variable -Wno-declaration-after-statement" -k -j$(nproc) Image 2>&1 | tee build.log
RC=${PIPESTATUS[0]}; set -eo pipefail
if [ "$RC" -ne 0 ] || [ ! -f out/arch/arm64/boot/Image ]; then
  { grep -nE "error:|undefined (symbol|reference)|fatal error:" build.log | head -120; echo; tail -150 build.log; } \
    > "$GITHUB_WORKSPACE/output/build-errors.txt"
  echo "❌ BUILD FAILED (rc=$RC)"; exit 1
fi
cp out/arch/arm64/boot/Image "$GITHUB_WORKSPACE/output/Image-${VER}"
cp out/System.map "$GITHUB_WORKSPACE/output/System.map-${VER}"
grep -cE ' (susfs_|ksu_)' out/System.map | tee -a "$AUDIT"  

# ==================== 8. COMPILATION KSUD ====================
echo ""
echo "=== Compilation ksud ==="
cd "$GITHUB_WORKSPACE"

KSUD_DIR=""
KSUD_ROOT=""
if [ -n "$KSU_REPO_ROOT" ] && [ -f "$KSU_REPO_ROOT/userspace/ksud/Cargo.toml" ]; then
    KSUD_DIR="$KSU_REPO_ROOT/userspace/ksud"
    KSUD_ROOT="$KSU_REPO_ROOT"
    echo "✅ ksud pris dans le MÊME checkout que le driver ($KSU_REF) : $KSUD_DIR"
else
    echo "⚠️  userspace/ksud absent du checkout $KSU_REF"
    echo "⚠️  Fallback : ksud depuis la branche '$KSUD_FALLBACK_REF' (risque de protocole différent du driver)"
    rm -rf "$GITHUB_WORKSPACE/ksud-src" 2>/dev/null || true
    git clone --depth=1 --branch "$KSUD_FALLBACK_REF" https://github.com/KernelSU-Next/KernelSU-Next.git "$GITHUB_WORKSPACE/ksud-src"
    KSUD_DIR="$GITHUB_WORKSPACE/ksud-src/userspace/ksud"
    KSUD_ROOT="$GITHUB_WORKSPACE/ksud-src"
    echo -n "  ksud fallback commit : "; git -C "$GITHUB_WORKSPACE/ksud-src" rev-parse HEAD
    echo -n "  ksud fallback describe : "; git -C "$GITHUB_WORKSPACE/ksud-src" describe --tags --always 2>/dev/null || echo "?"
    echo "  UAPI vue par ksud :"; grep -rn "KERNEL_SU_UAPI_VERSION" "$GITHUB_WORKSPACE/ksud-src" --include=*.h --include=*.rs 2>/dev/null | head -5 || true
fi

if [ ! -f "$KSUD_DIR/Cargo.toml" ]; then
    echo "❌ Cargo.toml de ksud introuvable dans $KSUD_DIR"; exit 1
fi

curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
source "$HOME/.cargo/env"
rustup toolchain install nightly; rustup default nightly; rustup target add aarch64-linux-android
wget -q https://dl.google.com/android/repository/android-ndk-r26d-linux.zip; unzip -q android-ndk-r26d-linux.zip
export ANDROID_NDK_ROOT="$GITHUB_WORKSPACE/android-ndk-r26d"; export ANDROID_NDK_HOME="$ANDROID_NDK_ROOT"
export AARCH64_CLANG_PATH="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android26-clang"
export AARCH64_CLANGXX_PATH="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android26-clang++"
export AR_PATH="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-ar"
export BINDGEN_EXTRA_CLANG_ARGS_aarch64_linux_android="--sysroot=$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/sysroot -I$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/aarch64-linux-android"

cd "$KSUD_DIR"
mkdir -p .cargo
cat > .cargo/config.toml <<EOF
[target.aarch64-linux-android]
linker = "$AARCH64_CLANG_PATH"
[env]
CC_aarch64_linux_android = "$AARCH64_CLANG_PATH"
CXX_aarch64_linux_android = "$AARCH64_CLANGXX_PATH"
AR_aarch64_linux_android = "$AR_PATH"
BINDGEN_EXTRA_CLANG_ARGS_aarch64_linux_android = "$BINDGEN_EXTRA_CLANG_ARGS_aarch64_linux_android"
EOF
export CARGO_NET_GIT_FETCH_WITH_CLI=true
cargo +nightly build --release --target aarch64-linux-android

KSUD_BINARY=$(find "$KSUD_ROOT" -type f -path "*aarch64-linux-android/release/ksud" 2>/dev/null | head -1 || true)
if [ -z "$KSUD_BINARY" ]; then echo "❌ ksud introuvable"; exit 1; fi
cp "$KSUD_BINARY" "$GITHUB_WORKSPACE/ksud"; chmod 755 "$GITHUB_WORKSPACE/ksud"
echo "✅ ksud compilé ($KSUD_BINARY)"
cd "$GITHUB_WORKSPACE"

# ==================== 9. REPACK ====================
echo ""
echo "=== Repack (méthode backslashxx : magiskboot cpio add) ==="

rm -f ./boot-stock.img 2>/dev/null || true
if gdown "https://drive.google.com/uc?id=${BOOT_GDRIVE_ID}" -O boot-stock.img 2>&1; then
    echo "  ✅ boot.img : $(du -h boot-stock.img | cut -f1)"
fi
if [ ! -f "boot-stock.img" ] || [ "$(stat -c%s boot-stock.img 2>/dev/null || echo 0)" -lt 50000000 ]; then
    echo "❌ boot-stock.img invalide"; exit 1
fi
rm -f ./dtbo-stock.img 2>/dev/null || true
gdown "https://drive.google.com/uc?id=${DTBO_GDRIVE_ID}" -O dtbo-stock.img 2>&1 || true

mkdir -p repack
cp boot-stock.img repack/boot.img
wget -q https://github.com/topjohnwu/Magisk/releases/download/v27.0/Magisk-v27.0.apk -O Magisk-v27.0.apk
unzip -q Magisk-v27.0.apk lib/x86_64/libmagiskboot.so
mv lib/x86_64/libmagiskboot.so repack/magiskboot
chmod +x repack/magiskboot
rm -rf ./Magisk-v27.0.apk ./lib 2>/dev/null || true

cd repack
set +e
./magiskboot unpack boot.img
set -e

cp "$GITHUB_WORKSPACE/kernel_sources/out/arch/arm64/boot/Image" kernel

./magiskboot cpio ramdisk.cpio \
    "mkdir 0755 data" \
    "mkdir 0755 data/adb" \
    "mkdir 0755 data/adb/ksud" \
    "add 0755 data/adb/ksud/ksud $GITHUB_WORKSPACE/ksud"

cp "$GITHUB_WORKSPACE/ksud" ./local_su_binary
chmod 755 ./local_su_binary
./magiskboot cpio ramdisk.cpio \
    "mkdir 0755 system" \
    "mkdir 0755 system/bin" \
    "add 06755 system/bin/su ./local_su_binary"
rm -f ./local_su_binary 2>/dev/null || true

./magiskboot repack boot.img new-boot.img
mv new-boot.img ../final_boot.img
cd ..

# ==================== 10. DIAGNOSTIC ====================
echo ""
echo "=== DIAGNOSTIC ==="
mkdir -p verify; cd verify
cp ../final_boot.img verify_boot.img
../repack/magiskboot unpack verify_boot.img 2>/dev/null || true
if [ -f "kernel" ]; then
    HASH_EXTRACTED=$(sha256sum kernel | cut -d' ' -f1)
    HASH_COMPILED=$(cat /tmp/kernel_compiled_hash.txt)
    [ "$HASH_EXTRACTED" = "$HASH_COMPILED" ] && echo "✅ Noyau IDENTIQUE"
fi

if [ -f "ramdisk.cpio" ]; then
    if ../repack/magiskboot cpio ramdisk.cpio "exists data/adb/ksud/ksud" 2>/dev/null; then
        echo "  ✅ ksud présent dans /data/adb/ksud/"
    else
        echo "  ❌ ksud absent"
    fi
fi
cd ..

# ==================== 11. SORTIE ====================
cp final_boot.img "output/KernelSU-Next-SUSFS-${VER}-boot.img"
cp dtbo-stock.img output/dtbo.img 2>/dev/null || true
cp kernel_sources/build.log output/
cp "$GITHUB_WORKSPACE/ksud" output/ksud 2>/dev/null || true
echo ""
echo "=== BUILD TERMINÉ ${VER} (KernelSU-Next $KSU_REF + SuSFS 2.3.0) ==="
echo "⚠️  Après flash et boot, vérifier sur le téléphone :"
echo "    su -c \"dmesg | grep -i selinux_hide\""
echo "    -> si rien, ou un message de skip lié à SuSFS : la fonctionnalité est inactive,"
echo "       le correctif anti-timing ne change alors rien à l'anomalie Duck Detector."
ls -lh output/
