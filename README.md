# EXCS Mammoth scripts

## `init-minion-image.sh`

Builds the operating system image that the minion Pi 5s run. Gru (the head
node, see the [gru repo](https://github.com/EXCS-Project-Mammoth/gru)) packs
this image into the files it serves over the network, and each minion boots it
straight into RAM.

Run it **on gru** (it has to run on an arm64 machine), as root:

```sh
init-minion-image.sh [--lock-root] <rootfs dir> [output squashfs]
```

| Argument | Meaning |
|---|---|
| `--lock-root` | Do not ask for a root password; lock it. The minions are then reachable only over SSH with the key in the script. Use this for unattended builds. Without it the script stops and asks you to type a root password. |
| `<rootfs dir>` | A new or empty directory to build the system in, for example `/var/tmp/minion-rootfs`. It must not be on a `noexec` mount. |
| `[output squashfs]` | Where to write the image. Default `/srv/squashfs/node.squashfs`, which is where gru's `build-ramboot-initramfs` reads it. |

Typical use:

```sh
sudo -i
rm -rf /var/tmp/minion-rootfs
/root/scripts/init-minion-image.sh --lock-root /var/tmp/minion-rootfs
build-ramboot-initramfs      # from the gru repo: packs the image into the initramfs
promote-ramboot              # from the gru repo: serves it to the minions
```

The download step (debootstrap) can take 20 minutes or more on a slow link.

### What it does

1. Checks it is root, the rootfs directory is empty and usable, and the host
   is arm64.
2. `debootstrap` installs a minimal Debian stable (arm64) plus `tinysshd`
   into the rootfs directory.
3. Removes package caches, documentation, translations and man pages, and
   tells dpkg not to install them again.
4. Sets a fallback hostname (`minion`). The real hostname and DNS come from
   DHCP at boot; gru's ramboot script writes them in.
5. Adds the `mammoth-minions` SSH public key for root.
6. Removes the SSH host keys made during the build and adds a small service
   that generates new ones at every boot, so the minions do not all share one
   key. They live in RAM, so a minion's host key changes when it reboots.
7. Locks the root password (`--lock-root`) or asks for one.
8. Packs the directory into a zstd-compressed squashfs.

### What the image does not have yet

- No kernel modules. The kernel comes from gru; only the modules the
  initramfs needs are loaded.
- No slurm or munge.

## Status of this branch (`ramboot-fixes`)

Not merged yet, and **no build from this version has finished**: the one test
run (2026-12-01, on a fresh gru) was interrupted during the debootstrap
download, about 15 minutes in, with no errors up to that point. Everything
after the download is untested:

- the tinysshd host-key service (it assumes the keys live in
  `/etc/tinyssh/sshkeydir`; check `etc/tinyssh` in the rootfs after the first
  build)
- `--lock-root`
- the squashfs step and the image booting on a minion

Changes from `main`:

- The SSH key step no longer aborts the script (`cat` was treating the key as
  a file name).
- The image is written to `/srv/squashfs/node.squashfs` by default.
- `/proc`, `/sys` and `/dev` are unmounted before packing, so the host's
  copies are not packed into the image.
- Refuses a non-empty or `noexec` rootfs directory, or a non-arm64 host
  without qemu.
- SSH host keys are generated per boot.
- New `--lock-root` option.
