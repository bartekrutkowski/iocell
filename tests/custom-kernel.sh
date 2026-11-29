#!/bin/sh
# Custom host kern.bootfile paths must allow chrooted freebsd-update across
# fetch, basejail/thickjail update, and thickjail upgrade without leaking dirs.
set -e
cd "$(dirname "$0")/.."
. ./lib/ioc-common
. ./lib/ioc-upgrade

workdir=$(mktemp -d "${TMPDIR:-/tmp}/iocell-custom-kernel.XXXXXX")
trap 'rm -rf "$workdir"' EXIT

failed=0

# 1. Direct __freebsd_update_chroot checks (including spaces and nested dirs).
sysctl () {
    [ "$1" = -n ] && [ "$2" = kern.bootfile ] || return 1
    printf '%s\n' "$bootfile"
}
chroot () {
    printf '%s\n' "$*" >> "$state/chroot.trace"
    [ -d "$1$want_dir" ] || { echo "missing $1$want_dir" >&2; return 88; }
    [ "$inject_fail" != yes ] || return 45
}

for case_name in dir-success dir-fail name-success nested-success standard-dir; do
    state="$workdir/$case_name"
    root="$state/root with spaces"
    mkdir -p "$root/boot/kernel"
    : > "$state/chroot.trace"
    inject_fail=no; want=0
    case "$case_name" in
        dir-success) bootfile=/boot/customkernel/kernel; want_dir=/boot/customkernel ;;
        dir-fail) bootfile=/boot/customkernel/kernel; want_dir=/boot/customkernel; inject_fail=yes; want=45 ;;
        name-success) bootfile=/boot/kernel/MYKERNEL; want_dir=/boot/kernel/MYKERNEL ;;
        nested-success) bootfile=/boot/custom/sub/MYKERNEL; want_dir=/boot/custom/sub/MYKERNEL ;;
        standard-dir) bootfile=/boot/kernel/kernel; want_dir=/boot/kernel ;;
    esac
    status=0
    __freebsd_update_chroot "$root" 15.1-RELEASE freebsd-update fetch > "$state/log" 2>&1 || status=$?
    if [ "$status" != "$want" ]; then
        echo "FAIL: $case_name status=$status expected=$want"; failed=1; continue
    fi
    if [ ! -d "$root/boot/kernel" ]; then
        echo "FAIL: $case_name removed pre-existing /boot/kernel"; failed=1; continue
    fi
    if [ "$case_name" != standard-dir ] && [ -e "$root$want_dir" ]; then
        echo "FAIL: $case_name leaked temporary directory $want_dir"; failed=1; continue
    fi
    if [ "$case_name" = nested-success ] && [ -e "$root/boot/custom" ]; then
        echo "FAIL: $case_name leaked temporary parent /boot/custom"; failed=1; continue
    fi
    echo "PASS: __freebsd_update_chroot $case_name"
done

# 2. Caller integration: __update (basejail & thickjail) and thickjail __upgrade.
pool=tank
id=11111111-1111-1111-1111-111111111111
ds="tank/iocell/jails/$id"
__find_jail () { echo "$ds"; }
__check_name () { echo "$id"; }
__get_jail_prop () {
    case "$1" in
        type) echo "$jail_type" ;;
        mountpoint) echo "$mp" ;;
        release) echo 14.5-RELEASE ;;
    esac
}
__set_jail_prop () { :; }
__check_basejail () { :; }
__umount_basejail () { :; }
__snapshot () { :; }
mount () { :; }
umount () { :; }
zfs () { :; }
sleep () { :; }
date () { echo 2026-11-28; }

bootfile=/boot/VIMAGE/kernel
want_dir=/boot/VIMAGE
inject_fail=no

for caller in update-basejail update-thickjail upgrade-thickjail; do
    state="$workdir/$caller"
    iocroot="$state/iocell"
    mp="$iocroot/jails/$id"
    rel_root="$iocroot/releases/14.5-RELEASE/root"
    new_rel_root="$iocroot/releases/15.1-RELEASE/root"
    mkdir -p "$mp/root/etc" "$mp/root/dev" "$mp/root/boot/kernel" \
        "$rel_root/etc" "$rel_root/dev" "$rel_root/boot/kernel" \
        "$new_rel_root/etc" "$new_rel_root/dev" "$new_rel_root/boot/kernel"
    : > "$rel_root/etc/freebsd-update.conf"
    : > "$rel_root/etc/resolv.conf"
    : > "$new_rel_root/etc/freebsd-update.conf"
    : > "$mp/root/etc/resolv.conf"
    : > "$state/chroot.trace"
    status=0
    case "$caller" in
        update-basejail)
            jail_type=basejail
            ( __update x x x "$id" ) > "$state/log" 2>&1 || status=$?
            target_root="$rel_root"
            want_calls=2 ;;
        update-thickjail)
            jail_type=thickjail
            ( __update x x x "$id" ) > "$state/log" 2>&1 || status=$?
            target_root="$mp/root"
            want_calls=2 ;;
        upgrade-thickjail)
            jail_type=thickjail
            iocset_release=15.1-RELEASE
            chroot () {
                printf '%s\n' "$*" >> "$state/chroot.trace"
                [ -d "$1$want_dir" ] || return 88
                case "$*" in *' install') return 1 ;; esac
                return 0
            }
            ( __upgrade "$id" ) > "$state/log" 2>&1 || status=$?
            target_root="$mp/root"
            want_calls=4 ;;
    esac
    calls=$(wc -l < "$state/chroot.trace" | tr -d ' ')
    if [ "$status" != 0 ] || [ "$calls" -ne "$want_calls" ] ||
        [ -e "$target_root$want_dir" ] || [ ! -d "$target_root/boot/kernel" ]; then
        echo "FAIL: $caller status=$status calls=$calls expected=$want_calls"; failed=1
    else
        echo "PASS: $caller handles custom kern.bootfile and cleans up"
    fi
done

exit "$failed"
