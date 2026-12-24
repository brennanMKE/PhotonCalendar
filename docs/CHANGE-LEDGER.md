# The ledger of changes

`ChangeLedger` in `Changes` writes down each change with the earlier version of the event before the change is made. It also
holds the limits of [PLAN.md](PLAN.md) section 5 and has the stop switch. It follows PhotonMail's send ledger, but is simpler.

**If it can't be read, written or understood, nothing is changed.**

## How a change is made

1. `Changes` asks for a permit for one exact change.
2. The ledger refuses if the same command was carried out before, if changes are stopped, or if a limit is reached. Over a
   limit means refused, never queued.
3. It writes the change, with the earlier version of the event, and forces it onto the disk. Only then there is a permit.
4. Right before each request to the provider, the caller checks `mayChange`.
5. The caller ends the permit as *done*, *not done* or *unknown*, with the new versions of the events.

If the program ends in between, the change is *unknown* after the next start. It isn't made again by itself.

## What counts

| Limit | From |
|---|---|
| Changes of an agent in an hour | `changesPerHour` of the role |
| Guests of an agent's changes in a day | `guestsPerDay` of the role |
| All agents together | 200 changes in an hour, 500 in a day, 100 guests in a day. Fixed in the code |

- Changes that weren't done count too. So do guests who were taken out, because they hear of it.
- 10 requests over a limit within an hour, from all agents together, stop all changes. Only the owner can go on.
- The owner's own undoing isn't limited, and works while changes are stopped. It is a change with a number of its own in the ledger,
  so it can be undone too.
- Agents are counted by name. A renamed one starts at zero, but the limits for all still hold.

## Time

The windows slide over **the ledger's own time**, which only moves forward and never faster than real time. It comes from the
clock that runs since the computer was started and that nobody can set. Time while the computer was off doesn't count. So
setting the date changes nothing, and limits can last longer than an hour or a day, but never shorter.

## The file

`changes` in PhotonCalendar's folder: a line with a checksum, and JSON. **It has events in it**, so it is as private as the
calendar.

- Each step reads the file and replaces it as a whole. Another process, such as a command of the owner, sees every change and
  counts with it.
- A change is remembered for 7 days, so that the same command isn't carried out twice. The latest 100 can be undone. If the file
  gets longer than 8 MiB, the oldest earlier versions go first, never the counts.
- **A missing file is an error,** never an empty ledger, because deleting it would reset all limits. Only a command of the
  owner makes one.
- A damaged file stays as it is. An older copy is noticed while the program runs, but not after a restart.
- Whoever can write in the folder as PhotonCalendar's user can forge it.
