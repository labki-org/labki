#!/usr/bin/env python3
"""Read and update Labki memory through MediaWiki's standard HTTPS Action API."""

import argparse
import http.cookiejar
import json
import os
import stat
import sys
import urllib.error
import urllib.parse
import urllib.request

MAX_WRITE_BYTES = 32768
MAX_RESPONSE_BYTES = 524288


class WikiError(Exception):
    """A sanitized API or configuration error that callers can report safely."""


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def read_profile(path):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(descriptor, encoding="utf-8") as file:
        info = os.fstat(file.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise WikiError("Use an owner-only regular credential file (mode 0600).")
        profile = json.load(file)
    if not isinstance(profile, dict) or not all(
        isinstance(profile.get(key), str) and profile[key]
        for key in ("origin", "username", "password")
    ):
        raise WikiError("The credential file needs origin, username and password.")
    return profile


class WikiClient:
    def __init__(self, origin, username, password):
        parsed = urllib.parse.urlsplit(origin)
        if (parsed.scheme != "https" or not parsed.hostname or parsed.username is not None
                or parsed.password is not None or parsed.query or parsed.fragment):
            raise WikiError("Configure the canonical HTTPS wiki base URL.")
        self.endpoint = origin.rstrip("/") + "/api.php"
        self.username = username
        self.password = password
        self.opener = urllib.request.build_opener(
            NoRedirect(), urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar())
        )

    def call(self, params, *, post=False):
        data = urllib.parse.urlencode({"format": "json", "formatversion": 2, **params})
        request = urllib.request.Request(self.endpoint, data.encode()) if post else self.endpoint + "?" + data
        try:
            with self.opener.open(request, timeout=20) as response:
                payload = response.read(MAX_RESPONSE_BYTES + 1)
            if len(payload) > MAX_RESPONSE_BYTES:
                raise WikiError("The wiki response exceeded the client limit.")
            result = json.loads(payload)
        except (urllib.error.URLError, TimeoutError, ValueError) as error:
            raise WikiError("The HTTPS wiki request failed.") from error
        if not isinstance(result, dict):
            raise WikiError("Unexpected wiki response.")
        if "error" in result:
            error = result["error"]
            code = str(error.get("code", "unknown")) if isinstance(error, dict) else "unknown"
            safe_code = code if code.replace("-", "").replace("_", "").isalnum() else "unknown"
            raise WikiError(f"MediaWiki rejected the request ({safe_code}).")
        return result

    def token(self, kind):
        return self.call({"action": "query", "meta": "tokens", "type": kind})["query"]["tokens"][kind + "token"]

    def login(self):
        result = self.call({
            "action": "login",
            "lgname": self.username,
            "lgpassword": self.password,
            "lgtoken": self.token("login"),
        }, post=True)
        if result.get("login", {}).get("result") != "Success":
            raise WikiError("The wiki rejected the bot credential.")

    def read(self, title):
        result = self.call({
            "action": "query", "titles": title, "prop": "revisions",
            "rvprop": "ids|content", "rvslots": "main",
        })
        page, = result["query"]["pages"]
        revisions = page.get("revisions", [])
        if not revisions or "content" not in revisions[0].get("slots", {}).get("main", {}):
            raise WikiError("The current revision is unavailable.")
        revision = revisions[0]
        return {"title": page["title"], "revid": revision["revid"], "text": revision["slots"]["main"]["content"]}

    def search(self, query, namespaces, *, vector=False):
        namespace_filter = "|".join(map(str, namespaces)) if namespaces else None
        if vector:
            params = {"action": "vectorsearch", "query": query, "assert": "user"}
            if namespace_filter:
                params["namespace"] = namespace_filter
            result = self.call(params, post=True)["vectorsearch"]
            return {"results": result["results"], "indexLag": result["indexLag"]}

        params = {"action": "query", "list": "search", "srsearch": query, "srlimit": 10, "srprop": ""}
        if namespace_filter:
            params["srnamespace"] = namespace_filter
        results = self.call(params)["query"]["search"]
        return [{"title": hit["title"], "pageid": hit["pageid"]} for hit in results]

    def write(self, title, text, *, create, base_revid):
        if create == (base_revid is not None) or (base_revid is not None and base_revid <= 0):
            raise WikiError("Choose create-only or a positive base revision for an update.")
        if not create and self.read(title)["revid"] != base_revid:
            raise WikiError("The wiki revision changed. Read it again before updating.")
        edit_condition = {"createonly": 1} if create else {"baserevid": base_revid, "nocreate": 1}
        result = self.call({
            "action": "edit", "title": title, "text": text, "token": self.token("csrf"),
            "assert": "user", "summary": "Labki memory handoff", **edit_condition,
        }, post=True)["edit"]
        if result.get("result") != "Success":
            raise WikiError("The wiki did not confirm the edit.")
        revid = result.get("newrevid", result.get("oldrevid"))
        if not isinstance(revid, int) or revid <= 0:
            raise WikiError("The wiki did not return a revision ID.")
        return {"title": result["title"], "revid": revid}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default=os.environ.get("LABKI_MEMORY_CREDENTIAL_FILE"),
                        help="Path to the owner-only JSON credential file")
    commands = parser.add_subparsers(dest="command", required=True)
    read = commands.add_parser("read")
    read.add_argument("title")
    search = commands.add_parser("search")
    search.add_argument("query")
    search.add_argument("--namespace", type=int, action="append")
    search.add_argument("--vector", action="store_true", help="Use the wiki's VectorSearch API")
    write = commands.add_parser("write", help="Read the replacement wikitext from standard input")
    write.add_argument("title")
    condition = write.add_mutually_exclusive_group(required=True)
    condition.add_argument("--create", action="store_true")
    condition.add_argument("--base-revid", type=int)
    args = parser.parse_args()
    if not args.profile:
        parser.error("set --profile or LABKI_MEMORY_CREDENTIAL_FILE")

    try:
        profile = read_profile(args.profile)
        client = WikiClient(profile["origin"], profile["username"], profile["password"])
        text = ""
        if args.command == "write":
            data = sys.stdin.buffer.read(MAX_WRITE_BYTES + 1)
            if not data.strip() or len(data) > MAX_WRITE_BYTES:
                raise WikiError("Supply 1–32,768 bytes of wikitext on standard input.")
            text = data.decode("utf-8")
        client.login()
        if args.command == "read":
            result = client.read(args.title)
        elif args.command == "search":
            result = client.search(args.query, args.namespace, vector=args.vector)
        else:
            result = client.write(args.title, text, create=args.create, base_revid=args.base_revid)
        print(json.dumps(result, ensure_ascii=False))
        return 0
    except WikiError as error:
        print(error, file=sys.stderr)
    except (OSError, ValueError, KeyError, TypeError):
        print("Could not load the credential file or parse a wiki response.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
