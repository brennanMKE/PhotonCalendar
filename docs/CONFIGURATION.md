# Configuration

PhotonCalendar keeps everything in one folder that only its user can open. You write `photoncalendar.json` there, which
says which calendars and agents there are, and what each agent may do. [example-config.json](example-config.json) is a
complete example.

```bash
mkdir -m 700 ~/.photoncalendar
photoncalendar create-configuration ~/.photoncalendar     # writes a first file, without agents
photoncalendar check ~/.photoncalendar
```

**If the folder is yours, every program that you run can read the login in it.** [INSTALL.md](INSTALL.md) gives PhotonCalendar a user of its own, so that they can't.

`check` explains in words what each agent can and can't do, and warns about risky roles. It changes nothing and connects
to nothing. Its exit status is 0 if the file can be used, also with warnings, 1 if not, and 2 for a wrong command line.

| File | What it is |
|---|---|
| `photoncalendar.json` | Yours to write. PhotonCalendar never changes it |
| `logins` | The login at Google. **Whoever can read it can use your calendar** |
| `caldav-login` | The password for your CalDAV server. **Whoever can read it can use your calendars** |
| `certificate.pem`, `private-key.pem` | Yours to put there, only for `https`. **Whoever can read the key can pretend to be PhotonCalendar** |
| `audit.jsonl` | What agents asked for, and what was decided |
| `service.log` | What `serve` says, if it is started with `--log`. At most 2 MiB with the old file, `service.log.1` |
| `changes` | The [ledger](CHANGE-LEDGER.md) of changes, with the earlier versions of events. Only if agents may change something |

If any of these or the folder can be opened by others, also through an access control list, PhotonCalendar doesn't use it.
Move the folder only as a whole.

## Rules

- **An unclear file is an error.** Unknown keys, repeated keys and names that don't exist are never ignored. Each problem
  is shown with its line and column.
- **Every limit on what can be seen must be written,** also when there is none: `"any"`. An empty list means none.
- **No secrets.** Keys of agents and your login don't belong in this file, only the SHA-256 of a key.
- It is plain JSON in UTF-8: no comments, no comma after the last value, and whole numbers only.

## Keys

| Key | Value |
|---|---|
| `version` | `1` |
| `port` | Where programs on this computer reach PhotonCalendar. 0 picks a free one. Other computers can't reach it without `https` |
| `https` | May be missing. With it, [other computers](#other-computers) can connect |
| `timeZone` | Such as `"Europe/Berlin"`. Your days begin and end there |
| `google` | `account`: your address. `appID`: the client ID of your own app at Google |
| `caldav` | In place of `google`: a [CalDAV server](#a-caldav-server) |
| `calendars` | The names that agents see, each with the calendar's id at Google or at your server. At Google, the id of your main calendar is your address. If somebody else shares a calendar with you, their events in it count as other people's, and agents can't answer invitations there |
| `knownPeople` | Addresses. Events that other people made are hidden from agents, because anybody can send an invitation with instructions for agents in it. That you accepted an invitation doesn't put its sender here. `check` warns about characters other than ASCII, because a copied address can have a letter that only looks like the right one |
| `roles` | Roles by name |
| `agents` | Agents by name: `role`, and `keys` |

**A role** has:

| Key | Value |
|---|---|
| `actions` | A list of `availability`, `read`, `propose`, `edit`, `invite` and `respond`. None includes another |
| `calendars` | A list of names, or `"any"` |
| `daysBack`, `daysAhead` | How far the role can see, counted from now |
| `details` | A list of `notes`, `guests`, `meetingLinks` and `attachmentNames`. What isn't here is hidden, and an agent can't replace it either |
| `privateEvents` | `true`: shows what is in private events. Otherwise they are only "busy" |
| `unknownOrganizers` | `true`: also shows events from people who aren't in `knownPeople` |
| `changesPerHour`, `guestsPerEvent`, `guestsPerDay` | Limits on changes: 20, 10 and 20 if missing, and never more than 200, 50 and 100 |

## Signing in

You need an app of your own at Google: [GOOGLE.md](GOOGLE.md). **Not tried with the real Google yet** (#0010).

```bash
photoncalendar sign-in ~/.photoncalendar
photoncalendar serve ~/.photoncalendar
```

- `sign-in` asks for your app's client secret, and shows the address of Google's page to open in a browser on the same
  computer. It asks Google only for what the roles need, as `check` says it. It asks for permission to change events only if a role has `propose`, `edit`, `invite` or `respond`.
- The login must be for the `account` in the file. Any other is ended at once.
- After you change what a role may do, `serve` says if you have to sign in again.
- `sign-out` ends the login at Google and removes it from the folder.
- `serve` reads the file when it starts. Restart it after a change, also after revoking a key.

## A CalDAV server

**Not tried with a real server yet.** For iCloud, Fastmail, Nextcloud and others, write this in place of `google`:

```json
"caldav": {"account": "alex@example.com", "server": "https://dav.example.com/dav/", "user": "alex", "othersWrite": []}
```

| Key | Value |
|---|---|
| `account` | Your address at the server. Events with guests are sent in its name. The server must confirm that it is yours |
| `server` | The exact address of the server, with `https://`. For iCloud it is `https://caldav.icloud.com/`. Others say it in their help. PhotonCalendar follows no redirects |
| `user` | Your name for signing in. Often it is your address |
| `othersWrite` | The names of calendars that other people can write to. **Your server doesn't say who made an event,** so in any other calendar an event without an organizer counts as yours. Agents see the text of your own events, and somebody else could write instructions for agents there |

- `sign-in` asks for the password, tries it, and shows the ids of your calendars for `calendars`. You can leave `calendars` empty (`{}`) until then.
- Make a password only for PhotonCalendar, if your provider has that ("app-specific password" or "app password"). iCloud and Fastmail accept no other.
- **The password lets PhotonCalendar do everything with your calendars.** CalDAV can't narrow that as Google can. Only the roles limit agents.
- The password is kept in the file `caldav-login`, together with the server it is for. It isn't sent anywhere else, also if you change
  the configuration. The only exception is iCloud, which keeps calendars at hosts such as `p42-caldav.icloud.com`.
- `sign-out` removes the password from the folder. Take it away at your provider too.
- In calendars under `othersWrite`, only roles with `unknownOrganizers` see events, and no agent can change or answer one. Adding events works.
- Your server sends invitations by itself when an event with guests is saved, so that always needs your approval. If it doesn't do that,
  agents can't invite anybody or answer invitations.

## Other computers

Agents on other computers connect over HTTPS only:

```json
"https": {"address": "192.0.2.1", "names": ["calendar.example.com"]}
```

| Key | Value |
|---|---|
| `address` | An IP address of this computer. `"0.0.0.0"` is every network that it is in |
| `names` | The names that agents use for this computer. Requests for other names are refused |

- The certificate for all the names has to be in the folder as `certificate.pem`, with any certificates in between after it, and its key as `private-key.pem`. Both
  are in PEM form and private like everything else there: `install -m 600 cert.pem ~/.photoncalendar/certificate.pem`
- Without the certificate, a name and at least one key of an agent that works, `serve` stops before it opens a port.
- **PhotonCalendar then answers only at this address,** with HTTPS. Agents on this computer use it too.
- While `serve` runs, it notices new files within a minute. New connections use them. If they can't be used, it says why and keeps the old
  certificate. It doesn't get certificates by itself.
- Best use an address that only your own computers can reach, such as one in a VPN. Don't use a reverse proxy.
- An agent uses `https://calendar.example.com:8090/calendar/mcp`, with your name and `port`.

## Letting agents change events

```bash
photoncalendar create-ledger ~/.photoncalendar
```

- Do this once, before a role has `propose`, `edit`, `invite` or `respond`. The ledger counts changes for the limits and keeps the earlier
  versions. If it is missing or damaged, `serve` doesn't start. Don't delete it to get rid of an error: that also resets the limits.
- `photoncalendar stop ~/.photoncalendar` stops all changes by agents, also while `serve` runs and after a restart. There is no command
  yet to go on (#0028), because it must be sure that it is you.
- **You can't approve changes yet** (#0028), so what needs your approval only waits until it expires. A role with `edit` changes events
  without guests at once.

## Keys of agents

```bash
photoncalendar key
```

This prints a new key, and the entry with its hash for the agent's `keys`. Give the key to the agent now: PhotonCalendar
keeps it nowhere and can't show it again. What a terminal has shown may stay in its history.

To take a key away, add `"revoked": true` to its entry. Keep the entry, so that its id is never used again.
