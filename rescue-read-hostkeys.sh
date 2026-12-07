#!/bin/bash
# SPDX-License-Identifier: MIT
# Run INSIDE the provider's rescue system (as root), never on the installed server.
# Reads the SSH host-key fingerprints of the INSTALLED system from its disk, strictly read-only, and
# prints three RECORD lines for the owner to copy from the KVM screen. Fails closed: any doubt is a STOP.
#   bash rescue-read-hostkeys.sh --expect-gb <N> /dev/sdX
#     /dev/sdX        the installed system's WHOLE disk (not a partition)
#     --expect-gb N   the VPS disk size shown in the provider's panel, in GB (decimal or binary: the
#                     disk must round to N in one of them). The exact byte count is printed for the record.
# Read-only by construction (from the R1 offline rehearsal, 29 Nov 2026):
#   block-level read-only on the disk and every partition BEFORE anything is mounted (blockdev --setro);
#   ext4 mounted ro,noload,nodev,nosuid,noexec on a freshly created private directory (no journal replay);
#   nothing from the installed disk is executed or sourced: os-release is parsed as plain KEY=value text;
#   every path read is checked to stay inside the mounted root (no symbolic links in the path, regular
#   files only); no repair tools; the read-only flags are left set until the rescue system is rebooted.
# Exit 0 only when every gate passes. The fingerprints are computed by the RESCUE system's ssh-keygen.
# The change-time cross-check is SUPPORTING evidence (inode times), not cryptographic proof.
set -u; umask 077
PATH=/usr/sbin:/usr/bin:/sbin:/bin; export PATH
MNT=""
STEP=start
p() { LC_ALL=C tr -cd '[:print:]\t\n'; }          # never echo control characters from the disk to the console
cleanup() { [ -n "$MNT" ] || return; mountpoint -q "$MNT" 2>/dev/null && umount "$MNT" 2>/dev/null; rmdir "$MNT" 2>/dev/null; }
stop() { echo "STOP [$STEP]: $*" | p; echo "RESULT: STOP. Do not record anything from this run; do not connect to the server. Report the STOP line for review."; cleanup; exit 1; }
say() { echo "$STEP: $*" | p; }
trap 'cleanup' EXIT

STEP=preflight
[ "$(id -u)" -eq 0 ] || stop "run as root in the rescue system"
GB=""; DEV=""
while [ $# -gt 0 ]; do
  case $1 in
    --expect-gb) [ $# -ge 2 ] || stop "--expect-gb needs a number"; GB=$2; shift 2 ;;
    /dev/*) [ -z "$DEV" ] || stop "only one disk may be given"; DEV=$1; shift ;;
    *) stop "usage: rescue-read-hostkeys.sh --expect-gb <N> /dev/<installed disk>" ;;
  esac
done
[ -n "$DEV" ] && [ -n "$GB" ] || stop "usage: rescue-read-hostkeys.sh --expect-gb <N> /dev/<installed disk>"
[[ $GB =~ ^[1-9][0-9]{0,5}$ ]] || stop "--expect-gb must be a whole number of GB"
for t in lsblk blkid blockdev findmnt mount umount mountpoint dumpe2fs ssh-keygen awk sort grep stat date \
         mktemp readlink head tr cut wc dirname; do
  type -P "$t" >/dev/null || stop "tool $t not found in the rescue system"
done
D=$(readlink -f "$DEV")
[ -b "$D" ] || stop "$DEV is not a block device"
[ "$(lsblk -dno TYPE "$D")" = disk ] || stop "$D is not a whole disk (give the disk, e.g. /dev/sdb, not a partition)"

# 1. identification: an unambiguous rescue root, exactly one other disk, of the expected size, unmounted
STEP=identify
lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,UUID,RO,MOUNTPOINTS | p
rootsrc=$(findmnt -nro SOURCE /); rootfs=$(findmnt -nro FSTYPE /)
[ -b "$rootsrc" ] || stop "unsupported rescue-root layout: / is '$rootsrc' ($rootfs), not a block device"
mapfile -t RDS < <(lsblk -nsrpo NAME,TYPE "$rootsrc" | awk '$2=="disk"{print $1}' | sort -u)
[ ${#RDS[@]} -eq 1 ] || stop "ambiguous rescue-root layout: / ($rootsrc) sits on ${#RDS[@]} disks: ${RDS[*]}"
RD=${RDS[0]}
[ "$RD" != "$D" ] || stop "$D holds the running rescue system's root ($rootsrc)"
# Candidates for an installed system are disks of at least 1 GiB. Smaller "disks" (a virtual floppy drive
# such as fd0, found in the 6 Dec rehearsal) cannot hold one; they are listed for the record, never chosen.
mapfile -t OTHERS < <(lsblk -bdnrpo NAME,TYPE,SIZE | awk -v r="$RD" '$2=="disk" && $1!=r && $3>=1073741824 {print $1}')
small=$(lsblk -bdnrpo NAME,TYPE,SIZE | awk -v r="$RD" '$2=="disk" && $1!=r && $3<1073741824 {printf "%s(%s bytes) ", $1, $3}')
[ -z "$small" ] || say "ignored as too small to hold an installed system (under 1 GiB): $small"
[ ${#OTHERS[@]} -eq 1 ] && [ "${OTHERS[0]}" = "$D" ] || stop "ambiguous disk layout: disks of 1 GiB or more other than the rescue root are [${OTHERS[*]}]; expected exactly $D"
bytes=$(blockdev --getsize64 "$D")
gbd=$(( (bytes + 500000000) / 1000000000 )); gbb=$(( (bytes + 536870912) / 1073741824 ))
[ "$gbd" = "$GB" ] || [ "$gbb" = "$GB" ] || stop "$D is $bytes bytes ($gbd GB, $gbb GiB), not the expected $GB GB"
mapfile -t PARTS < <(lsblk -nrpo NAME,TYPE "$D" | awk '$2=="part"{print $1}')
[ ${#PARTS[@]} -gt 0 ] || stop "no partitions on $D"
for n in "$D" "${PARTS[@]}"; do
  hit=$(findmnt -rn -S "$n" -o TARGET,OPTIONS)
  [ -z "$hit" ] || stop "$n is already mounted ($hit): evidence-preservation limitation; nothing further"
done
kids=$(lsblk -nrpo NAME,TYPE "$D" | awk '$2!="disk" && $2!="part"{print $1"("$2")"}' | tr '\n' ' ')
[ -z "$kids" ] || stop "storage layers present (LVM, RAID or encryption): $kids"
say "installed disk $D ($bytes bytes) with partitions ${PARTS[*]}; rescue root is $rootsrc on $RD"

# 2. block-level read-only before any mount
STEP=readonly
for n in "$D" "${PARTS[@]}"; do blockdev --setro "$n" || stop "blockdev --setro $n failed"; done
for n in "$D" "${PARTS[@]}"; do [ "$(blockdev --getro "$n")" = 1 ] || stop "$n is not read-only at block level"; done
say "block-level read-only set and confirmed on $D and ${#PARTS[@]} partition(s)"

# 3. find the root filesystem: exactly one ext4 partition holding etc/os-release and etc/ssh
STEP=filesystem
MNT=$(mktemp -d /run/mdn-installed.XXXXXXXX) || stop "cannot create a private mount directory"
[ -d "$MNT" ] && [ ! -L "$MNT" ] && [ "$(stat -c '%u %a' "$MNT")" = "0 700" ] || stop "mount directory $MNT is not a new root-only directory"
[ -z "$(ls -A "$MNT")" ] || stop "mount directory $MNT is not empty"
OPTS=ro,noload,nodev,nosuid,noexec
mount_ro() { # partition -> mounted on $MNT with every required option in force, or STOP
  mount -o "$OPTS" "$1" "$MNT" || stop "read-only mount of $1 failed (no repair is attempted)"
  local o; o=$(findmnt -rn -o OPTIONS "$MNT")
  for w in ro nodev nosuid noexec norecovery; do
    case ",$o," in *,"$w",*) ;; *) umount "$MNT"; stop "mount of $1 lacks $w ($o)" ;; esac
  done
}
ROOTP=""
for part in "${PARTS[@]}"; do
  t=$(blkid -o value -s TYPE "$part" 2>/dev/null)
  case "$t" in
    ext4) ;;
    vfat|"") continue ;;                       # EFI system partition, BIOS boot partition
    LVM2_member|crypto_LUKS|linux_raid_member) stop "$part is $t: unsupported here" ;;
    *) stop "unsupported filesystem '$t' on $part (this procedure handles ext4 only)" ;;
  esac
  dumpe2fs -h "$part" 2>/dev/null | grep -E '^(Filesystem state|Filesystem features):' | sed "s|^|$part |" | p
  if dumpe2fs -h "$part" 2>/dev/null | grep -q '^Filesystem features:.*needs_recovery'; then
    stop "$part has a journal that needs recovery: files read without replay may not be the final state; review required"
  fi
  mount_ro "$part"
  if { [ -L "$MNT/etc/os-release" ] || [ -e "$MNT/etc/os-release" ]; } && [ -e "$MNT/etc/ssh" ]; then
    [ -z "$ROOTP" ] || { umount "$MNT"; stop "more than one root filesystem ($ROOTP and $part)"; }
    ROOTP=$part
  fi
  umount "$MNT" || stop "unmount of $part failed"
done
[ -n "$ROOTP" ] || stop "no installed root filesystem found on $D"
mount_ro "$ROOTP"
say "installed root filesystem is $ROOTP, mounted $(findmnt -rn -o OPTIONS "$MNT")"
for t in ssh-keygen awk grep stat; do case "$(readlink -f "$(type -P "$t")")" in "$MNT"/*) stop "$t resolves inside the installed system" ;; esac; done

# Paths inside the installed root: every directory on the way must be a real directory (not a link), and
# every file read must be a regular file (not a link, device, FIFO or socket). Nothing leaves $MNT.
realdir() { local q=$MNT c; local -a cs; IFS=/ read -ra cs <<<"$1"
  for c in "${cs[@]}"; do [ -n "$c" ] || continue; q=$q/$c; [ -d "$q" ] && [ ! -L "$q" ] || return 1; done; }
regfile() { realdir "$(dirname "$1")" && [ -f "$MNT/$1" ] && [ ! -L "$MNT/$1" ]; }

# 4. the installed system (os-release parsed, never run) and its host keys
STEP=installed
realdir etc || stop "etc is not a plain directory"
OSREL=etc/os-release
if [ -L "$MNT/$OSREL" ]; then                      # Ubuntu: etc/os-release -> ../usr/lib/os-release
  case "$(readlink "$MNT/$OSREL")" in
    ../usr/lib/os-release|/usr/lib/os-release) OSREL=usr/lib/os-release ;;   # resolved inside $MNT, never via /
    *) stop "etc/os-release links to an unexpected place: $(readlink "$MNT/$OSREL")" ;;
  esac
fi
regfile "$OSREL" || stop "$OSREL is not a regular file inside the installed root"
[ "$(stat -c %s "$MNT/$OSREL")" -le 4096 ] || stop "$OSREL is unexpectedly large"
badl=$(LC_ALL=C grep -nvE '^([A-Z][A-Z0-9_]*=.*|#.*|[[:space:]]*)$' "$MNT/$OSREL" | head -1 | cut -d: -f1)
[ -z "$badl" ] || stop "$OSREL is not plain KEY=value text (line $badl); it is never run as code"
osval() { # KEY -> $OV (no subshell, so a STOP really stops); exactly one line; a plain or double-quoted value of safe characters only
  local n v q='^"([A-Za-z0-9._ ()-]*)"$' u='^[A-Za-z0-9._-]*$'
  n=$(grep -cE "^$1=" "$MNT/$OSREL"); [ "$n" = 1 ] || stop "$OSREL has $n $1 lines"
  v=$(grep -E "^$1=" "$MNT/$OSREL" | cut -d= -f2-)
  if [[ $v =~ $q ]]; then v=${BASH_REMATCH[1]}; elif ! [[ $v =~ $u ]]; then stop "$OSREL $1 has an unsafe value"; fi
  OV=$v
}
osval ID; id=$OV; osval VERSION_ID; id="$id/$OV"
[ "$id" = ubuntu/24.04 ] || stop "installed system is '$id', not ubuntu/24.04"
osval PRETTY_NAME; pretty=$OV
hn=unreadable; regfile etc/hostname && hn=$(head -c 64 "$MNT/etc/hostname" | tr -cd 'A-Za-z0-9.-')
say "installed system: $pretty (os-release parsed as text from $OSREL); hostname file: $hn"
realdir etc/ssh || stop "etc/ssh is not a plain directory inside the installed root"
shopt -s nullglob
pubs=""; privs=""
for f in "$MNT"/etc/ssh/ssh_host_*; do
  b=${f##*/}
  case $b in *.pub) pubs="$pubs$b " ;; *) privs="$privs$b " ;; esac
done
pubs=$(tr ' ' '\n' <<<"$pubs" | grep . | sort | tr '\n' ' '); privs=$(tr ' ' '\n' <<<"$privs" | grep . | sort | tr '\n' ' ')
[ "$pubs" = "ssh_host_ecdsa_key.pub ssh_host_ed25519_key.pub ssh_host_rsa_key.pub " ] || stop "public host keys are not exactly ecdsa, ed25519, rsa: [$pubs]"
[ "$privs" = "ssh_host_ecdsa_key ssh_host_ed25519_key ssh_host_rsa_key " ] || stop "private host keys are not exactly ecdsa, ed25519, rsa: [$privs]"
for t in ed25519 ecdsa rsa; do
  for f in etc/ssh/ssh_host_${t}_key etc/ssh/ssh_host_${t}_key.pub; do
    regfile "$f" || stop "$f is missing or a link, or not a regular file"
  done
done
regfile etc/ssh/sshd_config || stop "etc/ssh/sshd_config is missing or a link, or not a regular file"
CONF=("$MNT/etc/ssh/sshd_config")
if [ -L "$MNT/etc/ssh/sshd_config.d" ] || [ -e "$MNT/etc/ssh/sshd_config.d" ]; then
  realdir etc/ssh/sshd_config.d || stop "etc/ssh/sshd_config.d is not a plain directory"
  for f in "$MNT"/etc/ssh/sshd_config.d/* "$MNT"/etc/ssh/sshd_config.d/.[!.]*; do
    regfile "${f#$MNT/}" || stop "${f#$MNT} is not a regular file"
    case $f in *.conf) CONF+=("$f") ;; esac
  done
fi
shopt -u nullglob
inc=$(grep -hiE '^[[:space:]]*Include[[:space:]]' "${CONF[@]}" | grep -viE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf[[:space:]]*$')
[ -z "$inc" ] || stop "sshd configuration includes other files: $inc"
redir=$(grep -hiE '^[[:space:]]*(HostKey|HostCertificate|HostKeyAgent)[[:space:]]' "${CONF[@]}")
[ -z "$redir" ] || stop "sshd configuration points at other host keys: $redir"
declare -A FP
for t in ed25519 ecdsa rsa; do
  f=$MNT/etc/ssh/ssh_host_${t}_key.pub
  l=$(ssh-keygen -lf "$f" 2>/dev/null) || stop "${f#$MNT} is not a valid public key"
  bits=$(awk '{print $1}' <<<"$l"); fp=$(awk '{print $2}' <<<"$l"); ty=$(awk '{print $NF}' <<<"$l")
  case $t in
    ed25519) [ "$ty" = "(ED25519)" ] || stop "${f#$MNT} is $ty, not ED25519" ;;
    ecdsa)   [ "$ty" = "(ECDSA)" ] && [ "$bits" = 256 ] || stop "${f#$MNT} is $bits $ty, not 256-bit ECDSA" ;;
    rsa)     [ "$ty" = "(RSA)" ] && [[ $bits =~ ^[0-9]+$ ]] && [ "$bits" -ge 3072 ] || stop "${f#$MNT} is $bits $ty, not RSA of at least 3072 bits" ;;
  esac
  [[ $fp =~ ^SHA256:[A-Za-z0-9+/]{43}$ ]] || stop "unexpected fingerprint format for $t"
  FP[$t]=$fp
done
[ "$(printf '%s\n' "${FP[@]}" | sort -u | wc -l)" = 3 ] || stop "two host keys have the same fingerprint"

# 5. not the rescue system's own keys
STEP=not-rescue
for f in /etc/ssh/ssh_host_*_key.pub; do
  [ -e "$f" ] || continue
  r=$(ssh-keygen -lf "$f" 2>/dev/null | awk '{print $2}')
  for t in ed25519 ecdsa rsa; do [ "$r" != "${FP[$t]}" ] || stop "the $t key equals the rescue system's own key ($f)"; done
done
say "none of the three keys is a rescue-system key"

# 6. cloud-init's key-generation evidence on the disk. REQUIRED for a freshly reinstalled server: missing,
#    ambiguous or inconsistent evidence is a STOP for review, never a silent downgrade.
#    This is SUPPORTING evidence (inode change times can be forged with offline disk access), not proof.
STEP=cross-check
realdir var/lib/cloud/instances || stop "no cloud-init instance record on the disk: key-generation evidence missing; review required"
shopt -s nullglob; insts=("$MNT"/var/lib/cloud/instances/*); shopt -u nullglob
[ ${#insts[@]} -eq 1 ] || stop "${#insts[@]} cloud-init instance records on the disk (expected exactly 1 after a fresh reinstall); review required"
inst=${insts[0]#$MNT/}
regfile "$inst/sem/config_ssh" || stop "cloud-init key-generation record ($inst/sem/config_ssh) missing or not a regular file; review required"
semc=$(stat -c %Z "$MNT/$inst/sem/config_ssh")
[[ $semc =~ ^[0-9]+$ ]] || stop "cloud-init key-generation record has no usable change time; review required"
for t in ed25519 ecdsa rsa; do
  for f in etc/ssh/ssh_host_${t}_key etc/ssh/ssh_host_${t}_key.pub; do
    c=$(stat -c %Z "$MNT/$f")
    [ "$c" -le $((semc + 5)) ] || stop "/$f changed after cloud-init generated the host keys ($(date -u -d @"$c" +%FT%TZ) is later than $(date -u -d @"$semc" +%FT%TZ))"
    [ "$c" -ge $((semc - 300)) ] || stop "/$f is older than cloud-init's key generation ($(date -u -d @"$c" +%FT%TZ), record $(date -u -d @"$semc" +%FT%TZ)): not generated on this first boot; review required"
  done
done
say "host keys unchanged since cloud-init generated them ($(date -u -d @"$semc" +%FT%TZ)); supporting evidence only (inode change times), not cryptographic proof"
# cloud-init's printed fingerprint block, if an image keeps one in its output log (Ubuntu usually does not)
log=var/log/cloud-init-output.log
if [ -L "$MNT/$log" ] || [ -e "$MNT/$log" ]; then
  regfile "$log" || stop "/$log is not a regular file inside the installed root"
  if grep -q 'BEGIN SSH HOST KEY FINGERPRINTS' "$MNT/$log"; then
    ci=$(sed -n '/BEGIN SSH HOST KEY FINGERPRINTS/,/END SSH HOST KEY FINGERPRINTS/p' "$MNT/$log" | grep -oE 'SHA256:[A-Za-z0-9+/]{43}' | sort -u)
    want=$(printf '%s\n' "${FP[@]}" | sort -u)
    [ "$ci" = "$want" ] || stop "cloud-init's first-boot record differs from the keys on disk"
    say "cloud-init's printed first-boot record matches all three keys"
  else
    say "NOTE: no printed fingerprint block in cloud-init's output log (normal for Ubuntu images)"
  fi
fi

STEP=record
umount "$MNT" || stop "unmount failed"
for t in ed25519 ecdsa rsa; do echo "RECORD $t ${FP[$t]}"; done
echo "RESULT: OK. Copy the three RECORD lines exactly. Block-level read-only stays set until the rescue system reboots."
exit 0
