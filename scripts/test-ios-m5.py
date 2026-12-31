#!/usr/bin/env python3
"""Exercise the dispatcher without GitHub access or an M5."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("dispatch-ios-m5.sh")
FAKE = r'''#!/bin/bash
set -eu
echo "$*" >> "$LOG"
case "$*" in
  "api repos/Muesli-HQ/muesli-ios/actions/runs/123")
    echo '{"event":"pull_request","path":".github/workflows/ci.yml","actor":{"login":"pHequals7"},
      "triggering_actor":{"login":"pHequals7"},"head_repository":{"full_name":"Muesli-HQ/muesli-ios"},
      "head_sha":"ab12","status":"in_progress","pull_requests":[{"number":75}],"run_attempt":2}' ;;
  *"/pulls/75")
    echo '{"state":"open","base":{"ref":"main"},"user":{"login":"pHequals7"},
      "head":{"repo":{"full_name":"Muesli-HQ/muesli-ios"},"sha":"ab12"},"labels":[{"name":"self-host"}]}' ;;
  *"attempts/2/jobs")
    echo '{"jobs":[{"name":"build","status":"in_progress","steps":[{"status":"in_progress","name":"Verify M5 merge aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]}]}' ;;
  *"git/commits/"*) echo ab12 ;;
  *"git/ref/pull/"*) echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ;;
  *"/statuses/"*) ;;
  "run list "*)
    if [[ -f "$LOG.sent" ]]; then
      echo '[{"databaseId":42,"event":"workflow_dispatch","headBranch":"main","displayTitle":"iOS M5 123-2 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]'
    else echo '[]'; fi ;;
  "workflow run pr-ios.yml "*) touch "$LOG.sent" ;;
  *"private-ci/actions/runs/42/jobs") echo '{"jobs":[{"conclusion":"success","steps":[{"name":"Build and run iOS unit and UI tests","conclusion":"success"}]}]}' ;;
  *"private-ci/actions/runs/42 "*) echo success ;;
  *) exit 99 ;;
esac
'''


class DispatchTests(unittest.TestCase):
    def relay(self, old="", new="", *, fails=False):
        with tempfile.TemporaryDirectory() as temp:
            gh = Path(temp) / "gh"
            log = Path(temp) / "log"
            gh.write_text(FAKE.replace(old, new))
            gh.chmod(0o700)
            env = dict(PATH=temp + ":/usr/bin:/bin:/opt/homebrew/bin", LOG=str(log))
            run = subprocess.run(["bash", SCRIPT, "123"], env=env, timeout=10, capture_output=True)
            self.assertEqual(run.returncode != 0, fails, run.stderr)
            return log.read_text()

    def test_approved_merge(self):
        log = self.relay()
        self.assertIn("-f pr=75 -f revision=" + "a"*40 + " -f request=123-2", log)
        self.assertIn("state=success -f context=ios-m5/123/2", log)

    def test_ineligible(self):
        for old, new in [('login":"pHequals7', 'login":"other'), ('self-host', 'other'),
                         ('full_name":"Muesli-HQ/', 'full_name":"fork/'), ('ref":"main', 'ref":"other')]:
            with self.subTest(change=old):
                self.assertNotIn("workflow run", self.relay(old, new))

    def test_stale_merge(self):
        log = self.relay("echo " + "a"*40, "echo obsolete", fails=True)
        self.assertNotIn("workflow run", log)
        self.assertIn("state=failure", log)

    def test_failure_or_skipped_tests_cannot_pass(self):
        for old, new in [('echo success', 'echo failure'), ('"conclusion":"success"', '"conclusion":"skipped"')]:
            log = self.relay(old, new, fails=True)
            self.assertIn("state=failure", log)
            self.assertNotIn("state=success", log)


if __name__ == "__main__":
    unittest.main()
