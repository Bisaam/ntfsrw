# ntfsrw

Read **and write** NTFS drives on your Mac. Plug a drive in and it's writable.

- **No kernel extension.** Works on Apple silicon with full security. No Recovery mode.
- **Out of your way.** A menu bar icon and a background service. No windows, no settings.
- **Open source.** Tuxera's [ntfs-3g](https://github.com/tuxera/ntfs-3g) running on [OpenMacFUSE](https://github.com/ntfstool/openmacfuse).

Requires macOS 13 or later on Apple silicon. Tested on macOS 27.2.

## Install

1. Download `ntfsrw.zip` from [Releases](https://github.com/Bisaam/ntfsrw/releases), unzip it, and move **ntfsrw** to Applications.
2. Open it. macOS blocks the first launch because ntfsrw isn't notarized: go to **System Settings → Privacy & Security** and click **Open Anyway**.
3. Enter your password when ntfsrw asks. That installs its background service.
4. When prompted, turn on **ntfsrw** in **Full Disk Access**. macOS lets the service open disks only with that permission.

Your NTFS drives are now writable, including ones already plugged in.

## Using it

Use the drive in Finder as usual, and eject it before unplugging.

The menu bar icon lists your NTFS drives. Click one to open it, or eject it from there. If a drive is read-only, the menu says why:

- **Full Disk Access is off.** Use the menu's button to turn it on.
- **Windows Fast Startup or hibernation.** In Windows, run `powercfg /h off` as an administrator, then shut down fully.
- **The volume has errors.** Run `chkdsk /f` on it in Windows.
- **BitLocker** isn't supported.

To remove ntfsrw, choose **Uninstall ntfsrw…** in its menu, then move the app to the Trash.

## How it works

```mermaid
flowchart LR
    D[NTFS drive] --> N[ntfs-3g + OpenMacFUSE]
    N -- "private NFS socket" --> M[macOS NFS client]
    M --> F[Finder, read-write]
```

The service stops macOS's read-only NTFS mount and starts ntfs-3g instead. OpenMacFUSE serves the volume to the NFS client built into macOS, so no kernel extension is needed. If writing isn't safe, the drive is mounted read-only and the menu says why.

**Limitations:** macOS sees the drive as a network volume. Deleting skips the Trash, Spotlight doesn't index it, and some apps ask once for access to network volumes.

## Build from source

```bash
xcode-select --install
brew install autoconf automake libtool pkgconf
./build.sh          # makes build/dist/ntfsrw.app
tests/smoke.sh      # end-to-end test on a throwaway NTFS image
./install.sh        # copies the app to Applications and opens it
```

`build.sh` fetches ntfs-3g and OpenMacFUSE at pinned commits and applies [a small patch](patches/ntfs-3g-macos.patch). The code is in [`Sources/`](Sources).

## License

MIT for ntfsrw's own code ([LICENSE](LICENSE)). The bundled ntfs-3g is GPL-2.0-or-later (© Tuxera and contributors) and OpenMacFUSE is MIT.
