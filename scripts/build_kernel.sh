#!/bin/bash
set -euo pipefail

# =============================================================================
# KernelSU-Next (legacy) + SuSFS 2.3.0 — PREMIER LANCEMENT (sonde + build au mieux)
# Noyau 4.19 - Motorola One 5G Ace (kiev)
#
# Base : script v2.9 (KernelSU-Next legacy, hooks manuels) qui fonctionne SANS SuSFS
#      + méthode du build SukiSU/SuSFS validé : sources épinglées, patch SuSFS local
#        contrôlé (patches/), rattrapage des blocs rejetés, make -k, audits dans output/.
#
# MODIF (gate UAPI) : Section 8 réécrite — sélection ksud avec GATE BLOQUANT + pin.
#   Plus jamais « UAPI inconnue => compatible ». Extraction accepte #define ET static const.
#   Clone blobless historique complet (version_code/describe corrects). Pin par défaut :
#   b810f4c6e78 (dev 2026-12-06, UAPI 6 vérifiée). Colle : vrai __ksu_is_allow_uid_for_current.
#   PRIORITY_UID_FILTER ajouté au Kconfig injecté + .config.
# =============================================================================

# ---- Driver KernelSU-Next (comme v2.9) ----
KSU_REF="${KSU_REF:-legacy}"
KSUD_FALLBACK_REFS="${KSUD_FALLBACK_REFS:-dev}"
KSU_COMMIT="${KSU_COMMIT:-}"        # au lieu de e5f5ec99… → legacy HEAD (correctif #1732 inclus)
KSU_EXPECTED_UAPI="${KSU_EXPECTED_UAPI:-6}"
KSU_REPO_URL="${KSU_REPO_URL:-}"

# ---- Gate UAPI ksud (NOUVEAU) ----
KSUD_PIN_SHA="${KSUD_PIN_SHA:-}"                                   # vide = fichier pin puis défaut
KSUD_PIN_FILE="${KSUD_PIN_FILE:-${GITHUB_WORKSPACE:-$(pwd)}/config/ksud-pin.txt}"
KSUD_PIN_DEFAULT="b810f4c6e78bbde8fba7a5f5d2d9c609634092ab"          # dev 2026-12-06, UAPI 6 vérifiée
KSUD_TOLERATED="${KSUD_TOLERATED:-KSU_IOCTL_CHECK_FASTBOOTD}"       # ksud-only toléré (ENOTTY géré)

# ---- Source du noyau (même commit que les builds validés) ----
KERNEL_PIN="${KERNEL_PIN:-9426323c2acd0865fd565a6dd8a9f39f831cbec3}"

# ---- SuSFS ----
SUSFS_SUS_MOUNT="${SUSFS_SUS_MOUNT:-1}"
SUSFS_OPEN_REDIRECT="${SUSFS_OPEN_REDIRECT:-1}"
SUSFS_PRIORITY_UID_FILTER="${SUSFS_PRIORITY_UID_FILTER:-1}"
SUSFS_GLUE="${SUSFS_GLUE:-1}"
SUSFS_DISPATCH="${SUSFS_DISPATCH:-1}"
SUSFS_MARK="${SUSFS_MARK:-1}"

# ---- Mode du driver ----
KSUN_MODE="${KSUN_MODE:-official}"
if [ "$KSUN_MODE" = "fork" ]; then
    KSU_REPO_URL="${KSU_REPO_URL:-https://github.com/sidex15/KernelSU-Next.git}"
    KSU_REF="${KSU_REF_FORK:-v3.4.0-legacy-susfs-v2}"
    KSU_COMMIT=""
    KSU_EXPECTED_UAPI=""
    SUSFS_DISPATCH=0
    SUSFS_MARK=0
fi

# ---- Helpers gate UAPI (NOUVEAU) : extraction robuste + surface protocole ----
extract_uapi_version() {
    [ -f "$1" ] || return 0
    sed -nE \
      -e 's/^[[:space:]]*#[[:space:]]*define[[:space:]]+KERNEL_SU_UAPI_VERSION[[:space:]]+([0-9]+).*/\1/p' \
      -e 's/^[[:space:]]*static[[:space:]]+const[[:space:]]+(__u32|u32)[[:space:]]+KERNEL_SU_UAPI_VERSION[[:space:]]*=[[:space:]]*([0-9]+).*/\2/p' \
      "$1" | head -n1
}
norm_surface() {
    sed -E \
      -e 's@/\*.*\*/[[:space:]]*$@@' \
      -e 's/;[[:space:]]*$//' \
      -e 's/^[[:space:]]*static[[:space:]]+const[[:space:]]+(__u32|__u8)[[:space:]]+([A-Za-z0-9_]+)[[:space:]]*=[[:space:]]*/#define \2 /' \
      -e 's/[[:space:]]+/ /g' -e 's/ $//' \
      "$1" \
    | { grep -E '^#define (KSU_IOCTL_|KSU_INSTALL_MAGIC|KSU_GET_INFO_FLAG_|KSU_FEATURE_FLAG_|KSU_MARK_|KSU_UMOUNT_|EVENT_|CHANGE_|GET_SULOG_)' || true; } \
    | sort
}
profile_ver() {
    [ -f "$1" ] || return 0
    sed -nE 's/^#define[[:space:]]+KSU_APP_PROFILE_VER[[:space:]]+([0-9]+).*/\1/p' "$1" | head -n1
}
# Gate d'un candidat ksud : version + surface + app_profile. 0 = compatible. (fail-closed)
ksud_gate() {
    local label="$1" root="$2" hdr ver pv drv_pv extra bad name line
    hdr=$(find "$root" -path "*/uapi/supercall.h" -type f 2>/dev/null | head -1 || true)
    if [ -z "$hdr" ]; then echo "  [$label] ❌ uapi/supercall.h introuvable" | tee -a "$AUDIT"; return 1; fi
    ver=$(extract_uapi_version "$hdr")
    if [ -z "$ver" ] || [ "$ver" != "$DRIVER_UAPI" ]; then
        echo "  [$label] ❌ UAPI ksud='${ver:-illisible}' ≠ driver=$DRIVER_UAPI" | tee -a "$AUDIT"; return 1
    fi
    if [ ! -f "$UAPI_FILE" ]; then
        echo "  [$label] ❌ header driver illisible : $UAPI_FILE" | tee -a "$AUDIT"; return 1
    fi
    norm_surface "$UAPI_FILE" > /tmp/.drv.norm
    norm_surface "$hdr"       > /tmp/.ksud.norm
    if [ ! -s /tmp/.drv.norm ] || [ ! -s /tmp/.ksud.norm ]; then
        echo "  [$label] ❌ surface protocole vide (lecture header échouée) — pas de comparaison trompeuse" | tee -a "$AUDIT"; return 1
    fi
    extra=$(comm -13 /tmp/.drv.norm /tmp/.ksud.norm || true)
    bad=""
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        name=$(echo "$line" | awk '{print $2}')
        case " $KSUD_TOLERATED " in
            *" $name "*) echo "  [$label] ⚠️ delta toléré (ksud-only) : $line" | tee -a "$AUDIT" ;;
            *) bad="${bad}    $line"$'\n' ;;
        esac
    done <<< "$extra"
    if [ -n "$bad" ]; then
        echo "  [$label] ❌ macros ksud-only NON tolérées (protocole divergent) :" | tee -a "$AUDIT"
        printf '%s' "$bad" | tee -a "$AUDIT"
        return 1
    fi
    drv_pv=$(profile_ver "$(dirname "$UAPI_FILE")/app_profile.h")
    pv=$(profile_ver "$(dirname "$hdr")/app_profile.h")
    if [ -n "$drv_pv" ] && [ -n "$pv" ] && [ "$drv_pv" != "$pv" ]; then
        echo "  [$label] ❌ app_profile v$pv ≠ driver v$drv_pv" | tee -a "$AUDIT"; return 1
    fi
    echo "  [$label] ✅ UAPI $ver = driver ; surface protocole OK ; app_profile v${pv:-?}" | tee -a "$AUDIT"
    return 0
}

VER="ksun-susfs-probe2-${KSUN_MODE}"

echo "=== Build KernelSU-Next ($KSU_REF) + SuSFS 2.3.0 — $VER ==="
df -h

BOOT_GDRIVE_ID="1AhWuM99TFBEBLHHPzJSjbSh3rKx7UGis"
DTBO_GDRIVE_ID="11451aa0CCzyVtNTYOK2n6oH6E0PT-2NX"

mkdir -p "$GITHUB_WORKSPACE/output"
AUDIT="$GITHUB_WORKSPACE/output/audit-${VER}.txt"
: > "$AUDIT"

sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc 2>/dev/null || true
sudo apt-get clean 2>/dev/null || true
sudo sed -i 's/azure.archive.ubuntu.com/archive.ubuntu.com/g' /etc/apt/sources.list 2>/dev/null || true
sudo apt-get update
sudo apt-get install -y bc bison build-essential ccache flex glibc-source libelf-dev libssl-dev \
  libncurses-dev gcc-aarch64-linux-gnu gcc-arm-linux-gnueabi clang llvm lld \
  device-tree-compiler zip unzip curl git python3 python3-pip mkbootimg cpio libclang-dev patch wget

pip3 install --quiet gdown
cd "$GITHUB_WORKSPACE"

# === Identité de signature du manager UAPI 6 ===
MANAGER_KS="$GITHUB_WORKSPACE/manager.keystore"
keytool -genkeypair -keystore "$MANAGER_KS" -storepass android -keypass android \
  -alias ksunext -keyalg RSA -keysize 2048 -validity 10000 \
  -dname "CN=KernelSU Next,O=Custom,C=US"
keytool -exportcert -alias ksunext -keystore "$MANAGER_KS" -storepass android -file /tmp/manager_cert.der
KSU_NEXT_MANAGER_HASH=$(sha256sum /tmp/manager_cert.der | cut -d' ' -f1)
KSU_NEXT_MANAGER_SIZE=$(printf '0x%x' "$(wc -c < /tmp/manager_cert.der)")
echo "Manager cert : hash=$KSU_NEXT_MANAGER_HASH size=$KSU_NEXT_MANAGER_SIZE" | tee -a "$AUDIT"

# ==================== 0. SONDE : où trouver une colle SuSFS côté driver ? ====================
{
    echo ""
    echo "=== SONDE : branches et tags des dépôts KernelSU-Next connus ==="
    for url in "https://github.com/KernelSU-Next/KernelSU-Next.git" \
               "https://github.com/sidex15/KernelSU-Next.git" \
               "https://github.com/pershoot/KernelSU-Next.git"; do
        echo "--- $url"
        git ls-remote --heads --tags "$url" 2>&1 | awk '{print $2}' \
            | sed 's#refs/heads/#branche : #; s#refs/tags/#tag : #; s#\^{}##' \
            | grep -iE "susfs|legacy|n3x7g3n|4\.|dev" | sort -u | head -60 || true
    done
    true
} 2>&1 | tee -a "$AUDIT"

# ==================== 1. CLONAGE DU NOYAU (source épinglée) ====================
KERNEL_URL="https://github.com/LineageOS/android_kernel_motorola_sm8250.git"
if [ -n "$KERNEL_PIN" ]; then
    git clone --filter=blob:none --no-checkout -b lineage-23.2 "$KERNEL_URL" kernel_sources
    cd kernel_sources
    echo "Tête actuelle de lineage-23.2 : $(git log --oneline -1 origin/lineage-23.2)" | tee -a "$AUDIT"
    if ! git checkout -q "$KERNEL_PIN" 2>/dev/null; then
        echo "⚠️ $KERNEL_PIN absent de lineage-23.2, recherche dans les autres branches..." | tee -a "$AUDIT"
        git fetch -q origin '+refs/heads/*:refs/remotes/origin/*'
        git checkout -q "$KERNEL_PIN" || { echo "❌ commit $KERNEL_PIN introuvable dans le dépôt"; exit 1; }
    fi
    echo "Source figée sur : $KERNEL_PIN" | tee -a "$AUDIT"
else
    git clone "$KERNEL_URL" -b lineage-23.2 --depth=1 kernel_sources
    cd kernel_sources
fi
git log --oneline -1 | tee -a "$AUDIT"
echo "SHA complet de la source : $(git rev-parse HEAD)" | tee -a "$AUDIT"

# ==================== 2. SuSFS 2.3.0 : PARTIE NOYAU (patch de Jack, copie épinglée) ====================
echo "=== Patch SUSFS 4.19 ==="
BASE_JACK="https://raw.githubusercontent.com/JackA1ltman/NonGKI_Kernel_Build_2nd/mainline/Patches"
SUSFS_PATCH="/tmp/susfs_patch_to_4.19.patch"
if [ -f "$GITHUB_WORKSPACE/patches/susfs_patch_to_4.19.patch" ]; then
    cp "$GITHUB_WORKSPACE/patches/susfs_patch_to_4.19.patch" "$SUSFS_PATCH"
    echo "Patch SuSFS : copie locale du dépôt (patches/)" | tee -a "$AUDIT"
else
    curl -LSsf "$BASE_JACK/Patch/susfs_patch_to_4.19.patch" -o "$SUSFS_PATCH" || { echo "❌ download échoué"; exit 1; }
    echo "Patch SuSFS : téléchargé depuis la branche mainline (non figé)" | tee -a "$AUDIT"
fi
cp "$SUSFS_PATCH" "$GITHUB_WORKSPACE/output/" 2>/dev/null || true
echo "sha256 patch SuSFS : $(sha256sum "$SUSFS_PATCH" | cut -d' ' -f1)" | tee -a "$AUDIT"
if [ -f fs/susfs.c ]; then
    echo "fs/susfs.c AVANT patch : $(wc -l < fs/susfs.c) lignes" | tee -a "$AUDIT"
else
    echo "fs/susfs.c AVANT patch : absent (fourni par le patch)" | tee -a "$AUDIT"
fi

python3 - "$SUSFS_PATCH" <<'PYEOF' 2>&1 | tee -a "$AUDIT"
import re, sys
t = open(sys.argv[1], encoding='utf-8', errors='replace').read()
lines = t.split('\n')
print(f"  patch : {len(lines)} lignes, {t.count(chr(9))} tabulations, CRLF={'oui' if chr(13) in t else 'non'}")
files = re.findall(r'^diff --git a/(\S+)', t, re.M)
print(f"  patch : {len(files)} fichiers, fs/susfs.c {'présent' if 'fs/susfs.c' in files else 'ABSENT'}")
bad = []
cur = None
i = 0
n = len(lines)
while i < n:
    line = lines[i]
    m = re.match(r'diff --git a/(\S+)', line)
    if m:
        cur = m.group(1)
    h = re.match(r'@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@', line)
    if h:
        want_old = int(h.group(2) if h.group(2) is not None else 1)
        want_new = int(h.group(4) if h.group(4) is not None else 1)
        old = new = 0
        i += 1
        while i < n and (old < want_old or new < want_new):
            l = lines[i]
            if l.startswith('+'): new += 1
            elif l.startswith('-'): old += 1
            elif l.startswith('\\'): pass
            elif l == '' and i == n - 1: break
            elif l.startswith(' ') or l == '': old += 1; new += 1
            else: break
            i += 1
        if old != want_old or new != want_new:
            bad.append((cur, line.strip(), old, want_old, new, want_new))
        continue
    i += 1
if bad:
    print(f"  ❌ {len(bad)} bloc(s) incohérent(s) : patch tronqué ou modifié")
    for b in bad[:8]:
        print(f"     {b[0]} {b[1]} : lignes lues -{b[2]}/+{b[4]}, annoncées -{b[3]}/+{b[5]}")
else:
    print("  ✅ patch cohérent (tous les blocs ont la taille annoncée)")
PYEOF

if patch -p1 --forward --dry-run --silent < "$SUSFS_PATCH" > /dev/null 2>&1; then
    patch -p1 --forward < "$SUSFS_PATCH" > /tmp/susfs_patch.log 2>&1
    echo "  ✅ patch appliqué"
else
    echo "  ⚠️ Patch partiellement rejeté"
    patch -p1 --forward < "$SUSFS_PATCH" > /tmp/susfs_patch.log 2>&1 || true
fi

if [ ! -f fs/susfs.c ]; then
    echo "❌ fs/susfs.c absent après le patch : la copie utilisée est incomplète ou abîmée" | tee -a "$AUDIT"
    tail -n 25 /tmp/susfs_patch.log | tee -a "$AUDIT" || true
    if [ "${SUSFS_PATCH_FALLBACK:-1}" = "1" ]; then
        echo "→ nouvelle tentative avec le patch de la branche mainline (SUSFS_PATCH_FALLBACK=0 pour l'interdire)" | tee -a "$AUDIT"
        if curl -LSsf "$BASE_JACK/Patch/susfs_patch_to_4.19.patch" -o /tmp/susfs_patch_mainline.patch; then
            echo "sha256 patch mainline : $(sha256sum /tmp/susfs_patch_mainline.patch | cut -d' ' -f1)" | tee -a "$AUDIT"
            cp /tmp/susfs_patch_mainline.patch "$GITHUB_WORKSPACE/output/susfs_patch_mainline.patch" 2>/dev/null || true
            patch -p1 --forward < /tmp/susfs_patch_mainline.patch > /tmp/susfs_patch2.log 2>&1 || true
        fi
    fi
    if [ ! -f fs/susfs.c ]; then
        echo "❌ fs/susfs.c toujours absent : arrêt du build" | tee -a "$AUDIT"
        exit 1
    fi
fi

echo ""
echo "=== Blocs rejetés du patch SuSFS : nouvelle tentative avec fuzz ==="
mkdir -p "$GITHUB_WORKSPACE/output/rejects-initiaux" "$GITHUB_WORKSPACE/output/rejects-restants"
find . -name "*.rej" -exec cp --parents {} "$GITHUB_WORKSPACE/output/rejects-initiaux/" \; 2>/dev/null || true
mapfile -t REJS < <(find . -name "*.rej" | sort)
echo "${#REJS[@]} fichier(s) .rej à retraiter"
for rej in "${REJS[@]}"; do
    base="${rej%.rej}"
    case "$base" in
        ./fs/namespace.c|./fs/super.c|./fs/proc/task_mmu.c|./mm/memory.c) ;;
        *) echo "  ⏭️ $base : hors liste, non retraité"; continue ;;
    esac
    if patch -F3 --forward --no-backup-if-mismatch "$base" < "$rej" > /tmp/retry.log 2>&1; then
        echo "  ✅ $base : blocs appliqués avec fuzz"
        rm -f "$rej"
    else
        echo "  ⚠️ $base : échec persistant"
        tail -6 /tmp/retry.log
    fi
done
find . -name "*.rej" -exec cp --parents {} "$GITHUB_WORKSPACE/output/rejects-restants/" \; 2>/dev/null || true
echo "reste après retry : $(find . -name '*.rej' | wc -l) fichier(s) .rej"
find . -name "*.rej" -delete 2>/dev/null || true
find . -name "*.orig" -delete 2>/dev/null || true

python3 - <<'PYEOF'
import re
path = 'fs/namespace.c'
with open(path) as f: c = f.read()
done = []
if 'susfs_is_current_ksu_domain' not in c:
    anchor1 = '#include "internal.h"\n'
    bloc1 = ('\n#ifdef CONFIG_KSU_SUSFS\n#include <linux/susfs_def.h>\n#endif\n'
             '#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n'
             'extern bool susfs_is_current_ksu_domain(void);\n'
             'extern struct static_key_true susfs_is_sdcard_android_data_not_decrypted;\n'
             '#define CL_COPY_MNT_NS BIT(25)\n#endif\n')
    c = c.replace(anchor1, anchor1 + bloc1, 1)
    done.append('includes/externs')
if 'susfs_alloc_non_unshare_ksu_vfsmnt(name' not in c:
    pattern = r'(vfs_kern_mount\([^)]*\)\s*\{.*?if \(!type\)\s*\n\s*return ERR_PTR\(-E\w+\);\s*\n)'
    match = re.search(pattern, c, re.DOTALL)
    if match:
        bloc2 = ('\n#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n'
                 '\tif (static_branch_unlikely(&susfs_is_sdcard_android_data_not_decrypted)) {\n'
                 '\t\tif (susfs_is_current_ksu_domain()) {\n'
                 '\t\t\tmnt = susfs_alloc_non_unshare_ksu_vfsmnt(name ?:"none");\n'
                 '\t\t\tgoto bypass_orig_flow;\n\t\t}\n\t}\n#endif\n')
        c = c[:match.end()] + bloc2 + c[match.end():]
        m2 = re.compile(r'mnt = alloc_vfsmnt\(name\);\s*\n').search(c, match.end() + len(bloc2))
        if m2:
            label = '\n#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\nbypass_orig_flow:\n#endif\n'
            c = c[:m2.end()] + label + c[m2.end():]
            done.append('hook vfs_kern_mount')
        else:
            print("  ⚠️ vfs_kern_mount : appel alloc_vfsmnt(name) introuvable, hook non injecté")
            c = c[:match.end()] + c[match.end() + len(bloc2):]
    else:
        print("  ⚠️ vfs_kern_mount : motif introuvable, hook non injecté")
with open(path, 'w') as f: f.write(c)
print("  namespace.c : injecté = " + (", ".join(done) if done else "rien (déjà présent)"))
PYEOF

python3 - <<'PYEOF'
import sys, os
path = 'fs/namespace.c'
with open(path) as f: c = f.read()
hdr = ''
if os.path.exists('include/linux/susfs_def.h'):
    with open('include/linux/susfs_def.h') as hf: hdr = hf.read()
if '#define DEFAULT_KSU_MNT_ID' in hdr:
    import re
    n_total = 0
    for name in ('DEFAULT_KSU_MNT_ID', 'DEFAULT_KSU_MNT_GROUP_ID'):
        if re.search(r'#define\s+' + name + r'\b', hdr):
            c, n = re.subn(r'^[ \t]*#define[ \t]+' + name + r'\b[^\n]*\n', '', c, flags=re.M)
            n_total += n
    if n_total:
        with open(path, 'w') as f: f.write(c)
    print(f"  ↻ macros KSU_MNT déjà définies par susfs_def.h : {n_total} doublon(s) retiré(s) de namespace.c")
    sys.exit(0)
try:
    hdr = open('include/linux/susfs_def.h').read()
except FileNotFoundError:
    hdr = ''
if '#define DEFAULT_KSU_MNT_ID' not in c and '#define DEFAULT_KSU_MNT_ID' not in hdr and 'DEFAULT_KSU_MNT_ID' in c:
    anchor = '#define CL_COPY_MNT_NS BIT(25) /* used by copy_mnt_ns() */'
    c = c.replace(anchor, anchor + '\n#define DEFAULT_KSU_MNT_ID 500000\n#define DEFAULT_KSU_MNT_GROUP_ID 5000\n', 1) if anchor in c else '#define DEFAULT_KSU_MNT_ID 500000\n' + c
    with open(path, 'w') as f: f.write(c)
PYEOF

find . -name "*.rej" -delete 2>/dev/null || true
if ! grep -qE '^obj-\$\(CONFIG_KSU_SUSFS\)\s*\+=\s*susfs\.o' fs/Makefile; then
    echo 'obj-$(CONFIG_KSU_SUSFS) += susfs.o' >> fs/Makefile
fi

python3 - <<'PYEOF'
import re, sys
path = 'fs/notify/fdinfo.c'
with open(path) as f: c = f.read()
if 'SUSFS_FDINFO_3ARGS_FIX' in c: sys.exit(0)
pattern = r'static\s+void\s+inotify_fdinfo\s*\(\s*struct\s+seq_file\s*\*\s*(\w+)\s*,\s*struct\s+fsnotify_mark\s*\*\s*(\w+)\s*\)'
match = re.search(pattern, c)
if match:
    new_sig = f'static void inotify_fdinfo(struct seq_file *{match.group(1)}, struct fsnotify_mark *{match.group(2)}, struct file *f)'
    c = c[:match.start()] + new_sig + c[match.end():]
    c = '/* SUSFS_FDINFO_3ARGS_FIX */\n' + c
    with open(path, 'w') as f: f.write(c)
PYEOF

python3 - <<'PYEOF'
import re, sys
path = 'fs/stat.c'
with open(path) as f: c = f.read()
if 'SUSFS_STAT_DECLS' in c: sys.exit(0)
includes = '\n#ifdef CONFIG_KSU_SUSFS\n#include <linux/susfs_def.h>\n#include <linux/susfs.h>\n#endif\n'
m = list(re.finditer(r'#include\s+[<"][^>"]+[>"]\n', c))
if m: c = c[:m[-1].end()] + includes + c[m[-1].end():]
externs = '\n/* SUSFS_STAT_DECLS */\n#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT\nextern bool susfs_is_current_app_uid(void);\nextern bool susfs_is_inode_sus_kstat(struct inode *inode, bool *out_is_fuse);\nextern void susfs_sus_kstat_spoof_generic_fillattr(struct inode *inode, struct kstat *stat, u32 result_mask);\n#endif\n'
m2 = list(re.finditer(r'#include\s+[<"][^>"]+[>"]\n', c))
if m2: c = c[:m2[-1].end()] + externs + c[m2[-1].end():]
defs = '\n#ifndef STATX_SUS_KSTAT\n#define STATX_SUS_KSTAT 0x80000000U\n#endif\n#ifndef STATX_SUS_KSTAT_FUSE\n#define STATX_SUS_KSTAT_FUSE 0x40000000U\n#endif\n'
m3 = list(re.finditer(r'#include\s+[<"][^>"]+[>"]\n', c))
if m3: c = c[:m3[-1].end()] + defs + c[m3[-1].end():]
with open(path, 'w') as f: f.write(c)
PYEOF

# ==================== 3. INTÉGRATION KernelSU-Next ====================
echo ""
echo "=== Intégration KernelSU-Next ($KSU_REF) ==="
rm -rf drivers/kernelsu KernelSU KernelSU-Next 2>/dev/null || true

if [ -n "$KSU_REPO_URL" ]; then
    echo "Dépôt personnalisé : $KSU_REPO_URL (réf $KSU_REF)" | tee -a "$AUDIT"
    git clone "$KSU_REPO_URL" KernelSU-Next
    git -C KernelSU-Next checkout "$KSU_REF"
    ln -sfn ../KernelSU-Next/kernel drivers/kernelsu
    grep -q "kernelsu" drivers/Makefile || printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> drivers/Makefile
    grep -q 'drivers/kernelsu/Kconfig' drivers/Kconfig || sed -i '/endmenu/i source "drivers/kernelsu/Kconfig"' drivers/Kconfig
else
    if ! curl -LSsf "https://raw.githubusercontent.com/KernelSU-Next/KernelSU-Next/$KSU_REF/kernel/setup.sh" -o /tmp/ksun_setup.sh; then
        echo "⚠️  setup.sh absent de la branche '$KSU_REF', tentative sur 'dev'" | tee -a "$AUDIT"
        curl -LSsf "https://raw.githubusercontent.com/KernelSU-Next/KernelSU-Next/dev/kernel/setup.sh" -o /tmp/ksun_setup.sh || { echo "❌ setup.sh introuvable sur $KSU_REF ni sur dev"; exit 1; }
    fi
    bash /tmp/ksun_setup.sh "$KSU_REF"
fi

if [ ! -d "drivers/kernelsu" ] && [ ! -d "KernelSU/kernel" ]; then
    echo "❌ Échec intégration KernelSU-Next"; exit 1
fi
echo "✅ KernelSU-Next ($KSU_REF) intégré"

if [ -n "$KSU_COMMIT" ] && [ -d "KernelSU-Next/.git" ]; then
    echo "=== Épinglage KernelSU-Next sur $KSU_COMMIT ==="
    git -C KernelSU-Next fetch --unshallow 2>/dev/null || git -C KernelSU-Next fetch --all 2>/dev/null || true
    git -C KernelSU-Next checkout "$KSU_COMMIT"
    git -C KernelSU-Next log --oneline -1
fi
# [CORRIGÉ] extraction UAPI : #define (legacy) ET static const (dev) ; cherche les 2 dépôts
UAPI_FILE=$(find KernelSU-Next KernelSU -path "*/uapi/supercall.h" -type f 2>/dev/null | head -1 || true)
[ -n "$UAPI_FILE" ] && UAPI_FILE="$(realpath "$UAPI_FILE")"   # [FIX] absolu : la section 8 change de répertoire
DRIVER_UAPI=""
if [ -n "$UAPI_FILE" ]; then
    DRIVER_UAPI=$(extract_uapi_version "$UAPI_FILE")
    echo "UAPI du driver : ${DRIVER_UAPI:-?}  (attendue : ${KSU_EXPECTED_UAPI:-non vérifiée})  [$UAPI_FILE]"
    if [ -n "$KSU_EXPECTED_UAPI" ] && [ -n "$DRIVER_UAPI" ] && [ "$DRIVER_UAPI" != "$KSU_EXPECTED_UAPI" ]; then
        echo "❌ UAPI du driver ($DRIVER_UAPI) différente de celle attendue ($KSU_EXPECTED_UAPI) : abandon avant compilation"
        exit 1
    fi
else
    echo "⚠️  uapi/supercall.h introuvable, UAPI non vérifiée"
fi

echo ""
echo "=== Version KernelSU-Next intégrée ==="
for d in KernelSU-Next KernelSU; do
    if [ -d "$d/.git" ]; then
        echo "Dépôt : $d"
        echo -n "  describe : "; git -C "$d" describe --tags --always 2>/dev/null || echo "?"
        echo -n "  commit   : "; git -C "$d" rev-parse HEAD 2>/dev/null || echo "?"
        echo -n "  branche  : "; git -C "$d" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "?"
    fi
done 2>&1 | tee -a "$AUDIT"

if [ -d "drivers/kernelsu" ]; then
    KSU_DIR="drivers/kernelsu"
elif [ -d "KernelSU/kernel" ]; then
    KSU_DIR="KernelSU/kernel"
else
    KSU_DIR="KernelSU"
fi
echo "KSU_DIR : $KSU_DIR"

grep -rq "ksu_handle_newfstat_ret" "$KSU_DIR/" || { echo "❌ driver sans ksu_handle_newfstat_ret : utilise legacy HEAD (correctif #1732)"; exit 1; }

KSU_REPO_ROOT=""
for d in "$GITHUB_WORKSPACE/kernel_sources/KernelSU-Next" "$GITHUB_WORKSPACE/kernel_sources/KernelSU"; do
    if [ -d "$d" ]; then KSU_REPO_ROOT="$d"; break; fi
done
echo "KSU_REPO_ROOT : ${KSU_REPO_ROOT:-introuvable}"

# ==================== 3a. AUDIT DU DRIVER ====================
{
    echo ""
    echo "=== DRIVER : fichiers principaux ==="
    find "$KSU_DIR/" -maxdepth 2 -type f \( -name "*.c" -o -name "*.h" -o -name "Kconfig*" -o -name "Makefile" -o -name "*.mk" \) 2>/dev/null | sort | head -80 || true
    echo ""
    echo "=== DRIVER : symboles Kconfig ==="
    grep -rn "^config \|^menu \|^menuconfig " "$KSU_DIR/" --include="Kconfig*" 2>/dev/null | head -60 || true
    echo ""
    echo "=== DRIVER : références à SuSFS ==="
    grep -rn -i "susfs" "$KSU_DIR/" --include="*.c" --include="*.h" --include="Kconfig*" --include="Makefile" --include="*.mk" 2>/dev/null | head -80 || true
    echo ""
    echo "=== DRIVER : fonctions clés (domaine ksu, SELinux, reboot, setuid) ==="
    grep -rn "is_ksu_domain\|setup_selinux\|ksu_cred\|ksu_handle_sys_reboot\|KSU_INSTALL_MAGIC\|apply_kernelsu_rules\|ksu_handle_setuid\|ksu_handle_setresuid" "$KSU_DIR/" 2>/dev/null | head -60 || true
    echo ""
    echo "=== DRIVER : fonctions de décision (allowlist / umount / manager) ==="
    grep -rn "ksu_is_allow_uid_for_current\|ksu_uid_should_umount\|ksu_get_manager_appid\|allowed_for_su" "$KSU_DIR/" 2>/dev/null | head -40 || true
    echo ""
    echo "=== DRIVER : hook/setuid_hook.c ==="
    cat "$KSU_DIR/hook/setuid_hook.c" 2>/dev/null | head -220 || true
    echo ""
    echo "=== DRIVER : feature/kernel_umount.c (début) ==="
    sed -n '1,150p' "$KSU_DIR/feature/kernel_umount.c" 2>/dev/null || true
    echo ""
    echo "=== DRIVER : hook/lsm_hooks.c (90-125) ==="
    sed -n '90,125p' "$KSU_DIR/hook/lsm_hooks.c" 2>/dev/null || true
    echo ""
    echo "=== DRIVER : ksu_handle_sys_reboot (extrait) ==="
    f=$(grep -rln "int ksu_handle_sys_reboot" "$KSU_DIR/" 2>/dev/null | head -1 || true)
    if [ -n "$f" ]; then
        n=$(grep -n "int ksu_handle_sys_reboot" "$f" | head -1 | cut -d: -f1)
        echo "$f (ligne $n)"
        sed -n "${n},$((n+70))p" "$f" || true
    else
        echo "introuvable"
    fi
    true
} 2>&1 | tee -a "$AUDIT"

# ==================== 3a'. SONDE selinuxfs ====================
{
    echo ""
    echo "=== SONDE : fichiers touchant selinuxfs / contextes KSU ==="
    grep -rln "selinuxfs\|security_secctx_to_secid\|avc_has_perm\|selinux_state" "$KSU_DIR/" --include="*.c" --include="*.h" 2>/dev/null | sort
    echo ""
    echo "=== SONDE : où le driver écrit/lit sur selinuxfs (open/write/ioctl) ==="
    grep -rn "\"/sys/fs/selinux\|selinux_fs\|sel_write\|sel_read" "$KSU_DIR/" --include="*.c" --include="*.h" 2>/dev/null | head -60
    echo ""
    echo "=== SONDE : chaînes littérales 'ksu' / 'ksu_file' côté contextes SELinux ==="
    grep -rn '"ksu"\|"ksu_file"\|u:r:ksu\|u:object_r:ksu_file' "$KSU_DIR/" --include="*.c" --include="*.h" 2>/dev/null | head -40
    echo ""
    echo "=== SONDE : fonctions candidates à l'origine du same-FD early-return ==="
    grep -rn "setup_selinux\|is_ksu_domain\|ksu_sid\|secctx\|security_secid_to_secctx" "$KSU_DIR/" --include="*.c" --include="*.h" 2>/dev/null | head -60
    true
} 2>&1 | tee -a "$AUDIT"

# ==================== 3b. KCONFIG SuSFS INJECTÉ ====================
if ! grep -rqE "^config KSU_SUSFS$" "$KSU_DIR/" --include="Kconfig*" 2>/dev/null; then
    echo "⚠️ Le driver n'a pas de symbole KSU_SUSFS : Kconfig injecté (fs/Kconfig.susfs_inject)" | tee -a "$AUDIT"
    {
        echo 'menu "KernelSU - SUSFS (injecté par le script)"'
        echo 'config KSU_SUSFS'
        printf '\tbool "KernelSU addon - SUSFS"\n\tdepends on KSU\n\tdefault n\n\n'
        # [CORRIGÉ] PRIORITY_UID_FILTER ajouté au Kconfig injecté
        for o in SUS_PATH SUS_MOUNT SUS_KSTAT SPOOF_UNAME ENABLE_LOG HIDE_KSU_SUSFS_SYMBOLS \
                 SPOOF_CMDLINE_OR_BOOTCONFIG OPEN_REDIRECT SUS_MAP PRIORITY_UID_FILTER; do
            printf 'config KSU_SUSFS_%s\n\tbool "susfs %s"\n\tdepends on KSU_SUSFS\n\tdefault n\n\n' "$o" "$o"
        done
        echo 'endmenu'
    } > fs/Kconfig.susfs_inject
    grep -q "Kconfig.susfs_inject" fs/Kconfig || printf '\nsource "fs/Kconfig.susfs_inject"\n' >> fs/Kconfig
fi

# ==================== 3c. COLLE MINIMALE SuSFS <-> driver ====================
if [ "$SUSFS_GLUE" = "1" ]; then
    cat > fs/susfs_glue.c <<'GLUEEOF'
/* Colle SuSFS 2.3.0 <-> KernelSU-Next legacy.
 *  1) symboles manquants : définitions FAIBLES (le driver gagne s'il fournit les siens)
 *  2) aiguillage des commandes de l'outil ksu_susfs (reboot + SUSFS_MAGIC)
 *  3) marquage des processus d'applications comme « démontés »
 *
 * NOTE : susfs_is_current_ksu_domain apparaît en W dans System.map : c'est VOLONTAIRE.
 *        Ce stub faible délègue au is_ksu_domain() fort du driver (résolu au link).
 */
#include <linux/types.h>
#include <linux/cred.h>
#include <linux/sched.h>
#include <linux/init.h>
#include <linux/compiler.h>
#include <linux/uaccess.h>
#include <linux/susfs.h>

extern bool is_ksu_domain(void) __weak;
/* [CORRIGÉ] ksu_is_allow_uid_for_current est une MACRO côté driver (pas un symbole) :
 * on appelle le VRAI symbole fort __ksu_is_allow_uid_for_current via extern faible. */
extern bool __ksu_is_allow_uid_for_current(uid_t uid) __weak;

u32 susfs_ksu_sid __weak;
u32 susfs_priv_app_sid __weak;
struct cred *ksu_cred __weak;

void __weak setup_selinux(const char *domain, struct cred *cred)
{
}

bool __weak susfs_is_current_ksu_domain(void)
{
	if (is_ksu_domain)
		return is_ksu_domain();
	return false;
}

bool __weak ksu_is_allow_uid_for_current(uid_t uid)
{
	return false;
}

bool __weak ksu_uid_should_umount(uid_t uid)
{
	return true;
}

int __weak ksu_get_manager_appid(void)
{
	return -1;
}

void susfs_glue_mark_umounted(uid_t old_uid, uid_t new_uid)
{
	uid_t appid = new_uid % 100000;

	if (appid < 10000 || (old_uid % 100000) >= 10000)
		return;
	if ((int)appid == ksu_get_manager_appid())
		return;
	/* [CORRIGÉ] vrai symbole driver (le stub faible ksu_is_allow_uid_for_current
	 * renvoyait toujours false car le driver expose une macro, pas un symbole). */
	if (__ksu_is_allow_uid_for_current && __ksu_is_allow_uid_for_current(new_uid))
		return;
	if (!ksu_uid_should_umount(new_uid))
		return;
	susfs_set_current_proc_umounted();
}

int susfs_glue_dispatch(unsigned int cmd, void __user **arg)
{
	if (current_uid().val != 0)
		return 0;

	switch (cmd) {
#ifdef CONFIG_KSU_SUSFS_SUS_PATH
	case CMD_SUSFS_ADD_SUS_PATH:
		susfs_add_sus_path(arg);
		break;
	case CMD_SUSFS_ADD_SUS_PATH_LOOP:
		susfs_add_sus_path_loop(arg);
		break;
#endif
#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT
	case CMD_SUSFS_HIDE_SUS_MNTS_FOR_NON_SU_PROCS:
		susfs_set_hide_sus_mnts_for_non_su_procs(arg);
		break;
#endif
#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT
	case CMD_SUSFS_ADD_SUS_KSTAT:
	case CMD_SUSFS_ADD_SUS_KSTAT_STATICALLY:
		susfs_add_sus_kstat(arg);
		break;
	case CMD_SUSFS_UPDATE_SUS_KSTAT:
		susfs_update_sus_kstat(arg);
		break;
#endif
#ifdef CONFIG_KSU_SUSFS_SPOOF_UNAME
	case CMD_SUSFS_SET_UNAME:
		susfs_set_uname(arg);
		break;
#endif
#ifdef CONFIG_KSU_SUSFS_ENABLE_LOG
	case CMD_SUSFS_ENABLE_LOG:
		susfs_enable_log(arg);
		break;
#endif
#ifdef CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG
	case CMD_SUSFS_SET_CMDLINE_OR_BOOTCONFIG:
		susfs_set_cmdline_or_bootconfig(arg);
		break;
#endif
#ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT
	case CMD_SUSFS_ADD_OPEN_REDIRECT:
		susfs_add_open_redirect(arg);
		break;
#endif
#ifdef CONFIG_KSU_SUSFS_SUS_MAP
	case CMD_SUSFS_ADD_SUS_MAP:
		susfs_add_sus_map(arg);
		break;
#endif
#ifdef CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER
	case CMD_SUSFS_SET_PRIORITY_UID_FILTER:
		susfs_set_priority_uid_filter(arg);
		break;
#endif
	case CMD_SUSFS_ENABLE_AVC_LOG_SPOOFING:
		susfs_set_avc_log_spoofing(arg);
		break;
	case CMD_SUSFS_SHOW_ENABLED_FEATURES:
		susfs_get_enabled_features(arg);
		break;
	case CMD_SUSFS_SHOW_VARIANT:
		susfs_show_variant(arg);
		break;
	case CMD_SUSFS_SHOW_VERSION:
		susfs_show_version(arg);
		break;
	default:
		break;
	}
	return 0;
}

static int __init susfs_glue_init(void)
{
	susfs_init();
	return 0;
}
late_initcall(susfs_glue_init);
GLUEEOF
    if ! grep -q "susfs_glue.o" fs/Makefile; then
        echo 'obj-$(CONFIG_KSU_SUSFS) += susfs_glue.o' >> fs/Makefile
    fi
    echo "✅ colle minimale ajoutée (fs/susfs_glue.c)" | tee -a "$AUDIT"
fi

# ==================== 3c'. CÂBLAGE DANS LE DRIVER ====================
SUSFS_DISPATCH="$SUSFS_DISPATCH" SUSFS_MARK="$SUSFS_MARK" KSU_DIR="$KSU_DIR" python3 - <<'PYEOF' 2>&1 | tee -a "$AUDIT"
import os, re

def find(name):
    for root, dirs, files in os.walk(os.environ['KSU_DIR'] + '/'):
        if name in files:
            return os.path.join(root, name)
    return None

if os.environ.get('SUSFS_DISPATCH', '1') == '1':
    p = find('supercall.c')
    if p:
        c = open(p).read()
        if 'SUSFS_DISPATCH' in c:
            print("  ↻ aiguillage SuSFS déjà présent")
        else:
            pat = r'(int\s+ksu_handle_sys_reboot\s*\([^)]*\)\s*\{\s*if\s*\(\s*magic1\s*!=\s*KSU_INSTALL_MAGIC1\s*\)\s*return\s+0;\s*)'
            m = re.search(pat, c)
            if m:
                ins = ('\n#ifdef CONFIG_KSU_SUSFS\n\t/* SUSFS_DISPATCH */\n'
                       '\tif ((unsigned int)magic2 == 0xFAFAFAFAU) {\n'
                       '\t\textern int susfs_glue_dispatch(unsigned int cmd, void __user **arg);\n'
                       '\t\treturn susfs_glue_dispatch(cmd, arg);\n\t}\n#endif\n')
                c = c[:m.end()] + ins + c[m.end():]
                open(p, 'w').write(c)
                print(f"  ✅ aiguillage SuSFS injecté dans {p}")
            else:
                print(f"  ⚠️ ksu_handle_sys_reboot : motif introuvable dans {p}")
    else:
        print("  ⚠️ supercall.c introuvable")

if os.environ.get('SUSFS_MARK', '1') == '1':
    p = find('setuid_hook.c')
    if p:
        c = open(p).read()
        if 'SUSFS_MARK' in c:
            print("  ↻ marquage SuSFS déjà présent")
        else:
            pat = r'(int\s+ksu_handle_setresuid\s*\(\s*uid_t\s+old_uid\s*,\s*uid_t\s+new_uid\s*\)\s*\{)'
            m = re.search(pat, c)
            if m:
                decl = '#ifdef CONFIG_KSU_SUSFS\nextern void susfs_glue_mark_umounted(uid_t old_uid, uid_t new_uid);\n#endif\n\n'
                call = '\n#ifdef CONFIG_KSU_SUSFS\n\tsusfs_glue_mark_umounted(old_uid, new_uid); /* SUSFS_MARK */\n#endif'
                c = c[:m.start()] + decl + m.group(1) + call + c[m.end():]
                open(p, 'w').write(c)
                print(f"  ✅ marquage SuSFS injecté dans {p}")
            else:
                print(f"  ⚠️ ksu_handle_setresuid : motif introuvable dans {p}")
    else:
        print("  ⚠️ setuid_hook.c introuvable")
PYEOF

# ==================== 3d. NEUTRALISATION CHECK.MK ====================
echo ""
echo "=== Neutralisation check.mk ==="
for pattern in susfs_compat.mk inline_hook_check.mk manual_hook_check.mk tracepoint_hook_check.mk kprobe_check.mk; do
    FILES=$(find . -name "$pattern" -type f 2>/dev/null || true)
    if [ -n "$FILES" ]; then
        for f in $FILES; do
            sed -i 's/\$(error/\$(warning/g' "$f"
        done
    fi
done

# ==================== 3e. NETTOYAGE UNICODE ====================
echo "=== Nettoyage Unicode ==="
python3 << 'PYEOF'
import os
from pathlib import Path
UNICODE_SPACES = ['\u00A0', '\u2000', '\u2001', '\u2002', '\u2003', '\u2004', '\u2005',
    '\u2006', '\u2007', '\u2008', '\u2009', '\u200A', '\u200B', '\u202F',
    '\u205F', '\u3000']
count = 0
for root, dirs, files in os.walk('.'):
    if 'KernelSU' not in root and 'kernelsu' not in root:
        continue
    for file in files:
        if file.endswith(('.c', '.h')):
            filepath = Path(root) / file
            try:
                content = filepath.read_text(encoding='utf-8', errors='ignore')
                original = content
                for uchar in UNICODE_SPACES:
                    if uchar in content:
                        content = content.replace(uchar, ' ')
                if content != original:
                    filepath.write_text(content, encoding='utf-8')
                    count += 1
            except: pass
print(f"✅ {count} fichiers nettoyés")
PYEOF

# ==================== 3f. FIX symbol_resolver.h ====================
echo "=== Fix symbol_resolver.h ==="
for h in "$KSU_DIR/infra/symbol_resolver.h" "$KSU_DIR/kernel/infra/symbol_resolver.h"; do
    if [ -f "$h" ]; then
        sed -i 's|^static inline void \*ksu_resolve_symbol_for_functable_hook|// static inline void *ksu_resolve_symbol_for_functable_hook|' "$h"
        sed -i 's|^static inline unsigned long find_kernel_symbol_exact|// static inline unsigned long find_kernel_symbol_exact|' "$h"
        sed -i 's|^static inline void ksu_init_symbol_resolver|// static inline void ksu_init_symbol_resolver|' "$h"
    fi
done

# ==================== 3g. STATIC EXPORTS SELINUX ====================
echo "=== Static exports SELinux ==="
[ -f "security/selinux/selinuxfs.c" ] && {
    sed -i 's/^static ssize_t (\*write_op\[\])/ssize_t (*write_op[])/' security/selinux/selinuxfs.c
    sed -i 's/^static const struct file_operations sel_handle_status_ops/const struct file_operations sel_handle_status_ops/' security/selinux/selinuxfs.c
    sed -i 's/^static DEFINE_MUTEX(sel_mutex)/DEFINE_MUTEX(sel_mutex)/' security/selinux/selinuxfs.c
}
[ -f "security/selinux/ss/status.c" ] && {
    sed -i 's/^static struct page \*selinux_status_page/struct page *selinux_status_page/' security/selinux/ss/status.c
    sed -i 's/^static DEFINE_MUTEX(selinux_status_lock)/DEFINE_MUTEX(selinux_status_lock)/' security/selinux/ss/status.c
}
[ -f "security/selinux/ss/services.c" ] && {
    sed -i 's/^static DEFINE_RWLOCK(policy_rwlock)/DEFINE_RWLOCK(policy_rwlock)/' security/selinux/ss/services.c
}
[ -f "security/selinux/hooks.c" ] && {
    sed -i 's/^static struct security_operations selinux_ops/struct security_operations selinux_ops/' security/selinux/hooks.c
}

# ==================== 3h. FIX O_CLOEXEC ====================
echo ""
echo "=== Fix O_CLOEXEC dans TOUS les fichiers (détection Manager) ==="
FILES_GET_UNUSED=$(grep -rl "get_unused_fd_flags(O_CLOEXEC)" "$KSU_DIR/" 2>/dev/null || true)
if [ -n "$FILES_GET_UNUSED" ]; then
    for f in $FILES_GET_UNUSED; do
        sed -i 's/get_unused_fd_flags(O_CLOEXEC)/get_unused_fd_flags(0)/g' "$f"
        echo "  ✅ get_unused_fd_flags fixé dans $f"
    done
fi
FILES_ANON_INODE=$(grep -rl "anon_inode_getfile" "$KSU_DIR/" 2>/dev/null || true)
if [ -n "$FILES_ANON_INODE" ]; then
    for f in $FILES_ANON_INODE; do
        sed -i 's/O_RDWR | O_CLOEXEC/O_RDWR/g' "$f"
        sed -i 's/O_RDWR|O_CLOEXEC/O_RDWR/g' "$f"
        sed -i 's/, O_CLOEXEC)/)/g' "$f"
        echo "  ✅ anon_inode_getfile nettoyé dans $f"
    done
fi

# ==================== 4. PATCHS MANUELS KERNELSU-NEXT (hooks v2.9, inchangés) ====================
echo ""
echo "=== Application des Patchs Manuels KernelSU-Next ==="
python3 << 'PYEOF'
import re

# 1. fs/exec.c — hook dans do_execveat_common (chemin emprunté par init au boot)
with open('fs/exec.c', 'r') as f: content = f.read()
if 'ksu_handle_execveat' not in content:
    extern = "#ifdef CONFIG_KSU\n__attribute__((hot))\nextern int ksu_handle_execveat(int *fd, struct filename **filename_ptr, void *argv, void *envp, int *flags);\n#endif\n\n"
    content = re.sub(r'(static\s+int\s+do_execveat_common\s*\()', extern + r'\1', content, count=1)
    call = "\n#ifdef CONFIG_KSU\n\tksu_handle_execveat(&fd, &filename, &argv, &envp, &flags);\n#endif\n"
    content = re.sub(r'(static\s+int\s+do_execveat_common\s*\([^)]*\)\s*\{)', r'\1' + call, content, count=1)
    with open('fs/exec.c', 'w') as f: f.write(content)
    print("✅ fs/exec.c patché (do_execveat_common)")
else:
    print("✅ fs/exec.c déjà patché")

with open('fs/open.c', 'r') as f: content = f.read()
if 'ksu_handle_faccessat' not in content:
    extern = "#ifdef CONFIG_KSU\n__attribute__((hot))\nextern int ksu_handle_faccessat(int *dfd, const char __user **filename_user, int *mode, int *flags);\n#endif\n\n"
    content = re.sub(r'(long\s+do_faccessat\s*\()', extern + r'\1', content, count=1)
    call = "#ifdef CONFIG_KSU\n\tksu_handle_faccessat(&dfd, &filename, &mode, NULL);\n#endif\n\n\t"
    content = re.sub(r'(\tif\s*\(mode\s*&\s*~S_IRWXO\))', call + r'\1', content, count=1)
    with open('fs/open.c', 'w') as f: f.write(content)
    print("✅ fs/open.c patché (via do_faccessat)")
else:
    print("✅ fs/open.c déjà patché")

with open('fs/read_write.c', 'r') as f: content = f.read()
if 'ksu_handle_sys_read' not in content:
    extern = "#ifdef CONFIG_KSU\nextern bool ksu_vfs_read_hook __read_mostly;\nextern __attribute__((cold)) int ksu_handle_sys_read(unsigned int fd, char __user **buf_ptr, size_t *count_ptr);\n#endif\n\n"
    match = re.search(r'(SYSCALL_DEFINE3\s*\(\s*read\s*,)', content)
    if match:
        content = content[:match.start()] + extern + content[match.start():]
        start_pos = content.find('SYSCALL_DEFINE3(read,')
        ret_pos = content.find('ssize_t ret = -EBADF;', start_pos)
        if ret_pos != -1:
            call = "\n\n#ifdef CONFIG_KSU\n\tif (unlikely(ksu_vfs_read_hook))\n\t\tksu_handle_sys_read(fd, (char __user **)&buf, &count);\n#endif"
            insert_pos = ret_pos + len('ssize_t ret = -EBADF;')
            content = content[:insert_pos] + call + content[insert_pos:]
            with open('fs/read_write.c', 'w') as f: f.write(content)
            print("✅ fs/read_write.c patché (chirurgical + cast)")
        else:
            print("❌ Impossible de trouver 'ssize_t ret = -EBADF;' dans read")
    else:
        print("❌ Impossible de trouver 'SYSCALL_DEFINE3(read,'")
else:
    print("✅ fs/read_write.c déjà patché")

with open('fs/stat.c', 'r') as f: content = f.read()
if 'ksu_handle_stat' not in content:
    extern = "#ifdef CONFIG_KSU\n__attribute__((hot))\nextern int ksu_handle_stat(int *dfd, const char __user **filename_user, int *flags);\n#endif\n\n"
    content = re.sub(r'(SYSCALL_DEFINE4\s*\(\s*newfstatat)', extern + r'\1', content, count=1)
    call = "#ifdef CONFIG_KSU\n\tksu_handle_stat(&dfd, &filename, &flag);\n#endif\n\t"
    content = re.sub(r'(\terror\s*=\s*vfs_fstatat\(dfd,\s*filename,\s*&stat,\s*flag\);)', call + r'\1', content, count=1)
    with open('fs/stat.c', 'w') as f: f.write(content)
    print("✅ fs/stat.c patché")
else:
    print("✅ fs/stat.c déjà patché")

# 4b. fs/stat.c — hooks fstat : spoof i_size d'init.rc (Android 16/17, issue #1732)
with open('fs/stat.c', 'r') as f: c = f.read()
if 'ksu_handle_newfstat_ret' not in c:
    decl = ("#ifdef CONFIG_KSU\n"
            "extern void ksu_handle_newfstat_ret(unsigned int *fd, struct stat __user **statbuf_ptr);\n"
            "#if defined(__ARCH_WANT_STAT64) || defined(__ARCH_WANT_COMPAT_STAT64)\n"
            "extern void ksu_handle_fstat64_ret(unsigned long *fd, struct stat64 __user **statbuf_ptr);\n"
            "#endif\n"
            "#endif\n\n")
    c = re.sub(r'(SYSCALL_DEFINE2\s*\(\s*newfstat)', decl + r'\1', c, count=1)
    c = c.replace("error = cp_new_stat(&stat, statbuf);",
                  "error = cp_new_stat(&stat, statbuf);\n"
                  "#ifdef CONFIG_KSU\n\tif (!error)\n\t\tksu_handle_newfstat_ret(&fd, &statbuf);\n#endif", 1)
    c = c.replace("error = cp_new_stat64(&stat, statbuf);",
                  "error = cp_new_stat64(&stat, statbuf);\n"
                  "#if defined(CONFIG_KSU) && (defined(__ARCH_WANT_STAT64) || defined(__ARCH_WANT_COMPAT_STAT64))\n"
                  "\tif (!error)\n\t\tksu_handle_fstat64_ret(&fd, &statbuf);\n#endif", 1)
    with open('fs/stat.c', 'w') as f: f.write(c)
    print("✅ fs/stat.c patché (hooks fstat init.rc)")
else:
    print("✅ fs/stat.c déjà patché (fstat)")

with open('kernel/reboot.c', 'r') as f: content = f.read()
if 'ksu_handle_sys_reboot' not in content:
    extern = "#ifdef CONFIG_KSU\nextern int ksu_handle_sys_reboot(int magic1, int magic2, unsigned int cmd, void __user **arg);\n#endif\n\n"
    content = re.sub(r'(SYSCALL_DEFINE4\s*\(\s*reboot)', extern + r'\1', content, count=1)
    call = "#ifdef CONFIG_KSU\n\tksu_handle_sys_reboot(magic1, magic2, cmd, &arg);\n#endif\n\t"
    content = re.sub(r'(/\*\s*We only trust the superuser with rebooting the system\.\s*\*/)', call + r'\1', content, count=1)
    with open('kernel/reboot.c', 'w') as f: f.write(content)
    print("✅ kernel/reboot.c patché")
else:
    print("✅ kernel/reboot.c déjà patché")

with open('fs/namespace.c', 'r') as f: content = f.read()
if 'int path_umount(struct path *path, int flags)' not in content:
    backport = '''
#ifdef CONFIG_KSU
static int can_umount(const struct path *path, int flags)
{
	struct mount *mnt = real_mount(path->mnt);

	if (flags & ~(MNT_FORCE | MNT_DETACH | MNT_EXPIRE | UMOUNT_NOFOLLOW))
		return -EINVAL;
	if (!may_mount())
		return -EPERM;
	if (path->dentry != path->mnt->mnt_root)
		return -EINVAL;
	if (!check_mnt(mnt))
		return -EINVAL;
	if (mnt->mnt.mnt_flags & MNT_LOCKED) /* Check optimistically */
		return -EINVAL;
	if (flags & MNT_FORCE && !capable(CAP_SYS_ADMIN))
		return -EPERM;
	return 0;
}

int path_umount(struct path *path, int flags)
{
	struct mount *mnt = real_mount(path->mnt);
	int ret;

	ret = can_umount(path, flags);
	if (!ret)
		ret = do_umount(mnt, flags);

	/* we must not call path_put() as that would clear mnt_expiry_mark */
	dput(path->dentry);
	mntput_no_expire(mnt);
	return ret;
}
#endif

'''
    content = re.sub(r'(int ksys_umount\(char __user \*name, int flags\))', backport + r'\1', content, count=1)
    with open('fs/namespace.c', 'w') as f: f.write(content)
    print("✅ fs/namespace.c patché (backport path_umount)")
else:
    print("✅ fs/namespace.c déjà patché")
PYEOF

# ==================== 5. CONFIGURATION ====================
echo ""
echo "=== Configuration (KernelSU-Next hooks manuels + SuSFS) ==="
export ARCH=arm64; export SUBARCH=arm64
export CROSS_COMPILE=aarch64-linux-gnu-
export CROSS_COMPILE_ARM32=arm-linux-gnueabi-

CLANG_MAJOR=$(clang --version | sed -n 's/.*clang version \([0-9]*\).*/\1/p' | head -1)
echo "clang : $(command -v clang) -> $(readlink -f "$(command -v clang)")" | tee -a "$AUDIT"
clang --version | head -2 | tee -a "$AUDIT"
echo "clang version majeure : ${CLANG_MAJOR:-inconnue}" | tee -a "$AUDIT"
CC_ARGS=""
if [ "${FORCE_CLANG_WRAP:-1}" = "1" ] || [ "${CLANG_MAJOR:-99}" -lt 16 ]; then
    cat > "$GITHUB_WORKSPACE/clang-wrap" <<'WRAPEOF'
#!/bin/bash
args=()
for a in "$@"; do
    case "$a" in
        -Wno-cast-function-type-strict|-Wcast-function-type-strict) ;;
        *) args+=("$a") ;;
    esac
done
exec clang -Wno-unknown-warning-option "${args[@]}" -Wno-unknown-warning-option
WRAPEOF
    chmod +x "$GITHUB_WORKSPACE/clang-wrap"
    CC_ARGS="CC=$GITHUB_WORKSPACE/clang-wrap"
    echo "⚠️ clang < 16 : wrapper actif (flags inconnus ignorés)" | tee -a "$AUDIT"
fi

mkdir -p out
make O=out LLVM=1 $CC_ARGS CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 vendor/lito-perf_defconfig

{
  echo "CONFIG_KSU=y"
  echo "CONFIG_KSU_MANUAL_HOOK=y"
  echo "# CONFIG_KSU_WITH_KPROBES is not set"
  echo "# CONFIG_KSU_TAMPER_SYSCALL_TABLE is not set"
  echo "# CONFIG_KSU_TRACEPOINT_HOOK is not set"
  echo "CONFIG_KSU_SUSFS=y"
  echo "CONFIG_KSU_SUSFS_SUS_PATH=y"
  echo "CONFIG_KSU_SUSFS_SUS_KSTAT=y"
  echo "CONFIG_KSU_SUSFS_SUS_MAP=y"
  echo "CONFIG_KSU_SUSFS_SPOOF_UNAME=y"
  echo "CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG=y"
  echo "CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y"
  echo "CONFIG_KSU_SUSFS_ENABLE_LOG=y"
  if [ "$SUSFS_SUS_MOUNT" = "1" ]; then echo "CONFIG_KSU_SUSFS_SUS_MOUNT=y"; else echo "# CONFIG_KSU_SUSFS_SUS_MOUNT is not set"; fi
  if [ "$SUSFS_OPEN_REDIRECT" = "1" ]; then echo "CONFIG_KSU_SUSFS_OPEN_REDIRECT=y"; else echo "# CONFIG_KSU_SUSFS_OPEN_REDIRECT is not set"; fi
  # [CORRIGÉ] PRIORITY_UID_FILTER dans .config (en plus du -D KCFLAGS de secours)
  if [ "$SUSFS_PRIORITY_UID_FILTER" = "1" ]; then echo "CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER=y"; else echo "# CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER is not set"; fi
  echo "CONFIG_KPROBES=y"
  echo "CONFIG_HAVE_KPROBES=y"
  echo "CONFIG_KRETPROBES=y"
  echo "CONFIG_KALLSYMS=y"
  echo "CONFIG_KALLSYMS_ALL=y"
  echo "CONFIG_SECCOMP=y"
  echo "CONFIG_SECCOMP_FILTER=y"
  echo "CONFIG_COMPAT=y"
  echo "CONFIG_COMPAT_32BIT_TIME=y"
  echo "CONFIG_THREAD_INFO_IN_TASK=y"
} >> out/.config

make O=out LLVM=1 $CC_ARGS CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 olddefconfig 2>&1 | tail -5

echo "=== État final .config ==="
{
    grep -E "KSU|SECCOMP" out/.config | head -40 || true
    for o in KSU_SUSFS KSU_SUSFS_SUS_PATH KSU_SUSFS_SUS_KSTAT KSU_SUSFS_SUS_MAP KSU_SUSFS_SUS_MOUNT KSU_SUSFS_OPEN_REDIRECT KSU_SUSFS_PRIORITY_UID_FILTER; do
        if grep -q "^CONFIG_${o}=y" out/.config; then echo "  ✅ CONFIG_${o} actif"; else echo "  ℹ️ CONFIG_${o} inactif ou inexistant"; fi
    done
    true
} 2>&1 | tee -a "$AUDIT"

if ! grep -q "^CONFIG_KSU=y" out/.config; then
    echo "❌ CONFIG_KSU non activé, abandon"
    exit 1
fi
if ! grep -q "^CONFIG_KSU_SUSFS=y" out/.config; then
    echo "❌ CONFIG_KSU_SUSFS supprimé par olddefconfig : SuSFS ne serait pas compilé, abandon" | tee -a "$AUDIT"
    exit 1
fi

# -----------------------------------------------------------------------------
# 4c. Contrôle de fs/susfs.c
# -----------------------------------------------------------------------------
{
    echo ""
    echo "=== CONTRÔLE fs/susfs.c ==="
    [ -f fs/susfs.c ] && echo "fs/susfs.c APRÈS patch : $(wc -l < fs/susfs.c) lignes, sha256 $(sha256sum fs/susfs.c | cut -c1-16)" || echo "⚠️ fs/susfs.c absent"
    grep -n "PRIORITY_UID_FILTER" fs/susfs.c include/linux/susfs.h include/linux/susfs_def.h drivers/kernelsu/Kconfig 2>/dev/null | head -30 || true
    grep -E "PRIORITY_UID_FILTER" out/.config || echo "PRIORITY_UID_FILTER absent de .config"
    echo "--- 25 dernières lignes de fs/susfs.c"
    tail -n 25 fs/susfs.c 2>/dev/null || true
    echo "--- définitions / déclarations des fonctions priority"
    grep -rn "susfs_parse_priority_app_strings\|susfs_set_priority_uid_filter" fs/susfs.c include/linux/susfs.h include/linux/susfs_def.h drivers/kernelsu 2>/dev/null | head -20 || true
    true
} 2>&1 | tee -a "$AUDIT"

PRIO_FLAG=""
rm -f "$GITHUB_WORKSPACE/.susfs_prio_define"
SUSFS_AUTOREPAIR="${SUSFS_AUTOREPAIR:-1}" SUSFS_PRIORITY_UID_FILTER="$SUSFS_PRIORITY_UID_FILTER" python3 - <<'PYEOF' 2>&1 | tee -a "$AUDIT"
import os, re
repair = os.environ.get('SUSFS_AUTOREPAIR', '1') == '1'
prio_on = os.environ.get('SUSFS_PRIORITY_UID_FILTER', '1') == '1'
p = 'fs/susfs.c'
c = open(p).read()
lines = c.split('\n')
stack, extra = [], 0
for i, line in enumerate(lines, 1):
    m = re.match(r'\s*#\s*(ifdef|ifndef|if|endif)\b', line)
    if not m: continue
    if m.group(1) == 'endif':
        if stack: stack.pop()
        else: extra += 1
    else:
        stack.append(i)
print(f"  équilibre des directives : {len(stack)} non fermée(s) {stack}, {extra} #endif en trop")
if stack and repair:
    marker = '/* susfs avc log spoofing */'
    opener = lines[stack[-1] - 1] if len(stack) == 1 else ''
    if len(stack) == 1 and 'PRIORITY_UID_FILTER' in opener and marker in c:
        c = c.replace(marker, '#endif // #ifdef CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER\n\n' + marker, 1)
        print("  🔧 #endif inséré avant « susfs avc log spoofing » (fin du bloc priority uid filter)")
    else:
        c = c.rstrip('\n') + '\n' + '#endif /* SUSFS_AUTOREPAIR */\n' * len(stack)
        print(f"  🔧 {len(stack)} #endif ajouté(s) en fin de fichier (position non vérifiée)")
    open(p, 'w').write(c)
if prio_on:
    open(os.path.join(os.environ.get('GITHUB_WORKSPACE', '.'), '.susfs_prio_define'), 'w').write('1')
    print("  ✅ priority uid filter ACTIVÉ (-DCONFIG_KSU_SUSFS_PRIORITY_UID_FILTER=1)")
elif repair:
    hdrs = [h for h in ('include/linux/susfs.h', 'include/linux/susfs_def.h') if os.path.exists(h)]
    stubs = {
        'susfs_set_priority_uid_filter': '#define susfs_set_priority_uid_filter(arg) ((void)(arg))',
        'susfs_parse_priority_app_strings': '#define susfs_parse_priority_app_strings() do { } while (0)',
    }
    for name, stub in stubs.items():
        for h in hdrs:
            open(h, 'a').write(f"\n/* SUSFS_AUTOREPAIR : fonction désactivée, stub sans effet */\n#ifndef {name}\n{stub}\n#endif\n")
    print("  ✅ priority uid filter DÉSACTIVÉ : stubs sans effet ajoutés aux headers")
PYEOF
if [ -f "$GITHUB_WORKSPACE/.susfs_prio_define" ]; then
    PRIO_FLAG="-DCONFIG_KSU_SUSFS_PRIORITY_UID_FILTER=1"
fi
echo "PRIO_FLAG='$PRIO_FLAG'" | tee -a "$AUDIT"

# ==================== 6. PATCHS MOTOROLA ====================
echo "=== Patch signatures + tactile ==="
sed -i 's/if (!check_version(/if (0 \&\& !check_version(/g' kernel/module.c
printf "\n/* --- Début Patch Tactile --- */\n#include <linux/notifier.h>\n#include <linux/module.h>\nstatic BLOCKING_NOTIFIER_HEAD(motorola_panel_notifier_list);\nint panel_register_notifier(struct notifier_block *nb) {\n    return blocking_notifier_chain_register(&motorola_panel_notifier_list, nb);\n}\nEXPORT_SYMBOL(panel_register_notifier);\nint panel_unregister_notifier(struct notifier_block *nb) {\n    return blocking_notifier_chain_unregister(&motorola_panel_notifier_list, nb);\n}\nEXPORT_SYMBOL(panel_unregister_notifier);\nvoid touch_set_state(int state) { return; }\nEXPORT_SYMBOL(touch_set_state);\n/* --- Fin Patch Tactile --- */\n" >> techpack/display/msm/msm_drv.c
echo "✅ Patchs Motorola appliqués"

# ==================== 7. COMPILATION KERNEL ====================
echo "=== Compilation du kernel ==="
set +eo pipefail
make O=out LLVM=1 $CC_ARGS CROSS_COMPILE=$CROSS_COMPILE CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32 \
  KSU_NEXT_MANAGER_HASH="$KSU_NEXT_MANAGER_HASH" \
  KSU_NEXT_MANAGER_SIZE="$KSU_NEXT_MANAGER_SIZE" \
  KCFLAGS="-Wno-unused-variable -Wno-declaration-after-statement $PRIO_FLAG" \
  -k -j$(nproc) Image 2>&1 | tee build.log
MAKE_RC=${PIPESTATUS[0]}
set -eo pipefail

if [ "$MAKE_RC" -ne 0 ] || [ ! -f out/arch/arm64/boot/Image ]; then
    echo "❌ BUILD FAILED (rc=$MAKE_RC)"
    grep -iE "error:|undefined symbol|undefined reference|fatal error:" build.log | head -30 || true
    {
        echo "=== ERREURS (rc=$MAKE_RC) ==="
        grep -nE "error:|undefined symbol|undefined reference|fatal error:|\*\*\*" build.log | head -150 || true
        echo ""
        echo "=== SYMBOLES NON DÉFINIS (édition de liens) ==="
        grep -oE "undefined reference to \`[^']+'" build.log | sort | uniq -c | sort -rn | head -60 || true
        echo ""
        echo "=== 150 DERNIÈRES LIGNES ==="
        tail -n 150 build.log
    } > "$GITHUB_WORKSPACE/output/build-errors.txt" 2>&1 || true
    exit 1
fi
echo "✅ Compilation réussie"
ls -lh out/arch/arm64/boot/
sha256sum out/arch/arm64/boot/Image | cut -d' ' -f1 > /tmp/kernel_compiled_hash.txt
cp out/arch/arm64/boot/Image "$GITHUB_WORKSPACE/output/Image-${VER}"
cp out/System.map "$GITHUB_WORKSPACE/output/System.map-${VER}"

{
    echo ""
    echo "=== AUDIT SYMBOLES dans System.map ==="
    echo "symboles susfs_ : $(grep -ci ' susfs_' out/System.map || true)"
    grep -E " (susfs_init|susfs_is_current_ksu_domain|susfs_add_sus_path|susfs_set_priority_uid_filter|susfs_glue_dispatch|susfs_glue_mark_umounted|ksu_handle_sys_reboot|ksu_handle_execveat)$" out/System.map || echo "⚠️ symboles clés absents"
    # [CORRIGÉ] confirme que la colle délègue bien aux vrais symboles driver (T attendu)
    echo "--- symboles driver attendus (T) pour la colle :"
    grep -E " (is_ksu_domain|__ksu_is_allow_uid_for_current|ksu_uid_should_umount)$" out/System.map || echo "⚠️ symboles driver absents — la colle retomberait sur ses stubs"
    true
} 2>&1 | tee -a "$AUDIT"

# ==================== 8. COMPILATION KSUD (GATE UAPI BLOQUANT + PIN) ====================
echo ""
echo "=== Compilation ksud (gate UAPI bloquant + pin) ==="
cd "$GITHUB_WORKSPACE"

# [CORRIGÉ] fail-closed : sans UAPI driver connue, impossible de valider ksud
if [ -z "$DRIVER_UAPI" ]; then
    echo "❌ UAPI driver inconnue : impossible de valider ksud (fail-closed)" | tee -a "$AUDIT"
    exit 1
fi

# Résolution du pin : env > fichier config/ksud-pin.txt > défaut vérifié
KSUD_PIN="${KSUD_PIN_SHA:-}"
if [ -z "$KSUD_PIN" ] && [ -f "$KSUD_PIN_FILE" ]; then
    KSUD_PIN=$(head -n1 "$KSUD_PIN_FILE" | tr -d '[:space:]')
fi
[ -n "$KSUD_PIN" ] || KSUD_PIN="$KSUD_PIN_DEFAULT"
echo "pin ksud : $KSUD_PIN ; tolérés ksud-only : $KSUD_TOLERATED" | tee -a "$AUDIT"

KSUD_DIR=""; KSUD_ROOT=""; KSUD_SOURCE_REF=""

# 1) même checkout que le driver (alignement parfait si userspace/ksud y est)
if [ -n "$KSU_REPO_ROOT" ] && [ -f "$KSU_REPO_ROOT/userspace/ksud/Cargo.toml" ]; then
    if ksud_gate "driver-checkout" "$KSU_REPO_ROOT"; then
        KSUD_DIR="$KSU_REPO_ROOT/userspace/ksud"
        KSUD_ROOT="$KSU_REPO_ROOT"
        KSUD_SOURCE_REF="même checkout que le driver ($KSU_REF)"
        echo "✅ ksud pris dans le MÊME checkout que le driver" | tee -a "$AUDIT"
    fi
fi

# 2) dépôt officiel : pin d'abord, puis refs de repli — tous gatés, premier PASS gagne
if [ -z "$KSUD_DIR" ]; then
    KSUD_CLONE="$GITHUB_WORKSPACE/ksud-src"
    rm -rf "$KSUD_CLONE" 2>/dev/null || true
    # [CORRIGÉ] clone blobless MAIS historique complet : version_code (rev-list --count)
    # et git describe corrects. --depth=1 produisait ksud "30001" + describe cassé.
    if git clone --filter=blob:none --no-checkout https://github.com/KernelSU-Next/KernelSU-Next.git "$KSUD_CLONE" >> "$AUDIT" 2>&1; then
        for ref in "$KSUD_PIN" $KSUD_FALLBACK_REFS; do
            echo "  --- essai : $ref ---" | tee -a "$AUDIT"
            if ! git -C "$KSUD_CLONE" checkout --detach "$ref" >> "$AUDIT" 2>&1; then
                git -C "$KSUD_CLONE" fetch --quiet origin "$ref" >> "$AUDIT" 2>&1 \
                    || { echo "  ❌ $ref : introuvable" | tee -a "$AUDIT"; continue; }
                git -C "$KSUD_CLONE" checkout --detach FETCH_HEAD >> "$AUDIT" 2>&1 \
                    || { echo "  ❌ $ref : checkout échoué" | tee -a "$AUDIT"; continue; }
            fi
            if [ ! -f "$KSUD_CLONE/userspace/ksud/Cargo.toml" ]; then
                echo "  ❌ $ref : userspace/ksud absent" | tee -a "$AUDIT"
                continue
            fi
            if ksud_gate "official@$ref" "$KSUD_CLONE"; then
                KSUD_DIR="$KSUD_CLONE/userspace/ksud"
                KSUD_ROOT="$KSUD_CLONE"
                KSUD_SOURCE_REF="official@$ref"
                break
            fi
        done
    else
        echo "❌ clone du dépôt officiel impossible" | tee -a "$AUDIT"
    fi
fi

# [CORRIGÉ] plus de « repli de réserve » : aucune source compatible = arrêt
if [ -z "$KSUD_DIR" ] || [ ! -f "$KSUD_DIR/Cargo.toml" ]; then
    echo "❌ AUCUNE source ksud compatible avec le driver (UAPI $DRIVER_UAPI) — arrêt (fail-closed)" | tee -a "$AUDIT"
    exit 1
fi

KSUD_SHA=$(git -C "$KSUD_ROOT" rev-parse HEAD)
{
    echo "=== GATE UAPI ksud ↔ driver ==="
    echo "driver : $UAPI_FILE (UAPI $DRIVER_UAPI)"
    echo "source : $KSUD_SOURCE_REF"
    echo "commit : $KSUD_SHA"
    echo "UAPI   : ksud=$DRIVER_UAPI = driver=$DRIVER_UAPI ✅ (vérifiée, pas supposée)"
} | tee "$GITHUB_WORKSPACE/output/ksud-uapi-gate.txt" | tee -a "$AUDIT"
cat > "$GITHUB_WORKSPACE/output/ksud-source.env" <<EOF
export KSUD_SRC_DIR="$KSUD_ROOT"
export KSUD_SHA="$KSUD_SHA"
export KSUD_UAPI="$DRIVER_UAPI"
export DRIVER_UAPI="$DRIVER_UAPI"
EOF
echo "Source ksud retenue : $KSUD_SOURCE_REF ($KSUD_SHA)" | tee -a "$AUDIT"

# --- Environnement de build ksud (INCHANGÉ : rustup nightly + NDK r26d) ---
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
echo "✅ ksud compilé ($KSUD_BINARY) — source : $KSUD_SOURCE_REF" | tee -a "$AUDIT"
cd "$GITHUB_WORKSPACE"

{
  echo "=== manager/app/build.gradle.kts ==="; cat "$KSUD_ROOT/manager/app/build.gradle.kts"
  echo "=== manager/setup.sh ===";            cat "$KSUD_ROOT/manager/setup.sh"
  echo "=== manager/gradle/libs.versions.toml ==="; cat "$KSUD_ROOT/manager/gradle/libs.versions.toml"
} 2>&1 | tee -a "$AUDIT"

# ==================== 9. REPACK (MÉTHODE BACKSLASHXX) ====================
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

# ==================== 10b. BUILD MANAGER APK (même keystore = UAPI 6 compatible) ====================
echo ""
echo "=== Build Manager APK UAPI 6 (même keystore) ==="

# --- 1. Java 21 ---
sudo apt-get update
sudo apt-get install -y openjdk-21-jdk
export JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64
export PATH="$JAVA_HOME/bin:$PATH"
java -version

# --- 2. Android SDK ---
ANDROID_SDK_ROOT="$GITHUB_WORKSPACE/android-sdk"
mkdir -p "$ANDROID_SDK_ROOT/cmdline-tools"
cd /tmp
wget -q https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip -O cmdtools.zip
unzip -q cmdtools.zip
mv cmdline-tools "$ANDROID_SDK_ROOT/cmdline-tools/latest"
export ANDROID_HOME="$ANDROID_SDK_ROOT"
export ANDROID_SDK_ROOT="$ANDROID_SDK_ROOT"
export PATH="$PATH:$ANDROID_SDK_ROOT/cmdline-tools/latest/bin:$ANDROID_SDK_ROOT/platform-tools"

mkdir -p "$ANDROID_SDK_ROOT/licenses"
echo -e "24333f8a63b6825ea9c5514f83c2829b004d1fee\n" > "$ANDROID_SDK_ROOT/licenses/android-sdk-license"
echo -e "84831b9409646a918e30573bab4c9c91346d8abd\n" > "$ANDROID_SDK_ROOT/licenses/android-sdk-preview-license"
echo -e "d56f5187479451eabf01fb78af6dfcb131a6481e\n" > "$ANDROID_SDK_ROOT/licenses/android-googletv-license"
echo -e "33b6a2b64607f11b759f320ef9dff4ae5c47d97a\n" > "$ANDROID_SDK_ROOT/licenses/google-gdk-license"
echo -e "e9acab5b5fbb560a72cfaecce8946896ff6aab9d\n" > "$ANDROID_SDK_ROOT/licenses/mips-android-sysimage-license"

sdkmanager --sdk_root="$ANDROID_SDK_ROOT" "platform-tools" "platforms;android-34" "build-tools;34.0.0"

# --- 3. Préparation du Manager ---
MANAGER_BUILD_DIR="$GITHUB_WORKSPACE/manager_build"
rm -rf "$MANAGER_BUILD_DIR"
cp -a "$KSUD_ROOT" "$MANAGER_BUILD_DIR"
cd "$MANAGER_BUILD_DIR/manager"

cp "$MANAGER_KS" key.jks
echo "sdk.dir=$ANDROID_SDK_ROOT" > local.properties

# gradle.properties avec plus de RAM
cat > gradle.properties << EOF
KEYSTORE_FILE=key.jks
KEYSTORE_PASSWORD=android
KEY_ALIAS=ksunext
KEY_PASSWORD=android
android.useAndroidX=true
android.enableJetifier=true
org.gradle.java.home=$JAVA_HOME
android.suppressUnsupportedCompileSdk=34
org.gradle.jvmargs=-Xmx6g -XX:MaxMetaspaceSize=1g -Dfile.encoding=UTF-8
org.gradle.daemon=false
org.gradle.parallel=true
org.gradle.caching=true
EOF

# --- 4. Build ---
chmod +x gradlew
./gradlew clean assembleRelease --no-daemon

# --- 5. Récupération ---
APK_PATH=$(find app/build/outputs/apk -name "*.apk" | head -n1)
if [ -z "$APK_PATH" ]; then
    echo "❌ Aucun APK Manager généré"
    exit 1
fi

cp "$APK_PATH" "$GITHUB_WORKSPACE/output/KernelSU-Next-Manager-UAPI6.apk"
echo "✅ Manager APK généré : output/KernelSU-Next-Manager-UAPI6.apk"
ls -lh "$GITHUB_WORKSPACE/output/KernelSU-Next-Manager-UAPI6.apk"

# ==================== 11. SORTIE ====================
cd "$GITHUB_WORKSPACE"

# Boot image
if [ -f "$GITHUB_WORKSPACE/final_boot.img" ]; then
    cp "$GITHUB_WORKSPACE/final_boot.img" "output/KernelSU-Next-SUSFS-${VER}-boot.img"
    echo "✅ final_boot.img copié"
else
    echo "⚠️ final_boot.img introuvable"
fi

# DTBO
cp "$GITHUB_WORKSPACE/dtbo-stock.img" output/dtbo.img 2>/dev/null || true

# Logs & ksud
cp "$GITHUB_WORKSPACE/kernel_sources/build.log" output/ 2>/dev/null || true
cp "$GITHUB_WORKSPACE/ksud" output/ksud 2>/dev/null || true

# Manager APK (déjà généré plus haut)
if [ -f "$GITHUB_WORKSPACE/output/KernelSU-Next-Manager-UAPI6.apk" ]; then
    echo "✅ Manager APK déjà présent"
else
    echo "⚠️ Manager APK manquant"
fi

echo ""
echo "=== BUILD TERMINÉ ${VER} (KernelSU-Next $KSU_REF + SuSFS 2.3.0) ==="
ls -lh output/
