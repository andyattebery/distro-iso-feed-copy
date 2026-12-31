# distro-iso-feed-copy

Keeps the ISOs of chosen distros on a USB drive current, for example on a [Ventoy](https://www.ventoy.net) drive.

[distro-iso-feed-downloader](https://github.com/andyattebery/distro-iso-feed-downloader) keeps a folder of current ISOs, and writes down in
its `state.json` which file belongs to which distro. This script looks up the distros on your list there, mounts the drive, has rsync make one
folder on it match, and unmounts the drive again. Everything outside that folder stays as it is. With systemd, a copy starts when the drive is
plugged in, and when the downloader has placed a new ISO.

## Requirements

- Linux and root, because the script mounts the drive
- `bash` 4.4 or newer, `rsync` 3.2.4 or newer, `jq` and `curl`
- `unzip`, `gzip`, `bzip2` and `xz`, for distros whose image comes packed
- a driver for the drive's file system. Ventoy drives have exFAT: that is either the kernel's own driver or `exfat-fuse`

## Install

```sh
curl -fLo /usr/local/bin/distro-iso-feed-copy \
  https://github.com/andyattebery/distro-iso-feed-copy/releases/latest/download/distro-iso-feed-copy
chmod 755 /usr/local/bin/distro-iso-feed-copy
```

## Config

A file of shell variables, by default `/etc/distro-iso-feed-copy.env`. Keep it readable for root only if it has a Pushover token in it.

```sh
SOURCE=/srv/isos                       # the folder distro-iso-feed-download writes to
DRIVE=/dev/disk/by-id/usb-Example_Drive_0123456789-0:0-part1
FILE_SYSTEM=                           # for `mount -t`; empty: mount finds out by itself
FOLDER=distro-iso-feed                 # on the drive; rsync deletes in it whatever isn't on the list
DISTROS="debian:netinst arch:iso"      # distro-iso-feed names
PUSHOVER_TOKEN=
PUSHOVER_USER=
```

- `DRIVE` is a name from `/dev/disk/by-id/`. It has the drive's serial number in it, so no other drive is ever taken for this one.
- `FILE_SYSTEM=exfat-fuse` is for a system without the kernel's exFAT driver. `mount` doesn't find that one by itself.
- `FOLDER` is a plain name, and not a path. Ventoy finds ISOs in folders too.
- `DISTROS` can go over several lines. Only names that the downloader downloads can be copied.
- Without `PUSHOVER_TOKEN` and `PUSHOVER_USER`, no message is sent. The output has the same text either way.
- `STATE` is only needed if `state.json` isn't in `SOURCE/.state/`.

## Usage

```
distro-iso-feed-copy [-c FILE] [-q] [--version]
```

`-c` names another config, `-q` sends no message.

| Exit code | Meaning |
| --- | --- |
| 0 | fine, also when an ISO is left out because the downloader is replacing it right now |
| 1 | a problem. The output and the message say which |
| 2 | wrong usage, or an incomplete config. Nothing was mounted |
| 3 | the drive isn't connected |

You can pull the drive out whenever no copy is running, because it's only mounted during one.

## Start it with systemd

### When the drive is plugged in

systemd has a unit for every name in `/dev/disk/by-id/`, and starts what that unit wants each time the drive appears. This prints its name:

```sh
systemd-escape --path --suffix=device /dev/disk/by-id/usb-Example_Drive_0123456789-0:0-part1
```

`/etc/systemd/system/distro-iso-feed-copy.service`:

```ini
[Unit]
Description=Copy the current distro ISOs to the USB drive
Wants=network-online.target
After=network-online.target
RequiresMountsFor=/srv/isos

[Service]
Type=oneshot
ExecStart=/usr/local/bin/distro-iso-feed-copy
# A drive that no longer answers must not hold the script forever.
TimeoutStartSec=6h
# A stop during a copy has to wait until the drive has taken what is still in memory.
TimeoutStopSec=5min
PrivateMounts=yes
# The script never writes to the ISOs it copies from.
ReadOnlyPaths=/srv/isos

[Install]
WantedBy=dev-disk-by\x2did-usb\x2dExample_Drive_0123456789\x2d0:0\x2dpart1.device
```

`systemctl enable distro-iso-feed-copy.service` turns it on. `systemctl start distro-iso-feed-copy.service` starts a copy by hand.

### When the downloader has placed a new ISO

The downloader (1.1.0 or newer) runs a command of your choice then: its setting `hook`. Give that copy a service of its own, so that it sends no
message and doesn't count as failed while the drive is somewhere else.

`/etc/systemd/system/distro-iso-feed-copy-after-download.service` is the one above without `[Install]`, and with these lines in `[Service]`:

```ini
ExecStartPre=/usr/bin/rm -f /srv/iso-hook/request
ExecStart=/usr/local/bin/distro-iso-feed-copy --quiet
# The drive isn't connected.
SuccessExitStatus=3
```

A downloader that runs as root on the same machine can start it directly, and then `ExecStartPre=` isn't needed:

```yaml
hook: ["systemctl", "start", "--no-block", "distro-iso-feed-copy-after-download.service"]
```

One in a container, or without root, leaves a file instead, and systemd watches for it. Mount `/srv/iso-hook` into the container as `/hook`:

```yaml
hook: ["touch", "/hook/request"]
```

`/etc/systemd/system/distro-iso-feed-copy-after-download.path`, turned on with `systemctl enable --now`:

```ini
[Unit]
Description=Copy the distro ISOs to the USB drive after a download

[Path]
PathExists=/srv/iso-hook/request

[Install]
WantedBy=multi-user.target
```

## What is deleted, and when

rsync makes `FOLDER` match the list. So it deletes everything in it that isn't the current ISO of a name on the list: old versions, the ISOs of
names you took off the list, and files you put there yourself.

- An old version goes once the new one is there. If the drive doesn't have room for both, the old ones go first.
- If the list has a name the downloader doesn't know, or if a file is just being replaced, nothing is deleted as long as there is room. It could
  be a typo.
- If the drive is too small for the whole list, nothing is copied and nothing is deleted.
- An empty list is an error. It doesn't empty the folder.

## File names

- Where a file name doesn't have the version in it, the script adds it: `latest-nixos-minimal-x86_64-linux.iso` becomes
  `latest-nixos-minimal-x86_64-linux_26.11.3907.iso`. rsync compares names and sizes only, and this way a new version is a new name.
- `.zip`, `.gz`, `.bz2` and `.xz` files are unpacked, because Ventoy doesn't list packed images. From a `.zip` it takes the `.iso`.

## Limits

- One drive for each config.
- Nothing is read back from the drive after a copy. If the drive stores something wrong without reporting an error, nothing notices.
- It isn't for a drive that something else mounts, such as a desktop that mounts every USB drive. If the drive is mounted already, the script stops
  and says so.
- It reads schema 1 of `state.json`, and stops at any other.

## Tests

```sh
docker run --rm -v "$PWD":/src:ro -w /src ubuntu:22.04 bash -c \
  'apt-get -qq update && apt-get -qq install -y rsync jq curl unzip bzip2 xz-utils zip > /dev/null && tests/run-tests.sh'
```

There the drive is a folder. The workflow runs the same tests with a real exFAT file system in an image file.
