#!/usr/bin/env bash
# Build the minion OS image (node.squashfs) that gru RAM-boots the minions into.
#
# Usage: init-minion-image.sh [--lock-root] <rootfs dir> [output squashfs]
#   --lock-root      do not ask for a root password; lock it instead. The minions
#                    are then reachable only over SSH with the key below (no
#                    console login). Needed for unattended builds.
#   rootfs dir       empty/new directory to debootstrap into. Must not be on a
#                    noexec mount - use e.g.
#                    /var/tmp/minion-rootfs.
#   output squashfs  default /srv/squashfs/node.squashfs, which is where gru's
#                    build-ramboot-initramfs picks it up.
#
# Then on gru: build-ramboot-initramfs && promote-ramboot (see the gru repo).

set -euo pipefail

MINION_SSH_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKosjebuhxoxF7dHtO69Mnk598IpKSgQgAZSmkIrSKV4 mammoth-minions@excs"

# 1) check permissions, ensure directory is valid
if [ "$EUID" -ne 0 ]; then
    echo "Error: This script must be run as root." >&2
    exit 1
fi

LOCK_ROOT=0
if [ "${1:-}" = "--lock-root" ]; then
    LOCK_ROOT=1
    shift
fi

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "Usage: $0 [--lock-root] <rootfs dir> [output squashfs, default /srv/squashfs/node.squashfs]" >&2
    exit 1
fi

DIRECTORY="${1%/}" # Trims any trailing slash for safety
OUTPUT="${2:-/srv/squashfs/node.squashfs}"

if [ -z "$DIRECTORY" ] || [ "$DIRECTORY" = "/" ]; then
    echo "invalid or dangerous out directory" >&2
    exit 1
fi

if [ -e "$DIRECTORY" ] && [ -n "$(ls -A "$DIRECTORY")" ]; then
    echo "$DIRECTORY is not empty - remove it or pick a new directory" >&2
    exit 1
fi
mkdir -p "$DIRECTORY"

# The chroot step below executes binaries from the rootfs, which fails on a
# noexec mount.
if findmnt -no OPTIONS -T "$DIRECTORY" | tr ',' '\n' | grep -qx noexec; then
    echo "$DIRECTORY is on a noexec mount - use somewhere like /var/tmp/minion-rootfs" >&2
    exit 1
fi

# The image is arm64; chroot into it only works natively (e.g. on gru) or with
# qemu-user-static + binfmt on another architecture.
if [ "$(dpkg --print-architecture)" != arm64 ] && [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    echo "not an arm64 host and no qemu-aarch64 binfmt - run this on gru or install qemu-user-static" >&2
    exit 1
fi

mkdir -p "$(dirname "$OUTPUT")"

# 2) actually run debootstrap, including any packages we want
debootstrap --arch arm64 --include tinysshd stable "$DIRECTORY" https://deb.debian.org/debian

# https://sabotage-linux.neocities.org/blog/12/

# 3) trim the fat part1, installation leftovers:
rm -f "$DIRECTORY"/var/cache/apt/archives/*.deb
rm -f "$DIRECTORY"/var/cache/apt/*cache.bin
rm -f "$DIRECTORY"/var/cache/debconf/*.dat-old
rm -rf "$DIRECTORY"/var/lib/apt/lists/*

# 4) trim the fat part2, unneeded documentation and translation:
rm -rf "$DIRECTORY"/usr/share/doc/*
rm -rf "$DIRECTORY"/usr/share/locale/*
rm -rf "$DIRECTORY"/usr/share/man/*

# 5) keep it trimmed: tell dpkg not to install those again
cat << 'EOF' >> "$DIRECTORY/etc/dpkg/dpkg.cfg"
path-exclude=/usr/share/doc/*
path-exclude=/usr/share/locale/*
path-exclude=/usr/share/man/*
EOF

# 6) identity. The real hostname and DNS come from DHCP at boot: gru's ramboot
# initramfs script writes them into /etc/hostname and /etc/resolv.conf. These
# are only fallbacks.
echo minion > "$DIRECTORY/etc/hostname"
cat > "$DIRECTORY/etc/hosts" << 'EOF'
127.0.0.1   localhost
::1         localhost ip6-localhost ip6-loopback
EOF

# 7) Configure ssh & root password
mkdir -p "$DIRECTORY/root/.ssh"
chmod 700 "$DIRECTORY/root/.ssh"
echo "$MINION_SSH_KEY" > "$DIRECTORY/root/.ssh/authorized_keys"
chmod 600 "$DIRECTORY/root/.ssh/authorized_keys"

# tinysshd's host keys were generated during debootstrap, so every minion would
# share them. Drop them and generate fresh ones at boot instead (they live in
# RAM, so they change on every reboot - expect host-key warnings).
rm -rf "$DIRECTORY/etc/tinyssh/sshkeydir"
cat > "$DIRECTORY/etc/systemd/system/tinyssh-hostkeys.service" << 'EOF'
[Unit]
Description=Generate tinysshd host keys
ConditionPathExists=!/etc/tinyssh/sshkeydir
# No default dependencies: those would order this after basic.target, which is
# itself after sockets.target - an ordering cycle with Before= below.
DefaultDependencies=no
After=local-fs.target
Before=sockets.target tinysshd.socket

[Service]
Type=oneshot
ExecStart=/usr/sbin/tinysshd-makekey /etc/tinyssh/sshkeydir

[Install]
WantedBy=sockets.target
EOF
systemctl --root="$DIRECTORY" enable tinyssh-hostkeys.service

cleanup() {
    umount -lf "$DIRECTORY/dev" "$DIRECTORY/sys" "$DIRECTORY/proc" 2>/dev/null || true
}
# Run on ctrl+c or natural exit, call cleanup()
trap cleanup EXIT

# Mount virtual filesystems required for PAM/passwd
mount -t proc /proc "$DIRECTORY/proc"
mount -t sysfs /sys "$DIRECTORY/sys"
mount --bind /dev "$DIRECTORY/dev"

if [ "$LOCK_ROOT" -eq 1 ]; then
    echo "Locking the root password (SSH key login only)..."
    chroot "$DIRECTORY" /usr/bin/passwd -l root
else
    echo "Setting root password for chroot environment..."
    chroot "$DIRECTORY" /usr/bin/passwd root
fi

# Unmount before packing, otherwise mksquashfs walks the host's /proc, /sys
# and /dev through the chroot mounts.
cleanup

# 8) make the rootfs into a squashfs
mksquashfs "$DIRECTORY" "$OUTPUT" -comp zstd -Xcompression-level 19 -b 1M -noappend

echo
echo "Wrote $OUTPUT ($(du -h "$OUTPUT" | cut -f1))"
echo "On gru, next: build-ramboot-initramfs && promote-ramboot"

# TODO: slurmd + munge (and slurm.conf / munge.key matching gru) for the
# minions' actual job.
