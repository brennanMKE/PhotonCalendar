"""Shows that each rule in check_rules.py fails when it is broken."""

import copy
import unittest

from check_rules import package_problems, secret_problems, source_problems, test_run_problems


def target(name, *dependencies, kind="regular"):
    return {"name": name, "type": kind, "dependencies": [{"byName": [d, None]} for d in dependencies]}


GOOD = {
    "dependencies": [{"sourceControl": [{"identity": "photonhttp"}]}],
    "products": [{"name": "PhotonCalendar", "targets": ["PhotonCalendar"]}],
    "targets": [
        target("CalendarCore"), target("JSON"), target("Policy", "CalendarCore"), target("AuditLog", "CalendarCore"),
        target("Changes", "Policy", "AuditLog"), target("GoogleCalendar", "Changes", "ProviderHTTP"),
        target("CalDAV", "Changes", "ProviderHTTP"), target("ProviderHTTP", "CalendarCore"),
        target("AgentInterface", "Policy"), target("PhotonCalendar", "GoogleCalendar", "CalDAV", "AgentInterface"),
        target("PhotonCalendarCommand", "PhotonCalendar", "CalendarTestSupport", kind="executable"),
        target("CalendarTestSupport", "CalendarCore"),
        target("GoogleCalendarTests", "GoogleCalendar", "CalendarTestSupport", kind="test"),
    ],
}


class PackageRules(unittest.TestCase):
    def broken(self, name, dependency):
        package = copy.deepcopy(GOOD)
        for item in package["targets"]:
            if item["name"] == name:
                item["dependencies"].append({"byName": [dependency, None]})
        return package_problems(package)

    def test_good_package(self):
        self.assertEqual(package_problems(GOOD), [])

    def test_new_package_dependency(self):
        package = copy.deepcopy(GOOD)
        package["dependencies"].append({"fileSystem": [{"identity": "other"}]})
        self.assertEqual(package_problems(package), ["package dependency not allowed: other"])

    def test_direct_edge(self):
        self.assertIn("AgentInterface must not depend on Changes", self.broken("AgentInterface", "Changes"))
        self.assertIn("Changes must not depend on GoogleCalendar", self.broken("Changes", "GoogleCalendar"))

    def test_indirect_edge(self):
        self.assertIn("AgentInterface must not depend on Changes", self.broken("Policy", "Changes"))

    def test_second_user_of_the_provider(self):
        self.assertIn("only PhotonCalendar may depend on GoogleCalendar, not PhotonCalendarCommand",
                      self.broken("PhotonCalendarCommand", "GoogleCalendar"))

    def test_test_support_in_shipped_target(self):
        self.assertIn("only PhotonCalendarCommand may depend on CalendarTestSupport, not PhotonCalendar",
                      self.broken("PhotonCalendar", "CalendarTestSupport"))
        self.assertIn("PhotonCalendar ships and must not depend on HTTPTestSupport",
                      self.broken("PhotonCalendar", "HTTPTestSupport"))

    def test_test_support_in_product(self):
        package = copy.deepcopy(GOOD)
        package["products"][0]["targets"].append("CalendarTestSupport")
        self.assertEqual(package_problems(package), ["product PhotonCalendar must not contain CalendarTestSupport"])

    def test_renamed_target(self):
        for name in ("Policy", "CalendarTestSupport"):
            package = copy.deepcopy(GOOD)
            package["targets"] = [t for t in package["targets"] if t["name"] != name]
            self.assertTrue(any(f"{name} is missing" in p for p in package_problems(package)))


class SourceRules(unittest.TestCase):
    def test_policy_imports(self):
        self.assertEqual(source_problems({"Policy/A.swift": "package import CalendarCore\n"}), [])
        for line in ("import Foundation", "public import HTTPCore", "@preconcurrency import Darwin", "import struct Foundation.URL"):
            self.assertEqual(len(source_problems({"Policy/A.swift": line})), 1, line)

    def test_foundation_only_for_time_zones(self):
        self.assertEqual(source_problems({"CalendarCore/Zone.swift": "import Foundation"}), [])
        self.assertEqual(len(source_problems({"CalendarCore/Zone.swift": "import HTTPCore"})), 1)
        self.assertEqual(len(source_problems({"CalendarCore/Event.swift": "import Foundation"})), 1)

    def test_agent_interface_imports(self):
        self.assertEqual(source_problems({"AgentInterface/A.swift": "import Policy\nimport HTTPCore"}), [])
        for module in ("Changes", "GoogleCalendar"):
            self.assertEqual(source_problems({"AgentInterface/A.swift": f"package import {module}"}),
                             [f"AgentInterface/A.swift: AgentInterface must not import {module}"])

    def test_forbidden_code(self):
        for line in ("DispatchQueue.main.async {}", "import Dispatch", "Thread.sleep(1)", "Thread { }", "Task.detached {}",
                     "import Security", "SecItemAdd(q, nil)", "let p: UnsafeRawPointer", "x.withUnsafeBytes { _ in }"):
            self.assertEqual(len(source_problems({"Changes/A.swift": line})), 1, line)

    def test_unsafe_pointers_only_for_system_calls(self):
        self.assertEqual(source_problems({"AuditLog/FileCalls.swift": "let p: UnsafeRawPointer"}), [])
        self.assertEqual(len(source_problems({"AuditLog/AuditFile.swift": "let p: UnsafeRawPointer"})), 1)
        self.assertEqual(source_problems({"CalendarBench/System.swift": "let p: UnsafeRawPointer"}), [])

    def test_comments_are_ignored(self):
        self.assertEqual(source_problems({"Changes/A.swift": "/// Never use DispatchQueue.\n"}), [])


class SecretRules(unittest.TestCase):
    def test_secrets_are_found_and_not_shown(self):
        # Put together here, so that this file doesn't look like it holds secrets.
        filler = "a1B2" * 12
        for secret in ("-----BEGIN " + "EC PRIVATE KEY-----", "GOCSPX" + "-" + filler, "ya29" + "." + filler, "1//" + "0" + filler,
                       "AIza" + filler[:35], "ghp" + "_" + filler[:36], "pcal" + "_" + filler):
            problems = secret_problems({"docs/A.md": f"first line\nkey: {secret}\n"})
            self.assertEqual(len(problems), 1, secret)
            self.assertTrue(problems[0].startswith("docs/A.md:2: this looks like "))
            self.assertNotIn(filler[:20], problems[0])

    def test_ordinary_text(self):
        self.assertEqual(secret_problems({"docs/A.md": "Keys start with `pcal_`. See https://example.com/1//0."}), [])


class TestRunRules(unittest.TestCase):
    def test_output(self):
        good = "✔ Test run with 2 tests in 0 suites passed after 1 seconds.\n"
        self.assertEqual(test_run_problems(good, 1), [])
        self.assertEqual(len(test_run_problems("Build complete!", 1)), 1)
        self.assertEqual(len(test_run_problems(good, 2)), 1)
        self.assertEqual(len(test_run_problems(good.replace("2 tests", "0 tests"), 1)), 1)
        self.assertEqual(len(test_run_problems(good + "➜ Test slow() skipped.\n", 1)), 1)


if __name__ == "__main__":
    unittest.main()
