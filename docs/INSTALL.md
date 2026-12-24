# Installing PhotonCalendar on a Mac

From nothing to an agent that finds free time in your calendar. PhotonCalendar runs as `_photoncalendar`, a system user of its own. So agents
that run as you can't read its login or change its rules. You need macOS 15 or later, Xcode, and an administrator password. For Linux see [LINUX.md](LINUX.md).

**No real installation has been done yet** (#0037, #0038), and no real calendar was ever connected (#0010). The scripts were only tested with an invented Mac.

## Before you start: agents that run as you

`sudo` gives root to whatever is in the scripts and the program at that moment. **An agent that can change them, the tools that build them,
or your shell before you install has won, and nothing in PhotonCalendar can prevent or notice that.** So:

- **Do everything in this guide in another login:** an administrator account of this Mac that you make for this, and that never runs an agent.
- Clone there again. Don't use a checkout or a build folder that agents have worked in.
- If you use your usual login all the same, stop all agents first, and know that you trust everything they did before.

## 1. Build and install

```bash
git clone https://github.com/brennanMKE/PhotonCalendar.git
cd PhotonCalendar
git log -1                          # compare this commit with the one that GitHub shows on another device
swift build -c release --product photoncalendar             # never with sudo
scripts/macos/install.sh --plan     # shows every step, and changes nothing
/usr/bin/sudo scripts/macos/install.sh                      # shows them again, and asks
```

It stops at the first failure and says what was done. Run it again to go on or to repair something: it changes only what is missing or different.
It never takes over what belongs to somebody else, but says so and stops.

| What | Where | Who may use it |
|---|---|---|
| Program, and copies of the scripts | `/Library/PhotonCalendar` | Only root can change it |
| [Everything it keeps](CONFIGURATION.md): configuration, login, audit log, ledger, and its output in `service.log` | `/private/var/db/photoncalendar` | Only `_photoncalendar` |
| Service | `/Library/LaunchDaemons/co.sstools.PhotonCalendar.plist` | Only root can change it |

Root can read everything. The service isn't started yet, because nobody has signed in.

**Always write whole paths after `sudo`,** because it looks for programs in your `PATH`. In every command below, these two shorten what follows:

```bash
calendar() { /usr/bin/sudo -u _photoncalendar /Library/PhotonCalendar/bin/photoncalendar "$@"; }
folder=/private/var/db/photoncalendar
```

## 2. The configuration

Make a key for the agent. It is shown once, with an entry for the configuration:

```bash
/Library/PhotonCalendar/bin/photoncalendar key
/usr/bin/sudo -H -u _photoncalendar /usr/bin/nano $folder/photoncalendar.json
calendar check $folder
```

Edit it as `_photoncalendar`, as above, because a file of any other user is refused. [CONFIGURATION.md](CONFIGURATION.md) describes it, and
[example-config.json](example-config.json) is complete. Start with a role that has only `availability`: it shows when you are busy, and nothing else.

- **For Google** you need an app of your own there: [GOOGLE.md](GOOGLE.md).
- **For a CalDAV server** write `caldav` in place of `google`, and make a password only for PhotonCalendar: [CONFIGURATION.md](CONFIGURATION.md#a-caldav-server).

`check` explains what each agent can and can't do.

## 3. Sign in, and start it

```bash
calendar sign-in $folder
/usr/bin/sudo scripts/macos/install.sh      # now it also starts the service
/usr/bin/sudo /usr/bin/tail -n 20 $folder/service.log
```

- For a CalDAV server, `sign-in` shows the ids of your calendars. Put them into the configuration, and restart.
- If agents may change events: `calendar create-ledger $folder`, once and before the start.
- The last lines of the log must say `listening on 127.0.0.1:8090`. **Until then, send no key to this address.** Another program could be there, and would get it.
- After a mistake in the configuration the service tries again every 30 seconds, and the reason is in the log.

Changes of the configuration need a restart:

```bash
/usr/bin/sudo /bin/launchctl bootout system/co.sstools.PhotonCalendar
/usr/bin/sudo /bin/launchctl bootstrap system /Library/LaunchDaemons/co.sstools.PhotonCalendar.plist
```

If the start fails because the old one is still ending, repeat it after a few seconds.

## 4. Connect the agent

In your usual login, for example with Claude Code:

```bash
claude mcp add --transport http calendar http://127.0.0.1:8090/calendar/mcp --header "Authorization: Bearer <key>"
```

Then ask it for a free hour. **Every program that runs as you can read this key** and use its role. The role is the limit, not the key. To take the key
away, add `"revoked": true` to its entry and restart. Agents on other computers need HTTPS: [CONFIGURATION.md](CONFIGURATION.md#other-computers).

To stop all changes by agents at once, also while the service runs: `calendar stop $folder`

## Updating

In the login and checkout of step 1. Everything that PhotonCalendar keeps stays.

```bash
git pull --ff-only                  # compare the commit again
swift build -c release --product photoncalendar
scripts/macos/update.sh --plan
/usr/bin/sudo scripts/macos/update.sh
```

The new program must accept your configuration before the old one is stopped. A service that you stopped stays stopped.

## Removing

```bash
calendar sign-out $folder           # ends the login at Google, or forgets the password
/usr/bin/sudo /Library/PhotonCalendar/scripts/remove.sh
```

The service and program go. The folder stays, and so does the user, because the next user with its ID would own the folder. With `--delete-data` they go too,
and can't be brought back.

## Backups

Time Machine also copies the login. Leave `/private/var/db/photoncalendar` out, or encrypt the backup. Putting back an old ledger resets the limits to that time.
