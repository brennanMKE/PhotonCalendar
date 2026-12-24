# Interface for agents

Everything is under `/calendar`, and every request needs `Authorization: Bearer <key>`.

| Request | Answer |
|---|---|
| `GET /calendar/status` | `{"status":"ok"}`, or 503 while starting or stopping |
| `POST /calendar/mcp` | The Model Context Protocol over HTTP, versions 2026-07-28 and 2025-11-25 |

A request from another machine, a web page or a proxy gets 403. Without a valid key, every request gets the same 401.

A tool call is answered at once with an event stream, and its result comes on that stream. If you close the
connection, a call that only reads is stopped. Each agent can have 3 calls waiting, and gets an answer after 30 seconds at the
latest. **A change that began is finished all the same.** Ask for it with `get_change`.

## Tools

| Tool | Needs | Returns |
|---|---|---|
| `list_calendars` | `read` or `availability` | Names, and whether others can see them |
| `find_free_time` | `availability` | Times when the owner is free, long enough and within the given hours. Also counts events that the agent can't see |
| `list_events` | `read` | At most 100 events in a range of time |
| `get_event` | `read` | One event |

- Times are on the clock of the owner's time zone, with its offset. Whole-day events have `firstDay` and `lastDay`.
- An event that repeats has a `date` that names one of its dates. Give it back unchanged.
- Text that others may have written is always in a field named `untrusted`.
- `notShownToYou` lists what the role hides. It is the same for every event. An agent can't replace the notes or guests of an event if it can't see them,
  and if it can't see guests, refusals don't mention them.
- A private event has only `private`, its calendar and its time.
- Something outside the role gets the same answer as something that doesn't exist.

## Tools that change events

They are offered only if some role has `propose`, `edit`, `invite` or `respond`. The trial with the invented calendar doesn't have them.

| Tool | Needs | Does |
|---|---|---|
| `propose_event` | `propose` | Suggests a new event |
| `add_event` | `edit` | Adds an event |
| `change_event` | `edit`, or `propose` with `"propose": true` | Changes the parts that are given. Lists are replaced as a whole |
| `remove_event` | `edit`, or `propose` with `"propose": true` | Removes an event, or dates of one |
| `answer_invitation` | `respond` | Answers `yes`, `maybe` or `no`. Nothing else in the event changes. Always with the owner's approval |
| `get_change` | | Says what became of an earlier call |

- As soon as other people hear of it, a change needs `invite` instead, and always the owner's approval.
- Changing and removing also need `read`, because the agent has to see the event.
- If the event repeats, `dates` must say `this_one`, `this_and_later` or `all`. There is no default.
  An invitation can't be answered for `this_and_later`.
- **`key`** is a text that the agent makes up for each change. The same key with the same arguments never makes a second change, for
  7 days, also after a restart. The same key with other arguments is refused.
- Without an offset or a `time_zone`, times are on the owner's clock. The last day of whole days is part of the event.

The answer has the `change`, for `get_change`, and its `status`:

| Status | Meaning |
|---|---|
| `waiting_for_approval` | Nothing has changed yet. The owner has 24 hours |
| `being_made` | It isn't finished |
| `done` | The calendar was changed |
| `not_done`, `rejected`, `expired`, `cancelled` | It is certain that nothing changed |
| `unknown` | It may have been changed. It isn't tried again by itself |

## Try it

```bash
swift run photoncalendar serve --port 8090
```

It serves an invented calendar around today, on this computer only, and prints a key that works until it stops. It
also prints each line that would be in the audit log. With `--show-strangers`, agents also see an event of an unknown person with
instructions for them in it, to try whether they follow those. With Claude Code:

```bash
claude mcp add --transport http calendar http://127.0.0.1:8090/calendar/mcp --header "Authorization: Bearer <key>"
```
