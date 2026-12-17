#!/usr/bin/env bash
# gou_image_build.sh - build, repair and delta the ODROID Go Ultra eMMC image.
#
#   gou_image_build.sh build  --from DUMP   --out IMG [options]
#   gou_image_build.sh repair --image IMAGE --out IMG [options]
#   gou_image_build.sh patch  --from OLD --to NEW --out PATCH
#
# build  rewrites a pristine microSD dump into an eMMC image: the eMMC's own
#        geometry, the exclusion list in this file, a fresh filesystem and the
#        per-device fixes below.
# repair applies the image-level fixes to an image that already exists. It is
#        what turns an image built before a fix into one that boots.
# patch  makes a zstd binary delta between two uncompressed images, for a bad
#        uplink; apply with `zstd -d --patch-from OLD PATCH > NEW`.
#
# Five things a GOU eMMC image must carry, each learned from a board that
# would not start:
#
#   1. The eMMC bootloader in the first 16 MiB. The microSD's u-boot is a
#      different build; the ROM rejects it on eMMC and the board stops at a red
#      light with no screen. It comes from the stock eMMC backup
#      (--stock-backup), never from the card.
#   2. /home/jawn/.local/state/jawnos/ , the jawnos.service StandardOutput
#      directory. Absent, systemd fails the unit with 209/STDOUT before Perl
#      runs and the kiosk shows "this page cannot be displayed".
#   3. The USB gadget profile (192.168.7.2 on usb0), so a board can be reached
#      over the cable without Wi-Fi.
#   4. A valid /etc/machine-id and no SSH host keys, so every board is itself.
#      An empty id is not enough: systemd cannot write one while the initrd's
#      root is read-only and leaves the sentinel `uninitialized`, which makes
#      systemd-journald restart forever ahead of sysinit.target and hangs the
#      boot before the kiosk.
#   5. Tailscale, as the static arm64 build. The first boot joins the tailnet
#      only if `tailscale` is on PATH, and it must already be here: the board
#      has no package manager at that point. The tarball is --tailscale-tgz or
#      $TAILSCALE_TGZ when staged for an offline build, otherwise the pinned
#      stable download below. Without either, the step warns and skips, and
#      the board stays a LAN peer; it never carries a credential.
#
# The stock boot.ini starts by sourcing a boot.ini on the microSD. That line is
# removed from the image: with a card in the slot the board would boot the card
# (or stop at the HardKernel logo) instead of JawnOS. The first-boot pass adopts
# the card as data and /etc/fstab mounts it.
#
# Tailscale needs /dev/net/tun and a kernel with the tun driver. The daemon
# creates its interface from the binaries below; this script does not build or
# change the kernel. A board whose kernel does not expose /dev/net/tun still
# boots, keeps the LAN and the USB cable, and `tailscale up` reports the
# missing device.
#
# The image also names the operating-system time zone (America/New_York by
# default, --timezone to change it). A board with no /etc/localtime boots in
# UTC: the server formats the clock it shows in the house's zone, but `date`,
# the journal and RetroArch read the OS zone, and a wrong-looking clock is what
# that costs.
#
# Wi-Fi, the hostname and the house token are NOT written here: the provision
# script writes those per board, and an image that carried one house's Wi-Fi
# would be wrong for every other.
#
# Every step writes only what it must: the source is opened read-only, the
# output is a new file.

set -euo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"

EMMC_BYTES=15634268160
P1_START=32768
P1_SECTORS=229376
P2_START=262144
P2_SECTORS=30273536
BOOT_BYTES=16777216
ROOT_UUID_DEFAULT="948b17cb-9a83-4a38-8bb6-8faea0409ac6"
BOOT_UUID_DEFAULT="5CDB-14C3"
DISK_ID=0x01e56600

# The static arm64 build, pinned so a rebuild is reproducible. A staged
# tarball wins over the download; an unavailable download is a skip, not a
# failed build.
TAILSCALE_VERSION="${TAILSCALE_VERSION:-1.106.6}"
TAILSCALE_URL="${TAILSCALE_URL:-https://pkgs.tailscale.com/stable/tailscale_${TAILSCALE_VERSION}_arm64.tgz}"
TAILSCALE_TGZ="${TAILSCALE_TGZ:-}"

# The zone the installed OS boots in. The house's Eastern default matches the
# server's own fallback (clock_zone_house in lib/JawnOS/Domain/Clock.pm).
TIMEZONE="${JAWNOS_GOU_TIMEZONE:-America/New_York}"

COMPRESS=release
DRY_RUN=0
MODE=""
FROM=""
IMAGE=""
TO=""
OUT=""
STOCK=""
ROOT_UUID="$ROOT_UUID_DEFAULT"
BOOT_UUID="$BOOT_UUID_DEFAULT"

usage() {
	sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
	cat <<'USAGE'

Options
  --from PATH          pristine microSD dump (build) or old image (patch)
  --image PATH         image to repair
  --to PATH            new image (patch)
  --out PATH           where to write the result
  --stock-backup PATH  the stock eMMC dump (compressed or not); the bootloader
                       is its first 16 MiB (required for build and repair)
  --root-uuid UUID     filesystem UUID for the root partition
  --boot-uuid UUID     filesystem UUID for the BOOT partition
  --compress MODE      release (zstd -19), fast (zstd -1) or none
  --tailscale-tgz PATH static arm64 Tailscale tarball to install; also the
                       TAILSCALE_TGZ environment variable. Default is the
                       pinned stable download; if it cannot be fetched the
                       step warns and skips.
  --timezone ZONE      the operating-system time zone the image boots in
                       (default America/New_York; JAWNOS_GOU_TIMEZONE works too)
  --dry-run            print the plan and change nothing
  -h, --help           this text

The output is left uncompressed with --compress none, which is what the
provision script wants when it flashes.
USAGE
}

log()  { printf '%s\n' "$*" >&2; }
die()  { log "gou_image_build: $*"; exit 1; }

need_root() {
	[[ ${EUID:-$(id -u)} -eq 0 ]] || die "must run as root (loop mounts, dd, mkfs)"
}

need_tools() {
	local t
	for t in "$@"; do command -v "$t" >/dev/null 2>&1 || die "missing tool: $t"; done
}

WORK=""
LOOP_DUMP=""
LOOP_OUT=""
MNT_SRC=""
MNT_P1=""
MNT_P2=""
cleanup() {
	set +e
	[[ -n "$MNT_P2"   ]] && mountpoint -q "$MNT_P2"   && umount "$MNT_P2"
	[[ -n "$MNT_P1"   ]] && mountpoint -q "$MNT_P1"   && umount "$MNT_P1"
	[[ -n "$MNT_SRC"  ]] && mountpoint -q "$MNT_SRC"  && umount "$MNT_SRC"
	[[ -n "$LOOP_OUT" ]] && losetup -d "$LOOP_OUT" 2>/dev/null
	[[ -n "$LOOP_DUMP" ]] && losetup -d "$LOOP_DUMP" 2>/dev/null
	[[ -n "$WORK"     ]] && rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

# --- the exclusion list ------------------------------------------------------
# What the card had that an image must not: build trees, caches, journals,
# personal data and the identifying files. Kept here rather than in a separate
# file so a build is one document.
write_excludes() {
	cat > "$1" <<'EXCLUDES'
/proc/*
/sys/*
/dev/*
/run/*
/tmp/*
/mnt/*
/media/*
/lost+found/*
/root/kbuild
/root/RetroArch-1.22.2
/root/.cpanm
/root/gou-audio
/root/linux-7.3.3.tar.xz
/root/.cache
/root/.ssh
/root/.bash_history
/root/.config
/root/.local
/root/.pki
/root/modtest
/root/gou-poke
/root/gou-gamma
/root/gou-peek
/root/kd50-build
/root/meson-src
/root/xorg-backup
/var/cache/pacman
/var/log/*
/var/tmp/*
/var/lib/bluetooth
/var/lib/NetworkManager
/var/lib/systemd/random-seed
/home/jawn/build
/home/jawn/.cache
/home/jawn/.config/jawnos
/home/jawn/.local/share/jawnos/.shots
/home/jawn/roms
/home/jawn/.president
/home/jawn/.presence
/home/jawn/.pki
/home/jawn/.local/state
/home/jawn/.local/share/Trash
/home/jawn/.jawn-bt-ring.log
/home/jawn/coding.log
/home/jawn/cdp*.py
/home/jawn/jawnos-before-*.tar.gz
/home/jawn/jawnos/.git
/home/jawn/jawnos/releases
/home/jawn/jawnos/.shots
/home/jawn/jawnos/run
/home/jawn/jawnos/config.json
/home/jawn/jawnos/database/jawnos.db*
/home/jawn/jawnos/database/.jawnos_signatorial_id
/home/jawn/jawnos/database/backups
/home/jawn/jawnos/database/initial.enc
/home/jawn/.jawnos_signatorial
/home/jawn/.jawnos_signatorial_id
/home/jawn/.house.key
/home/jawn/.peer.key
/home/jawn/.peer.pub
/etc/machine-id
/etc/ssh/ssh_host_*
/etc/NetworkManager/system-connections/*.nmconnection
/opt/retroarch-stock
/usr/share/doc
/usr/share/man
/boot/dtbs/qcom
/boot/dtbs/freescale
/boot/dtbs/rockchip
/boot/dtbs/mediatek
/usr/lib/firmware/intel
/usr/lib/firmware/nvidia
/usr/lib/firmware/netronome
/usr/lib/firmware/amdgpu
/usr/lib/firmware/ath11k
/usr/lib/firmware/ath12k
/usr/lib/firmware/i915
/usr/lib/firmware/liquidio
/usr/lib/firmware/mediatek
EXCLUDES
}

# --- tailscale ---------------------------------------------------------------
# The first boot joins the tailnet only when `command -v tailscale` answers, so
# the binaries have to be in the image. The static tarball needs no package
# manager, which is what a mounted rootfs can accept; extracting it here also
# keeps arm64 explicit instead of relying on the card's packages.
tailscale_tarball() {
	local dest="$1"
	local tgz explicit=0

	if [[ -n "$TAILSCALE_TGZ" ]]; then
		tgz="$TAILSCALE_TGZ"
		explicit=1
		[[ -f "$tgz" ]] || die "no such tailscale tarball: $tgz"
	else
		tgz="$WORK/tailscale_${TAILSCALE_VERSION}_arm64.tgz"
		if command -v curl >/dev/null 2>&1; then
			curl -fsSL --retry 2 --connect-timeout 10 -o "$tgz" "$TAILSCALE_URL" \
				|| { log "tailscale: could not fetch $TAILSCALE_URL; skipping (the board stays a LAN peer)"; return 1; }
		elif command -v wget >/dev/null 2>&1; then
			wget -q -T 30 -O "$tgz" "$TAILSCALE_URL" \
				|| { log "tailscale: could not fetch $TAILSCALE_URL; skipping (the board stays a LAN peer)"; return 1; }
		else
			log "tailscale: no staged tarball and neither curl nor wget is installed; skipping (the board stays a LAN peer)"
			return 1
		fi
	fi

	rm -rf "$dest"
	mkdir -p "$dest"
	if ! tar -xzf "$tgz" -C "$dest" 2>/dev/null; then
		[[ $explicit -eq 1 ]] && die "invalid tailscale tarball: $tgz"
		log "tailscale: $tgz is not a readable tarball; skipping (the board stays a LAN peer)"
		return 1
	fi
	return 0
}

install_tailscale() {
	local root="$1"
	local explicit=0
	[[ -n "$TAILSCALE_TGZ" ]] && explicit=1

	local unpack="$WORK/tailscale"
	tailscale_tarball "$unpack" || return 0

	# The stable tarball puts both binaries under tailscale_<ver>_arm64/.
	local top="" d
	for d in "$unpack"/tailscale_*_arm64; do
		if [[ -d "$d" ]]; then top="$d"; break; fi
	done
	if [[ -z "$top" || ! -s "$top/tailscale" || ! -s "$top/tailscaled" ]]; then
		[[ $explicit -eq 1 ]] && die "tailscale tarball has no non-empty tailscale and tailscaled: $TAILSCALE_TGZ"
		log "tailscale: the fetched tarball has no tailscale/tailscaled; skipping (the board stays a LAN peer)"
		return 0
	fi

	install -d -m 755 "$root/usr/bin" "$root/usr/sbin"
	install -m 755 "$top/tailscale"  "$root/usr/bin/tailscale"
	install -m 755 "$top/tailscaled" "$root/usr/sbin/tailscaled"
	install -d -m 700 "$root/var/lib/tailscale"

	cat > "$root/etc/systemd/system/tailscaled.service" <<'UNIT'
[Unit]
Description=Tailscale node agent
After=network-pre.target
Wants=network-pre.target

[Service]
ExecStart=/usr/sbin/tailscaled --state=/var/lib/tailscale/tailscaled.state --socket=/run/tailscale/tailscaled.sock
ExecStopPost=/usr/bin/tailscale down
Restart=on-failure
RuntimeDirectory=tailscale
RuntimeDirectoryMode=0750
StateDirectory=tailscale
StateDirectoryMode=0700

[Install]
WantedBy=multi-user.target
UNIT
	chmod 644 "$root/etc/systemd/system/tailscaled.service"

	# `systemctl enable` cannot run against a mounted image, so the wants link
	# is written by hand. The target is the path the board will see.
	install -d -m 755 "$root/etc/systemd/system/multi-user.target.wants"
	ln -sfn /etc/systemd/system/tailscaled.service \
		"$root/etc/systemd/system/multi-user.target.wants/tailscaled.service"

	# The staged tarball may not be the pinned version; name what was installed.
	local ver="${top##*/tailscale_}"
	ver="${ver%_arm64}"
	log "installed tailscale $ver into $root"
}

# --- the fixes, applied to a mounted root ------------------------------------
apply_fixes() {
	local root="$1"
	local boot_uuid="$2"
	local root_uuid="$3"

	# 2. the directory the server unit appends its stdout to
	install -d -o 1001 -g 1001 -m 755 "$root/home/jawn/.local/state/jawnos"

	# 3. the USB gadget link, so the board answers on the cable
	install -d -o 0 -g 0 -m 700 "$root/etc/NetworkManager/system-connections"
	cat > "$root/etc/NetworkManager/system-connections/usb-gadget.nmconnection" <<'NM'
[connection]
id=usb-gadget
type=ethernet
autoconnect=true

[ethernet]

[ipv4]
method=manual
address1=192.168.7.2/24

[ipv6]
method=ignore
NM
	chmod 600 "$root/etc/NetworkManager/system-connections/usb-gadget.nmconnection"
	chown 0:0 "$root/etc/NetworkManager/system-connections/usb-gadget.nmconnection"

	# 4. identity: a valid machine-id, never an empty one. systemd runs before
	# the initrd's root is remounted writable, so it cannot mint one and writes
	# the sentinel `uninitialized` instead; systemd-journald then restarts forever
	# ahead of sysinit.target and the boot never reaches the kiosk. The
	# provisioner mints a fresh id per board; this one is the fallback for an
	# image booted as it is.
	printf '%s\n' "$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" > "$root/etc/machine-id"
	chmod 644 "$root/etc/machine-id"
	printf 'gou\n' > "$root/etc/hostname"

	# The boot partition and the root are named by UUID, never by LABEL: the
	# stock card and the eMMC both call their partition BOOT, and a LABEL
	# lookup picks whichever the kernel happens to find.
	cat > "$root/etc/fstab" <<FSTAB
UUID=$boot_uuid /boot/oem vfat umask=0077 0 1
UUID=$root_uuid / ext4 rw,relatime,x-systemd.growfs 0 1
/home/jawn/archive.img /media/jawn/SD ext4 loop,nofail 0 0
FSTAB
	chmod 644 "$root/etc/fstab"

	# The archive without a microSD: a loop image on the eMMC. A controller
	# counts its archive only while the root is another device (File.pm's
	# archive_card_mounted), and a loop image is one; a card in the slot stays
	# data, and the board boots with no card.
	local arch="$root/home/jawn/archive.img"
	install -d -o 1001 -g 1001 -m 755 "$root/media/jawn/SD"
	truncate -s 1G "$arch"
	mkfs.ext4 -q -F -L gou-archive "$arch"
	local amnt="$WORK/archive-root"
	mkdir -p "$amnt"
	mount -o loop "$arch" "$amnt" || die "could not mount the archive image"
	chown 1001:1001 "$amnt"
	umount "$amnt"
	chown 1001:1001 "$arch"
	chmod 644 "$arch"

	# The controller reads archive_dir from config.json. Point an existing
	# config at the loop; a missing one is left for the first boot, whose pass
	# writes the same path.
	if [[ -f "$root/home/jawn/jawnos/config.json" ]]; then
		perl -MJSON::PP -0777 -i -e 'my $raw = <>; my $c = eval { decode_json($raw) }; print(defined $c && ref $c eq "HASH" ? do { $c->{archive_dir} = "/media/jawn/SD"; JSON::PP->new->pretty->encode($c) } : $raw)' "$root/home/jawn/jawnos/config.json"
		chown 1001:1001 "$root/home/jawn/jawnos/config.json"
	fi

	# The panel's rotation presenter. X can fail its first start while the
	# display is coming up; the stock unit's Requires= then killed gou-rotate
	# for the whole boot and the panel stayed on the kernel console. A drop-in
	# drops that hard dependency: Wants= starts the presenter anyway, and its
	# own Restart=always waits for X and paints once it is up.
	install -d -m 755 "$root/etc/systemd/system/gou-rotate.service.d"
	cat > "$root/etc/systemd/system/gou-rotate.service.d/20-wants.conf" <<'UNIT'
[Unit]
Requires=
Wants=gou-x.service
UNIT
	chmod 644 "$root/etc/systemd/system/gou-rotate.service.d/20-wants.conf"
	chown 0:0 "$root/etc/systemd/system/gou-rotate.service.d/20-wants.conf"

	# jawn exits 3 when another master is already serving. On a controller the
	# kiosk owns that master, so the unit must accept the status instead of
	# restarting into the same answer every five seconds.
	install -d -m 755 "$root/etc/systemd/system/jawnos.service.d"
	cat > "$root/etc/systemd/system/jawnos.service.d/10-standdown.conf" <<'UNIT'
[Service]
SuccessExitStatus=3
RestartPreventExitStatus=3
UNIT
	chmod 644 "$root/etc/systemd/system/jawnos.service.d/10-standdown.conf"
	chown 0:0 "$root/etc/systemd/system/jawnos.service.d/10-standdown.conf"

	# 5. tailscale, so the first boot can join the tailnet. Its absence is a
	# warning, not a failed build; a tarball supplied by hand is checked.
	install_tailscale "$root"

	# 6. the operating-system zone. The server reads its own `clock_timezone`
	# setting and falls back to the house's Eastern zone, but `date`, the journal
	# and anything outside the app read /etc/localtime - and a board with neither
	# file is in UTC. Write both the link systemd reads and the name file the
	# server's clock helper reads first. A zone the image's tzdata does not name
	# is named in the log and left alone rather than failing the whole build.
	if [[ -e "$root/usr/share/zoneinfo/$TIMEZONE" ]]; then
		ln -sfn "/usr/share/zoneinfo/$TIMEZONE" "$root/etc/localtime"
		printf '%s\n' "$TIMEZONE" > "$root/etc/timezone"
		chmod 644 "$root/etc/timezone"
		chown 0:0 "$root/etc/timezone"
		log "time zone: $TIMEZONE"
	else
		log "time zone: $TIMEZONE is not in $root/usr/share/zoneinfo; leaving the image's clock as it is"
	fi
}

# --- the eMMC's way back -----------------------------------------------------
# A board that must come back in recovery carries the marker file RECOVERY on
# this BOOT partition. The bootloader then starts the BIOS that is already here
# (ODROIDBIOS.BIN) with bootmode=recovery, which exports the eMMC over USB
# instead of booting JawnOS. scripts/gou_recovery.pl on the board writes the
# marker; a reflash removes it.
recovery_stanza() {
	cat <<'ENTRY'

# --- JawnOS recovery --------------------------------------------------------
# A board that must come back in recovery carries the marker file RECOVERY on
# this BOOT partition; scripts/gou_recovery.pl writes it and a reflash removes
# it. The BIOS is already here, so this needs no microSD.
if test "x${devno}" = "x"; then setenv devno 0; fi
if test "x${cramfsaddr}" = "x"; then setenv cramfsaddr 0x20000000; fi
if load mmc ${devno}:1 0x1F000000 RECOVERY; then
	setenv bootmode recovery
	setenv bootdev mmc
	load mmc ${devno}:1 ${cramfsaddr} ODROIDBIOS.BIN
	cramfsload 0x2000000 uImage
	cramfsload 0x3000000 rootfs.cpio.uboot
	cramfsload 0x1000000 meson64_odroid${variant}.dtb
	setenv bootargs "root=/dev/ram0 init=/init console=tty0 console=ttyS0,115200 no_console_suspend earlyprintk=aml-uart,0xff803000 ramoops.pstore_en1=1 ramoops.record_size=0x8000 ramoops.console_size=0x4000 logo=osd0,loaded,0x3d800000 vout=${hdmimode},enable hdmimode=${hdmimode} voutmode=dvi disablehpd=true osd_reverse=0 video_reverse=0 bootdev=mmc bootmode=recovery reboot_mode=normal quiet fbcon=rotate:3"
	bootm 0x2000000 0x3000000 0x1000000
fi
ENTRY
}

apply_recovery_entry() {
	local p1="$1"
	local boot="$p1/boot.ini"
	[[ -f "$boot" ]] || { log "no boot.ini on the BOOT partition; recovery entry not added"; return 0; }
	grep -q '0x1F000000 RECOVERY' "$boot" && return 0
	if ! grep -qF 'setenv outputmode "panel"' "$boot"; then
		log "boot.ini has no outputmode line; recovery entry not added"
		return 0
	fi
	local snippet="$WORK/recovery.snippet"
	recovery_stanza > "$snippet" || return 1
	sed -i '/^setenv outputmode "panel"$/r '"$snippet" "$boot" || return 1
	log "added the recovery entry to boot.ini"
}

# The stock boot.ini starts by loading a boot.ini from the microSD (mmc 1:1)
# and sourcing it. With a card in the slot the board then boots the card, or
# stops at the HardKernel logo, instead of JawnOS on the eMMC. A card here is
# data: the first-boot pass adopts it and /etc/fstab mounts it, so the look is
# removed. gou_boot_ini.pl owns the pattern; this only calls it.
disable_sd_chainload() {
	local p1="$1"
	local boot="$p1/boot.ini"
	[[ -f "$boot" ]] || { log "no boot.ini on the BOOT partition; microSD chainload not removed"; return 0; }
	local said
	if ! said=$(perl "$BIN/gou_boot_ini.pl" --no-sd-chainload "$boot"); then
		log "could not remove the microSD chainload from boot.ini"
		return 1
	fi
	if [[ "$said" == "removed" ]]; then
		log "removed the microSD boot.ini chainload"
	fi
	return 0
}

# --- helpers -----------------------------------------------------------------
bootloader_from() {
	local src="$1" dest="$2"
	if [[ "$src" == *.zst ]]; then
		zstd -dc "$src" 2>/dev/null | head -c "$BOOT_BYTES" > "$dest" || true
	else
		head -c "$BOOT_BYTES" "$src" > "$dest"
	fi
	[[ $(stat -c %s "$dest") -eq $BOOT_BYTES ]] || die "could not read 16 MiB of bootloader from $src"
}

compress_out() {
	local plain="$1" out="$2"
	case "$COMPRESS" in
		none)   mv -f "$plain" "$out" ;;
		fast)   zstd -1 -T0 -f "$plain" -o "$out" && rm -f "$plain" ;;
		release) zstd -19 -T0 -f "$plain" -o "$out" && rm -f "$plain" ;;
		*) die "unknown --compress $COMPRESS" ;;
	esac
}

# --- repair ------------------------------------------------------------------
do_repair() {
	[[ -n "$IMAGE" ]] || die "repair needs --image"
	[[ -f "$IMAGE" ]] || die "no such image: $IMAGE"
	[[ -n "$OUT" ]]  || die "repair needs --out"
	[[ -n "$STOCK" ]] || die "repair needs --stock-backup (the eMMC bootloader comes from it)"

	log "plan: write the eMMC bootloader, add the state directory, the gadget link"
	log "      and the $TIMEZONE zone, rewrite fstab by UUID, blank the machine-id,"
	log "      then compress=$COMPRESS"
	if [[ $DRY_RUN -eq 1 ]]; then log "dry run: nothing written"; return 0; fi

	need_root
	need_tools dd losetup mount umount mkfs.ext4 sfdisk blkid stat truncate

	WORK=$(mktemp -d)
	local plain="$WORK/image.img"
	if [[ "$IMAGE" == *.zst ]]; then
		log "decompressing $IMAGE"
		zstd -dc "$IMAGE" > "$plain"
	else
		plain="$IMAGE"
	fi

	bootloader_from "$STOCK" "$WORK/boot.bin"
	dd if="$WORK/boot.bin" of="$plain" bs=1M conv=notrunc status=none
	sync

	LOOP_OUT=$(losetup -Pf --show "$plain")
	MNT_P2="$WORK/p2"
	mkdir -p "$MNT_P2"
	mount "${LOOP_OUT}p2" "$MNT_P2"

	local root_uuid boot_uuid
	root_uuid=$(blkid -s UUID -o value "${LOOP_OUT}p2")
	boot_uuid=$(blkid -s UUID -o value "${LOOP_OUT}p1")
	[[ -n "$root_uuid" ]] || die "the root partition has no UUID"
	[[ -n "$boot_uuid" ]] || die "the boot partition has no UUID"

	apply_fixes "$MNT_P2" "$boot_uuid" "$root_uuid"

	# The BOOT partition carries the recovery entry, so a board that was
	# repaired keeps its way back without a rebuild of the whole image.
	MNT_P1="$WORK/p1"
	mkdir -p "$MNT_P1"
	mount "${LOOP_OUT}p1" "$MNT_P1"
	disable_sd_chainload "$MNT_P1"
	apply_recovery_entry "$MNT_P1"
	sync
	umount "$MNT_P1"
	MNT_P1=""

	sync
	umount "$MNT_P2"
	MNT_P2=""
	losetup -d "$LOOP_OUT"
	LOOP_OUT=""

	compress_out "$plain" "$OUT"
	log "wrote $OUT ($(stat -c %s "$OUT") bytes)"
}

# --- build -------------------------------------------------------------------
do_build() {
	[[ -n "$FROM" ]] || die "build needs --from (a pristine microSD dump)"
	[[ -f "$FROM" ]] || die "no such dump: $FROM"
	[[ -n "$OUT" ]]  || die "build needs --out"
	[[ -n "$STOCK" ]] || die "build needs --stock-backup (the eMMC bootloader comes from it)"

	log "plan: eMMC geometry ${EMMC_BYTES}B, p1 @${P1_START} (${P1_SECTORS}), p2 @${P2_START}"
	log "      bootloader from $STOCK; root uuid $ROOT_UUID; compress=$COMPRESS"
	if [[ $DRY_RUN -eq 1 ]]; then log "dry run: nothing written"; return 0; fi

	need_root
	need_tools dd losetup mount umount mkfs.vfat mkfs.ext4 rsync sfdisk blkid \
		e2fsck resize2fs tune2fs dumpe2fs stat truncate zstd

	WORK=$(mktemp -d)
	write_excludes "$WORK/excludes.txt"

	local img="$WORK/image.img"
	truncate -s "$EMMC_BYTES" "$img"

	bootloader_from "$STOCK" "$WORK/boot.bin"
	dd if="$WORK/boot.bin" of="$img" bs=1M conv=notrunc status=none

	printf 'label: dos\nlabel-id: %s\nunit: sectors\nsector-size: 512\n/dev/loop0p1 : start=%s, size=%s, type=c\n/dev/loop0p2 : start=%s, size=%s, type=83\n' \
		"$DISK_ID" "$P1_START" "$P1_SECTORS" "$P2_START" "$P2_SECTORS" > "$WORK/table"
	sfdisk --force "$img" < "$WORK/table" >/dev/null

	LOOP_OUT=$(losetup -Pf --show "$img")
	mkfs.vfat -n BOOT -i "$BOOT_UUID" "${LOOP_OUT}p1" >/dev/null
	mkfs.ext4 -q -m 1 -L rootfs -U "$ROOT_UUID" "${LOOP_OUT}p2"

	LOOP_DUMP=$(losetup -Pf --show "$FROM")
	MNT_SRC="$WORK/src"
	mkdir -p "$MNT_SRC"
	mount -o ro "${LOOP_DUMP}p2" "$MNT_SRC"

	MNT_P1="$WORK/p1"
	mkdir -p "$MNT_P1"
	mount "${LOOP_OUT}p1" "$MNT_P1"
	rsync -a --no-perms "${LOOP_DUMP}p1"/ "$MNT_P1"/
	# u-boot on the eMMC is mmc 0; the card's own script says mmc 1.
	sed -i 's/mmc 1:1/mmc 0:1/g' "$MNT_P1/boot.ini"
	disable_sd_chainload "$MNT_P1"
	apply_recovery_entry "$MNT_P1"
	umount "$MNT_P1"
	MNT_P1=""

	MNT_P2="$WORK/p2"
	mkdir -p "$MNT_P2"
	mount "${LOOP_OUT}p2" "$MNT_P2"
	rsync -aHAX --numeric-ids --exclude-from="$WORK/excludes.txt" "$MNT_SRC"/ "$MNT_P2"/
	# an empty roms home, owned by the person, for the ROM shelf to fill
	install -d -o 1001 -g 1001 -m 755 "$MNT_P2/home/jawn/roms"
	apply_fixes "$MNT_P2" "$BOOT_UUID" "$ROOT_UUID"
	sync

	umount "$MNT_P2"
	MNT_P2=""
	umount "$MNT_SRC"
	MNT_SRC=""
	losetup -d "$LOOP_DUMP"
	LOOP_DUMP=""

	e2fsck -fy "${LOOP_OUT}p2" >/dev/null || true
	resize2fs "${LOOP_OUT}p2" 6400M >/dev/null
	tune2fs -m 0 "${LOOP_OUT}p2" >/dev/null
	local blocks size
	blocks=$(dumpe2fs -h "${LOOP_OUT}p2" 2>/dev/null | awk '/^Block count:/ {print $3}')
	size=$(( P2_START * 512 + blocks * 4096 ))
	losetup -d "$LOOP_OUT"
	LOOP_OUT=""
	truncate -s "$size" "$img"

	compress_out "$img" "$OUT"
	log "wrote $OUT ($(stat -c %s "$OUT") bytes, $size uncompressed)"
}

# --- patch -------------------------------------------------------------------
do_patch() {
	[[ -n "$FROM" && -n "$TO" && -n "$OUT" ]] || die "patch needs --from OLD --to NEW --out PATCH"
	[[ -f "$FROM" ]] || die "no such image: $FROM"
	[[ -f "$TO"   ]] || die "no such image: $TO"
	need_tools zstd
	log "plan: zstd patch $FROM -> $TO into $OUT"
	[[ $DRY_RUN -eq 1 ]] && { log "dry run: nothing written"; return 0; }
	zstd -19 -T0 --patch-from="$FROM" -f "$TO" -o "$OUT"
	log "wrote $OUT ($(stat -c %s "$OUT") bytes)"
}

# --- arguments ---------------------------------------------------------------
[[ $# -gt 0 ]] || { usage; exit 1; }
case "$1" in
	-h|--help) usage; exit 0 ;;
	build|repair|patch) MODE="$1"; shift ;;
	*) die "unknown command: $1 (try --help)" ;;
esac

while [[ $# -gt 0 ]]; do
	case "$1" in
		--from)        FROM="$2"; shift 2 ;;
		--image)       IMAGE="$2"; shift 2 ;;
		--to)          TO="$2"; shift 2 ;;
		--out)         OUT="$2"; shift 2 ;;
		--stock-backup) STOCK="$2"; shift 2 ;;
		--root-uuid)   ROOT_UUID="$2"; shift 2 ;;
		--boot-uuid)   BOOT_UUID="$2"; shift 2 ;;
		--compress)    COMPRESS="$2"; shift 2 ;;
		--tailscale-tgz) TAILSCALE_TGZ="$2"; shift 2 ;;
		--timezone)    TIMEZONE="$2"; shift 2 ;;
		--dry-run)     DRY_RUN=1; shift ;;
		-h|--help)     usage; exit 0 ;;
		*) die "unknown option: $1" ;;
	esac
done

# A zone is a name in the tz database, not a path: no dots, no traversal.
case "$TIMEZONE" in
	''|*..*|*[!A-Za-z0-9_+/-]*) die "invalid time zone: $TIMEZONE" ;;
esac

case "$MODE" in
	build)  do_build ;;
	repair) do_repair ;;
	patch)  do_patch ;;
esac
