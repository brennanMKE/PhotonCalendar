"""Builds for debugging and release, tests, and checks the project rules. Run it with scripts/check.sh."""

import json
import os
import pathlib
import signal
import subprocess
import sys
import threading
import time

from check_rules import package_problems, secret_problems, source_problems, test_run_problems

ROOT = pathlib.Path(__file__).resolve().parent.parent
DEADLINE = time.monotonic() + int(os.environ.get("CHECK_TIMEOUT", "900"))


def descendants(pid):
    """Every process below `pid`. Test helpers leave its process group, so the group isn't enough."""
    listing = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout
    for child in map(int, listing.split()):
        yield from descendants(child)
        yield child


def run(*command, quiet=False):
    """Runs `command`, stopping it and its children at the deadline. Returns its output."""
    print("+", *command, flush=True)
    process = subprocess.Popen(command, cwd=ROOT, text=True, stdout=subprocess.PIPE,
                               stderr=None if quiet else subprocess.STDOUT)
    timed_out = threading.Event()

    def stop():
        timed_out.set()
        for pid in [*descendants(process.pid), process.pid]:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    timer = threading.Timer(max(0, DEADLINE - time.monotonic()), stop)
    timer.start()
    lines = []
    try:
        for line in process.stdout:
            lines.append(line)
            if not quiet:
                print(line, end="", flush=True)
        status = process.wait()
    finally:
        timer.cancel()
    if timed_out.is_set():
        sys.exit("check: FAILED: time limit reached")
    if status != 0:
        sys.exit(f"check: FAILED: exit status {status}")
    return "".join(lines)


def committed_files():
    """Every file that is in git or could be added to it, by path. Text that is not UTF-8 is kept as well as possible."""
    names = run("git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", quiet=True).split("\0")
    paths = {name: ROOT / name for name in names if name}
    return {name: path.read_text(errors="replace") for name, path in paths.items() if path.is_file()}


def main():
    jobs = os.environ.get("CHECK_JOBS", "2")
    run(sys.executable, "scripts/test_rules.py")
    package = json.loads(run("swift", "package", "dump-package", quiet=True))
    sources = {str(p.relative_to(ROOT / "Sources")): p.read_text() for p in (ROOT / "Sources").rglob("*.swift")}
    problems = package_problems(package) + source_problems(sources) + secret_problems(committed_files())
    if not problems and sys.platform == "darwin":
        # The install scripts, with an invented Mac.
        run(sys.executable, "scripts/macos/test_service.py")
    if not problems:
        # The rules are quick, so report them before spending time on a build.
        run("swift", "build", "-j", jobs, "--build-tests")
        output = run("swift", "test", "-j", jobs, "--skip-build")
        problems = test_run_problems(output, sum(t["type"] == "test" for t in package["targets"]))
        # Optimized code can fail to link where debug code doesn't (PhotonMail #0040).
        run("swift", "build", "-j", jobs, "-c", "release")
    for problem in problems:
        print("check:", problem)
    if problems:
        sys.exit("check: FAILED")
    print("check: passed")


if __name__ == "__main__":
    main()
