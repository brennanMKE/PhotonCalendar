"""Random repeat rules and their dates according to python-dateutil 2.9.0.post0, for RuleFixtureTests.

Run by hand, in a virtual environment with that package:

    for part in 1 2; do python scripts/make-rule-fixture.py $part > Tests/CalendarCoreTests/Fixtures/rules-$part.txt & done; wait

Left out, because dateutil differs from RFC 5545 there. SeriesTests has these cases:
- BYWEEKNO without BYDAY gives every day of the week, instead of the weekday of the first date.
- BYSETPOS with WEEKLY counts only from the first date in the first week, not in the whole week.
- BYWEEKNO=-52 and -53 can be week 1. Its days in December are missing.
"""
import datetime as d
import itertools
import random
import sys

from dateutil.rrule import rrulestr
# dateutil looks for dates up to this year, also for rules that never match.
d.MAXYEAR = 2099
random.seed(20261224 + int(sys.argv[1]))
WD = "MO TU WE TH FR SA SU".split()
out = ["# rule | first date | the first dates of the series up to 2099, at most 12. From scripts/make-rule-fixture.py."]
def some(pool, most): return ",".join(map(str, sorted(random.sample(pool, random.randint(1, most)))))
def signed(n): return [i for i in range(-n, n + 1) if i]
while len(out) < 751:
    f = random.choice(["DAILY", "WEEKLY", "MONTHLY", "YEARLY"]); p = [f"FREQ={f}"]; r = random.random
    if r() < .5: p.append(f"INTERVAL={random.randint(1, 5)}")
    if r() < .35: p.append("BYMONTH=" + some(list(range(1, 13)), 4))
    if f != "WEEKLY" and r() < .35: p.append("BYMONTHDAY=" + some(signed(31), 4))
    weekno = f == "YEARLY" and r() < .2
    if weekno: p.append("BYWEEKNO=" + some([i for i in signed(53) if i > -52], 4))
    if f == "YEARLY" and not weekno and r() < .15: p.append("BYYEARDAY=" + some(signed(366), 8))
    if weekno or r() < .45:
        days = random.sample(WD, random.randint(1, 4))
        if f in ("MONTHLY", "YEARLY") and not weekno and r() < .5:
            days = [f"{random.choice(signed(5))}{x}" for x in days]
        p.append("BYDAY=" + ",".join(days))
    if f != "WEEKLY" and any(x.startswith("BY") for x in p) and r() < .25: p.append("BYSETPOS=" + some(signed(4), 2))
    if r() < .4: p.append("WKST=" + random.choice(WD))
    start = d.datetime(random.randint(1995, 2030), random.randint(1, 12), 1) + d.timedelta(random.randint(0, 30))
    rule = rrulestr(";".join(p) + ";UNTIL=20991231", dtstart=start)
    found = [x for x in itertools.islice(rule, 13) if x != start]
    dates = [start] + found
    kind = r()
    if kind < .3: n = random.randint(1, 12); p.insert(1, f"COUNT={n}"); dates = dates[:n]
    elif kind < .6 and len(dates) > 1:
        until = random.choice(dates[1:]) + d.timedelta(random.choice([0, 0, 1, -1])); p.insert(1, f"UNTIL={until:%Y%m%d}")
        dates = [start] + [x for x in dates[1:] if x <= until]
    out.append(";".join(p) + "|" + f"{start:%Y%m%d}|" + ",".join(f"{x:%Y%m%d}" for x in dates[:12]))
print("\n".join(out))
