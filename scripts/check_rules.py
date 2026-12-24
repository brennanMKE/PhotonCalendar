"""Project rules the compiler can't check. Run by scripts/check.sh; tested by test_rules.py."""

import re

# Targets that must not reach these others, even through a third target (docs/PLAN.md section 3).
PROVIDERS = {"GoogleCalendar", "CalDAV", "ProviderHTTP"}
UNREACHABLE = {
    "CalendarCore": {"JSON", "Policy", "AuditLog", "Changes", *PROVIDERS, "AgentInterface"},
    "JSON": {"CalendarCore", "Policy", "AuditLog", "Changes", *PROVIDERS, "AgentInterface"},
    "Policy": {"JSON", "AuditLog", "Changes", *PROVIDERS, "AgentInterface"},
    "AuditLog": {"Changes", *PROVIDERS, "AgentInterface"},
    "Changes": {*PROVIDERS, "AgentInterface"},
    "GoogleCalendar": {"CalDAV", "AgentInterface"},
    "CalDAV": {"GoogleCalendar", "AgentInterface"},
    "ProviderHTTP": {"JSON", "Policy", "AuditLog", "Changes", "GoogleCalendar", "CalDAV", "AgentInterface"},
    "AgentInterface": {"Changes", *PROVIDERS},
}

# The targets that may depend on these. Tests always may.
ONLY_USERS = {
    "GoogleCalendar": {"PhotonCalendar"},
    "CalDAV": {"PhotonCalendar"},
    "ProviderHTTP": {"PhotonCalendar", "GoogleCalendar", "CalDAV"},
    "CalendarTestSupport": {"PhotonCalendarCommand"},
}

# The only modules a source file in these targets may import.
ALLOWED_IMPORTS = {"CalendarCore": set(), "Policy": {"CalendarCore"}}
# Foundation is there for its time zone data and nothing else.
FOUNDATION_FILE = "CalendarCore/Zone.swift"

FORBIDDEN_CODE = {
    r"\bDispatchQueue\b|\bimport\s+Dispatch\b": "dispatch queues are not allowed; use tasks",
    r"\bThread\s*[.({]|\bpthread_create\b": "threads are not allowed; use tasks",
    r"\bTask\.detached\b": "detached tasks are not allowed; use structured tasks",
    r"\bimport\s+Security\b|\bSecItem\w+": "the Keychain can raise a system prompt",
}
UNSAFE_CODE = r"\bUnsafe\w*Pointer\b|\bwithUnsafe\w+|\bunsafeBitCast\b"
# The only file with unsafe pointers: some calls of the system need them.
UNSAFE_FILE = "AuditLog/FileCalls.swift"
# Benchmarks may have them too, and measure providers. They are in no product.
BENCHMARKS = "CalendarBench"

IMPORT = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?"
    r"import\s+(?:(?:struct|class|enum|protocol|func|var|let|typealias)\s+)?(\w+)", re.M)

# Each pattern is written so that it doesn't match itself.
SECRETS = {
    r"-----BEGIN [A-Z ]*PRIVATE KEY-----": "a private key",
    r"\bGOCSPX-[\w-]{20,}": "a Google client secret",
    r"\bya29\.[\w-]{20,}": "a Google access token",
    r"\b1//0[\w-]{20,}": "a Google refresh token",
    r"\bAIza[\w-]{35}\b": "a Google API key",
    r"\bgh[pousr]_\w{36,}|\bgithub_pat_\w{50,}": "a GitHub token",
    r"\bpcal_[\w-]{20,}": "an agent's key",
}


def package_problems(package):
    """Problems in the output of `swift package dump-package`."""
    problems = []
    for dependency in package["dependencies"]:
        for source in dependency.values():
            for item in source:
                if item["identity"] != "photonhttp":
                    problems.append(f"package dependency not allowed: {item['identity']}")

    edges, kinds = {}, {}
    for target in package["targets"]:
        kinds[target["name"]] = target["type"]
        edges[target["name"]] = {next(iter(d.values()))[0] for d in target["dependencies"]}

    def reachable(name):
        found, todo = set(), [name]
        while todo:
            for dependency in edges.get(todo.pop(), ()):
                if dependency not in found:
                    found.add(dependency)
                    todo.append(dependency)
        return found

    for name in sorted(UNREACHABLE.keys() | ONLY_USERS.keys()):
        if name not in edges:
            problems.append(f"target {name} is missing; update check_rules.py if it was renamed")
    for name, banned in UNREACHABLE.items():
        for other in sorted(reachable(name) & banned):
            problems.append(f"{name} must not depend on {other}")
    for name, dependencies in edges.items():
        if kinds[name] == "test" or name == BENCHMARKS:
            continue
        for used, users in ONLY_USERS.items():
            if used in dependencies and name not in users:
                problems.append(f"only {' and '.join(sorted(users))} may depend on {used}, not {name}")
        if "HTTPTestSupport" in dependencies and name != "CalendarTestSupport":
            problems.append(f"{name} ships and must not depend on HTTPTestSupport")
    for product in package["products"]:
        for target in {"CalendarTestSupport", BENCHMARKS} & set(product["targets"]):
            problems.append(f"product {product['name']} must not contain {target}")
    return problems


def source_problems(files):
    """Problems in `files`, a dictionary of path below Sources/ to text."""
    problems = []
    for path, text in sorted(files.items()):
        code = re.sub(r"//.*", "", text)
        target = path.split("/")[0]
        if target in ALLOWED_IMPORTS:
            allowed = ALLOWED_IMPORTS[target] | ({"Foundation"} if path == FOUNDATION_FILE else set())
            for module in sorted(set(IMPORT.findall(code)) - allowed):
                problems.append(f"{path}: {target} must not import {module}")
        elif target == "AgentInterface":
            # The package's edges forbid this too, but a build can let such an import through.
            for module in sorted(set(IMPORT.findall(code)) & UNREACHABLE[target]):
                problems.append(f"{path}: {target} must not import {module}")
        for pattern, reason in FORBIDDEN_CODE.items():
            if re.search(pattern, code):
                problems.append(f"{path}: {reason}")
        if path != UNSAFE_FILE and target != BENCHMARKS and re.search(UNSAFE_CODE, code):
            problems.append(f"{path}: unsafe pointers are not allowed")
    return problems


def secret_problems(files):
    """Places in `files`, a dictionary of path to text, that look like a secret. The secret itself is never shown."""
    problems = []
    for path, text in sorted(files.items()):
        for pattern, what in SECRETS.items():
            for match in re.finditer(pattern, text):
                line = text.count("\n", 0, match.start()) + 1
                problems.append(f"{path}:{line}: this looks like {what}")
    return problems


def test_run_problems(output, test_targets):
    """Problems in the output of `swift test`, which has one summary per test target."""
    runs = [int(n) for n in re.findall(r"Test run with (\d+) tests? .*passed", output)]
    problems = []
    if len(runs) != test_targets:
        problems.append(f"{len(runs)} test targets passed, expected {test_targets}")
    if 0 in runs:
        problems.append("a test target ran no tests")
    skipped = re.findall(r"Test (\S+) skipped", output)
    if skipped:
        problems.append("skipped tests: " + ", ".join(sorted(set(skipped))))
    return problems
