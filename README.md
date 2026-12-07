# mdn-rescue-tools

One read-only script, `rescue-read-hostkeys.sh`, used when commissioning our own servers.

It runs inside a VPS provider's **rescue system**. It reads the SSH host-key fingerprints of the server's
**installed** system straight from its disk, so they can be written down from the provider's console
before the first SSH connection. It never changes the disk: the disk and its partitions are set read-only
at block level before anything is mounted, the file system is mounted read-only without journal replay,
and nothing from the disk is executed. Any doubt stops the script, and nothing should then be recorded.

```
bash rescue-read-hostkeys.sh --expect-gb <disk size in GB from the provider panel> /dev/sdX
```

**Check before running.** Use only a copy fetched over HTTPS from a URL pinned to one commit, and compare
its SHA-256 with the value printed on your own run sheet (never one fetched from here):

```
sha256sum rescue-read-hostkeys.sh
```

The file contains no addresses, keys, passwords or other secrets. Licence: MIT (`LICENSE`).
