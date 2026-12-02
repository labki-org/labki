import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "labki_memory.py"
SPEC = importlib.util.spec_from_file_location("labki_memory", SCRIPT)
memory = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(memory)


class FixtureClient(memory.WikiClient):
    def __init__(self):
        self.calls = []
        self.revid = 41

    def read(self, title):
        return {"title": title, "revid": self.revid, "text": "Current fixture"}

    def call(self, params, *, post=False):
        self.calls.append((params, post))
        if params.get("meta") == "tokens":
            return {"query": {"tokens": {params["type"] + "token": "fixture-token"}}}
        if params["action"] == "edit":
            return {"edit": {"result": "Success", "title": params["title"], "newrevid": 42}}
        raise AssertionError("Unexpected API request")


class MemoryClientTest(unittest.TestCase):
    def test_update_sends_revision_guard_and_explicit_session_assertion(self):
        client = FixtureClient()
        receipt = client.write("MemoryPilot:Fixture", "New content", create=False, base_revid=41)
        params, posted = client.calls[-1]
        self.assertTrue(posted)
        self.assertEqual((params["baserevid"], params["nocreate"], params["assert"]), (41, 1, "user"))
        self.assertEqual(receipt["revid"], 42)

    def test_creation_cannot_replace_a_page(self):
        client = FixtureClient()
        client.write("MemoryPilot:Fixture", "New page", create=True, base_revid=None)
        params, _ = client.calls[-1]
        self.assertEqual(params["createonly"], 1)
        self.assertNotIn("baserevid", params)

    def test_unguarded_writes_never_contact_the_wiki(self):
        client = FixtureClient()
        for create, base in [(False, None), (False, 0), (True, 12)]:
            with self.assertRaises(memory.WikiError):
                client.write("MemoryPilot:Fixture", "Unsafe edit", create=create, base_revid=base)
        self.assertEqual(client.calls, [])

    def test_stale_writes_never_request_an_edit(self):
        client = FixtureClient()
        with self.assertRaisesRegex(memory.WikiError, "revision changed"):
            client.write("MemoryPilot:Fixture", "Outdated content", create=False, base_revid=40)
        self.assertEqual(client.calls, [])

    def test_profile_permissions_and_transport(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "profile.json"
            path.write_text(json.dumps({"origin": "https://fixture.invalid/wiki", "username": "Fixture@Bot",
                                        "password": "synthetic-only"}), encoding="utf-8")
            path.chmod(0o644)
            with self.assertRaises(memory.WikiError):
                memory.read_profile(path)
            path.chmod(0o600)
            profile = memory.read_profile(path)
            self.assertEqual(memory.WikiClient(**profile).endpoint, "https://fixture.invalid/wiki/api.php")
        with self.assertRaises(memory.WikiError):
            memory.WikiClient("http://fixture.invalid", "Fixture", "synthetic-only")
