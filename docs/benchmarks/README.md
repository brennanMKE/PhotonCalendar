# Benchmarks

```bash
swift run -c release CalendarBench      # about 10 seconds
```

It measures, in memory and without a network: a request for another path with and without PhotonCalendar in the chain, working out the dates of
repeating events, and reading the answers of Google and of a CalDAV server.

- **Quiet machine only.** The first line prints the load average. Don't record a run that started above about a quarter of the number of cores, and
  don't run it beside a build. Allocations don't depend on that. They are counted on macOS only.
- It isn't part of `scripts/check.sh`.
- Record results here in a file named after the date, with the commit.

No run on a quiet machine is recorded yet. #0039 has the numbers of the first one.
