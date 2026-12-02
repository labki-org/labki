import contextlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest import mock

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
        if params["action"] == "vectorsearch":
            return {"vectorsearch": {
                "results": [{"title": "MemoryPilot:Fixture", "pageid": 42, "revid": 41}],
                "indexLag": {"pending": 1, "isLowerBound": False},
            }}
        if params.get("list") == "search":
            return {"query": {"search": [{"title": "MemoryPilot:Fixture", "pageid": 42}]}}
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

    def test_keyword_search_retains_default_request_and_result(self):
        client = FixtureClient()
        self.assertEqual(client.search("fixture", [0, 2]), [{"title": "MemoryPilot:Fixture", "pageid": 42}])
        self.assertEqual(client.calls, [({
            "action": "query", "list": "search", "srsearch": "fixture", "srlimit": 10,
            "srprop": "", "srnamespace": "0|2",
        }, False)])

    def test_vector_search_cli_posts_filter_and_returns_index_lag(self):
        client = FixtureClient()
        client.login = mock.Mock()
        profile = {"origin": "https://fixture.invalid", "username": "Fixture@Bot", "password": "synthetic-only"}
        argv = ["labki_memory.py", "--profile", "unused", "search", "fixture", "--namespace", "0",
                "--namespace", "2", "--vector"]
        output = io.StringIO()
        with mock.patch.object(memory.sys, "argv", argv), mock.patch.object(memory, "read_profile", return_value=profile), \
                mock.patch.object(memory, "WikiClient", return_value=client), contextlib.redirect_stdout(output):
            self.assertEqual(memory.main(), 0)
        client.login.assert_called_once_with()
        self.assertEqual(client.calls, [({
            "action": "vectorsearch", "query": "fixture", "assert": "user", "namespace": "0|2",
        }, True)])
        self.assertEqual(json.loads(output.getvalue()), {
            "results": [{"title": "MemoryPilot:Fixture", "pageid": 42, "revid": 41}],
            "indexLag": {"pending": 1, "isLowerBound": False},
        })

    def test_vector_api_error_does_not_fall_back_to_keyword(self):
        client = memory.WikiClient("https://fixture.invalid", "Fixture@Bot", "synthetic-only")
        for code in ("vectorsearch-disabled", "vectorsearch-provider"):
            with self.subTest(code=code):
                response = io.BytesIO(json.dumps({"error": {"code": code, "info": "private detail"}}).encode())
                with mock.patch.object(client.opener, "open", return_value=response) as request:
                    with self.assertRaisesRegex(memory.WikiError, rf"request \({code}\)\.$"):
                        client.search("fixture", None, vector=True)
                request.assert_called_once()
                self.assertEqual(request.call_args.args[0].data.decode(),
                                 "format=json&formatversion=2&action=vectorsearch&query=fixture&assert=user")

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
