# PhotonCalendar: initial plan

PhotonCalendar lets AI agents work with a calendar through limited keys. It runs as middleware in
[PhotonHTTP](https://github.com/brennanMKE/PhotonHTTP) on the user's own computer, holds the login to the
calendar, and enforces what each agent may do. [AGENT-GATEWAYS.md](AGENT-GATEWAYS.md) has the reasons.

This is the starting plan. Names, defaults and formats are proposals until a milestone settles them. Much of
the design comes from [PhotonMail](https://github.com/brennanMKE/PhotonMail).

## 1. Priorities

When two of these conflict, the higher one wins.

1. **No agent can exceed its role.** Limits are enforced in code, never by a prompt.
2. **Nothing reaches another person by mistake.** That always needs the owner's approval.
3. **No change is lost.** An agent's change can be undone, and never overwrites a newer one by the owner.
4. **Efficiency.** Little CPU, memory and network use, especially when idle.
5. **Features.**

## 2. Scope

**In:** calendars, free/busy, events, repeating events, invitations, roles, approvals, limits, undo, an audit
log, an MCP interface for agents and a command line for the owner.

**Out:**
- Being a calendar server or a calendar app.
- Creating, sharing or deleting whole calendars.
- Public booking pages.
- Contacts and tasks. They would be gateways of their own.

## 3. How it fits together

```
agent ── MCP ──> agent interface ──> policy ──> calendar ──> provider (Google, later CalDAV)
                                       │            ▲
                                       └──> changes ┘
                                              ▲
owner ── approve / reject / undo ─────────────┘
```

- Every request of an agent passes through **policy**. No other path leads to a calendar.
- **Changes** is the only code that can make a change that a provider accepts. It checks the role again, holds
  what waits for approval, counts, and keeps the earlier version.
- The owner's approval channel is separate from the agents' interface.
- HTTP requests never wait for the provider. A request puts a command in a bounded queue, and the result comes
  back as an event, as in PhotonMail. PhotonHTTP's `docs/PRIORITY.md` applies.

| Target | Job |
|---|---|
| `CalendarCore` | Events, times, time zones, repeats, people. Value types with no I/O |
| `JSON` | Reads and writes JSON strictly, for agents, providers and files. Uses only `HTTPCore` |
| `Policy` | Roles and decisions: pure functions with no I/O |
| `AuditLog` | One record for each request and decision. Also the checks of private files, which the ledger and the login use |
| `Changes` | Approvals, limits, undo. The only maker of an approved change |
| `GoogleCalendar` | Google's Calendar API and sign-in |
| `CalDAV` | Calendars at a CalDAV server |
| `ProviderHTTP` | HTTPS connections to a provider, and repeating questions. It knows nothing of calendars' contents |
| `AgentInterface` | MCP tools and agent keys. It can't reach approvals |
| `PhotonCalendar` | Connects the parts; the middleware |
| `PhotonCalendarCommand` | The program `photoncalendar` |
| `CalendarTestSupport` | An invented calendar and a scripted provider, for tests and trials |
| `CalendarBench` | Benchmarks for development, in no product |

`AgentInterface` never depends on `Changes` or a provider. `Policy` depends only on `CalendarCore`. A provider
imports `Changes`, never the reverse. `JSON`, `AuditLog`, `Changes`, `GoogleCalendar` and `AgentInterface` use PhotonHTTP's `HTTPCore` for its
queues, buffers and blocking calls. Only tests and
the command's trial mode use `CalendarTestSupport`.

## 4. Roles

A role grants **actions** within **limits**. Everything not granted is refused.

- **Actions:** `availability`, `read`, `propose`, `edit`, `invite`, `respond`.
- **Limits:** calendars, how far back and ahead, which details, changes per hour, guests per day.
- **Details** are off unless granted: notes, guests, meeting links, attachments' names. A meeting link lets
  whoever has it join, so it counts as a secret.
- **Private events** appear only as "busy", unless the role says otherwise.

| Change | Needs approval |
|---|---|
| `propose` | Always. The owner accepts or rejects it |
| `edit`: an event without guests, in a calendar that isn't shared | No, within limits |
| `invite`: adding guests, or changing or cancelling an event that has guests | Always |
| `respond`: answering an invitation | Always |

- `edit` in a calendar that others can see needs a role that names that calendar.
- An event outside a role looks the same as one that doesn't exist. Free/busy still counts it as busy.
- Each agent has its own key, stored only as a hash. It can be revoked or narrowed by itself.

## 5. Changes

1. The agent sends the change. PhotonCalendar builds the complete event and checks it against the role.
2. If it needs approval, the owner sees exactly what will happen: time and time zone, repeats, guests, place,
   text, and what is different from now.
3. The approval is tied to a hash of that event and to the version it was based on. If either changes, the
   approval is void. Google supports this with
   [conditional updates](https://developers.google.com/workspace/calendar/api/guides/version-resources).
4. An approval works once and expires. How the owner approves is the same as in PhotonMail: a fresh sign-in at
   an identity provider, Portiko first.
5. The earlier version is stored before the change is made, so the owner can undo it.

- **Repeating events.** The agent must say "this one", "this and later" or "all". There is no default, and the
  owner's view names it.
- **No quiet changes.** Google can save guests without telling them, but its documentation warns that events
  can then be lost for some people. So PhotonCalendar doesn't offer that.
- **Undo** puts back the version in the ledger, once, and only if nobody changed the event since. The owner's role and limits don't
  matter for it, and it works while changes are stopped. A removed event comes back as a new one, because providers don't take an old
  id again.
- **Undo and other people.** Undoing an event with guests tells them again, so it needs approval too. So does undoing a change of
  more than one date of a series, because single dates may have guests that the ledger doesn't know.
- **Uncertain results.** If the connection drops, the change may have been made. It's looked up, not repeated.
- **Limits count across restarts,** and a stop switch ends all changes at once.

## 6. Threats

| Threat | Answer |
|---|---|
| An invitation contains instructions for agents | Events from unknown organizers are hidden by default. Everything others wrote is marked as untrusted |
| An agent leaks what it reads in an event it creates | Events with guests, and shared calendars, need approval or a named calendar |
| An agent invites thousands of people | Approval, a limit on guests per event and per day, and a fixed ceiling in the code |
| An agent fills or empties the calendar | Changes per hour, undo, the stop switch |
| The owner approves something else than they saw | The approval is tied to a hash of the exact event |
| Another program on the computer reads the login | A system user of its own, and a file only that user can read |
| A key is stolen | It has a narrow role and can be revoked by itself. Other machines are answered only over HTTPS |

## 7. Providers

- **Google first,** through its Calendar API rather than CalDAV, because Google's CalDAV has no free/busy and the
  API has [narrow permissions](https://developers.google.com/workspace/calendar/api/auth). The login should ask
  only for what the roles need: free/busy alone, reading, or events.
- **Each user registers their own Google app.** Its
  [personal mode](https://support.google.com/cloud/answer/13464323) is limited to the person who created it and
  shows no warning. In Google's testing mode, access
  [ends after 7 days](https://developers.google.com/identity/protocols/oauth2). Whether personal mode avoids that is not
  documented where we looked, so it has to be tried.
- **Staying current** with [incremental sync](https://developers.google.com/workspace/calendar/api/guides/sync), asked for
  when an agent needs it. Google's notifications need an address it can reach, so they aren't used.
- **CalDAV later,** for iCloud, Fastmail and Nextcloud. A CalDAV server may send invitations by itself when an event
  is saved ([RFC 6638](https://www.rfc-editor.org/rfc/rfc6638)), so events with guests need extra care there.
- **Google's own [calendar MCP server](https://developers.google.com/workspace/calendar/api/guides/configure-mcp-server)**
  has approvals too, enforced where the assistant supports them. PhotonCalendar enforces them itself, for every agent.

## 8. Where it runs, and Agora

- On a Mac first, then Linux: a Raspberry Pi with an external drive, or a small rented server.
- Agora is the first user, through its runner's connected MCP servers. Nothing is made for Agora alone.
- An agent in Agora can post what it read, and everyone in the room sees it. The guide has to say so.
- On Linux, PhotonHTTP has no TLS for outgoing connections yet (its issue 0300), so real calendars wait for that. `URLSession` isn't
  used in its place: it crashed there when a session ended, and sent a `DELETE` twice (#0055).

## 9. Milestones

Automated tests use the invented calendar and scripted servers, never a real calendar.

- **M0 Foundations.** Package, check script, calendar types, repeats and time zones.
  *Done when* repeating events are right across changes to and from summer time.
- **M1 Trial calendar.** Roles, agent keys, audit log and MCP tools on an invented calendar.
  *Done when* every action is tested granted and refused, and an agent in Agora has used it.
- **M2 Google, reading.** Sign-in, free/busy, events, sync.
  *Done when* a test proves that no request can change a calendar. **First useful release.**
- **M3 Your own events.** Propose, add, move, remove, undo, limits.
- **M4 Other people.** Invitations and answers, with approval.
  *Done when* no test finds a way to reach a guest without an approval of the exact event.
- **M5 CalDAV.** iCalendar, a provider for CalDAV servers, and its configuration.
  *Done when* the tests of M4 pass for CalDAV too.
- **M6 Release.** Linux, packages, install guide.

## 10. Decisions

### Decided by the owner, 2026-12-23

- PhotonCalendar is the next gateway after PhotonMail, in its own repository, and speaks MCP.
- The login stays on a computer that the user controls: at home, or a small Linux server.
- Agora uses it too, like any other agent.

### Taken over from PhotonMail, to confirm

- Its own program, `photoncalendar`, on top of PhotonHTTP. HTTPS for other machines. License MIT.
- A system user of its own, with the login in a file only that user can read.
- One person at first, with the rules between people built in.

### Decided by the agent, 2026-12-24, to confirm

The owner asked not to wait for decisions that an agent can make. Each of these can still be changed.

- **Agent keys and MCP code are copied from PhotonMail** and named as copies. A shared package comes later. Until then,
  security fixes go to both.
- **Google is built first,** against scripted servers only. Everything outside `GoogleCalendar` is the same for CalDAV.
- **Reading tools only read.** They are stopped when the agent leaves, and up to four run at the same time. Changes get a
  way of their own that finishes what it began.
- **Nothing is shown without a record.** If the audit log can't be written, the tools refuse.
- **Google expands repeating events** when reading, so agents see the same dates as the owner does in Google's app.
- **HTTPS comes from PhotonHTTP's client,** to Google's two hosts only. It has no HTTPS on Linux yet, so there the provider isn't
  available (#0055).
- **The login is in a file** that only PhotonCalendar's user can read. If that user is you, every program you run can read it.
- **A service with a user of its own** is the way to install it. Its output is in the same private folder. It starts only once somebody has signed in.
- **One private folder** holds the configuration, the login, the audit log and later the change ledger, so that limits can't be
  started anew by moving only a part. It answers on its own computer only, unless the file has `https`.
- **Other computers need HTTPS.** There is one place where PhotonCalendar answers: this computer without TLS, or an address with it, never both. The
  certificate and key are in the private folder under fixed names, so their checks are the same as for the login. The command uses PhotonHTTP's `ACME`
  only to read them, and doesn't ask for certificates.
- **One account** for now, at Google or at a CalDAV server. Each agent has one role.
- **No copy of the calendar is kept.** Each question asks Google again, so the answer is current. #0019, with sync, stays open
  until the owner decides.
- **Changes wait in memory.** A restart drops them, and none is made then. An approval is waited for up to 24 hours and is good for
  15 minutes.
- **Whoever changes or removes many dates touches all of them.** They must be in the role's days, and if one date has guests of its
  own, the owner has to approve.
- **A change at Google is the whole event sent back,** with the version it is for. After a dropped connection the event is looked up for
  ten seconds. If that doesn't show the change, the result is unknown, never "not done".
- **The ledger is made by a command of its own,** so that a deleted one isn't replaced unnoticed.
- **Guests of single dates of a series are part of what the owner approves.** Google doesn't give the series a new version when a date gets
  guests, so PhotonCalendar looks at the dates again right before a change.
- **An invitation is answered with a role that has `respond`,** for one date or for all, and always with the owner's approval.
- **Only the owner's list says who is known.** The plan was to add people whose invitations the owner accepted before. But at Google
  the sender of an invitation can set the answers of guests, also "accepted", so an answer in the calendar proves nothing
  ([responseStatus](https://developers.google.com/workspace/calendar/api/v3/reference/events)).
- **CalDAV has no redirects and no search for the server.** The owner names the exact address. The login goes only to that host, and for iCloud
  also to the hosts `p…-caldav.icloud.com`, where Apple keeps the calendars.
- **A CalDAV server doesn't say who made an event,** so the owner has to name the calendars that others write to (`othersWrite`). Nothing in
  them counts as the owner's.
- **Google's `self` means the calendar, not who asks** ([events](https://developers.google.com/workspace/calendar/api/v3/reference/events)).
  In a calendar that somebody else shares with the owner, it means that person. So it counts as the owner only in the main calendar of the
  login. Elsewhere, invitations can't be answered, and only events that the owner's address made count as the owner's.
- **An agent can't replace notes or guests that its role hides,** and refusals don't mention them.
- **CalDAV event ids are hashes of the files' names,** because whoever invites the owner can choose such a name.
- **CalDAV keeps no copy either,** so its sync (RFC 6578) isn't used. An object that can't be read is left out, and the list says that it isn't complete.
- **A CalDAV server tells the guests of everything that is different** in an object. PhotonCalendar works that out before it sends anything, and
  refuses if the approval doesn't name all of them. If a date with guests of its own is removed, the guests of the series are named too.
- **Guests need a server that tells them.** If a CalDAV server doesn't say that it sends invitations by itself (RFC 6638), changes that name other
  people are refused. PhotonCalendar sends no email.
- **iCalendar is changed line by line.** Only what is different is written anew, so what PhotonCalendar doesn't know stays. Zones that aren't
  in the IANA database are worked out from the object itself, but a series in one can't be, and is reported as unreadable.
- **Agents see the owner's names for calendars,** never the ids, because an id is often an address.

### Open

1. **Which provider first?** The plan assumes Google. If the owner's calendar is on iCloud, CalDAV comes first.
2. **Agents outside the home.** A relay the user hosts, or assistants such as Muse and Dots too?

## 11. Standards

iCalendar RFC 5545, scheduling RFC 5546, CalDAV RFC 4791, scheduling in CalDAV RFC 6638, OAuth for installed apps RFC 8252, PKCE
RFC 7636.
