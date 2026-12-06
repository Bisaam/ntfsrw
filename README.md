# ntfsrw

Read **and write** NTFS drives on your Mac. Plug a drive in and it's writable: no app to open, no kernel extension, no lowering your Mac's security settings.

- **Out of your way.** A small background service with no window, no menu bar icon and no settings.
- **No kernel extension.** Works on Apple silicon with full security, no trip to Recovery mode.
- **Open source end to end.** Tuxera's [ntfs-3g](https://github.com/tuxera/ntfs-3g), the NTFS driver Linux has relied on for years, running on [OpenMacFUSE](https://github.com/ntfstool/openmacfuse).

Tested on macOS 27.2 on Apple silicon.

## Install

You need the Xcode Command Line Tools and a few build tools from [Homebrew](https://brew.sh):

```bash
xcode-select --install
brew install autoconf automake libtool pkgconf
```

Then build and install:

```bash
git clone https://github.com/ahtasham3512/ntfsrw.git
cd ntfsrw
./build.sh
./install.sh
```

`install.sh` asks for your password because the service runs as root. NTFS drives that are already connected switch to read-write right away. New ones are writable as soon as you plug them in.

## Using it

There's nothing to do. Use the drive in Finder like any other, and eject it before you unplug it.

To see what the service is doing:

```console
$ ntfsrw status
disk6s2  read-write  /Volumes/Backup
```

The log is at `/var/log/ntfsrw.log`.

### When a drive stays read-only

ntfsrw never forces a write onto a drive that isn't safe to write. In those cases the drive is mounted read-only, you get a notification, and `ntfsrw status` gives the reason:

- **Windows Fast Startup or hibernation.** Windows left the drive in a saved state, and writing to it now could lose data. In Windows, turn off *Fast Startup* (Control Panel → Power Options → *Choose what the power buttons do*), or run `powercfg /h off` as an administrator, then shut down fully.
- **The volume has errors.** Run `chkdsk /f` on it in Windows.
- **BitLocker-encrypted volumes** aren't supported.

## Uninstall

```bash
./uninstall.sh
```

Connected drives are unmounted cleanly first. When you reconnect them, they go back to macOS's read-only driver.

## How it works

```mermaid
flowchart LR
    plug([NTFS drive plugged in]) --> DA[Disk Arbitration]
    DA -- "mount it read-only?" --> S[ntfsrw service]
    S -- "no, I'll take it" --> DA
    S -- starts --> N[ntfs-3g]
    N -- "reads/writes the disk" --> D[(/dev/diskNsM)]
    N -- "OpenMacFUSE: serves it over a private NFS socket" --> NFS[macOS NFS client]
    NFS --> F[Finder: /Volumes/Name, writable]
```

1. The **ntfsrw service** registers with Disk Arbitration and declines macOS's read-only NTFS mount. It then starts ntfs-3g for the volume.
2. **ntfs-3g** opens the disk as root, switches to your user, and mounts the volume at `/Volumes/<name>`. The mount belongs to you, so Finder can eject it.
3. **OpenMacFUSE** runs an NFSv4 server inside the ntfs-3g process on a private Unix socket, and macOS's built-in NFS client mounts it. That's how it works without a kernel extension.

The service handles every way a drive comes and goes:

| Situation | What happens |
|---|---|
| Plugged in | Mounted read-write |
| Already mounted read-only when the service starts | Switched to read-write |
| Ejected in Finder | ntfs-3g saves everything and exits |
| Ejected in Disk Utility or with `diskutil eject` | The volume is saved and unmounted first, then the disk is ejected |
| Unplugged without ejecting | The mount is removed at once so apps don't hang. Recent writes may be lost, as with any drive. |
| Mac shuts down, or ntfsrw is uninstalled | Every drive is unmounted cleanly |
| The service crashes | The drives keep working, and the restarted service picks them up |
| Disk image (`hdiutil attach`) | Mounted read-only by macOS first, then switched |

### Why this approach

There are several ways to write NTFS on a Mac. Each of the others breaks one of the goals:

| Approach | Problem |
|---|---|
| macOS's hidden `mount -o rw` for NTFS | Experimental and known to corrupt data. Current macOS ships an FSKit NTFS driver that is read-only. |
| ntfs-3g + macFUSE | Needs a kernel extension, so Apple silicon Macs must lower their security in Recovery mode. macFUSE's kext-free FSKit backend only supports libfuse3, and ntfs-3g uses FUSE 2. |
| A custom FSKit file system module | macOS only loads it if it's signed with a restricted Apple Developer entitlement |
| Commercial drivers (Paragon, Tuxera, …) | Paid, and some still rely on kernel extensions |
| ntfs-3g + FUSE-T | Also kext-free, but the FUSE layer is closed source and installs system-wide |
| **ntfs-3g + OpenMacFUSE (ntfsrw)** | Open source and kext-free, built into one 500 KB binary. The trade-offs are listed under Limitations. |

## Details

- **Owner and permissions** match macOS's own NTFS driver: files belong to you, with mode `rwxr-xr-x`.
- **File names Windows can't use** (`: * ? " < > |`, a trailing dot or space, `CON`, `NUL`, …) are refused, so the drive stays usable in Windows.
- **Extended attributes** (Finder tags, comments, quarantine) are stored as NTFS alternate data streams. No `._` files end up on the drive.
- **Hidden files**: the Windows *hidden* attribute and Finder's hidden flag are the same thing. `$RECYCLE.BIN` and `System Volume Information` stay out of sight.
- **Case-insensitive** like Windows and APFS, unless the drive already holds names that differ only by case.
- **Creation dates** are kept both ways.

## Limitations

- **macOS sees the drive as a network volume**, because it's mounted through NFS:
  - Deleting in Finder deletes right away. There's no Trash.
  - Spotlight doesn't index the drive.
  - Apps other than Finder may ask once for permission to access *network volumes*.
- **Speed.** Large files copy at about the drive's own speed. Many small files are slower than on a native file system.
- **Unplugging without ejecting** can lose writes from the last moments, as with any drive.
- **OpenMacFUSE is new.** Its authors test it on macOS 12 and 27, and ntfsrw was tested on macOS 27.2. Other versions should work but are untested. Keep backups of anything important, as with any file system driver.

## Building and testing

`build.sh` fetches ntfs-3g and OpenMacFUSE at pinned commits, applies [`patches/ntfs-3g-macos.patch`](patches/ntfs-3g-macos.patch), and builds everything into `build/dist`. The resulting ntfs-3g binary depends only on system libraries.

```bash
./build.sh          # or: make
tests/smoke.sh      # or: make test
```

The smoke test formats a throwaway NTFS image and mounts it the way the service does. It writes and checks data, remounts to confirm everything reached the disk, and runs `ntfsfix` on the volume. It needs no root and touches no real disks.

The patch makes four changes to ntfs-3g. It runs as the desktop user once the disk is open, maps Windows' *hidden* attribute to Finder's hidden flag, fixes creation and change times on macOS, and fixes an uninitialised variable. Details are at the top of the patch.

For development, the service reads a few environment variables. `NTFSRW_ONLY=disk8` limits it to one disk, and `NTFSRW_NTFS3G`, `NTFSRW_MOUNT_ROOT` and `NTFSRW_STATE_FILE` override paths. That lets you run `build/dist/ntfsrw daemon` as yourself against a disk image.

## Safety

- **One writer per disk.** ntfs-3g holds an `fcntl` lock on the device for as long as it runs, so a second mount of the same disk is refused. The service uses that lock to recognise a mount it should pick up after a restart. It never opens the disk again.
- **Clean stops.** On shutdown or uninstall the service asks each ntfs-3g to unmount and waits until everything is written.
- **Read-only when in doubt.** If Windows left the volume hibernated, or ntfs-3g can't mount it read-write for any other reason, the drive is mounted read-only.

## License

ntfsrw's own code (the service, scripts and tests) is MIT-licensed, see [LICENSE](LICENSE). The ntfs-3g patch is GPL-2.0-or-later, like ntfs-3g itself. The `ntfs-3g` binary that `build.sh` produces contains ntfs-3g (GPL-2.0-or-later, © Tuxera and contributors) and OpenMacFUSE (MIT). If you distribute it, the GPL applies to it.
