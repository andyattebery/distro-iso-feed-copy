#!/usr/bin/env bash
#
# Tests for distro-iso-feed-copy. They need Linux and root, because the script mounts a drive. In a container:
#
#   docker run --rm -v "$PWD":/src:ro -w /src ubuntu:22.04 bash -c \
#     'apt-get -qq update && apt-get -qq install -y rsync jq curl unzip bzip2 xz-utils zip > /dev/null && tests/run-tests.sh'
#
# With mkfs.exfat, losetup and mount.exfat-fuse, the drive is a real exFAT file system in an image file. Without them, the programs in
# tests/stand-ins move a folder in place of mounting a drive.
#
#   tests/run-tests.sh --exfat     refuses to run with the stand-ins
#   SCRIPT=FILE tests/run-tests.sh tests another copy of the script
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script=${SCRIPT:-$here/../distro-iso-feed-copy}
folder=distro-iso-feed

export REAL=''
command -v mkfs.exfat > /dev/null && command -v losetup > /dev/null && command -v mount.exfat-fuse > /dev/null && REAL=yes
[[ $(id -u) == 0 ]] || { echo "the script mounts a drive, so its tests need root" >&2; exit 2; }
[[ ${1:-} != --exfat || $REAL ]] || { echo "mkfs.exfat, losetup or mount.exfat-fuse is missing" >&2; exit 2; }
if [[ $REAL ]]; then echo 'The drive is a real exFAT file system.'; else echo 'The drive is a folder, moved by the stand-ins.'; fi

# ---------------------------------------------------------------- one case ---

passed=0 failed=0 name='' problems='' out='' loop=''
export CASE=''

begin() { # name
  name=$1 problems=''
  CASE=$(mktemp -d)
  mkdir -p "$CASE"/{source/.state,originals,drive,by-id}
  echo '{"schema": 1, "variants": {}}' > "$CASE/source/.state/state.json"
  if [[ $REAL ]]; then
    truncate -s 300M "$CASE/drive.img"
    loop=$(losetup -f)
    # A container only has the devices that were there when it started.
    [[ -e $loop ]] || mknod "$loop" b 7 "${loop#/dev/loop}"
    losetup "$loop" "$CASE/drive.img" && mkfs.exfat "$loop" > /dev/null || exit 1
    ln -s "$loop" "$CASE/by-id/usb-Test_Drive_0123456789-0:0-part1"
  else
    ln -s "$CASE/drive" "$CASE/by-id/usb-Test_Drive_0123456789-0:0-part1"
  fi
}

end() {
  local line
  if [[ $problems ]]; then
    failed=$((failed + 1))
    printf 'FAIL  %s\n' "$name"
    while IFS= read -r line; do printf '        %s\n' "$line"; done <<< "${problems}The last output was:"$'\n'"$out"
  else
    passed=$((passed + 1))
    printf 'ok    %s\n' "$name"
  fi
  [[ ! $loop ]] || losetup -d "$loop"
  loop=''
  rm -r "$CASE"
}

bad() { problems+="$*"$'\n'; }

config() { # the list of distros, then lines to add
  cat > "$CASE/config" << EOF
SOURCE=$CASE/source
DRIVE=$CASE/by-id/usb-Test_Drive_0123456789-0:0-part1
FILE_SYSTEM=${REAL:+exfat-fuse}
FOLDER=$folder
DISTROS="$1"
PUSHOVER_TOKEN=token-1234
PUSHOVER_USER=user-5678
LOCK=$CASE/lock
EOF
  shift
  printf '%s\n' "$@" >> "$CASE/config"
}

# ------------------------------------------------------------- the source ---

random() { head -c "$(($1 * 1024))" /dev/urandom; } # KB

record() { # name, file, version: the downloader's record of a file that is there
  jq --arg name "$1" --arg file "$2" --arg version "$3" --argjson size "$(stat -c %s "$CASE/source/$2")" \
    '.variants[$name] = {filename: $file, version: $version, size_on_disk: $size}' "$CASE/source/.state/state.json" > "$CASE/state.new" &&
    mv "$CASE/state.new" "$CASE/source/.state/state.json"
}

placed() { # name, file, version, KB: a new ISO takes the place of the old one, as the downloader does it
  local old
  old=$(jq -r --arg name "$1" '.variants[$name].filename // empty' "$CASE/source/.state/state.json")
  [[ ! $old ]] || rm -f "$CASE/source/$old"
  random "${4:-64}" > "$CASE/source/$2"
  record "$@"
}

fingerprint() {
  (cd "$CASE/source" && find . -printf '%p %y %s %T@ %l\n' | sort && find . -type f -exec sha256sum {} + | sort)
}

# -------------------------------------------------------------- the drive ---

open() { [[ ! $REAL ]] || mount -t exfat-fuse "$loop" "$CASE/drive" > /dev/null; }
close() { [[ ! $REAL ]] || umount "$CASE/drive"; }

put() { # path, KB
  open
  mkdir -p "$(dirname "$CASE/drive/$1")"
  random "${2:-4}" > "$CASE/drive/$1"
  close
}

leave_free() { # KB, by way of a big file that isn't the script's
  open
  truncate -s "$(($("$here/stand-ins/df" --output=avail -B1 "$CASE/drive" | tail -n 1) - $1 * 1024))" "$CASE/drive/Win11.iso"
  close
}

# A file that is written again gets today's date.
age() { open; find "$CASE/drive" -type f -exec touch -d 2026-01-01 {} +; close; }
expect_not_written_again() {
  local new
  open; new=$(find "$CASE/drive" -type f -newermt 2026-01-02 -printf '%P\n'); close
  [[ ! $new ]] || bad "written again: $new"
}

expect_drive() { # all files that should be there, each as PATH, or as PATH=FILE with the same content as FILE
  local arg paths=() have
  open
  for arg; do
    paths+=("${arg%%=*}")
    [[ $arg != *=* ]] || cmp -s "$CASE/drive/${arg%%=*}" "$CASE/${arg#*=}" || bad "${arg%%=*} on the drive isn't the same as ${arg#*=}"
  done
  have=$(cd "$CASE/drive" && find . -type f -printf '%P\n' | sort)
  close
  [[ $have == "$(printf '%s\n' "${paths[@]}" | sort)" ]] ||
    bad "on the drive:"$'\n'"$have"$'\n'"and not:"$'\n'"$(printf '%s\n' "${paths[@]}" | sort)"
}

# ---------------------------------------------------------------- the run ---

run() { # arguments for the script
  local before
  before=$(fingerprint)
  rm -f "$CASE"/{curl.args,curl.stdin,mounts}
  out=$(PATH="$here/stand-ins:$PATH" "$script" -c "$CASE/config" "$@" 2>&1)
  rc=$?
  after_run "$before"
}

start() { # a file for the output; in the background, in a process group of its own
  PATH="$here/stand-ins:$PATH" setsid "$script" -c "$CASE/config" > "$CASE/$1" 2>&1 &
}

after_run() { # the fingerprint from before
  local left
  [[ $(fingerprint) == "$1" ]] || bad "THE SOURCE FOLDER CHANGED"$'\n'"$(diff <(echo "$1") <(fingerprint))"
  left=$(compgen -G '/run/distro-iso-feed-copy.*'; compgen -G '/var/tmp/distro-iso-feed-copy.*')
  [[ ! $left ]] || bad "left behind: $left"
  [[ $out$(cat "$CASE/curl.args" 2> /dev/null) != *token-1234* ]] || bad "the token is in the output or in curl's arguments"
}

copying() { compgen -G "/run/distro-iso-feed-copy.*/$folder/.*.iso.*" > /dev/null; } # rsync's temporary file
wait_until() { # a command
  local i
  for ((i = 0; i < 100; i++)); do "$@" && return; sleep 0.1; done
  bad "it didn't come to this within 10 seconds: $*"
}

expect_rc() { [[ $rc == "$1" ]] || bad "exit code $rc, and not $1"; }
expect_out() { [[ $out == *"$1"* ]] || bad "the output doesn't have: $1"; }
expect_message() { # title, then texts that are in it
  local title=$1 text sent
  sent=$(cat "$CASE/curl.args" 2> /dev/null)
  [[ $(grep '^title=' <<< "$sent") == "title=$title" ]] || bad "no message '$title', but: $sent"
  shift
  for text; do [[ $sent == *"$text"* ]] || bad "the message doesn't have '$text', but: $sent"; done
}
expect_no_message() { [[ ! -e $CASE/curl.args ]] || bad "a message was sent: $(< "$CASE/curl.args")"; }
expect_not_mounted() { [[ ! -e $CASE/mounts ]] || bad "it mounted the drive"; }

# ------------------------------------------------------------------ cases ---

begin 'the first run copies the ISOs on the list'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
placed arch:iso archlinux-2026.12.01-x86_64.iso 2026.12.01
placed alpine:standard alpine-standard-3.23.2-x86_64.iso 3.23.2
config 'debian:netinst arch:iso'
run
expect_rc 0
expect_message 'ISO drive updated' \
  $'message=Copied:\narchlinux-2026.12.01-x86_64.iso\ndebian-13.8.0-amd64-netinst.iso\nYou can unplug the drive.'
expect_drive \
  "$folder/archlinux-2026.12.01-x86_64.iso=source/archlinux-2026.12.01-x86_64.iso" \
  "$folder/debian-13.8.0-amd64-netinst.iso=source/debian-13.8.0-amd64-netinst.iso"
end

begin 'the second run writes nothing'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
placed arch:iso archlinux-2026.12.01-x86_64.iso 2026.12.01
config 'debian:netinst arch:iso'
run
age
run
expect_rc 0
expect_message 'ISO drive is up to date' 'message=You can unplug the drive.'
expect_drive "$folder/archlinux-2026.12.01-x86_64.iso" "$folder/debian-13.8.0-amd64-netinst.iso"
expect_not_written_again
end

begin 'a new version replaces the old one, and nothing outside the folder is touched'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
config 'debian:netinst'
run
put "$folder/._debian-13.8.0-amd64-netinst.iso"
put Win11_24H2_English_x64.iso
put debian-12.11.0-amd64-netinst.iso
placed debian:netinst debian-13.9.0-amd64-netinst.iso 13.9.0
run
expect_rc 0
expect_message 'ISO drive updated' \
  $'message=Copied:\ndebian-13.9.0-amd64-netinst.iso\nDeleted:\ndebian-13.8.0-amd64-netinst.iso\nYou can unplug the drive.'
expect_drive Win11_24H2_English_x64.iso debian-12.11.0-amd64-netinst.iso \
  "$folder/debian-13.9.0-amd64-netinst.iso=source/debian-13.9.0-amd64-netinst.iso"
end

begin 'a rolling image gets its version into the file name'
placed nixos:minimal latest-nixos-minimal-x86_64-linux.iso 26.11.1
config 'nixos:minimal'
run
expect_drive "$folder/latest-nixos-minimal-x86_64-linux_26.11.1.iso=source/latest-nixos-minimal-x86_64-linux.iso"
placed nixos:minimal latest-nixos-minimal-x86_64-linux.iso 26.11.2 # with the same size
run
expect_rc 0
expect_message 'ISO drive updated' latest-nixos-minimal-x86_64-linux_26.11.1.iso latest-nixos-minimal-x86_64-linux_26.11.2.iso
expect_drive "$folder/latest-nixos-minimal-x86_64-linux_26.11.2.iso=source/latest-nixos-minimal-x86_64-linux.iso"
end

begin 'a name taken off the list: its ISO goes'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
placed arch:iso archlinux-2026.12.01-x86_64.iso 2026.12.01
config 'debian:netinst arch:iso'
run
config 'debian:netinst'
run
expect_rc 0
expect_message 'ISO drive updated' $'message=Deleted:\narchlinux-2026.12.01-x86_64.iso\nYou can unplug the drive.'
expect_drive "$folder/debian-13.8.0-amd64-netinst.iso"
end

begin 'a typo in the list, with room: nothing is deleted'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
placed arch:iso archlinux-2026.12.01-x86_64.iso 2026.12.01
config 'debian:netinst arch:iso'
run
placed debian:netinst debian-13.9.0-amd64-netinst.iso 13.9.0
config 'debian:netinst arch:isoo'
run
expect_rc 1
expect_message 'ISO drive: a problem' "arch:isoo isn't one of the downloaded distros" debian-13.9.0-amd64-netinst.iso
expect_drive "$folder/archlinux-2026.12.01-x86_64.iso" "$folder/debian-13.8.0-amd64-netinst.iso" \
  "$folder/debian-13.9.0-amd64-netinst.iso=source/debian-13.9.0-amd64-netinst.iso"
end

begin 'a typo in the list, without room for old and new: the old ones go'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0 3072
placed arch:iso archlinux-2026.12.01-x86_64.iso 2026.12.01 1024
config 'debian:netinst arch:iso'
run
leave_free 2048
placed debian:netinst debian-13.9.0-amd64-netinst.iso 13.9.0 4096
config 'debian:netinst arch:isoo'
run
expect_rc 1
expect_message 'ISO drive: a problem' "arch:isoo isn't one of the downloaded distros"
expect_drive Win11.iso "$folder/debian-13.9.0-amd64-netinst.iso=source/debian-13.9.0-amd64-netinst.iso"
end

begin 'a source that is being replaced: not copied, and nothing is deleted'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
placed arch:iso archlinux-2026.12.01-x86_64.iso 2026.12.01
placed tails:iso tails-amd64-7.19.iso 7.19
config 'debian:netinst arch:iso tails:iso'
run
placed debian:netinst debian-13.9.0-amd64-netinst.iso 13.9.0
random 1 >> "$CASE/source/debian-13.9.0-amd64-netinst.iso" # another size than in state.json
placed tails:iso tails-amd64-7.20.iso 7.20
rm "$CASE/source/tails-amd64-7.20.iso"
run
expect_rc 0
expect_message 'ISO drive: not complete yet' 'debian:netinst tails:iso'
expect_drive "$folder/archlinux-2026.12.01-x86_64.iso" "$folder/debian-13.8.0-amd64-netinst.iso" "$folder/tails-amd64-7.19.iso"
end

begin 'packed images are unpacked once'
cd "$CASE/originals" || exit 1
for file in mt86plus64.iso openwrt-25.12-x86-64.img slackware-15.1.iso void-20261101.iso; do random 64 > "$file"; done
echo 'read me' > README.txt
zip -q "$CASE/source/mt86plus_9.20.iso.zip" README.txt mt86plus64.iso
gzip -c openwrt-25.12-x86-64.img > "$CASE/source/openwrt-25.12-x86-64.img.gz"
bzip2 -c slackware-15.1.iso > "$CASE/source/slackware-15.1.iso.bz2"
xz -c void-20261101.iso > "$CASE/source/void-20261101.iso.xz"
cd / || exit 1
record memtest:iso mt86plus_9.20.iso.zip 9.20
record openwrt:x86-64 openwrt-25.12-x86-64.img.gz 25.12
record slackware:iso slackware-15.1.iso.bz2 15.1
record void:base void-20261101.iso.xz 20261101
config 'memtest:iso openwrt:x86-64 slackware:iso void:base'
unpacked=(
  "$folder/mt86plus_9.20.iso=originals/mt86plus64.iso"
  "$folder/openwrt-25.12-x86-64.img=originals/openwrt-25.12-x86-64.img"
  "$folder/slackware-15.1.iso=originals/slackware-15.1.iso"
  "$folder/void-20261101.iso=originals/void-20261101.iso"
)
run
expect_rc 0
expect_message 'ISO drive updated' mt86plus_9.20.iso openwrt-25.12-x86-64.img slackware-15.1.iso void-20261101.iso
expect_drive "${unpacked[@]}"
# With garbage of the same size as their source, unpacking them again would fail.
for file in "$CASE"/source/*.*; do
  size=$(stat -c %s "$file")
  head -c "$size" /dev/urandom > "$file"
done
age
run
expect_rc 0
expect_message 'ISO drive is up to date'
expect_drive "${unpacked[@]}"
expect_not_written_again
# A new version of one of them.
random 64 > "$CASE/originals/void-20261201.iso"
rm "$CASE/source/void-20261101.iso.xz"
xz -c "$CASE/originals/void-20261201.iso" > "$CASE/source/void-20261201.iso.xz"
record void:base void-20261201.iso.xz 20261201
run
expect_rc 0
expect_message 'ISO drive updated' $'message=Copied:\nvoid-20261201.iso\nDeleted:\nvoid-20261101.iso\nYou can unplug the drive.'
expect_drive "${unpacked[@]:0:3}" "$folder/void-20261201.iso=originals/void-20261201.iso"
end

begin 'packed files that are cut off: a problem, and the others are copied'
cd "$CASE/originals" || exit 1
random 64 > image.iso
zip -q whole.zip image.iso
gzip -c image.iso > whole.gz
bzip2 -c image.iso > whole.bz2
xz -c image.iso > whole.xz
for ending in zip gz bz2 xz; do
  head -c 40000 "whole.$ending" > "$CASE/source/cut-1.0-$ending.iso.$ending"
  record "cut:$ending" "cut-1.0-$ending.iso.$ending" 1.0
done
cd / || exit 1
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
config 'cut:zip cut:gz cut:bz2 cut:xz debian:netinst'
run
expect_rc 1
expect_message 'ISO drive: a problem' "cut-1.0-zip.iso.zip couldn't be unpacked" "cut-1.0-gz.iso.gz couldn't be unpacked" \
  "cut-1.0-bz2.iso.bz2 couldn't be unpacked" "cut-1.0-xz.iso.xz couldn't be unpacked"
expect_drive "$folder/debian-13.8.0-amd64-netinst.iso"
end

for first in a:plain b:plain; do
  begin "x.iso and x.iso.xz have one file name, and ${first/plain/} is the plain one: a problem, and both sources stay"
  packed=$([[ $first == a:plain ]] && echo b:packed || echo a:packed)
  random 64 > "$CASE/originals/x-1.0.iso"
  xz -c "$CASE/originals/x-1.0.iso" > "$CASE/source/x-1.0.iso.xz"
  record "$packed" x-1.0.iso.xz 1.0
  placed "$first" x-1.0.iso 1.0
  config "$first $packed"
  run
  expect_rc 1
  if [[ $first == a:plain ]]; then
    expect_message 'ISO drive: a problem' 'b:packed would have the same file name as another one: x-1.0.iso'
    expect_drive "$folder/x-1.0.iso=source/x-1.0.iso"
  else
    expect_message 'ISO drive: a problem' 'b:plain would have the same file name as another one: x-1.0.iso'
    expect_drive "$folder/x-1.0.iso=originals/x-1.0.iso"
  fi
  end
done

begin 'the list over several lines, with a name twice'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
placed arch:iso archlinux-2026.12.01-x86_64.iso 2026.12.01
config $'debian:netinst\n  arch:iso\n\n\tdebian:netinst\n'
run
expect_rc 0
expect_message 'ISO drive updated'
expect_drive "$folder/archlinux-2026.12.01-x86_64.iso" "$folder/debian-13.8.0-amd64-netinst.iso"
end

begin 'an empty list: nothing is mounted, and nothing is deleted'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
config 'debian:netinst'
run
for list in '' ' ' $'\n\t\n'; do
  config "$list"
  run
  expect_rc 2
  expect_not_mounted
  expect_drive "$folder/debian-13.8.0-amd64-netinst.iso"
done
end

begin 'state.json with schema 2, or missing: no ISO changes'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
config 'debian:netinst'
run
age
placed debian:netinst debian-13.9.0-amd64-netinst.iso 13.9.0
sed -i 's/"schema": 1/"schema": 2/' "$CASE/source/.state/state.json"
run
expect_rc 1
expect_message 'ISO drive: a problem' "can't use $CASE/source/.state/state.json"
expect_drive "$folder/debian-13.8.0-amd64-netinst.iso"
expect_not_written_again
rm "$CASE/source/.state/state.json"
run
expect_rc 1
expect_message 'ISO drive: a problem' "can't use $CASE/source/.state/state.json"
expect_drive "$folder/debian-13.8.0-amd64-netinst.iso"
expect_not_written_again
end

begin 'the list needs more than the drive has: no ISO changes'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0 3072
config 'debian:netinst'
run
leave_free 2048
age
placed debian:netinst debian-13.9.0-amd64-netinst.iso 13.9.0 8192
run
expect_rc 1
expect_message 'ISO drive: a problem' 'the list needs 8.4MB, and the drive has room for 5.'
expect_drive Win11.iso "$folder/debian-13.8.0-amd64-netinst.iso"
expect_not_written_again
end

begin 'no room for old and new together: the old one goes first'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0 3072
config 'debian:netinst'
run
leave_free 2048
placed debian:netinst debian-13.9.0-amd64-netinst.iso 13.9.0 4096
run
expect_rc 0
expect_message 'ISO drive updated' debian-13.9.0-amd64-netinst.iso debian-13.8.0-amd64-netinst.iso
expect_drive Win11.iso "$folder/debian-13.9.0-amd64-netinst.iso=source/debian-13.9.0-amd64-netinst.iso"
end

begin 'FOLDER is empty or a path: nothing is mounted'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
put Win11.iso
for value in '' . .. ../x a/b /; do
  config 'debian:netinst' "FOLDER=$value"
  run
  expect_rc 2
  expect_not_mounted
  expect_drive Win11.iso
done
end

begin 'without the drive: exit code 3, and no message'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
config 'debian:netinst'
rm "$CASE"/by-id/*
run
expect_rc 3
expect_out 'not connected'
expect_no_message
expect_not_mounted
end

begin 'the drive is already mounted: a problem, and it stays mounted'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
config 'debian:netinst'
if [[ $REAL ]]; then open; else touch "$CASE/mounted-elsewhere"; fi
run
expect_rc 1
expect_message 'ISO drive: a problem' 'is already mounted'
expect_not_mounted
[[ ! $REAL ]] || findmnt "$CASE/drive" > /dev/null || bad "it was unmounted"
close
end

begin 'a step fails that has no message of its own: the message has its line'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
config 'debian:netinst'
line=$(grep -n '^mkdir ' "$script" | cut -d : -f 1)
put "$folder" # a file where the folder should be
run
expect_rc 1
expect_message 'ISO drive: a problem' "the script stopped at line $line"
expect_drive "$folder"
if [[ $REAL ]]; then
  open; rm "$CASE/drive/$folder"; close
  blockdev --setro "$loop"
  run
  expect_rc 1
  expect_message 'ISO drive: a problem' "the script stopped at line $line"
  expect_drive
  blockdev --setrw "$loop"
fi
end

begin "umount fails: don't unplug it, and every file is still there"
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
config 'debian:netinst'
put Win11.iso
touch "$CASE/umount-fails"
run
expect_rc 1
expect_message 'ISO drive: a problem' "the drive couldn't be unmounted" "Don't unplug the drive yet."
mounted=$(< "$CASE/mounts")
[[ $problems == "left behind: $mounted"$'\n' ]] && problems='' # as it should be here
rm "$CASE/umount-fails"
if ! "$here/stand-ins/umount" "$mounted" || ! rmdir "$mounted"; then bad "$mounted wasn't mounted any more"; fi
expect_drive Win11.iso "$folder/debian-13.8.0-amd64-netinst.iso=source/debian-13.8.0-amd64-netinst.iso"
end

if [[ $REAL ]]; then
  begin 'the file system goes away during the copy: a problem, and the next run finishes'
  placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0 8192
  config 'debian:netinst'
  before=$(fingerprint)
  echo 1024 > "$CASE/slow"
  start out
  wait_until copying
  pkill -KILL -f 'mount.exfat-fuse .*/run/distro-iso-feed-copy' || bad "no exfat-fuse process"
  wait $!
  rc=$? out=$(< "$CASE/out")
  after_run "$before"
  expect_rc 1
  expect_message 'ISO drive: a problem' 'rsync stopped with code'
  rm "$CASE/slow"
  run
  expect_rc 0
  expect_message 'ISO drive updated'
  expect_drive "$folder/debian-13.8.0-amd64-netinst.iso=source/debian-13.8.0-amd64-netinst.iso"
  end
fi

begin '-q sends no message, neither for a success nor for a problem'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
config 'debian:netinst'
run -q
expect_rc 0
expect_out 'ISO drive updated'
expect_no_message
config 'debian:netinst arch:isoo'
run --quiet
expect_rc 1
expect_out "arch:isoo isn't one of the downloaded distros"
expect_no_message
echo '{"schema": 2}' > "$CASE/source/.state/state.json"
run -q
expect_rc 1
expect_out "can't use"
expect_no_message
end

begin "Pushover can't be reached: exit code 1, and the ISOs are there"
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
config 'debian:netinst'
touch "$CASE/offline"
run
expect_rc 1
expect_drive "$folder/debian-13.8.0-amd64-netinst.iso=source/debian-13.8.0-amd64-netinst.iso"
end

begin "the token goes in through curl's stdin"
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
config 'debian:netinst'
run # looks for the token in the output and in curl's arguments, as after every run
expect_rc 0
[[ $(< "$CASE/curl.stdin") == $'form-string = "token=token-1234"\nform-string = "user=user-5678"' ]] || bad "stdin: $(< "$CASE/curl.stdin")"
end

begin 'without a token or a user key: no message'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
config 'debian:netinst' 'PUSHOVER_TOKEN='
run
expect_rc 0
expect_no_message
config 'debian:netinst' 'PUSHOVER_USER='
run
expect_rc 0
expect_no_message
end

begin 'two runs at once: the second one waits, and has nothing to do'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0 3072
config 'debian:netinst'
before=$(fingerprint)
echo 1024 > "$CASE/slow"
start out.1
one=$!
wait_until copying
start out.2
two=$!
sleep 1
[[ $(wc -l < "$CASE/mounts") == 1 ]] || bad "the second run didn't wait"
wait $one || bad "the first run failed"
wait $two || bad "the second run failed"
out=$(cat "$CASE"/out.[12])
after_run "$before"
grep -qx 'ISO drive updated' "$CASE/out.1" || bad "the first run said: $(< "$CASE/out.1")"
grep -qx 'ISO drive is up to date' "$CASE/out.2" || bad "the second run said: $(< "$CASE/out.2")"
expect_drive "$folder/debian-13.8.0-amd64-netinst.iso=source/debian-13.8.0-amd64-netinst.iso"
end

begin 'stopped during a copy, as systemd does it: unmounted, no half file, no message, and the next run finishes'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0 8192
config 'debian:netinst'
before=$(fingerprint)
echo 1024 > "$CASE/slow"
start out
wait_until copying
kill -TERM -- "-$!"
# systemd signals every process of the service, and the file system's own one is among them.
[[ ! $REAL ]] || pkill -TERM -f 'mount.exfat-fuse .*/run/distro-iso-feed-copy'
wait $!
rc=$? out=$(< "$CASE/out")
sleep 1 # rsync takes 0.4 seconds to stop
# The file system's process unmounts by itself when it's told to stop. If it was faster than the script, an empty folder is left.
[[ ! $REAL ]] || rmdir /run/distro-iso-feed-copy.* 2> /dev/null
after_run "$before"
[[ $rc != 0 ]] || bad "exit code 0"
expect_no_message
open; [[ ! -e $CASE/drive/$folder/debian-13.8.0-amd64-netinst.iso ]] || bad "a half file under the real name"; close
rm "$CASE/slow"
run
expect_rc 0
expect_message 'ISO drive updated'
expect_drive "$folder/debian-13.8.0-amd64-netinst.iso=source/debian-13.8.0-amd64-netinst.iso"
end

begin 'a config that is missing or incomplete, and a wrong option: exit code 2'
placed debian:netinst debian-13.8.0-amd64-netinst.iso 13.8.0
rm -f "$CASE/config"
run
expect_rc 2
expect_out "can't read"
for line in SOURCE= DRIVE=; do
  config 'debian:netinst' "$line"
  run
  expect_rc 2
  expect_not_mounted
done
config 'debian:netinst'
run --qiet
expect_rc 2
expect_out usage
expect_not_mounted
end

begin 'the version, and the stamp that the release gets'
out=$("$script" --version)
[[ $out == 'distro-iso-feed-copy dev' ]] || bad "not stamped, it says: $out"
sed "s|^VERSION='dev'\$|VERSION='v9.9.9'|" "$script" > "$CASE/stamped"
out=$(bash "$CASE/stamped" --version)
[[ $out == 'distro-iso-feed-copy v9.9.9' ]] || bad "stamped, it says: $out"
end

printf '\n%d passed, %d failed\n' "$passed" "$failed"
((failed == 0))
