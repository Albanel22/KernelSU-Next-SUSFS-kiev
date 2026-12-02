#!/bin/bash
set -euo pipefail

# =============================================================================
# KernelSU-Next legacy-susfs-v2 + SuSFS in-tree — Noyau 4.19
# Motorola One 5G Ace (kiev) — LineageOS 23.2
#
# Cible : sidex15/KernelSU-Next branche legacy-susfs-v2
#   - couche compat/ pour 4.19 (TWA_RESUME, ksu_access_ok, kvcalloc...)
#   - ksu_handle_sys_reboot() présent + dispatch SUSFS_MAGIC natif
#   - Kconfig avec KSU_MANUAL_HOOK + menu KernelSU - SUSFS
#   - Kbuild auto-patchant (path_umount, filter_count, selinux_cred/inode)
# =============================================================================

# ---- Driver ----
KSU_REPO_URL="${KSU_REPO_URL:-https://github.com/sidex15/KernelSU-Next.git}"
KSU_REF="${KSU_REF:-legacy-susfs-v2}"
KSU_COMMIT="${KSU_COMMIT:-d999a2aff11575c6e2f520129ecffb7c6058fb02}"  # vide = tête de branche
KSU_EXPECTED_UAPI="${KSU_EXPECTED_UAPI:-}"                            # vide = on lit, on ne bloque pas

# ---- Noyau ----
KERNEL_URL="${KERNEL_URL:-https://github.com/LineageOS/android_kernel_motorola_sm8250.git}"
KERNEL_BRANCH="${KERNEL_BRANCH:-lineage-23.2}"
KERNEL_PIN="${KERNEL_PIN:-9426323c2acd0865fd565a6dd8a9f39f831cbec3}"
DEFCONFIG="${DEFCONFIG:-vendor/lito-perf_defconfig}"

# ---- SuSFS ----
SUSFS_PATCH_URL="${SUSFS_PATCH_URL:-https://raw.githubusercontent.com/JackA1ltman/NonGKI_Kernel_Build_2nd/mainline/Patches/Patch/susfs_patch_to_4.19.patch}"
SUSFS_STRICT_FUZZ="${SUSFS_STRICT_FUZZ:-0}"   # 1 = arrêt si un hunk est appliqué avec fuzz
SUSFS_SUS_MOUNT="${SUSFS_SUS_MOUNT:-1}"
SUSFS_OPEN_REDIRECT="${SUSFS_OPEN_REDIRECT:-1}"
SUSFS_TRY_UMOUNT="${SUSFS_TRY_UMOUNT:-1}"
SUSFS_SUS_MEMFD="${SUSFS_SUS_MEMFD:-0}"

# ---- selinux_hide : le .c existe mais peut ne pas être dans kernelsu-objs ----
ADD_SELINUX_HIDE_OBJ="${ADD_SELINUX_HIDE_OBJ:-0}"   # 1 = forcer l'ajout au Kbuild (à ne faire qu'après lecture de l'audit)

# ---- Toolchain ----
FORCE_CLANG_WRAP="${FORCE_CLANG_WRAP:-0}"

VER="ksun-legacy-susfs-v2"
BOOT_GDRIVE_ID="1AhWuM99TFBEBLHHPzJSjbSh3rKx7UGis"
DTBO_GDRIVE_ID="11451aa0CCzyVtNTYOK2n6oH6E0PT-2NX"

: "${GITHUB_WORKSPACE:?GITHUB_WORKSPACE non défini}"
OUT="$GITHUB_WORKSPACE/output"
mkdir -p "$OUT"
AUDIT="$OUT/audit-${VER}.txt"; : > "$AUDIT"
audit() { printf '%s\n' "$*" | tee -a "$AUDIT"; }

echo "=== Build $VER — driver $KSU_REF ==="
df -h

sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc 2>/dev/null || true
sudo apt-get clean 2>/dev/null || true
sudo sed -i 's/azure.archive.ubuntu.com/archive.ubuntu.com/g' /etc/apt/sources.list 2>/dev/null || true
sudo apt-get update
sudo apt-get install -y bc bison build-essential ccache flex glibc-source libelf-dev libssl-dev \
  libncurses-dev gcc-aarch64-linux-gnu gcc-arm-linux-gnueabi clang llvm lld \
  device-tree-compiler zip unzip curl git python3 python3-pip mkbootimg cpio libclang-dev patch wget
pip3 install --quiet gdown
cd "$GITHUB_WORKSPACE"

# ==================== 0. SONDE DÉPÔTS ====================
{
  echo ""; echo "=== A0 : branches / tags KernelSU-Next ==="
  for url in https://github.com/KernelSU-Next/KernelSU-Next.git \
             https://github.com/sidex15/KernelSU-Next.git \
             https://github.com/pershoot/KernelSU-Next.git; do
    echo "--- $url"
    git ls-remote --heads --tags "$url" 2>&1 | awk '{print $2}' \
      | sed 's#refs/heads/#branche : #; s#refs/tags/#tag : #; s#\^{}##' \
      | grep -iE "susfs|legacy|3\.4|dev" | sort -u | head -40 || true
  done
  true
} 2>&1 | tee -a "$AUDIT"

# ==================== 1. NOYAU ====================
if [ -n "$KERNEL_PIN" ]; then
  git clone --filter=blob:none --no-checkout -b "$KERNEL_BRANCH" "$KERNEL_URL" kernel_sources
  cd kernel_sources
  audit "Tête $KERNEL_BRANCH : $(git log --oneline -1 "origin/$KERNEL_BRANCH")"
  if ! git checkout -q "$KERNEL_PIN" 2>/dev/null; then
    audit "⚠️ $KERNEL_PIN absent de $KERNEL_BRANCH, recherche ailleurs..."
    git fetch -q origin '+refs/heads/*:refs/remotes/origin/*'
    git checkout -q "$KERNEL_PIN" || { audit "❌ commit noyau introuvable"; exit 1; }
  fi
else
  git clone "$KERNEL_URL" -b "$KERNEL_BRANCH" --depth=1 kernel_sources
  cd kernel_sources
fi
audit "Noyau figé : $(git rev-parse HEAD)"
git log --oneline -1 | tee -a "$AUDIT"

# ==================== 2. DRIVER ====================
echo ""; echo "=== Intégration driver $KSU_REF ==="
rm -rf drivers/kernelsu KernelSU KernelSU-Next 2>/dev/null || true
git clone "$KSU_REPO_URL" KernelSU-Next
if [ -n "$KSU_COMMIT" ]; then
  git -C KernelSU-Next checkout -q "$KSU_COMMIT" 2>/dev/null \
    || { audit "⚠️ SHA $KSU_COMMIT indisponible, repli sur la branche $KSU_REF"; git -C KernelSU-Next checkout -q "$KSU_REF"; }
else
  git -C KernelSU-Next checkout -q "$KSU_REF"
fi
ln -sfn ../KernelSU-Next/kernel drivers/kernelsu
grep -q "kernelsu" drivers/Makefile || printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> drivers/Makefile
grep -q 'drivers/kernelsu/Kconfig' drivers/Kconfig || sed -i '/endmenu/i source "drivers/kernelsu/Kconfig"' drivers/Kconfig
[ -d drivers/kernelsu ] || { audit "❌ intégration driver échouée"; exit 1; }
KSU_DIR="drivers/kernelsu"
KSU_REPO_ROOT="$GITHUB_WORKSPACE/kernel_sources/KernelSU-Next"
audit "KSU_DIR : $KSU_DIR   KSU_REPO_ROOT : $KSU_REPO_ROOT"

# ==================== 2a. AUDIT DRIVER ====================
{
  echo ""; echo "=== A1 : traçabilité driver ==="
  echo -n "  describe : "; git -C KernelSU-Next describe --tags --always 2>/dev/null || echo "?"
  echo -n "  commit   : "; git -C KernelSU-Next rev-parse HEAD
  echo -n "  branche  : "; git -C KernelSU-Next rev-parse --abbrev-ref HEAD
  UAPI_FOUND=$(sed -nE 's/.*KERNEL_SU_UAPI_VERSION[^0-9]*([0-9]+).*/\1/p' KernelSU-Next/uapi/supercall.h 2>/dev/null | head -1 || true)
  echo "  UAPI     : ${UAPI_FOUND:-?}  (attendue : ${KSU_EXPECTED_UAPI:-non vérifiée})"

  echo ""; echo "=== A1 : symboles Kconfig déclarés ==="
  grep -rh "^config \|^menu \|^choice" "$KSU_DIR/" --include="Kconfig*" 2>/dev/null | head -60 || true

  echo ""; echo "=== A1 : fichiers .c PRÉSENTS mais NON COMPILÉS ==="
  python3 - <<'PY'
import re, os
kb = open('drivers/kernelsu/Kbuild', errors='replace').read()
objs = set(re.findall(r'kernelsu-objs\s*(?::=|\+=|=)\s*([\w/]+)\.o', kb))
src = set()
for root, dirs, files in os.walk('drivers/kernelsu', followlinks=True):
    for f in files:
        if f.endswith('.c'):
            src.add(os.path.relpath(os.path.join(root, f), 'drivers/kernelsu')[:-2])
dead = sorted(src - objs)
print(f"  {len(src)} .c présents / {len(objs)} dans kernelsu-objs / {len(dead)} orphelin(s)")
for d in dead:
    print(("  🚨 " if 'selinux_hide' in d else "  ⚠️  ") + d + ".c absent de kernelsu-objs")
inc = False
for root, dirs, files in os.walk('drivers/kernelsu', followlinks=True):
    for f in files:
        if f.endswith(('.c', '.h')):
            p = os.path.join(root, f)
            if re.search(r'#include\s*"[^"]*selinux_hide\.c"', open(p, errors='replace').read()):
                print(f"  ↪ selinux_hide.c est #include dans {p}"); inc = True
open('/tmp/selhide_orphan', 'w').write('1' if ('feature/selinux_hide' in dead and not inc) else '0')
PY

  echo ""; echo "=== A1 : selinux_hide (objectif Duck Detector) ==="
  if [ -f "$KSU_DIR/feature/selinux_hide.c" ]; then
    sha256sum "$KSU_DIR/feature/selinux_hide.c"
    wc -l "$KSU_DIR/feature/selinux_hide.c" "$KSU_DIR/feature/selinux_hide.h" 2>/dev/null || true
    grep -n "seqno\|sequence\|policyload\|fake_status\|ksu_fix_access_response\|side.channel" \
      "$KSU_DIR/feature/selinux_hide.c" | head -25 || true
    grep -rn "ksu_selinux_hide_init\|SELINUX_HIDE" "$KSU_DIR/core/" "$KSU_DIR/policy/" "$KSU_DIR/Kbuild" 2>/dev/null | head -15 || true
  else
    echo "  🚨 feature/selinux_hide.c ABSENT de ce checkout"
  fi

  echo ""; echo "=== A1 : dispatch SuSFS natif ==="
  grep -n "SUSFS_MAGIC\|CMD_SUSFS_" "$KSU_DIR/supercall/supercall.c" 2>/dev/null | head -30 || true
  grep -rn "susfs_set_current_proc_umounted\|susfs_is_current_ksu_domain" "$KSU_DIR/" 2>/dev/null | head -15 || true

  echo ""; echo "=== A1 : hooks manuels + couche compat ==="
  grep -rn "ksu_handle_sys_reboot\|ksu_handle_setresuid\|ksu_vfs_read_hook" "$KSU_DIR/" 2>/dev/null | head -20 || true
  sed -n '1,40p' "$KSU_DIR/hook/lsm_hooks.c" 2>/dev/null || true
  grep -n "TWA_RESUME\|kvcalloc\|ksu_access_ok\|LINUX_VERSION_CODE" "$KSU_DIR/compat/kernel_compat.h" 2>/dev/null | head -20 || true

  echo ""; echo "=== A1 : garde-fous du Kbuild (NE PAS neutraliser) ==="
  grep -n '\$(error\|HAVE_KSU_HOOK\|SUSFS_VERSION\|KSU_COMPAT_' "$KSU_DIR/Kbuild" 2>/dev/null | head -40 || true

  echo ""; echo "=== A1 : setuid_hook.c ==="
  sed -n '1,120p' "$KSU_DIR/hook/setuid_hook.c" 2>/dev/null || true
  true
} 2>&1 | tee -a "$AUDIT"

if [ -n "$KSU_EXPECTED_UAPI" ] && [ -n "${UAPI_FOUND:-}" ] && [ "$UAPI_FOUND" != "$KSU_EXPECTED_UAPI" ]; then
  audit "❌ UAPI driver ($UAPI_FOUND) ≠ attendue ($KSU_EXPECTED_UAPI)"; exit 1
fi

# --- PRÉ-VOL : les symboles attendus par les hooks manuels existent-ils ? ---
MISSING=0
for s in ksu_handle_execveat ksu_handle_faccessat ksu_handle_sys_read \
         ksu_vfs_read_hook ksu_handle_stat ksu_handle_sys_reboot; do
  if grep -rq "\b$s\b" "$KSU_DIR/" --include=*.c --include=*.h; then
    audit "  ✅ $s"
  else
    audit "  ❌ $s ABSENT du driver"; MISSING=1
  fi
done
grep -q "SUSFS_MAGIC" "$KSU_DIR/supercall/supercall.c" || { audit "❌ pas de dispatch SuSFS natif : mauvaise branche"; exit 1; }
[ "$MISSING" = 0 ] || { audit "❌ API driver incompatible avec les hooks manuels : arrêt"; exit 1; }

# --- Option : forcer la compilation de selinux_hide.c ---
if [ "$ADD_SELINUX_HIDE_OBJ" = "1" ] && [ "$(cat /tmp/selhide_orphan 2>/dev/null || echo 0)" = "1" ]; then
  printf '\nkernelsu-objs += feature/selinux_hide.o\n' >> "$KSU_DIR/Kbuild"
  audit "🔧 feature/selinux_hide.o ajouté à kernelsu-objs (ADD_SELINUX_HIDE_OBJ=1)"
fi

# ==================== 3. SuSFS : APPLICATION CONTRÔLÉE ====================
echo ""; echo "=== Patch SuSFS 4.19 ==="
SUSFS_PATCH=/tmp/susfs_patch_to_4.19.patch
if [ -f "$GITHUB_WORKSPACE/patches/susfs_patch_to_4.19.patch" ]; then
  cp "$GITHUB_WORKSPACE/patches/susfs_patch_to_4.19.patch" "$SUSFS_PATCH"
  audit "Patch SuSFS : copie locale patches/ (figée)"
else
  curl -LSsf "$SUSFS_PATCH_URL" -o "$SUSFS_PATCH" || { audit "❌ téléchargement patch échoué"; exit 1; }
  audit "Patch SuSFS : téléchargé (non figé)"
fi
cp "$SUSFS_PATCH" "$OUT/"
audit "sha256 patch : $(sha256sum "$SUSFS_PATCH" | cut -d' ' -f1)"

# --- A2 : intégrité structurelle du patch ---
python3 - "$SUSFS_PATCH" <<'PYEOF' 2>&1 | tee -a "$AUDIT"
import re, sys
t = open(sys.argv[1], encoding='utf-8', errors='replace').read()
lines = t.split('\n')
print(f"  patch : {len(lines)} lignes, {t.count(chr(9))} tabulations, CRLF={'oui' if chr(13) in t else 'non'}")
files = re.findall(r'^diff --git a/(\S+)', t, re.M)
print(f"  patch : {len(files)} fichiers, fs/susfs.c {'présent' if 'fs/susfs.c' in files else 'ABSENT'}")
bad, cur, i, n = [], None, 0, len(lines)
while i < n:
    m = re.match(r'diff --git a/(\S+)', lines[i])
    if m: cur = m.group(1)
    h = re.match(r'@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@', lines[i])
    if h:
        wo = int(h.group(2) if h.group(2) is not None else 1)
        wn = int(h.group(4) if h.group(4) is not None else 1)
        o = w = 0; i += 1
        while i < n and (o < wo or w < wn):
            l = lines[i]
            if l.startswith('+'): w += 1
            elif l.startswith('-'): o += 1
            elif l.startswith('\\'): pass
            elif l == '' and i == n - 1: break
            elif l.startswith(' ') or l == '': o += 1; w += 1
            else: break
            i += 1
        if o != wo or w != wn: bad.append((cur, o, wo, w, wn))
        continue
    i += 1
if bad:
    print(f"  ❌ {len(bad)} bloc(s) incohérent(s) : patch tronqué ou modifié")
    for b in bad[:8]: print(f"     {b[0]} : lu -{b[1]}/+{b[3]}, annoncé -{b[2]}/+{b[4]}")
else:
    print("  ✅ patch cohérent (tous les blocs à la taille annoncée)")
PYEOF

# --- Diagnostic AVANT de toucher l'arbre ---
patch -p1 -F0 --forward --dry-run < "$SUSFS_PATCH" > "$OUT/susfs-dryrun-F0.txt" 2>&1 || true
git apply --check --verbose "$SUSFS_PATCH" > "$OUT/susfs-gitapply.txt" 2>&1 || true
{
  echo ""; echo "=== A2 : dry-run fuzz 0 — anomalies ==="
  grep -nE "FAILED|malformed|can't find|Reversed|previously applied|unexpected end" "$OUT/susfs-dryrun-F0.txt" || echo "  (aucune)"
  true
} 2>&1 | tee -a "$AUDIT"

# --- Application réelle, sans fuzz ---
patch -p1 -F0 --forward --no-backup-if-mismatch < "$SUSFS_PATCH" > /tmp/susfs.log 2>&1 || true
cp /tmp/susfs.log "$OUT/susfs-apply.log"

# --- Rapport par fichier ---
python3 - <<'PY' 2>&1 | tee -a "$AUDIT"
import re
cur=None; rows=[]
for l in open('/tmp/susfs.log', errors='replace'):
    m=re.match(r'patching file (.+)', l.strip())
    if m: cur=m.group(1); continue
    m=re.search(r'Hunk #(\d+) (succeeded|FAILED)(.*)', l)
    if m: rows.append((cur, m.group(1), m.group(2), m.group(3).rstrip()))
bad=[r for r in rows if r[2]=='FAILED' or 'fuzz' in r[3]]
print(f"  hunks traités : {len(rows)}   à risque : {len(bad)}")
for f,h,st,rest in bad:
    print(f"   {'❌' if st=='FAILED' else '⚠️ '} {f} hunk #{h} {st}{rest}")
open('/tmp/susfs_fuzz','w').write('1' if any('fuzz' in r[3] for r in bad) else '0')
PY

# --- Retry fuzz sur fichiers NON critiques uniquement ---
CRIT='fs/namei\.c|fs/namespace\.c|fs/proc/|mm/memory\.c|kernel/sys\.c|security/selinux/'
find . -path ./KernelSU-Next -prune -o -name '*.rej' -print | sort > /tmp/rejlist
mkdir -p "$OUT/rejects-initiaux" "$OUT/rejects"
while IFS= read -r rej; do
  [ -n "$rej" ] || continue
  cp --parents "$rej" "$OUT/rejects-initiaux/" 2>/dev/null || true
  base="${rej%.rej}"
  if echo "$base" | grep -qE "$CRIT"; then
    audit "  ⛔ $base : fichier critique, pas de fuzz automatique"
    continue
  fi
  if patch -F2 --forward --no-backup-if-mismatch "$base" < "$rej" >/dev/null 2>&1; then
    audit "  ✅ $base : hunk(s) appliqué(s) avec fuzz 2"; rm -f "$rej"
  else
    audit "  ⚠️ $base : échec persistant"
  fi
done < /tmp/rejlist

find . -path ./KernelSU-Next -prune -o -name '*.rej' -exec cp --parents {} "$OUT/rejects/" \; 2>/dev/null || true
NREJ=$(find . -path ./KernelSU-Next -prune -o -name '*.rej' -print | wc -l)
audit "rejets restants : $NREJ"

if [ ! -f fs/susfs.c ]; then
  audit "❌ fs/susfs.c absent après patch : arrêt"; tail -30 /tmp/susfs.log; exit 1
fi
if [ "$NREJ" -gt 0 ]; then
  audit "❌ $NREJ hunk(s) non appliqués → SuSFS incomplet, symboles manquants garantis."
  audit "   Rapports : output/susfs-dryrun-F0.txt, susfs-gitapply.txt, susfs-apply.log, rejects/"
  exit 1
fi
if [ "$(cat /tmp/susfs_fuzz 2>/dev/null || echo 0)" = "1" ]; then
  audit "###################################################################"
  audit "# ⚠️  DES HUNKS ONT ÉTÉ APPLIQUÉS AVEC FUZZ / FORT OFFSET."
  audit "# Le code SuSFS peut être inséré au mauvais endroit → risque de"
  audit "# panic au boot. Voir output/susfs-apply.log avant de flasher."
  audit "###################################################################"
  [ "$SUSFS_STRICT_FUZZ" = "1" ] && { audit "❌ SUSFS_STRICT_FUZZ=1 : arrêt"; exit 1; }
fi

find . -path ./KernelSU-Next -prune -o \( -name '*.rej' -o -name '*.orig' \) -delete 2>/dev/null || true
grep -qE '^obj-\$\(CONFIG_KSU_SUSFS\)\s*\+=\s*susfs\.o' fs/Makefile \
  || echo 'obj-$(CONFIG_KSU_SUSFS) += susfs.o' >> fs/Makefile

# --- Audit lecture seule : équilibre des directives + version ---
{
  echo ""; echo "=== A2 : fs/susfs.c après patch ==="
  wc -l fs/susfs.c; sha256sum fs/susfs.c | cut -c1-16
  grep -m1 '^#define SUSFS_VERSION' include/linux/susfs.h 2>/dev/null || echo "  SUSFS_VERSION introuvable"
  python3 - <<'PY'
import re
lines = open('fs/susfs.c', errors='replace').read().split('\n')
stack, extra = [], 0
for i, l in enumerate(lines, 1):
    m = re.match(r'\s*#\s*(ifdef|ifndef|if|endif)\b', l)
    if not m: continue
    if m.group(1) == 'endif':
        if stack: stack.pop()
        else: extra += 1
    else: stack.append(i)
print(f"  directives : {len(stack)} non fermée(s) {stack[:10]}, {extra} #endif en trop")
print("  ✅ équilibré" if not stack and not extra else "  🚨 DÉSÉQUILIBRE — patch incohérent, ne pas flasher")
PY
  grep -c 'PRIORITY_UID_FILTER' fs/susfs.c 2>/dev/null || true
  grep -n 'susfs' fs/Makefile || true
  true
} 2>&1 | tee -a "$AUDIT"

# ==================== 4. HOOKS MANUELS (API legacy) ====================
echo ""; echo "=== Hooks manuels KernelSU-Next ==="
python3 << 'PYEOF'
import re, sys
ok = True

def apply(path, guard, fn, label):
    global ok
    c = open(path).read()
    if guard in c:
        print(f"↻ {path} : déjà patché"); return
    n = fn(c)
    if n == c or guard not in n:
        print(f"❌ {path} : {label} — motif introuvable, hook NON inséré"); ok = False; return
    open(path, 'w').write(n); print(f"✅ {path} : {label}")

def exec_c(c):
    e = "#ifdef CONFIG_KSU\n__attribute__((hot))\nextern int ksu_handle_execveat(int *fd, struct filename **filename_ptr, void *argv, void *envp, int *flags);\n#endif\n\n"
    c = re.sub(r'(int\s+do_execve\s*\()', e + r'\1', c, count=1)
    call = "#ifdef CONFIG_KSU\n\tksu_handle_execveat((int *)AT_FDCWD, &filename, &argv, &envp, 0);\n#endif\n\t"
    return re.sub(r'(\treturn\s+do_execveat_common\(AT_FDCWD,\s*filename,\s*argv,\s*envp,\s*0\);)', call + r'\1', c, count=1)

def open_c(c):
    e = "#ifdef CONFIG_KSU\n__attribute__((hot))\nextern int ksu_handle_faccessat(int *dfd, const char __user **filename_user, int *mode, int *flags);\n#endif\n\n"
    c = re.sub(r'(long\s+do_faccessat\s*\()', e + r'\1', c, count=1)
    call = "#ifdef CONFIG_KSU\n\tksu_handle_faccessat(&dfd, &filename, &mode, NULL);\n#endif\n\n\t"
    return re.sub(r'(\tif\s*\(mode\s*&\s*~S_IRWXO\))', call + r'\1', c, count=1)

def rw_c(c):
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
    e = "#ifdef CONFIG_KSU\n__attribute__((hot))\nextern int ksu_handle_stat(int *dfd, const char __user **filename_user, int *flags);\n#endif\n\n"
    c = re.sub(r'(SYSCALL_DEFINE4\s*\(\s*newfstatat)', e + r'\1', c, count=1)
    call = "#ifdef CONFIG_KSU\n\tksu_handle_stat(&dfd, &filename, &flag);\n#endif\n\t"
    return re.sub(r'(\terror\s*=\s*vfs_fstatat\(dfd,\s*filename,\s*&stat,\s*flag\);)', call + r'\1', c, count=1)

def reboot_c(c):
    e = "#ifdef CONFIG_KSU\nextern int ksu_handle_sys_reboot(int magic1, int magic2, unsigned int cmd, void __user **arg);\n#endif\n\n"
    c = re.sub(r'(SYSCALL_DEFINE4\s*\(\s*reboot)', e + r'\1', c, count=1)
    call = "#ifdef CONFIG_KSU\n\tksu_handle_sys_reboot(magic1, magic2, cmd, &arg);\n#endif\n\t"
    return re.sub(r'(/\*\s*We only trust the superuser with rebooting the system\.\s*\*/)', call + r'\1', c, count=1)

apply('fs/exec.c',       'ksu_handle_execveat',   exec_c,   'execveat')
apply('fs/open.c',       'ksu_handle_faccessat',  open_c,   'faccessat')
apply('fs/read_write.c', 'ksu_handle_sys_read',   rw_c,     'sys_read')
apply('fs/stat.c',       'ksu_handle_stat',       stat_c,   'newfstatat')
apply('kernel/reboot.c', 'ksu_handle_sys_reboot', reboot_c, 'sys_reboot')
# NB : path_umount / can_umount sont injectés par le Kbuild du driver — ne pas doubler.
sys.exit(0 if ok else 1)
PYEOF
[ $? -eq 0 ] || { audit "❌ un hook manuel n'a pas pu être inséré : arrêt"; exit 1; }

# ==================== 5. EXPORTS SELINUX (compat, inoffensif) ====================
{
  echo ""; echo "=== A3 : de-static SELinux (compat driver) ==="
  if [ -f security/selinux/ss/services.c ]; then
    sed -i 's/^static DEFINE_RWLOCK(policy_rwlock);/DEFINE_RWLOCK(policy_rwlock);/' security/selinux/ss/services.c
    grep -n '^DEFINE_RWLOCK(policy_rwlock);' security/selinux/ss/services.c || echo "  policy_rwlock : motif absent"
  fi
  if [ -f security/selinux/selinuxfs.c ]; then
    sed -i 's/^static ssize_t (\*write_op\[\])/ssize_t (*write_op[])/' security/selinux/selinuxfs.c
    sed -i 's/^static DEFINE_MUTEX(sel_mutex)/DEFINE_MUTEX(sel_mutex)/' security/selinux/selinuxfs.c
  fi
  true
} 2>&1 | tee -a "$AUDIT"

# ==================== 6. PATCHS MOTOROLA ====================
echo "=== Patchs Motorola (signatures + tactile) ==="
sed -i 's/if (!check_version(/if (0 \&\& !check_version(/g' kernel/module.c
printf "\n/* --- Début Patch Tactile --- */\n#include <linux/notifier.h>\n#include <linux/module.h>\nstatic BLOCKING_NOTIFIER_HEAD(motorola_panel_notifier_list);\nint panel_register_notifier(struct notifier_block *nb) {\n    return blocking_notifier_chain_register(&motorola_panel_notifier_list, nb);\n}\nEXPORT_SYMBOL(panel_register_notifier);\nint panel_unregister_notifier(struct notifier_block *nb) {\n    return blocking_notifier_chain_unregister(&motorola_panel_notifier_list, nb);\n}\nEXPORT_SYMBOL(panel_unregister_notifier);\nvoid touch_set_state(int state) { return; }\nEXPORT_SYMBOL(touch_set_state);\n/* --- Fin Patch Tactile --- */\n" >> techpack/display/msm/msm_drv.c
echo "✅ Patchs Motorola appliqués"

# ==================== 7. CONFIGURATION ====================
echo ""; echo "=== Configuration ==="
export ARCH=arm64 SUBARCH=arm64
export CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi-

CLANG_MAJOR=$(clang --version | sed -n 's/.*clang version \([0-9]*\).*/\1/p' | head -1)
{ echo "clang : $(command -v clang) -> $(readlink -f "$(command -v clang)")"; clang --version | head -2; echo "majeure : ${CLANG_MAJOR:-?}"; } 2>&1 | tee -a "$AUDIT"
CC_ARGS=""
if [ "$FORCE_CLANG_WRAP" = "1" ] || [ "${CLANG_MAJOR:-99}" -lt 16 ]; then
  cat > "$GITHUB_WORKSPACE/clang-wrap" <<'WRAPEOF'
#!/bin/bash
args=()
for a in "$@"; do
  case "$a" in
    -Wno-cast-function-type-strict|-Wcast-function-type-strict) ;;
    *) args+=("$a") ;;
  esac
done
exec clang -Wno-unknown-warning-option "${args[@]}"
WRAPEOF
  chmod +x "$GITHUB_WORKSPACE/clang-wrap"
  CC_ARGS="CC=$GITHUB_WORKSPACE/clang-wrap"
  audit "⚠️ wrapper clang actif"
fi

mkdir -p out
make O=out LLVM=1 $CC_ARGS CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 "$DEFCONFIG"

{
  echo "CONFIG_KSU=y"
  echo "CONFIG_KSU_MANUAL_HOOK=y"
  echo "CONFIG_THREAD_INFO_IN_TASK=y"
  echo "CONFIG_KSU_SUSFS=y"
  echo "CONFIG_KSU_SUSFS_SUS_PATH=y"
  echo "CONFIG_KSU_SUSFS_SUS_KSTAT=y"
  echo "CONFIG_KSU_SUSFS_SUS_MAP=y"
  echo "CONFIG_KSU_SUSFS_SPOOF_UNAME=y"
  echo "CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG=y"
  echo "CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y"
  echo "CONFIG_KSU_SUSFS_ENABLE_LOG=y"
  [ "$SUSFS_SUS_MOUNT" = "1" ]    && echo "CONFIG_KSU_SUSFS_SUS_MOUNT=y"    || echo "# CONFIG_KSU_SUSFS_SUS_MOUNT is not set"
  [ "$SUSFS_OPEN_REDIRECT" = "1" ] && echo "CONFIG_KSU_SUSFS_OPEN_REDIRECT=y" || echo "# CONFIG_KSU_SUSFS_OPEN_REDIRECT is not set"
  [ "$SUSFS_TRY_UMOUNT" = "1" ]   && echo "CONFIG_KSU_SUSFS_TRY_UMOUNT=y"   || echo "# CONFIG_KSU_SUSFS_TRY_UMOUNT is not set"
  [ "$SUSFS_SUS_MEMFD" = "1" ]    && echo "CONFIG_KSU_SUSFS_SUS_MEMFD=y"    || echo "# CONFIG_KSU_SUSFS_SUS_MEMFD is not set"
  echo "CONFIG_KPROBES=y"
  echo "CONFIG_HAVE_KPROBES=y"
  echo "CONFIG_KRETPROBES=y"
  echo "CONFIG_KALLSYMS=y"
  echo "CONFIG_KALLSYMS_ALL=y"
  echo "CONFIG_SECCOMP=y"
  echo "CONFIG_SECCOMP_FILTER=y"
  echo "CONFIG_COMPAT=y"
} >> out/.config

make O=out LLVM=1 $CC_ARGS CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 olddefconfig 2>&1 | tail -5

{
  echo ""; echo "=== A3 : état final .config ==="
  grep -E "KSU|SECCOMP|KPROBES|THREAD_INFO_IN_TASK" out/.config | head -60 || true
  for o in KSU KSU_MANUAL_HOOK KSU_KPROBES_HOOK KSU_SYSCALL_TABLE_HOOK KSU_SUSFS \
           KSU_SUSFS_SUS_PATH KSU_SUSFS_SUS_MOUNT KSU_SUSFS_SUS_KSTAT KSU_SUSFS_TRY_UMOUNT \
           KSU_SUSFS_SUS_MAP KSU_SUSFS_OPEN_REDIRECT KSU_SUSFS_SUS_MEMFD; do
    grep -q "^CONFIG_${o}=y" out/.config && echo "  ✅ $o" || echo "  ℹ️  $o inactif/inexistant"
  done
  true
} 2>&1 | tee -a "$AUDIT"

for o in KSU KSU_MANUAL_HOOK KSU_SUSFS; do
  grep -q "^CONFIG_${o}=y" out/.config || { audit "❌ CONFIG_$o perdu par olddefconfig : arrêt"; exit 1; }
done

# ==================== 8. COMPILATION ====================
echo "=== Compilation du kernel ==="
set +eo pipefail
make O=out LLVM=1 $CC_ARGS CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 \
  KCFLAGS="-Wno-unused-variable -Wno-declaration-after-statement" \
  -k -j"$(nproc)" Image 2>&1 | tee build.log
MAKE_RC=${PIPESTATUS[0]}
set -eo pipefail

{
  echo ""; echo "=== A4 : messages \$(info) du Kbuild ==="
  grep -E "^-- (KernelSU-Next|KSU_NEXT|SUSFS_VERSION|You have not)" build.log | head -40 || true
  echo ""; echo "=== A4 : backports appliqués par le Kbuild ==="
  grep -E "^-- KSU_NEXT: (adding|patching)" build.log | head -30 || true
  true
} 2>&1 | tee -a "$AUDIT"

if [ "$MAKE_RC" -ne 0 ] || [ ! -f out/arch/arm64/boot/Image ]; then
  echo "❌ BUILD FAILED (rc=$MAKE_RC)"
  {
    echo "=== ERREURS (rc=$MAKE_RC) ==="
    grep -nE "error:|undefined symbol|undefined reference|fatal error:|\*\*\*" build.log | head -150 || true
    echo ""; echo "=== SYMBOLES NON DÉFINIS ==="
    grep -oE "undefined (reference to|symbol:?) \`?[^' ]+" build.log | sort | uniq -c | sort -rn | head -60 || true
    echo ""; echo "=== 200 DERNIÈRES LIGNES ==="
    tail -n 200 build.log
  } > "$OUT/build-errors.txt" 2>&1 || true
  grep -iE "error:|fatal error:" build.log | head -25 || true
  exit 1
fi
echo "✅ Compilation réussie"
ls -lh out/arch/arm64/boot/
sha256sum out/arch/arm64/boot/Image | cut -d' ' -f1 > /tmp/kernel_compiled_hash.txt
cp out/arch/arm64/boot/Image "$OUT/Image-${VER}"
cp out/System.map "$OUT/System.map-${VER}"

{
  echo ""; echo "=== A4 : symboles dans System.map ==="
  echo "  susfs_ : $(grep -c ' susfs_' out/System.map || true)   ksu_ : $(grep -c ' ksu_' out/System.map || true)"
  grep -E " (susfs_init|susfs_add_sus_path|susfs_set_uname|ksu_handle_sys_reboot|ksu_handle_execveat|ksu_selinux_hide_init|path_umount)$" out/System.map || echo "  ⚠️ symboles clés absents"
  if grep -q ' ksu_selinux_hide_init$' out/System.map; then
    echo "  ✅ selinux_hide EST dans le noyau"
  else
    echo "  🚨 selinux_hide ABSENT du noyau → l'anomalie Duck Detector ne sera pas corrigée."
    echo "     Relance avec ADD_SELINUX_HIDE_OBJ=1 après lecture de la section A1."
  fi
  true
} 2>&1 | tee -a "$AUDIT"

# ==================== 9. KSUD ====================
echo ""; echo "=== Compilation ksud ==="
cd "$GITHUB_WORKSPACE"
KSUD_DIR=""; KSUD_ROOT=""
if [ -f "$KSU_REPO_ROOT/userspace/ksud/Cargo.toml" ]; then
  KSUD_DIR="$KSU_REPO_ROOT/userspace/ksud"; KSUD_ROOT="$KSU_REPO_ROOT"
  audit "✅ ksud du MÊME checkout que le driver : $KSUD_DIR"
else
  audit "⚠️ userspace/ksud absent du checkout — repli sur le MÊME fork/branche"
  rm -rf "$GITHUB_WORKSPACE/ksud-src" 2>/dev/null || true
  git clone --depth=1 --branch "$KSU_REF" "$KSU_REPO_URL" "$GITHUB_WORKSPACE/ksud-src"
  KSUD_DIR="$GITHUB_WORKSPACE/ksud-src/userspace/ksud"; KSUD_ROOT="$GITHUB_WORKSPACE/ksud-src"
  git -C "$KSUD_ROOT" rev-parse HEAD | tee -a "$AUDIT"
fi
[ -f "$KSUD_DIR/Cargo.toml" ] || { audit "❌ Cargo.toml ksud introuvable dans $KSUD_DIR"; exit 1; }

curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
source "$HOME/.cargo/env"
rustup toolchain install nightly; rustup default nightly; rustup target add aarch64-linux-android
wget -q https://dl.google.com/android/repository/android-ndk-r26d-linux.zip
unzip -q android-ndk-r26d-linux.zip
export ANDROID_NDK_ROOT="$GITHUB_WORKSPACE/android-ndk-r26d"
export ANDROID_NDK_HOME="$ANDROID_NDK_ROOT"
NDKBIN="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin"
export AARCH64_CLANG_PATH="$NDKBIN/aarch64-linux-android26-clang"
export AARCH64_CLANGXX_PATH="$NDKBIN/aarch64-linux-android26-clang++"
export AR_PATH="$NDKBIN/llvm-ar"
export BINDGEN_EXTRA_CLANG_ARGS_aarch64_linux_android="--sysroot=$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/sysroot -I$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/aarch64-linux-android"

cd "$KSUD_DIR"; mkdir -p .cargo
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
[ -n "$KSUD_BINARY" ] || { audit "❌ ksud introuvable"; exit 1; }
cp "$KSUD_BINARY" "$GITHUB_WORKSPACE/ksud"; chmod 755 "$GITHUB_WORKSPACE/ksud"
audit "✅ ksud compilé : $KSUD_BINARY"
cd "$GITHUB_WORKSPACE"

# ==================== 10. REPACK ====================
echo ""; echo "=== Repack (magiskboot cpio add) ==="
rm -f ./boot-stock.img ./dtbo-stock.img 2>/dev/null || true
gdown "https://drive.google.com/uc?id=${BOOT_GDRIVE_ID}" -O boot-stock.img 2>&1 || true
if [ ! -f boot-stock.img ] || [ "$(stat -c%s boot-stock.img 2>/dev/null || echo 0)" -lt 50000000 ]; then
  audit "❌ boot-stock.img invalide"; exit 1
fi
audit "boot.img : $(du -h boot-stock.img | cut -f1)"
gdown "https://drive.google.com/uc?id=${DTBO_GDRIVE_ID}" -O dtbo-stock.img 2>&1 || true

mkdir -p repack; cp boot-stock.img repack/boot.img
wget -q https://github.com/topjohnwu/Magisk/releases/download/v27.0/Magisk-v27.0.apk -O Magisk-v27.0.apk
unzip -q Magisk-v27.0.apk lib/x86_64/libmagiskboot.so
mv lib/x86_64/libmagiskboot.so repack/magiskboot; chmod +x repack/magiskboot
rm -rf ./Magisk-v27.0.apk ./lib 2>/dev/null || true

cd repack
set +e; ./magiskboot unpack boot.img; set -e
cp "$GITHUB_WORKSPACE/kernel_sources/out/arch/arm64/boot/Image" kernel
./magiskboot cpio ramdisk.cpio \
  "mkdir 0755 data" "mkdir 0755 data/adb" "mkdir 0755 data/adb/ksud" \
  "add 0755 data/adb/ksud/ksud $GITHUB_WORKSPACE/ksud"
cp "$GITHUB_WORKSPACE/ksud" ./local_su_binary; chmod 755 ./local_su_binary
./magiskboot cpio ramdisk.cpio \
  "mkdir 0755 system" "mkdir 0755 system/bin" \
  "add 06755 system/bin/su ./local_su_binary"
rm -f ./local_su_binary
./magiskboot repack boot.img new-boot.img
mv new-boot.img ../final_boot.img
cd ..

# ==================== 11. DIAGNOSTIC ====================
echo ""; echo "=== Diagnostic boot.img ==="
mkdir -p verify; cd verify
cp ../final_boot.img verify_boot.img
../repack/magiskboot unpack verify_boot.img 2>/dev/null || true
if [ -f kernel ]; then
  H1=$(sha256sum kernel | cut -d' ' -f1); H2=$(cat /tmp/kernel_compiled_hash.txt)
  [ "$H1" = "$H2" ] && echo "✅ Noyau IDENTIQUE" || echo "🚨 Noyau DIFFÉRENT du compilé"
fi
if [ -f ramdisk.cpio ]; then
  ../repack/magiskboot cpio ramdisk.cpio "exists data/adb/ksud/ksud" 2>/dev/null \
    && echo "  ✅ ksud dans /data/adb/ksud/" || echo "  ❌ ksud absent"
fi
cd ..

# ==================== 12. SORTIE ====================
cp final_boot.img "$OUT/KernelSU-Next-SUSFS-${VER}-boot.img"
cp dtbo-stock.img "$OUT/dtbo.img" 2>/dev/null || true
cp kernel_sources/build.log "$OUT/"
cp "$GITHUB_WORKSPACE/ksud" "$OUT/ksud" 2>/dev/null || true

echo ""
echo "=== BUILD TERMINÉ : $VER ==="
echo "⚠️  AVANT DE FLASHER :"
echo "    1. output/susfs-apply.log  → aucun hunk appliqué avec fuzz sur un fichier critique ?"
echo "    2. audit A4                → ksu_selinux_hide_init présent dans System.map ?"
echo "    3. Manager                 → utiliser celui du fork legacy-susfs-v2, PAS la v3.4.2."
echo "       UAPI driver relevée : ${UAPI_FOUND:-?}"
echo "⚠️  APRÈS BOOT : su -c \"dmesg | grep -i selinux_hide\""
echo "    attendu : 'fake status ready seq=0' + 'track type: :ksu:'"
ls -lh "$OUT/"
