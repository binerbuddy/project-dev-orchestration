"""issuehub — a made-up GitHub for `pdo issue` in a trial and in the tests: issues in one JSON file, answered in the form that `gh api` has. No network.

The file: {"me": "own", "repos": {"acme/widget": {"visibility": "PRIVATE", "labels": [...], "types": [...], "write": [logins with write access],
"issues": {"1": {title, body, state, reason, created, author, editor, edited, renamed: [login, at], type, assignees, labels, blocked_by: [refs], board, comments: [{id, author, at, body, editor, edited}]}}}},
"crash": null}. crash makes the next write that fits fail once: {"write": "POST issues/1/comments", "how": "lost" (written, no answer), "gone" (not written, no answer), or "denied" (HTTP 403)}.
"""
import json
import os
import re
import subprocess
import time
import urllib.parse


def now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def user(login):
    return {"login": login, "__typename": "Bot" if login.endswith("-bot") else "User"} if login else None


def many(rows):
    return {"totalCount": len(rows), "nodes": rows}


class Hub:
    def __init__(self, path):
        self.path = path
        with open(path, encoding="utf-8") as f:
            self.d = json.load(f)

    def save(self):
        tmp = f"{self.path}.{os.getpid()}.tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(self.d, f, indent=1, ensure_ascii=False)
        os.replace(tmp, self.path)

    def issue(self, repo, n):
        return self.d["repos"][repo]["issues"].get(str(n))

    def find(self, ref):
        return self.issue(*ref.split("#")) if ref.split("#")[0] in self.d["repos"] else None

    def id_of(self, ref):
        return str(7000000000 + sorted(self.d["repos"]).index(ref.split("#")[0]) * 100000 + int(ref.split("#")[1]))

    def by_id(self, i):
        return next((f"{r}#{n}" for r, v in self.d["repos"].items() for n in v["issues"] if self.id_of(f"{r}#{n}") == str(i)), None)

    def small(self, ref):
        x = self.find(ref)
        return {"number": int(ref.split("#")[1]), "state": x.get("state", "OPEN"), "title": x["title"], "fullDatabaseId": self.id_of(ref), "repository": {"nameWithOwner": ref.split("#")[0]},
                "labels": many([{"name": l} for l in x.get("labels", [])])}

    def comment(self, c):
        return {"fullDatabaseId": str(c["id"]), "createdAt": c.get("at", "2026-12-01T00:00:00Z"), "body": c["body"], "author": user(c.get("author", self.d["me"])), "editor": user(c.get("editor")), "lastEditedAt": c.get("edited")}

    def node(self, repo, n):
        x, ref = self.issue(repo, n), f"{repo}#{n}"
        blocks = [f"{r}#{k}" for r, v in self.d["repos"].items() for k, y in v["issues"].items() if ref in y.get("blocked_by", [])]
        return {"number": int(n), "title": x["title"], "body": x.get("body", ""), "url": f"https://github.com/{repo}/issues/{n}", "state": x.get("state", "OPEN"), "stateReason": x.get("reason"),
                "createdAt": x.get("created", "2026-12-01T00:00:00Z"), "author": user(x.get("author", self.d["me"])), "editor": user(x.get("editor")), "lastEditedAt": x.get("edited"), "fullDatabaseId": self.id_of(ref),
                "issueType": {"name": x["type"]} if x.get("type") else None, "assignees": many([{"login": a} for a in x.get("assignees", [])]), "labels": many([{"name": l} for l in x.get("labels", [])]),
                "blockedBy": many([self.small(b) for b in x.get("blocked_by", [])]), "blocking": many([self.small(b) for b in blocks]),
                "projectItems": many([{"project": {"number": 7, "owner": {"login": repo.split("/")[0]}}, "fieldValueByName": x["board"] and {"name": x["board"]}}] if "board" in x else []),
                "timelineItems": {"nodes": [{"actor": user(x["renamed"][0]), "createdAt": x["renamed"][1]}] if x.get("renamed") else []}}

    def gh(self, repo, *a):
        def out(code, o="", e=""):
            return subprocess.CompletedProcess(a, code, o if isinstance(o, str) else json.dumps(o), e)
        r = self.d["repos"].get(repo)
        if not r or r.get("down"):
            return out(1, "", "HTTP 404")
        if a[1] == "graphql":
            return self.query(repo, r, dict(x.split("=", 1) for x in a[2:] if "=" in x), out)
        if "-X" in a:
            return self.write(repo, r, a, out)
        path = a[1].split("?")[0].removeprefix(f"repos/{repo}/")
        if path.startswith("collaborators/"):
            return out(0, "write\n") if path.split("/")[1] in r.get("write", []) else out(1, "", "HTTP 404")
        if path == "issues":
            return out(0, "\n".join(json.dumps({"number": int(n), "body": x.get("body", "")}) for n, x in r["issues"].items()))
        m = re.fullmatch(r"issues/comments/(\d+)", path)
        hit = m and next(((n, c) for n, x in r["issues"].items() for c in x.get("comments", []) if c["id"] == int(m[1])), None)
        return out(0, {"id": hit[1]["id"], "body": hit[1]["body"], "issue_url": f"https://api.github.com/repos/{repo}/issues/{hit[0]}"}) if hit else out(1, "", "HTTP 404")

    def query(self, repo, r, v, out):
        x, at, q = {"nameWithOwner": repo, "visibility": r.get("visibility", "PRIVATE")}, int(v.get("c") or 0), v["query"]

        def page(rows, size):
            return {"totalCount": len(rows), "pageInfo": {"hasNextPage": len(rows) > at + size, "endCursor": str(at + size)}, "nodes": rows[at:at + size]}
        if ":issue(number:" in q:  # several at once, by alias
            x = {a: self.issue(repo, n) and {**self.node(repo, n), "comments": page([self.comment(c) for c in self.issue(repo, n).get("comments", [])], 100)} for a, n in re.findall(r"(i\d+):issue\(number:(\d+)\)", q)}
            return out(0, {"data": {"repository": x}})
        if "issue(number" in q:
            i = self.issue(repo, v["n"])
            if not i:
                return out(1, {"errors": [{"message": "Could not resolve to an Issue"}]}, "gh: Could not resolve to an Issue")
            c = [self.comment(c) for c in i.get("comments", [])]
            x["issue"] = {"comments": page(c, 100)} if "comments(first" in q else {**self.node(repo, v["n"]), "comments": {"totalCount": len(c), "nodes": c[-20:]}}
        elif "issues(" in q:
            rows = [self.node(repo, n) for n, i in sorted(r["issues"].items(), key=lambda t: int(t[0])) if i.get("state", "OPEN") == "OPEN" and "needs-triage" in i.get("labels", [])]
            for b in (b for i in rows for b in i["blocking"]["nodes"]):
                b.pop("labels")  # the list doesn't ask for them
            x["issues"] = page(rows, 50)
        else:
            x.update(issueTypes={"nodes": [{"name": t, "isEnabled": True} for t in r.get("types", [])]}, labels=page([{"name": l} for l in r["labels"]], 100))
        return out(0, {"data": {"repository": x}})

    def write(self, repo, r, a, out):
        method, path = a[a.index("-X") + 1], next(x for x in a if x.startswith("repos/")).removeprefix(f"repos/{repo}/")
        body = {}
        if "--input" in a:
            with open(a[a.index("--input") + 1], encoding="utf-8") as f:
                body = json.load(f)
        crash = self.d.get("crash")
        how = crash["how"] if crash and f"{method} {path}".startswith(crash["write"]) else None
        self.d.setdefault("writes", []).append(f"{method} {path}")
        if how:
            self.d["crash"] = None
        if how in ("denied", "gone"):
            self.save()
            return out(1, "", "gh: Forbidden (HTTP 403)" if how == "denied" else "connection reset")
        code, got = self.do(repo, r, method, path, body)
        self.save()
        return out(1, "", f"HTTP {code}") if code >= 400 else out(1, "", "connection reset") if how == "lost" else out(0, got)

    def do(self, repo, r, method, path, body):
        if (method, path) == ("POST", "issues"):
            n = str(max([int(k) for v in self.d["repos"].values() for k in v["issues"]] + [0]) + 1)
            r["issues"][n] = {"title": body["title"], "body": body["body"], "labels": body.get("labels", []), "type": body.get("type"), "author": self.d["me"], "created": now()}
            return 201, {"number": int(n)}
        parts = path.split("/")
        x = self.issue(repo, parts[1])
        if not x:
            return 404, {}
        if method == "PATCH":
            if "title" in body and body["title"] != x["title"]:
                x.update(title=body["title"], renamed=[self.d["me"], now()])
            if "body" in body:
                x.update(body=body["body"], editor=self.d["me"], edited=now())
            if "state" in body:
                x.update(state=body["state"].upper(), reason=body["state_reason"].upper())
        elif parts[2] == "comments":
            c = {"id": 1 + max([5000000000] + [c["id"] for v in self.d["repos"].values() for i in v["issues"].values() for c in i.get("comments", [])]), "author": self.d["me"], "at": now(), "body": body["body"]}
            x.setdefault("comments", []).append(c)
            return 201, {"id": c["id"], "body": c["body"]}
        elif parts[2] == "labels" and method == "POST":
            x["labels"] = x.get("labels", []) + [l for l in body["labels"] if l not in x.get("labels", [])]
        elif parts[2] == "labels":
            name = urllib.parse.unquote(parts[3])
            if name not in x.get("labels", []):
                return 404, {}
            x["labels"].remove(name)
        elif parts[2] == "dependencies" and method == "POST":
            x.setdefault("blocked_by", []).append(self.by_id(body["issue_id"]))
        elif parts[2] == "dependencies":
            x["blocked_by"].remove(self.by_id(parts[4]))
        return 200, {}
