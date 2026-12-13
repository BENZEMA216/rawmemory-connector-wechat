"""Only aggregate delivery information belongs in a plugin log."""
import json
import unittest

from sync_inbox import summary


class InboxTests(unittest.TestCase):
    def test_success_and_partial(self):
        report = {"collector":"chat","status":"ok","events_emitted":6,
                  "created":3,"updated":1,"existing":2,"skipped_errors":0,"message":"do-not-echo"}
        response = summary({"report":report})
        self.assertEqual(response["status"], "ok")
        self.assertEqual(response["ingest"], {"created":3,"updated":1,"existing":2})
        self.assertNotIn("do-not-echo", json.dumps(response))
        for change in ({"status":"unconfigured"},{"status":"degraded"},{"skipped_errors":2},
                       {"errors":["private-file.txt"]},{"spooled":1},{"status":"error"}):
            partial = summary({"report":dict(report, **change)})
            self.assertNotEqual(partial["status"], "ok")
            self.assertNotIn("private-file",json.dumps(partial))
            self.assertNotIn("do-not-echo",json.dumps(partial))

    def test_invalid_reply(self):
        for item in (None, {}, {"status":"ok"}, {"report":[]}, {"report":{"status":"ok","collector":"other"}},
                     {"report":{"status":"ok","collector":"chat","created":True}},
                     {"report":{"status":"ok","collector":"chat","created":-1}},
                     {"report":{"status":"ok","collector":"chat","updated":"x"}}):
            self.assertEqual(summary(item)["status"], "error")
