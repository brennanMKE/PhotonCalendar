# PhotonCalendar on Linux

**Nothing here has run on Linux yet,** and PhotonCalendar can't be used with a real calendar there: PhotonHTTP has no HTTPS client for Linux,
so `sign-in` and `serve <folder>` stop and say so. What works without it is the trial, `serve --port`. (#0036)

## Two builds

| | Static | On the Linux machine |
|---|---|---|
| Command | `scripts/linux/build-static.sh` on a Mac | `swift build -c release --product photoncalendar` |
| Needs | Swift 6.4.3 from swift.org and the SDK `swift-6.4.3-RELEASE_static-linux-0.1.0` | Swift 6.4.3 and OpenSSL 3 (`libssl-dev`) |
| Runs on | Any distribution, x86_64 or aarch64, about 170 MB | The same distribution |
| Answers other computers | **No,** it has no TLS. With `https` in the configuration it doesn't start | Yes |
| Tests | Can't be built: the SDK has no `Testing` | Yes |

The script installs nothing and writes only below `.build/linux-x86_64` and `.build/linux-aarch64`, which you can delete.

## What differs from macOS

| What | On Linux |
|---|---|
| Files and rights | The same checks of owner and mode. On NFS, SMB and FUSE the server may allow more than the mode says, so keep the folder on a local disk |
| Forcing to the disk | `fsync`, in place of `F_FULLFSYNC` |
| The ledger's clock | `CLOCK_BOOTTIME`, and `/proc/sys/kernel/random/boot_id`. If that is missing, time before a start doesn't count, so limits last longer |
| Time zones | From the program or the system. If neither has them, every command that needs them stops and says so. Install `tzdata` then |
| The port | PhotonHTTP listens with `SO_REUSEPORT`, so another program of the **same user** can share the port and get keys of agents (PhotonHTTP's issue 0299). Use a user of its own |

## As a service

**Never tried yet** (#0037). [photoncalendar.service](../scripts/linux/photoncalendar.service) runs it as a user of its own, so that your other programs can't
read its login. As root:

```bash
useradd --system --home-dir /var/lib/photoncalendar --shell /usr/sbin/nologin --user-group photoncalendar
install -m 755 photoncalendar /usr/local/bin/photoncalendar
install -m 644 photoncalendar.service /etc/systemd/system/photoncalendar.service
install -d -m 700 -o photoncalendar -g photoncalendar /var/lib/photoncalendar
sudo -u photoncalendar photoncalendar create-configuration /var/lib/photoncalendar
```

Then configure it and sign in as in [INSTALL.md](INSTALL.md), with this user and folder, and start it with `systemctl enable --now photoncalendar`.

## To run on a Linux machine

As a user that isn't root, and without a real calendar.

```bash
scripts/check.sh                                      # must end with "check: passed"
```

This was never compiled with glibc, so there may be something to fix. Then the static program:

```bash
./photoncalendar --version
./photoncalendar serve --port 8090 &                  # prints a key
curl -i -H "Authorization: Bearer KEY" http://127.0.0.1:8090/calendar/status       # 200
curl -i http://127.0.0.1:8090/calendar/status                                      # 401
kill -TERM $!; wait $!; echo $?                       # 0
mkdir -m 700 own; cp example-config.json own/photoncalendar.json; chmod 600 own/photoncalendar.json
./photoncalendar check own; echo $?                   # 0
chmod 640 own/photoncalendar.json; ./photoncalendar check own; echo $?             # 1
```

Do the last part again on a system without `/usr/share/zoneinfo`: it must work, or name the package `tzdata`.
