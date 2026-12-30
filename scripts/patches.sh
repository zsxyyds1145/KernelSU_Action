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

# Akershus OS3: millet (Xiaomi app freezer backend) 4.9 port - phase 1: netlink core + handshake.
if [[ "${BASH_SOURCE[0]}" == "$0" && "${1:-}" == all && "${KERNEL_CONFIG:-}" == vendor/zte/akershus_defconfig ]]; then
    (
        cd "$KERNEL_DIR"
        mkdir -p drivers/millet
        cat > drivers/millet/millet.h <<'MILLET_EOF'
/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef _MILLET_H_
#define _MILLET_H_

#include <linux/types.h>
#include <linux/ktime.h>
#include <linux/timekeeping.h>
#include <linux/string.h>
#include <linux/sched.h>

#ifndef CONFIG_MILLET_NETLINK_PROTO
#define CONFIG_MILLET_NETLINK_PROTO 31
#endif

#define NETLINK_MILLET		CONFIG_MILLET_NETLINK_PROTO
#define MILLET_KERNEL_ID	0x12341234ULL
#define MILLET_USER_ID		0xabcddcbaULL

#define MILLET_PRI_USER_LEN	6
#define MILLET_PRI_KERN_LEN	7

enum millet_type {
	O_TYPE = 0,
	SIG_TYPE = 1,
	BINDER_TYPE = 2,
	BINDER_ST_TYPE = 3,
	MEM_TYPE = 4,
	PKG_TYPE = 5,
	HANDSHK_TYPE = 6,
	MILLET_TYPES_NUM = 7,
};

enum millet_msg_type {
	O_MSG = 0,
	LOOPBACK_MSG = 1,
	MSG_TO_USER = 2,
	MSG_TO_KERN = 3,
	MSG_TYPE_MAX = 4,
};

enum millet_binder_stat {
	BINDER_IN_IDLE = 0,
	BINDER_IN_BUSY = 1,
	BINDER_THREAD_IN_BUSY = 2,
	BINDER_PROC_IN_BUSY = 3,
	BINDER_IN_TRANSACTION = 4,
};

enum millet_pkg_cmd {
	PKG_CMD_ADD_UID = 1,
	PKG_CMD_DEL_UID = 2,
	PKG_CMD_CLEAR_ALL_UID = 3,
};

struct millet_userconf {
	u32 owner;
	u32 msg_type;
	u64 src_port;
	u64 dest_port;
	u64 pri[MILLET_PRI_USER_LEN];
	union {
		struct {
			u32 cmd;
			u32 uid;
		} pkg;
		struct {
			u32 uid;
			u32 reserved;
		} binder_st;
		u64 raw;
	} mod;
};

struct millet_msg {
	u32 type;
	u32 owner;
	u32 msg_type;
	u32 pad0;
	u64 src_port;
	u64 dest_port;
	u32 uid;
	u32 pad1;
	s64 tv_sec;
	s64 tv_nsec;
	u64 pri[MILLET_PRI_KERN_LEN];
	union {
		struct {
			u64 pad;
			s32 killed_pid;
			u32 reserved;
		} k_sig;
		struct {
			u64 pad;
			u32 caller_uid;
			s32 caller_pid;
			s32 caller_tid;
			s32 dst_pid;
			u8 is_oneway;
			u8 pad2[3];
			u32 code;
		} k_binder;
		struct {
			s32 pid;
			s32 tid;
			u32 reason;
			u32 reserved;
		} k_binder_stat;
		u8 raw[32];
	} mod;
};

typedef void (*millet_recv_fn_t)(const struct millet_userconf *uc, u32 src_pid);

/* implemented in kernel/cgroup_freezer.c for the 4.9 port */
extern bool cgroup_task_frozen(struct task_struct *task);

static inline bool millet_is_task_frozen(struct task_struct *task)
{
	if (!task)
		return false;
	return cgroup_task_frozen(task);
}

static inline void millet_fill_common(struct millet_msg *msg,
				      enum millet_type type,
				      enum millet_type owner,
				      enum millet_msg_type msg_type,
				      u32 uid)
{
	struct timespec64 ts;

	memset(msg, 0, sizeof(*msg));
	ktime_get_ts64(&ts);
	msg->type = type;
	msg->owner = owner;
	msg->msg_type = msg_type;
	msg->src_port = MILLET_KERNEL_ID;
	msg->dest_port = MILLET_USER_ID;
	msg->uid = uid;
	msg->tv_sec = ts.tv_sec;
	msg->tv_nsec = ts.tv_nsec;
}

int millet_register_recv_hook(enum millet_type type, millet_recv_fn_t fn);
void millet_unregister_recv_hook(enum millet_type type);
int millet_sendmsg(const struct millet_msg *msg);
u32 millet_get_portid(enum millet_type owner);
enum millet_type millet_get_any_active_owner(void);

int millet_binder_init(void);
void millet_binder_exit(void);
int millet_sig_init(void);
void millet_sig_exit(void);
int millet_pkg_init(void);
void millet_pkg_exit(void);
int millet_hs_init(void);
void millet_hs_exit(void);
void millet_hs_notify_online(void);

unsigned int millet_pkg_concerned_count(void);

#ifdef CONFIG_MILLET_DEBUG
#define millet_dbg(fmt, ...) pr_info("millet: " fmt, ##__VA_ARGS__)
#else
#define millet_dbg(fmt, ...) no_printk("millet: " fmt, ##__VA_ARGS__)
#endif

#endif
MILLET_EOF
        cat > drivers/millet/millet_core.c <<'MILLET_EOF'
// SPDX-License-Identifier: GPL-2.0-only
/* 4.9 port of Xiaomi HyperOS millet netlink core (from cmillet clean-room ABI) */
#include <linux/atomic.h>
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/netlink.h>
#include <linux/proc_fs.h>
#include <linux/seq_file.h>
#include <linux/skbuff.h>
#include <linux/spinlock.h>
#include <linux/stddef.h>
#include <linux/workqueue.h>
#include <net/net_namespace.h>
#include <net/sock.h>

#include "millet.h"

#define MILLET_TX_RING_SIZE	256
#define MILLET_TX_RING_MASK	(MILLET_TX_RING_SIZE - 1)

static struct sock *millet_nl_sk;
static atomic_t millet_portids[MILLET_TYPES_NUM];
static millet_recv_fn_t millet_recv_hooks[MILLET_TYPES_NUM];
static DEFINE_SPINLOCK(millet_hook_lock);

static struct millet_msg millet_tx_ring[MILLET_TX_RING_SIZE];
static unsigned int millet_tx_head;
static unsigned int millet_tx_tail;
static DEFINE_RAW_SPINLOCK(millet_tx_lock);

static atomic64_t stat_tx_sent[MILLET_TYPES_NUM];
static atomic64_t stat_tx_drop;
static atomic64_t stat_rx_loopback;
static atomic64_t stat_rx_cmd;
static atomic64_t stat_nl_err;

static void millet_tx_work_fn(struct work_struct *work);
static DECLARE_WORK(millet_tx_work, millet_tx_work_fn);

static bool millet_valid_type(enum millet_type type)
{
	return type > O_TYPE && type < MILLET_TYPES_NUM;
}

int millet_register_recv_hook(enum millet_type type, millet_recv_fn_t fn)
{
	unsigned long flags;

	if (!millet_valid_type(type))
		return -EINVAL;

	spin_lock_irqsave(&millet_hook_lock, flags);
	millet_recv_hooks[type] = fn;
	spin_unlock_irqrestore(&millet_hook_lock, flags);
	return 0;
}

void millet_unregister_recv_hook(enum millet_type type)
{
	unsigned long flags;

	if (!millet_valid_type(type))
		return;

	spin_lock_irqsave(&millet_hook_lock, flags);
	millet_recv_hooks[type] = NULL;
	spin_unlock_irqrestore(&millet_hook_lock, flags);
}

u32 millet_get_portid(enum millet_type owner)
{
	if (!millet_valid_type(owner))
		return 0;
	return (u32)atomic_read(&millet_portids[owner]);
}

enum millet_type millet_get_any_active_owner(void)
{
	static const enum millet_type pref[] = { PKG_TYPE, BINDER_TYPE, SIG_TYPE };
	int i;

	for (i = 0; i < ARRAY_SIZE(pref); i++) {
		if (millet_get_portid(pref[i]) != 0)
			return pref[i];
	}
	return O_TYPE;
}

static int millet_nl_unicast_now(const struct millet_msg *msg, u32 portid)
{
	struct sk_buff *skb;
	struct nlmsghdr *nlh;
	struct sock *sk = READ_ONCE(millet_nl_sk);
	int ret;

	if (!sk || !portid)
		return -ENOTCONN;

	skb = nlmsg_new(sizeof(*msg), GFP_KERNEL);
	if (!skb)
		return -ENOMEM;

	nlh = nlmsg_put(skb, 0, 0, NLMSG_DONE, sizeof(*msg), 0);
	if (!nlh) {
		kfree_skb(skb);
		return -EMSGSIZE;
	}

	memcpy(nlmsg_data(nlh), msg, sizeof(*msg));
	ret = netlink_unicast(sk, skb, portid, MSG_DONTWAIT);
	if (ret < 0) {
		atomic64_inc(&stat_nl_err);
		if (ret == -ECONNREFUSED) {
			if (millet_valid_type(msg->owner))
				atomic_cmpxchg(&millet_portids[msg->owner], portid, 0);
		}
		return ret;
	}

	if (millet_valid_type(msg->type))
		atomic64_inc(&stat_tx_sent[msg->type]);
	return 0;
}

static void millet_tx_work_fn(struct work_struct *work)
{
	struct millet_msg msg;
	unsigned long flags;
	bool has_msg;
	u32 portid;

	for (;;) {
		raw_spin_lock_irqsave(&millet_tx_lock, flags);
		if (millet_tx_head != millet_tx_tail) {
			msg = millet_tx_ring[millet_tx_tail & MILLET_TX_RING_MASK];
			millet_tx_tail++;
			has_msg = true;
		} else {
			has_msg = false;
		}
		raw_spin_unlock_irqrestore(&millet_tx_lock, flags);

		if (!has_msg)
			break;

		portid = millet_get_portid(msg.owner);
		if (!portid)
			continue;

		millet_nl_unicast_now(&msg, portid);
	}
}

int millet_sendmsg(const struct millet_msg *msg)
{
	unsigned long flags;

	if (!msg || !millet_valid_type(msg->type) || !millet_valid_type(msg->owner))
		return -EINVAL;

	if (!millet_get_portid(msg->owner))
		return -ENOTCONN;

	raw_spin_lock_irqsave(&millet_tx_lock, flags);
	if ((millet_tx_head - millet_tx_tail) >= MILLET_TX_RING_SIZE) {
		raw_spin_unlock_irqrestore(&millet_tx_lock, flags);
		atomic64_inc(&stat_tx_drop);
		return -ENOBUFS;
	}
	millet_tx_ring[millet_tx_head & MILLET_TX_RING_MASK] = *msg;
	millet_tx_head++;
	raw_spin_unlock_irqrestore(&millet_tx_lock, flags);

	queue_work(system_highpri_wq, &millet_tx_work);
	return 0;
}

static void millet_handle_loopback(enum millet_type owner, u32 src_pid)
{
	struct millet_msg reply;

	atomic_set(&millet_portids[owner], (int)src_pid);
	atomic64_inc(&stat_rx_loopback);
	millet_dbg("loopback registered owner=%d pid=%u\n", owner, src_pid);

	millet_fill_common(&reply, owner, owner, LOOPBACK_MSG, 0);
	millet_nl_unicast_now(&reply, src_pid);

	if (millet_get_portid(SIG_TYPE) &&
	    millet_get_portid(BINDER_TYPE) &&
	    millet_get_portid(PKG_TYPE))
		millet_hs_notify_online();
}

static void millet_nl_recv(struct sk_buff *skb)
{
	struct nlmsghdr *nlh;
	struct millet_userconf uc;
	millet_recv_fn_t fn = NULL;
	unsigned long flags;

	if (!skb || skb->len < nlmsg_total_size(sizeof(uc)))
		return;

	nlh = nlmsg_hdr(skb);
	if (nlmsg_len(nlh) < sizeof(uc))
		return;

	memcpy(&uc, nlmsg_data(nlh), sizeof(uc));

	if (uc.src_port != MILLET_USER_ID || uc.dest_port != MILLET_KERNEL_ID) {
		millet_dbg("bad port magic src=0x%llx dst=0x%llx\n",
			   uc.src_port, uc.dest_port);
		return;
	}

	if (!millet_valid_type(uc.owner))
		return;

	if (uc.msg_type == LOOPBACK_MSG) {
		millet_handle_loopback(uc.owner, nlh->nlmsg_pid);
		return;
	}

	if (uc.msg_type == MSG_TO_KERN) {
		atomic64_inc(&stat_rx_cmd);
		spin_lock_irqsave(&millet_hook_lock, flags);
		fn = millet_recv_hooks[uc.owner];
		spin_unlock_irqrestore(&millet_hook_lock, flags);

		if (fn)
			fn(&uc, nlh->nlmsg_pid);
		return;
	}
}

static int millet_stat_show(struct seq_file *m, void *v)
{
	static const char *const names[MILLET_TYPES_NUM] = {
		"NONE", "SIG", "BINDER", "BINDER_STAT", "MEM", "PKG", "HANDSHK"
	};
	int i;

	seq_printf(m, "millet_netlink_proto: %d\n", NETLINK_MILLET);
	seq_printf(m, "rx_loopback: %lld\n", atomic64_read(&stat_rx_loopback));
	seq_printf(m, "rx_cmd: %lld\n", atomic64_read(&stat_rx_cmd));
	seq_printf(m, "tx_drop: %lld\n", atomic64_read(&stat_tx_drop));
	seq_printf(m, "nl_err: %lld\n", atomic64_read(&stat_nl_err));
	seq_printf(m, "concerned_uids: %u\n", millet_pkg_concerned_count());
	for (i = 1; i < MILLET_TYPES_NUM; i++) {
		seq_printf(m, "type[%d:%-11s] portid=%-8u tx_sent=%lld\n",
			   i, names[i], millet_get_portid(i),
			   atomic64_read(&stat_tx_sent[i]));
	}
	return 0;
}

static int millet_stat_open(struct inode *inode, struct file *file)
{
	return single_open(file, millet_stat_show, NULL);
}

static const struct file_operations millet_stat_fops = {
	.open		= millet_stat_open,
	.read		= seq_read,
	.llseek		= seq_lseek,
	.release	= single_release,
};

static int __init millet_init(void)
{
	struct netlink_kernel_cfg cfg = {
		.input = millet_nl_recv,
	};
	int ret;

	BUILD_BUG_ON(sizeof(struct millet_userconf) != 80);
	BUILD_BUG_ON(sizeof(struct millet_msg) != 144);

	millet_nl_sk = netlink_kernel_create(&init_net, NETLINK_MILLET, &cfg);
	if (!millet_nl_sk) {
		pr_err("millet: failed to create netlink socket proto=%d\n",
		       NETLINK_MILLET);
		return -ENOMEM;
	}

	ret = millet_hs_init();
	if (ret)
		pr_warn("millet: hs init failed: %d\n", ret);

	ret = millet_pkg_init();
	if (ret)
		pr_warn("millet: pkg init failed: %d\n", ret);

	proc_create("millet_stat", 0444, NULL, &millet_stat_fops);

	pr_info("millet: 4.9 port initialized (netlink proto=%d)\n", NETLINK_MILLET);
	return 0;
}
late_initcall(millet_init);
MILLET_EOF
        cat > drivers/millet/millet_hs.c <<'MILLET_EOF'
// SPDX-License-Identifier: GPL-2.0-only
#include <linux/workqueue.h>
#include <linux/jiffies.h>

#include "millet.h"

static void millet_hs_send(void)
{
	struct millet_msg msg;
	enum millet_type owner = millet_get_any_active_owner();

	if (owner == O_TYPE)
		return;

	millet_fill_common(&msg, HANDSHK_TYPE, owner, MSG_TO_USER, 0);
	millet_sendmsg(&msg);
}

static void millet_hs_online_work_fn(struct work_struct *work)
{
	millet_hs_send();
}

static DECLARE_DELAYED_WORK(millet_hs_online_work, millet_hs_online_work_fn);

void millet_hs_notify_online(void)
{
	mod_delayed_work(system_wq, &millet_hs_online_work,
			 msecs_to_jiffies(2000));
}

static void millet_hs_recv(const struct millet_userconf *uc, u32 src_pid)
{
	millet_dbg("hs recv loop_once from pid=%u\n", src_pid);
	millet_hs_send();
}

int millet_hs_init(void)
{
	return millet_register_recv_hook(HANDSHK_TYPE, millet_hs_recv);
}

void millet_hs_exit(void)
{
	cancel_delayed_work_sync(&millet_hs_online_work);
	millet_unregister_recv_hook(HANDSHK_TYPE);
}
MILLET_EOF
        cat > drivers/millet/millet_pkg.c <<'MILLET_EOF'
// SPDX-License-Identifier: GPL-2.0-only
/* 4.9 millet pkg module: concerned-uid list only (netfilter wakeup is phase 2) */
#include <linux/atomic.h>
#include <linux/jiffies.h>
#include <linux/spinlock.h>
#include <linux/uidgid.h>

#include "millet.h"

#define MILLET_MAX_CONCERNED_UIDS	256
#define MILLET_PKG_RATELIMIT_MS		1000

struct millet_uid_entry {
	u32 uid;
	unsigned long last_report_jiffies;
};

static struct millet_uid_entry concerned_uids[MILLET_MAX_CONCERNED_UIDS];
static unsigned int concerned_count;
static atomic_t concerned_count_fast = ATOMIC_INIT(0);
static DEFINE_SPINLOCK(concerned_lock);

unsigned int millet_pkg_concerned_count(void)
{
	return (unsigned int)atomic_read(&concerned_count_fast);
}

static void millet_pkg_add_uid(u32 uid)
{
	unsigned long flags;
	unsigned int i;

	if (uid < 10000)
		return;

	spin_lock_irqsave(&concerned_lock, flags);
	for (i = 0; i < concerned_count; i++) {
		if (concerned_uids[i].uid == uid) {
			concerned_uids[i].last_report_jiffies = 0;
			spin_unlock_irqrestore(&concerned_lock, flags);
			return;
		}
	}
	if (concerned_count < MILLET_MAX_CONCERNED_UIDS) {
		concerned_uids[concerned_count].uid = uid;
		concerned_uids[concerned_count].last_report_jiffies = 0;
		concerned_count++;
		atomic_set(&concerned_count_fast, (int)concerned_count);
	}
	spin_unlock_irqrestore(&concerned_lock, flags);
	millet_dbg("pkg add uid=%u (total=%u)\n", uid, millet_pkg_concerned_count());
}

static void millet_pkg_del_uid(u32 uid)
{
	unsigned long flags;
	unsigned int i;

	spin_lock_irqsave(&concerned_lock, flags);
	for (i = 0; i < concerned_count; i++) {
		if (concerned_uids[i].uid == uid) {
			concerned_count--;
			if (i < concerned_count)
				concerned_uids[i] = concerned_uids[concerned_count];
			atomic_set(&concerned_count_fast, (int)concerned_count);
			break;
		}
	}
	spin_unlock_irqrestore(&concerned_lock, flags);
	millet_dbg("pkg del uid=%u (total=%u)\n", uid, millet_pkg_concerned_count());
}

static void millet_pkg_clear_uids(void)
{
	unsigned long flags;

	spin_lock_irqsave(&concerned_lock, flags);
	concerned_count = 0;
	atomic_set(&concerned_count_fast, 0);
	spin_unlock_irqrestore(&concerned_lock, flags);
	millet_dbg("pkg clear all uids\n");
}

static void millet_pkg_recv(const struct millet_userconf *uc, u32 src_pid)
{
	switch (uc->mod.pkg.cmd) {
	case PKG_CMD_ADD_UID:
		millet_pkg_add_uid(uc->mod.pkg.uid);
		break;
	case PKG_CMD_DEL_UID:
		millet_pkg_del_uid(uc->mod.pkg.uid);
		break;
	case PKG_CMD_CLEAR_ALL_UID:
		millet_pkg_clear_uids();
		break;
	default:
		millet_dbg("pkg ignored cmd=%u arg=%u\n",
			   uc->mod.pkg.cmd, uc->mod.pkg.uid);
		break;
	}
}

int millet_pkg_init(void)
{
	return millet_register_recv_hook(PKG_TYPE, millet_pkg_recv);
}

void millet_pkg_exit(void)
{
	millet_unregister_recv_hook(PKG_TYPE);
}
MILLET_EOF
        printf 'obj-y += millet_core.o millet_hs.o millet_pkg.o\n' > drivers/millet/Makefile
        grep -q 'millet/' drivers/Makefile || printf '\nobj-y += millet/\n' >> drivers/Makefile
        echo 'millet 4.9 port (phase 1) installed'
    )
fi

# Akershus OS3: millet netlink proto 31 conflicts with RMNET_NETLINK_PROTO (rmnet_data, 4.9) -> use 29
if [[ "${BASH_SOURCE[0]}" == "$0" && "${1:-}" == all && "${KERNEL_CONFIG:-}" == vendor/zte/akershus_defconfig ]]; then
    (
        cd "$KERNEL_DIR"
        sed -i 's/#define CONFIG_MILLET_NETLINK_PROTO 31/#define CONFIG_MILLET_NETLINK_PROTO 29/' drivers/millet/millet.h
        grep -n 'CONFIG_MILLET_NETLINK_PROTO' drivers/millet/millet.h
    )
fi

# Akershus OS3: AOD-phase double-tap support in synaptics_zte_2.7 touch driver.
# During DOZE_AOD the display stays ON so the driver is not suspended and the
# suspend-path wake gesture is inactive.  A userspace helper (97-aod-gesture.sh)
# toggles /proc/touchscreen/aod_active from DozeMachine logs; when active the
# driver detects a double tap from normal touch events and emits KEY_WAKEUP.
if [[ "${BASH_SOURCE[0]}" == "$0" && "${1:-}" == all && "${KERNEL_CONFIG:-}" == vendor/zte/akershus_defconfig ]]; then
    (
        cd "$KERNEL_DIR"
        python3 - <<'PY'
from pathlib import Path
p = Path('drivers/input/touchscreen/synaptics_zte_2.7/synaptics_dsx_core.c')
s = p.read_text()

if 'syna_aod_active' not in s:
    inc = '#include <linux/kernel.h>\n'
    assert inc in s
    if '#include <linux/jiffies.h>' not in s:
        s = s.replace(inc, inc + '#include <linux/jiffies.h>\n', 1)

    anchor = 'static bool syna_wake_gesture_flag = false;\n'
    assert anchor in s
    s = s.replace(anchor, anchor +
        'static bool syna_aod_active;\n'
        'static unsigned long syna_aod_down_jiffies;\n'
        'static unsigned long syna_aod_up_jiffies;\n', 1)

    ife = 'static int synaptics_rmi4_f12_abs_report(struct synaptics_rmi4_data *rmi4_data,'
    helper = '''static void syna_aod_tap_report(struct synaptics_rmi4_data *rmi4_data, int fingers)
{
	unsigned long now = jiffies;

	if (!syna_aod_active) {
		syna_aod_up_jiffies = 0;
		return;
	}
	/* same finger-up may be reported through two paths: debounce */
	if (syna_aod_up_jiffies &&
	    time_before(now, syna_aod_up_jiffies + msecs_to_jiffies(60)))
		return;

	if (syna_aod_down_jiffies &&
	    time_before(now, syna_aod_down_jiffies + msecs_to_jiffies(400)) &&
	    fingers <= 1) {
		if (syna_aod_up_jiffies &&
		    time_before(now, syna_aod_up_jiffies + msecs_to_jiffies(450))) {
			syna_aod_up_jiffies = 0;
			syna_aod_down_jiffies = 0;
			pr_notice("%s: AOD double tap detected -> KEY_WAKEUP\\n", __func__);
			input_report_key(rmi4_data->input_dev, KEY_WAKEUP, 1);
			input_sync(rmi4_data->input_dev);
			input_report_key(rmi4_data->input_dev, KEY_WAKEUP, 0);
			input_sync(rmi4_data->input_dev);
			return;
		}
		syna_aod_up_jiffies = now;
		return;
	}
	syna_aod_up_jiffies = 0;
}

'''
    assert ife in s
    s = s.replace(ife, helper + ife, 1)

    td_old = '\t\tif ((!finger_presence) && (finger == 0))\n\t\t\tpr_notice("%s : touch down[%u,%u]\\n", __func__, x, y);\n'
    td_new = ('\t\tif ((!finger_presence) && (finger == 0)) {\n'
              '\t\t\tpr_notice("%s : touch down[%u,%u]\\n", __func__, x, y);\n'
              '\t\t\tif (syna_aod_active)\n'
              '\t\t\t\tsyna_aod_down_jiffies = jiffies;\n'
              '\t\t}\n')
    assert td_old in s
    s = s.replace(td_old, td_new, 1)

    tu_old = '\tif (touch_count == 0) {\n\t\tfinger_presence = 0;\n\t\tpr_notice("%s : touch up: max_num: %d\\n", __func__, max_touch_num);\n\t\tmax_touch_num = 0;\n'
    tu_new = ('\tif (touch_count == 0) {\n\t\tfinger_presence = 0;\n'
              '\t\tpr_notice("%s : touch up: max_num: %d\\n", __func__, max_touch_num);\n'
              '\t\tsyna_aod_tap_report(rmi4_data, max_touch_num);\n'
              '\t\tmax_touch_num = 0;\n')
    assert tu_old in s
    s = s.replace(tu_old, tu_new, 1)

    ep_old = '\tif (!fingers_to_process) {\n\t\tsynaptics_rmi4_free_fingers(rmi4_data);\n\t\tfinger_presence = 0;\n\t\tstylus_presence = 0;\n\t\treturn 0;\n\t}\n'
    ep_new = ('\tif (!fingers_to_process) {\n\t\tsynaptics_rmi4_free_fingers(rmi4_data);\n'
              '\t\tfinger_presence = 0;\n\t\tstylus_presence = 0;\n'
              '\t\tsyna_aod_tap_report(rmi4_data, 1);\n\t\treturn 0;\n\t}\n')
    assert ep_old in s
    s = s.replace(ep_old, ep_new, 1)

    wg_end = '\tpr_notice("%s: rmi4_data->enable_wakeup_gesture=%d\\n",\n\t\t__func__, rmi4_data->enable_wakeup_gesture);\n\n\treturn count;\n}\n'
    aodfns = wg_end + '''
static ssize_t synaptics_rmi4_aod_active_read(struct file *file,
					 char __user *buffer, size_t size, loff_t *ppos)
{
	char data_buf[16];
	int count;

	if (*ppos)
		return 0;
	count = snprintf(data_buf, sizeof(data_buf), "%d\\n", syna_aod_active ? 1 : 0);
	if (copy_to_user(buffer, data_buf, count))
		return -EINVAL;
	*ppos += count;
	return count;
}

static ssize_t synaptics_rmi4_aod_active_write(struct file *file,
				const char __user *buffer, size_t count, loff_t *pos)
{
	char data_buf[16] = {0};
	unsigned int input;

	if (count >= sizeof(data_buf))
		count = sizeof(data_buf) - 1;
	if (copy_from_user(data_buf, buffer, count))
		return -EFAULT;
	if (kstrtouint(data_buf, 0, &input))
		return -EINVAL;
	syna_aod_active = (input > 0);
	if (!syna_aod_active) {
		syna_aod_down_jiffies = 0;
		syna_aod_up_jiffies = 0;
	}
	pr_notice("%s: aod_active=%d\\n", __func__, syna_aod_active);
	return count;
}
'''
    assert s.count(wg_end) == 1
    s = s.replace(wg_end, aodfns, 1)

    fops_old = 'static const struct file_operations  proc_ops_wake_gesture = {\n\t   .owner = THIS_MODULE,\n\t.read = synaptics_rmi4_wake_gesture_read,\n\t.write = synaptics_rmi4_wake_gesture_write,\n};\n'
    fops_new = fops_old + '''
static const struct file_operations proc_ops_aod_active = {
	.owner = THIS_MODULE,
	.read = synaptics_rmi4_aod_active_read,
	.write = synaptics_rmi4_aod_active_write,
};
'''
    assert fops_old in s
    s = s.replace(fops_old, fops_new, 1)

    pc_old = '\trefresh = proc_create("wake_gesture", 0664, dir, &proc_ops_wake_gesture);\n\tif (refresh == NULL)\n\t\tpr_notice("proc_create wake_gesture failed!\\n");\n'
    pc_new = pc_old + '''
	refresh = proc_create("aod_active", 0664, dir, &proc_ops_aod_active);
	if (refresh == NULL)
		pr_notice("proc_create aod_active failed!\\n");
'''
    assert pc_old in s
    s = s.replace(pc_old, pc_new, 1)

    p.write_text(s)
    print('patched synaptics_zte_2.7: aod-phase double tap support')
else:
    print('synaptics aod_active patch already applied')
PY
    )
fi

# Akershus OS3: millet thaw hooks (binder transaction + wakeup signal events) - stage 3
# The millet userspace monitor needs these events so Greeze can thaw (wake) a frozen app.
if [[ "${BASH_SOURCE[0]}" == "$0" && "${1:-}" == all && "${KERNEL_CONFIG:-}" == vendor/zte/akershus_defconfig ]]; then
    (
        cd "$KERNEL_DIR"
        cat > drivers/millet/millet_ev.c <<'MILLET_EOF'
// SPDX-License-Identifier: GPL-2.0-only
/*
 * millet event hooks for the 4.9 port: notify the Xiaomi millet monitor when
 * a binder transaction or a wakeup signal targets an app.
 */
#include <linux/kernel.h>
#include <linux/sched.h>
#include <linux/sched/signal.h>
#include <linux/signal.h>
#include <linux/cred.h>
#include <linux/uidgid.h>
#include <linux/user_namespace.h>
#include <linux/jiffies.h>
#include <linux/spinlock.h>

#include "millet.h"

static bool millet_is_wakeup_signal(int sig)
{
	switch (sig) {
	case SIGKILL:
	case SIGTERM:
	case SIGABRT:
	case SIGQUIT:
	case SIGSEGV:
	case SIGBUS:
	case SIGFPE:
	case SIGILL:
	case SIGSYS:
	case SIGCONT:
		return true;
	default:
		return false;
	}
}

void millet_sig_hook(int sig, struct task_struct *dst)
{
	struct millet_msg msg;
	u32 uid;

	if (!dst || !millet_is_wakeup_signal(sig))
		return;

	rcu_read_lock();
	uid = from_kuid_munged(&init_user_ns, __task_cred(dst)->uid);
	rcu_read_unlock();
	if (uid < 10000)
		return;

	millet_fill_common(&msg, SIG_TYPE, SIG_TYPE, MSG_TO_USER, uid);
	msg.pri[0] = (u64)sig;
	msg.mod.k_sig.killed_pid = task_tgid_nr(dst);
	millet_sendmsg(&msg);
}

static DEFINE_SPINLOCK(millet_bh_lock);
static unsigned long millet_bh_last_any;
static unsigned long millet_bh_last_uid_jiffies;
static int millet_bh_last_uid = -1;

void millet_binder_hook(u32 dst_uid, s32 dst_pid, u32 caller_uid, s32 caller_pid,
			s32 caller_tid, u8 is_oneway, u32 code, u8 buf_warn)
{
	struct millet_msg msg;
	unsigned long flags;
	unsigned long now = jiffies;

	if (dst_uid < 10000)
		return;

	/* light rate limit: binder traffic is extremely frequent */
	spin_lock_irqsave(&millet_bh_lock, flags);
	if (time_before(now, millet_bh_last_any + msecs_to_jiffies(20))) {
		spin_unlock_irqrestore(&millet_bh_lock, flags);
		return;
	}
	if ((int)dst_uid == millet_bh_last_uid &&
	    time_before(now, millet_bh_last_uid_jiffies + msecs_to_jiffies(200))) {
		spin_unlock_irqrestore(&millet_bh_lock, flags);
		return;
	}
	millet_bh_last_any = now;
	millet_bh_last_uid = (int)dst_uid;
	millet_bh_last_uid_jiffies = now;
	spin_unlock_irqrestore(&millet_bh_lock, flags);

	millet_fill_common(&msg, BINDER_TYPE, BINDER_TYPE, MSG_TO_USER, dst_uid);
	msg.pri[0] = (u64)buf_warn;
	msg.mod.k_binder.caller_uid = caller_uid;
	msg.mod.k_binder.caller_pid = caller_pid;
	msg.mod.k_binder.caller_tid = caller_tid;
	msg.mod.k_binder.dst_pid = dst_pid;
	msg.mod.k_binder.is_oneway = is_oneway;
	msg.mod.k_binder.code = code;
	millet_sendmsg(&msg);
}
MILLET_EOF
        python3 - <<'PY'
from pathlib import Path

# 1) millet.h prototypes
p = Path('drivers/millet/millet.h')
s = p.read_text()
if 'millet_sig_hook' not in s:
    i = s.rstrip().rfind('#endif')
    assert i > 0
    s = s[:i] + (
        'void millet_sig_hook(int sig, struct task_struct *dst);\n'
        'void millet_binder_hook(u32 dst_uid, s32 dst_pid, u32 caller_uid, s32 caller_pid,\n'
        '\t\t\ts32 caller_tid, u8 is_oneway, u32 code, u8 buf_warn);\n\n'
    ) + s[i:]
    p.write_text(s)

# 2) binder.c: includes + hook call after target_proc is known
p = Path('drivers/android/binder.c')
s = p.read_text()
if 'millet_binder_hook' not in s:
    inc = '#include "binder_alloc.h"\n'
    assert s.count(inc) == 1
    s = s.replace(inc, '#include <linux/uidgid.h>\n#include <linux/user_namespace.h>\n' + inc, 1)

    anchor = '\tif (target_thread)\n\t\te->to_thread = target_thread->pid;\n\te->to_proc = target_proc->pid;\n'
    assert s.count(anchor) == 1
    hook = anchor + '''	{
		u32 __millet_duid = from_kuid_munged(&init_user_ns,
						     target_proc->cred->uid);
		u32 __millet_cuid = from_kuid_munged(&init_user_ns,
						     proc->cred->uid);
		u8 __millet_bufwarn = 0;

		if (!reply && (tr->flags & TF_ONE_WAY)) {
			size_t __bs = target_proc->alloc.buffer_size;
			size_t __fa = binder_alloc_get_free_async_space(&target_proc->alloc);

			if (__bs > 0 && __fa < (__bs >> 1))
				__millet_bufwarn = 1;
		}
		millet_binder_hook(__millet_duid, target_proc->pid, __millet_cuid,
				   proc->pid,
				   thread ? thread->pid : proc->pid,
				   reply ? 0 : !!(tr->flags & TF_ONE_WAY),
				   tr->code, __millet_bufwarn);
	}
'''
    s = s.replace(anchor, hook, 1)
    p.write_text(s)

# 3) signal.c: hook in do_send_sig_info
p = Path('kernel/signal.c')
s = p.read_text()
if 'millet_sig_hook' not in s:
    anchor = ('int do_send_sig_info(int sig, struct siginfo *info, struct task_struct *p,\n'
              '\t\t\tbool group)\n{\n\tunsigned long flags;\n\tint ret = -ESRCH;\n')
    assert s.count(anchor) == 1
    repl = ('extern void millet_sig_hook(int sig, struct task_struct *dst);\n\n' + anchor +
            '\n\tmillet_sig_hook(sig, p);\n')
    s = s.replace(anchor, repl, 1)
    p.write_text(s)

# 4) Makefile
p = Path('drivers/millet/Makefile')
t = p.read_text()
if 'millet_ev.o' not in t:
    p.write_text(t + 'obj-y += millet_ev.o\n')

print('millet thaw hooks (binder/signal) installed')
PY
    )
fi

# Akershus OS3: fix implicit declaration of millet_binder_hook in binder.c (millet.h is not included there)
if [[ "${BASH_SOURCE[0]}" == "$0" && "${1:-}" == all && "${KERNEL_CONFIG:-}" == vendor/zte/akershus_defconfig ]]; then
    (
        cd "$KERNEL_DIR"
        python3 - <<'PY'
from pathlib import Path
p = Path('drivers/android/binder.c')
s = p.read_text()
decl = '\textern void millet_binder_hook(u32 dst_uid, s32 dst_pid, u32 caller_uid, s32 caller_pid,\n\t\t\t\ts32 caller_tid, u8 is_oneway, u32 code, u8 buf_warn);\n'
if decl not in s:
    anchor = '\t{\n\t\tu32 __millet_duid = from_kuid_munged(&init_user_ns,'
    assert anchor in s
    s = s.replace(anchor, decl + anchor, 1)
    p.write_text(s)
print('binder.c: added millet_binder_hook prototype')
PY
    )
fi

# Akershus OS3: 4.9 has no linux/sched/signal.h (split in 4.11); drop that include from millet_ev.c
if [[ "${BASH_SOURCE[0]}" == "$0" && "${1:-}" == all && "${KERNEL_CONFIG:-}" == vendor/zte/akershus_defconfig ]]; then
    (
        cd "$KERNEL_DIR"
        python3 - <<'PY'
from pathlib import Path
p = Path('drivers/millet/millet_ev.c')
s = p.read_text()
if '#include <linux/sched/signal.h>\n' in s:
    s = s.replace('#include <linux/sched/signal.h>\n', '')
    p.write_text(s)
print('millet_ev.c: removed linux/sched/signal.h include for 4.9')
PY
    )
fi

# Akershus OS3: experimental NXP PN81A/PN8XT eSE driver (driver only).
# Only the dedicated config/akershus-ese.env profile may run this; the normal
# akershus.env profile must stay untouched. The eSE DTB change is disabled by
# default: enabling qupv3_se0_spi made the Axon 9 Pro unbootable (2026-12-30).
if [[ "${BASH_SOURCE[0]}" == "$0" && "${1:-}" == all && "${KERNEL_CONFIG:-}" == vendor/zte/akershus_defconfig && "${CONFIG_ENV:-}" == "config/akershus-ese.env" ]]; then
    python3 "${REPO_ROOT}/patches/akershus_ese/apply_ese.py" "$KERNEL_DIR"
fi
