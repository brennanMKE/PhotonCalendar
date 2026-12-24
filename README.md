# PhotonCalendar

A calendar gateway for AI agents, written in Swift. It runs on your own computer, as middleware in
[PhotonHTTP](https://github.com/brennanMKE/PhotonHTTP), and is a sibling of
[PhotonMail](https://github.com/brennanMKE/PhotonMail). PhotonCalendar holds the login to your calendar.
Each agent gets a key of its own with a limited role, and never sees the login.

**Status: early.** It can read and change calendars at Google or at a CalDAV server, but only scripted servers were tried, never a real calendar. You can't approve
changes yet, so agents can only change events without guests. Try it with an invented one: see
[docs/API.md](docs/API.md). [docs/CONFIGURATION.md](docs/CONFIGURATION.md) describes the file with
the roles, which `photoncalendar check` explains. The design and milestones are in [docs/PLAN.md](docs/PLAN.md), and the work in progress is
in [issues/](issues/Issues.md).

## Goals

- **Limited roles.** A role says which calendars and dates an agent can see, how much of each event, and
  what it can change. Anything not granted is refused, in code.
- **Nothing reaches another person without you.** Inviting guests, changing an event that has guests and
  answering an invitation always need your approval of that exact change.
- **Changes can be undone.** The earlier version of an event is kept.
- **You stay in control.** Every agent's key can be narrowed or revoked by itself, and everything an
  agent asked for is recorded.
- **Any agent.** The interface is plain MCP, for Agora, Claude Code, Codex and others.

## Example roles

| Role | Can | Can't |
|---|---|---|
| Availability | See when you're free or busy | See what an event is |
| Assistant | See titles, times and places, and suggest events | Change anything itself |
| Planner | Add and move events without guests in one calendar | Invite people, see other calendars |
| Host | Prepare invitations for your approval | Send them without you |

What an agent reads still goes to the company that runs its model, unless the model runs on your own
computer. So give each role as little to see as it needs. [Why gateways](docs/AGENT-GATEWAYS.md) has the
reasons behind this design.

## Building

Needs Swift 6.4 and macOS 15 or later.

```bash
swift build -j 2
swift test -j 2
swift run photoncalendar serve --port 8090   # an invented calendar
```

## Installing

[docs/INSTALL.md](docs/INSTALL.md) for a Mac, and [docs/LINUX.md](docs/LINUX.md). Neither was tried with a real calendar yet.

## License

MIT. See [LICENSE](LICENSE).
