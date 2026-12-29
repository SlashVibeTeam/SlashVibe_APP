import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[2] / "Scripts/checks/check_main_actor.py"


class MainActorCheckTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.script = root / "Scripts/checks/check_main_actor.py"
        self.script.parent.mkdir(parents=True)
        shutil.copyfile(SCRIPT, self.script)
        self.sources = root / "Sources"
        self.baseline = self.script.with_name("main_actor_baseline.txt")
        self.baseline.write_text("")

    def write(self, text, path="SlashVibeApplication/Worker.swift"):
        file = self.sources / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)

    def run_check(self, expected):
        result = subprocess.run([sys.executable, str(self.script)], capture_output=True, text=True)
        self.assertEqual(result.returncode, expected, result.stderr)
        return result.stderr

    def test_new_dependency_names_source_and_offers_an_alternative(self):
        self.write("// Process commands\n@MainActor\nfinal class Worker {}")
        errors = self.run_check(1)
        self.assertIn("Sources/SlashVibeApplication/Worker.swift:2:", errors)
        self.assertIn("MainActor/Worker", errors)
        self.assertIn("AsyncStream", errors)
        self.assertIn("await the prior task's exit", errors)
        self.assertIn("before delivery", errors)

    def test_help_and_violations_explain_when_a_producer_can_wait_or_drop_work(self):
        self.write("func record() async { await MainActor.run {} }")
        help_text = subprocess.check_output([sys.executable, str(self.script), "--help"], text=True)
        for message in (help_text, self.run_check(1)):
            for scenario, choice in (("P6-A", "AsyncChannel"), ("P6-B", "report overflow"),
                                     ("P6-C", "bufferingNewest(1)"), ("P6-D", "explicit ACK")):
                self.assertRegex(message, scenario + r".*" + re.escape(choice))

    def test_an_existing_exception_cannot_move_to_another_function_or_remain_unused(self):
        self.baseline.write_text("SlashVibeApplication/Worker.swift | MainActor/show\n")
        self.write("\n// Moved down\n@MainActor func show() {}")
        self.run_check(0)
        self.write("@MainActor func save() {}")
        errors = self.run_check(1)
        self.assertIn("MainActor/save", errors)
        self.assertIn("stale MainActor/show", errors)
        self.write("func show() {}")
        self.assertIn("stale MainActor/show", self.run_check(1))

    def test_each_nested_callback_counts_even_on_the_same_line(self):
        self.baseline.write_text("SlashVibeApplication/Worker.swift | MainActor/observe\n")
        self.write("let observe: @MainActor (@MainActor () -> Void) -> Void")
        self.assertIn("unreviewed", self.run_check(1))

    def test_only_app_and_non_code_are_ignored(self):
        self.write("@MainActor class Window {}", "SlashVibeApp/Views/Window.swift")
        self.write(r'''
            // MainActor.run { }
            /* outer /* inner */ @MainActor */
            let a = "escaped \" MainActor.run"
            let b = #"quoted " DispatchQueue.main"#
            let c = """
            @MainActor
            CFRunLoopGetMain()
            """
        ''')
        self.run_check(0)
        self.write(r'let value = "result \(tryRead(MainActor.shared))"')
        self.assertIn("MainActor.shared", self.run_check(1))

    def test_hops_and_main_queue_alternatives_are_checked_in_every_other_target(self):
        self.write("""
            func update() async {
                await MainActor
                    .run {}
                MainActor.assumeIsolated {}
                Task { @MainActor in }
                DispatchQueue /* target */ .main.async {}
                OperationQueue.main.addOperation {}
                receive(on: RunLoop.main)
                listen(queue: .main)
                CFRunLoopGetMain()
            }
        """, "SlashVibeDomain/Update.swift")
        errors = self.run_check(1)
        for kind in ("MainActor.run", "MainActor.assumeIsolated", "MainActor", "DispatchQueue.main",
                     "OperationQueue.main", "RunLoop.main", "queue:.main", "CFRunLoopGetMain"):
            self.assertIn(kind + "/update", errors)
