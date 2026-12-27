#!/usr/bin/env bash
# Kernel source patching: SUSFS, path_umount backport, hide_stuff, manual hooks.
#
# Everything here is idempotent and version-aware. Each step is skipped with a
# clear message when it is unnecessary (feature already present) rather than
# failing, because these trees are frequently already partially patched.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

KERNEL_DIR=${KERNEL_DIR:?KERNEL_DIR must point at the kernel source tree}
WORKSPACE=${WORKSPACE:-$(cd "${KERNEL_DIR}/.." && pwd)}
# Resolved from this file's location, not $PWD -- several helpers below run
# with the working directory changed into the kernel tree.
REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# mido 4.9 SUSFS v2.4.0 bundle (path_umount + SukiSU/SUSFS inline hooks + SUSFS).
MIDO_SUSFS_PATCH="${REPO_ROOT}/patches/mido_4.9_susfs_v2.4.0.patch"

mido_susfs_patch_apply() {
	group "Applying mido 4.9 SUSFS v2.4.0 patch"
	[ -f "$MIDO_SUSFS_PATCH" ] || die "missing ${MIDO_SUSFS_PATCH}"
	( cd "$KERNEL_DIR" && apply_patch "$MIDO_SUSFS_PATCH" 1 ) \
		|| die "mido SUSFS v2.4.0 patch failed; the kernel tree may have changed"
	export_env SUSFS_VERSION "v2.4.0"
	export_env SUSFS_BRANCH_RESOLVED "mido-4.9-v2.4.0"
	ok "mido SUSFS v2.4.0 patch applied (includes path_umount + SUSFS inline hooks)"
	summary "| SUSFS | \`v2.4.0\` (mido 4.9 custom patch) |"
	endgroup
}

# akershus 4.9 SUSFS (susfs4ksu kernel-4.9 patch adapted to LineageOS 22.2 4.9.337).
AKERSHUS_SUSFS_PATCH="${REPO_ROOT}/patches/akershus_4.9_susfs_v2.4.0_full.patch"

akershus_susfs_patch_apply() {
	group "Applying akershus 4.9 SUSFS v2.4.0 patch"
	[ -f "$AKERSHUS_SUSFS_PATCH" ] || die "missing ${AKERSHUS_SUSFS_PATCH}"
	# Self-contained SUSFS v2.4.0 port for the LineageOS 22.2 4.9.337 tree:
	# the GKI-era SUSFS API backported to 4.9, plus the SukiSU-Ultra inline-hook
	# call sites (ksu_handle_*) that CONFIG_KSU_SUSFS relies on. It also carries
	# the susfs core sources (fs/susfs.c, include/linux/susfs*.h) itself.
	( cd "$KERNEL_DIR" && apply_patch "$AKERSHUS_SUSFS_PATCH" 1 ) \
		|| die "akershus SUSFS patch failed; the kernel tree may have changed"
	export_env SUSFS_VERSION "v2.4.0"
	export_env SUSFS_BRANCH_RESOLVED "akershus-4.9-v2.4.0-full"
	ok "akershus SUSFS v2.4.0 patch applied"
	summary "| SUSFS | \`v2.4.0\` (akershus 4.9 adapted patch, inline hooks) |"
	endgroup
}

# ====================================================================== SUSFS

# susfs_branch_for KVER -- map a kernel version onto a susfs4ksu branch.
#
# susfs4ksu is branched per kernel version. The GKI branches are named after
# the Android release they ship with; where a kernel version spans two Android
# releases (5.10 -> android12/android13, 5.15 -> android13/android14) we pick
# the older, which is the one the vast majority of trees are based on.
# Override with SUSFS_BRANCH when that guess is wrong.
susfs_branch_for() {
	case "$1" in
		4.9)  echo "kernel-4.9" ;;
		4.14) echo "kernel-4.14" ;;
		4.19) echo "kernel-4.19" ;;
		5.4)  echo "kernel-5.4" ;;
		5.10) echo "gki-android12-5.10" ;;
		5.15) echo "gki-android13-5.15" ;;
		6.1)  echo "gki-android14-6.1" ;;
		6.6)  echo "gki-android15-6.6" ;;
		6.12) echo "gki-android16-6.12" ;;
		*)    echo "" ;;
	esac
}

susfs_apply() {
	local repo=${SUSFS_REPO:-https://gitlab.com/simonpunk/susfs4ksu.git}
	local branch=${SUSFS_BRANCH:-auto}
	local kver
	kver=$(kernel_version "$KERNEL_DIR") || die "cannot read kernel version from ${KERNEL_DIR}/Makefile"

	group "Applying SUSFS"

	if [ "$branch" = "auto" ]; then
		branch=$(susfs_branch_for "$kver")
		[ -n "$branch" ] || die "no susfs4ksu branch is known for kernel ${kver}; set SUSFS_BRANCH explicitly.
       Available: $(git ls-remote --heads "$repo" | awk '{print $2}' | sed 's@refs/heads/@@' | tr '\n' ' ')"
		info "kernel ${kver} -> susfs branch '${branch}'"
	fi

	ref_exists "$repo" "$branch" \
		|| die "susfs4ksu has no branch '${branch}'.
       Available: $(git ls-remote --heads "$repo" | awk '{print $2}' | sed 's@refs/heads/@@' | tr '\n' ' ')"

	local susfs_dir="${WORKSPACE}/susfs4ksu"
	rm -rf "$susfs_dir"
	retry 3 git clone -q --depth=1 -b "$branch" "$repo" "$susfs_dir" \
		|| die "failed to clone ${repo} @ ${branch}"

	local kp="${susfs_dir}/kernel_patches"
	[ -d "$kp" ] || die "unexpected susfs4ksu layout: ${kp} missing"

	# 1. Drop in the SUSFS sources. The non-GKI branches carry sus_su.c too.
	info "copying SUSFS sources into the kernel tree"
	cp -v "${kp}/fs/"*.c              "${KERNEL_DIR}/fs/"            2>/dev/null || true
	cp -v "${kp}/include/linux/"*.h   "${KERNEL_DIR}/include/linux/" 2>/dev/null || true

	# 2. Patch the kernel itself.
	local kernel_patch="${kp}/50_add_susfs_in_${branch}.patch"
	[ -f "$kernel_patch" ] || {
		# Fall back to whatever 50_* patch the branch actually ships.
		kernel_patch=$(find "$kp" -maxdepth 1 -name '50_add_susfs_in_*.patch' | head -n1)
	}
	[ -n "$kernel_patch" ] && [ -f "$kernel_patch" ] \
		|| die "no 50_add_susfs_in_*.patch found in ${kp}"

	( cd "$KERNEL_DIR" && apply_patch "$kernel_patch" 1 ) \
		|| die "the SUSFS kernel patch did not apply cleanly.
       This usually means SUSFS_BRANCH does not match your kernel. Detected
       kernel ${kver}, used branch '${branch}'."

	# 3. Patch the KernelSU side -- but only when the variant does not already
	#    ship SUSFS support. SukiSU-Ultra's 'builtin' branch, for instance,
	#    declares CONFIG_KSU_SUSFS itself; applying the patch on top conflicts.
	local ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}"
	local ksu_patch="${kp}/KernelSU/10_enable_susfs_for_ksu.patch"

	if susfs_is_bundled; then
		info "${KSU_NAME:-the selected variant} already bundles SUSFS at ref '${KSU_REF_RESOLVED:-}'; skipping 10_enable_susfs_for_ksu.patch"
	elif [ ! -d "$ksu_dir" ]; then
		warn "KernelSU directory ${ksu_dir} not found; skipping the KernelSU-side SUSFS patch"
	elif [ ! -f "$ksu_patch" ]; then
		warn "branch ${branch} ships no KernelSU/10_enable_susfs_for_ksu.patch; skipping"
	else
		( cd "$ksu_dir" && apply_patch "$ksu_patch" 1 ) || {
			warn "the KernelSU-side SUSFS patch did not apply."
			warn "susfs4ksu's non-GKI branches were last updated in early 2025 and still"
			warn "target the old flat KernelSU layout; modern forks have since moved to a"
			warn "modular kernel/ tree. Try a variant/ref whose layout matches, or a fork"
			warn "that bundles SUSFS itself (e.g. KSU_VARIANT=sukisu-ultra KSU_REF=builtin)."
			die "SUSFS integration failed"
		}
	fi

	# Record the SUSFS version for the build summary.
	local sv
	sv=$(sed -nE 's/.*SUSFS_VERSION[[:space:]]+"([^"]+)".*/\1/p' \
		"${KERNEL_DIR}/include/linux/susfs.h" 2>/dev/null | head -n1)
	export_env SUSFS_VERSION "${sv:-unknown}"
	export_env SUSFS_BRANCH_RESOLVED "$branch"
	ok "SUSFS ${sv:-?} applied from branch ${branch}"
	summary "| SUSFS | \`${sv:-unknown}\` (branch \`${branch}\`) |"
	endgroup
}

# Does the selected variant+ref already contain SUSFS?
susfs_is_bundled() {
	local bundled=${KSU_SUSFS_BUNDLED_REFS:--} ref=${KSU_REF_RESOLVED:-}
	[ "$bundled" = "-" ] && return 1
	local r
	for r in $bundled; do
		[ "$r" = "$ref" ] && return 0
	done
	# Fall back to inspecting the tree, which is authoritative.
	local ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}"
	[ -d "$ksu_dir" ] && grep -rqs 'CONFIG_KSU_SUSFS\|config KSU_SUSFS' "${ksu_dir}/kernel/Kconfig" 2>/dev/null
}

susfs_defconfig() {
	local defconfig=$1
	local ksu_dir="${KERNEL_DIR}/${KSU_DIR:-KernelSU}"

	# The SUSFS option set is NOT stable across branches, so it is discovered
	# from the Kconfig that was actually patched in rather than hardcoded.
	#
	# Concretely: the GKI branches ship SUSFS v2.x, which declares SUS_MAP and
	# has dropped the AUTO_ADD_*/SUS_OVERLAYFS/HAS_MAGIC_MOUNT knobs. The
	# non-GKI branches are still on v1.5.5 (last touched early 2025), which is
	# the exact opposite: it has the AUTO_ADD_* family and no SUS_MAP. A
	# hardcoded list is therefore wrong on one side or the other -- and wrong
	# in the silent direction, since an unknown symbol in a defconfig is simply
	# dropped, leaving the feature off with no warning.
	local syms
	syms=$(grep -rhoE '^[[:space:]]*config[[:space:]]+KSU_SUSFS[A-Z_]*' \
			"$ksu_dir" "${KERNEL_DIR}/fs/Kconfig" "${KERNEL_DIR}/drivers/kernelsu" 2>/dev/null \
		| awk '{print $2}' | sort -u)

	if [ -z "$syms" ]; then
		die "found no KSU_SUSFS Kconfig symbols to enable.
       The SUSFS sources are in the tree but nothing declares its options, so
       the feature would silently compile out and you would ship a kernel that
       looks patched but hides nothing. Check that the KernelSU-side patch
       applied, or pick a variant that bundles SUSFS."
	fi

	local s enabled=0
	for s in $syms; do
		case "$s" in
			# sus_su is the legacy in-kernel su backend, superseded by the
			# manager; overlayfs hiding conflicts with magic mount. Both are
			# off in the reference builds.
			KSU_SUSFS_SUS_SU | KSU_SUSFS_SUS_OVERLAYFS)
				kconf_disable "$defconfig" "CONFIG_${s}" ;;
			*)
				kconf_enable "$defconfig" "CONFIG_${s}"; enabled=$((enabled + 1)) ;;
		esac
	done
	ok "enabled ${enabled} SUSFS options discovered from Kconfig"
	debug "SUSFS symbols: $(printf '%s ' $syms)"
}

# =============================================================== path_umount

# path_umount() landed upstream in Linux 5.9. KernelSU uses it to unmount its
# own overlays before handing control to an app that is checking for root, so
# on older trees it has to be backported or module unmounting silently no-ops.
#
# The body below is upstream's, unchanged. It is inserted immediately before
# the comment that introduces the umount syscall, which puts it after
# do_umount() -- its only forward dependency -- in every tree from 4.9 to 5.4.
path_umount_apply() {
	local ns="${KERNEL_DIR}/fs/namespace.c"
	group "Backporting path_umount()"

	local kver
	kver=$(kernel_version "$KERNEL_DIR") || die "cannot read kernel version"

	if ver_ge "$kver" "5.9"; then
		info "kernel ${kver} already provides path_umount() upstream; nothing to do"
		endgroup; return 0
	fi
	[ -f "$ns" ] || die "fs/namespace.c not found"

	if grep -q '^int path_umount\|^static int path_umount' "$ns"; then
		info "path_umount() is already present in fs/namespace.c; nothing to do"
		endgroup; return 0
	fi

	local anchor='Now umount can handle mount points as well as block devices'
	grep -q "$anchor" "$ns" \
		|| die "could not find the insertion point in fs/namespace.c; patch this kernel manually"

	local snippet
	snippet=$(mktemp)
	# 'can_umount' is a separate helper upstream; guard it in case a partial
	# backport already added it.
	if ! grep -q 'static int can_umount' "$ns"; then
		cat >>"$snippet" <<'EOF'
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

EOF
	fi
	cat >>"$snippet" <<'EOF'
int path_umount(struct path *path, int flags)
{
	struct mount *mnt = real_mount(path->mnt);
	int ret;

	ret = can_umount(path, flags);
	if (!ret)
		ret = do_umount(mnt, flags);

	/* we mustn't call path_put() as that would clear mnt_expiry_mark */
	dput(path->dentry);
	mntput_no_expire(mnt);
	return ret;
}

EOF

	# Insert before the line *above* the anchor comment body, i.e. at the '/*'
	# that opens it.
	local lineno
	lineno=$(grep -n "$anchor" "$ns" | head -n1 | cut -d: -f1)
	# Walk back to the opening '/*' of that comment block.
	local start=$lineno
	while [ "$start" -gt 1 ] && ! sed -n "${start}p" "$ns" | grep -q '/\*'; do
		start=$((start - 1))
	done

	local tmp
	tmp=$(mktemp)
	head -n "$((start - 1))" "$ns" >"$tmp"
	cat "$snippet" >>"$tmp"
	tail -n "+${start}" "$ns" >>"$tmp"
	mv "$tmp" "$ns"
	rm -f "$snippet"

	grep -q '^int path_umount' "$ns" || die "path_umount() insertion failed"
	ok "path_umount() backported into fs/namespace.c (kernel ${kver})"
	summary "| path_umount | backported (kernel ${kver}) |"
	endgroup
}

# ============================================================== extra patches

SUKISU_PATCH_REPO=${SUKISU_PATCH_REPO:-https://github.com/ShirkNeko/SukiSU_patch.git}

# Clone the shared patch/tool repo once, on demand.
sukisu_patch_dir() {
	local dir="${WORKSPACE}/SukiSU_patch"
	if [ ! -d "$dir" ]; then
		retry 3 git clone -q --depth=1 "$SUKISU_PATCH_REPO" "$dir" \
			|| die "failed to clone ${SUKISU_PATCH_REPO}"
	fi
	printf '%s' "$dir"
}

# hide_stuff removes the most obvious KernelSU fingerprints from the build.
hide_stuff_apply() {
	group "Applying hide_stuff"
	local dir patch
	dir=$(sukisu_patch_dir)
	patch="${dir}/69_hide_stuff.patch"
	[ -f "$patch" ] || { warn "69_hide_stuff.patch not found in the patch repo; skipping"; endgroup; return 0; }
	( cd "$KERNEL_DIR" && apply_patch "$patch" 1 ) || warn "hide_stuff did not apply cleanly; continuing"
	endgroup
}

# Manual/syscall hook patches for pre-GKI trees, used when the fork expects the
# hooks to already exist in the kernel source rather than hooking via kprobes.
hooks_patch_apply() {
	local variant=${KSU_VARIANT:-none} kver
	kver=$(kernel_version "$KERNEL_DIR") || return 0

	group "Applying manual syscall hooks (kernel ${kver})"

	# ReSukiSU publishes scope-minimised hook patches keyed by kernel version.
	if [ "$variant" = "resukisu" ]; then
		local dir="${WORKSPACE}/ReSukiSU_Patches"
		[ -d "$dir" ] || retry 3 git clone -q --depth=1 \
			https://github.com/ReSukiSU/ReSukiSU_Patches.git "$dir" || true
		local p="${dir}/scope-minimized/kernel-${kver}.patch"
		if [ -f "$p" ]; then
			( cd "$KERNEL_DIR" && apply_patch "$p" 1 ) && { endgroup; return 0; }
		else
			info "ReSukiSU ships no scope-minimized patch for kernel ${kver}"
		fi
	fi

	# SukiSU's patch repo carries per-version hook patches too.
	if [ "$variant" = "sukisu-ultra" ]; then
		local dir p
		dir=$(sukisu_patch_dir)
		for p in "${dir}/${kver}/"*hook*.patch "${dir}/hooks/syscall_hooks.patch"; do
			[ -f "$p" ] || continue
			if ( cd "$KERNEL_DIR" && apply_patch "$p" 1 ); then endgroup; return 0; fi
		done
	fi

	# Fall back to the in-repo sed script, which is what this action shipped
	# historically and still works for the 4.9-5.4 KernelSU 0.9.x hook API.
	info "falling back to the bundled legacy hook script"
	( cd "$KERNEL_DIR" && bash "${REPO_ROOT}/patches/legacy_ksu_hooks.sh" )
	endgroup
}

# ======================================================================== KPM

# SukiSU-Ultra's Kernel Patch Module support needs a post-link step: the
# patch_linux tool rewrites the built Image and emits oImage.
kpm_patch_image() {
	local image=$1
	group "Applying KPM (patch_linux)"
	local dir tool
	dir=$(sukisu_patch_dir)
	tool="${dir}/kpm/patch_linux"
	[ -f "$tool" ] || die "kpm/patch_linux not found in ${SUKISU_PATCH_REPO}"
	chmod +x "$tool"
	( cd "$(dirname "$image")" && "$tool" "$(basename "$image")" ) \
		|| die "patch_linux failed"
	local out
	out="$(dirname "$image")/oImage"
	[ -f "$out" ] || die "patch_linux did not produce oImage"
	mv -f "$out" "$image"
	ok "KPM applied to $(basename "$image")"
	summary "| KPM | applied |"
	endgroup
}

# --------------------------------------------------------------------- main ---

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
	case "${1:-all}" in
		susfs)        susfs_apply ;;
		path_umount)  path_umount_apply ;;
		hide_stuff)   hide_stuff_apply ;;
		hooks)        hooks_patch_apply ;;
		kpm)          kpm_patch_image "$2" ;;
		all)
			# mido + SukiSU-Nova builtin uses a single, tree-specific patch:
			# path_umount + SUSFS v2.4.0 + the inline hooks that go with it.
			# The generic flow below would otherwise apply stale SUSFS 1.5.5
			# and the old KernelSU hook script, so skip it for this profile.
			if [ -f "$AKERSHUS_SUSFS_PATCH" ] && \
			   [ "${KERNEL_CONFIG:-}" = "vendor/zte/akershus_defconfig" ] && \
			   [ "${KSU_VARIANT:-none}" = "sukisu-ultra" ] && \
			   is_true "${ENABLE_SUSFS:-false}"; then
				akershus_susfs_patch_apply
			elif [ -f "$MIDO_SUSFS_PATCH" ] && \
			   [ "${KERNEL_CONFIG:-}" = "mido_defconfig" ] && \
			   [ "${KSU_VARIANT:-none}" = "sukisu-ultra" ] && \
			   is_true "${ENABLE_SUSFS:-false}"; then
				mido_susfs_patch_apply
			else
				# Order matters and this is the tested one (4.19 + SukiSU builtin
				# + SUSFS 1.5.5, no rejects):
				#   path_umount and the hook patches both key off textual anchors
				#   in files that SUSFS later rewrites, so they go first.
				if is_true "${ENABLE_PATH_UMOUNT:-false}"; then path_umount_apply; fi

				# Driven by the *resolved* hook mode, not the raw setting, so that
				# KSU_HOOK_MODE=auto on a pre-GKI kernel still gets its hooks
				# patched in rather than only getting the Kconfig symbol set.
				if [ "${KSU_VARIANT:-none}" != "none" ] &&
				   [ "${KSU_HOOK_MODE_RESOLVED:-}" = "manual" ]; then
					hooks_patch_apply
				fi

				if is_true "${ENABLE_SUSFS:-false}";      then susfs_apply;      fi
				if is_true "${ENABLE_HIDE_STUFF:-false}"; then hide_stuff_apply; fi
			fi
			;;
		*) die "unknown patch step '$1'" ;;
	esac
fi



# Akershus only: Linux stable LPM trie for Android 16 network maps.
if [[ "${BASH_SOURCE[0]}" == "$0" && "${1:-}" == all && "${KERNEL_CONFIG:-}" == vendor/zte/akershus_defconfig ]]; then
    (
        cd "$KERNEL_DIR"
        curl -fsSL --retry 3 https://raw.githubusercontent.com/gregkh/linux/linux-4.19.y/kernel/bpf/lpm_trie.c -o kernel/bpf/lpm_trie.c
        echo '058cae425949550ff15f9d7d4252d78e7d3acd13249a58958c6f3a823a4fcb40  kernel/bpf/lpm_trie.c' | sha256sum -c -
        python3 - <<'PY'
from pathlib import Path
import re
h = Path('include/uapi/linux/bpf.h')
s = h.read_text()
anchor = 'BPF_MAP_TYPE_CGROUP_ARRAY,\n};'
assert anchor in s and 'BPF_MAP_TYPE_LPM_TRIE' not in s
h.write_text(s.replace(anchor, '''BPF_MAP_TYPE_CGROUP_ARRAY,
    BPF_MAP_TYPE_LPM_TRIE = 11,
};

struct bpf_lpm_trie_key {
    __u32 prefixlen;
    __u8 data[0];
};''', 1))
p = Path('kernel/bpf/lpm_trie.c')
s = p.read_text()
s = re.sub(r'#include <(?:uapi/)?linux/btf.h>\n', '', s)
s = re.sub(r'static int trie_check_btf\(.*?\n\}\n', '', s, flags=re.S)
s = re.sub(r'\s*\.map_check_btf = trie_check_btf,', '', s)
s = re.sub(r'#define LPM_CREATE_FLAG_MASK.*?\n\n', '#define LPM_CREATE_FLAG_MASK BPF_F_NO_PREALLOC\n\n', s, flags=re.S)
s = s.replace('trie->map.numa_node', 'NUMA_NO_NODE')
s = s.replace('bpf_map_init_from_attr(&trie->map, attr);', '\n\t'.join('trie->map.%s = attr->%s;' % (f,f) for f in ['map_type','key_size','value_size','max_entries','map_flags']))
s = s.replace('const struct bpf_map_ops trie_map_ops', 'static const struct bpf_map_ops trie_map_ops')
assert 'bpf_map_init_from_attr' not in s and 'trie_check_btf' not in s and 'BPF_F_NUMA_NODE' not in s
p.write_text(s + '''
static struct bpf_map_type_list lpm_type __read_mostly = {
    .ops = &trie_map_ops,
    .type = BPF_MAP_TYPE_LPM_TRIE,
};
static int __init register_lpm_map(void)
{
    bpf_register_map_type(&lpm_type);
    return 0;
}
late_initcall(register_lpm_map);
''')
with open('kernel/bpf/Makefile','a') as f:
    f.write('\nobj-$(CONFIG_BPF_SYSCALL) += lpm_trie.o\n')
PY
    )
fi

# Akershus OS3: expose BPF_FUNC_skb_load_bytes to SOCKET_FILTER (Android 16 netd uses it).
if [[ "${BASH_SOURCE[0]}" == "$0" && "${1:-}" == all && "${KERNEL_CONFIG:-}" == vendor/zte/akershus_defconfig ]]; then
    (
        cd "$KERNEL_DIR"
        python3 - <<'PY'
from pathlib import Path
p = Path('net/core/filter.c')
s = p.read_text()
i = s.index('sk_filter_func_proto(enum bpf_func_id func_id)')
j = s.index('tc_cls_act_func_proto(enum bpf_func_id func_id)', i)
seg = s[i:j]
if 'BPF_FUNC_skb_load_bytes' not in seg:
    assert 'BPF_FUNC_get_socket_uid' in seg and 'default:' in seg
    seg = seg.replace('default:', 'case BPF_FUNC_skb_load_bytes:\n\t\treturn &bpf_skb_load_bytes_proto;\n\tdefault:', 1)
    s = s[:i] + seg + s[j:]
    p.write_text(s)
    print('patched sk_filter_func_proto: +BPF_FUNC_skb_load_bytes')
else:
    print('sk_filter_func_proto already has skb_load_bytes')
PY
    )
fi
