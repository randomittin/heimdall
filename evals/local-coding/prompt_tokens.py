#!/usr/bin/env python3
"""Tokens per component of a recorded first request (fake_model.py --record), counted by a model that is already being served.

  prompt_tokens.py RECORD.jsonl [--url http://127.0.0.1:8080] [--model qwen] [--json]

Only /tokenize and /v1/messages/count_tokens are called: neither generates anything. The total is the server's own count of the whole request,
chat template included. A tool is counted as the difference it makes; a piece of text is tokenized on its own.
"""
import argparse
import json
import re
import urllib.request

# A line that starts one of the parts Claude Code puts into its injected messages, and what to call that part.
PARTS = (
    (r"SessionStart[^\n]*: HMD OUTPUT COMPRESSION", "hook: output compression"),
    (r"SessionStart hook additional context: <EXTREMELY_IMPORTANT>", "hook: superpowers plugin"),
    (r"SessionStart[^\n]*:", "hook: other hmd notices"),
    (r"UserPromptSubmit[^\n]*:", "hook: prompt notices"),
    (r"# Environment", "environment"),
    (r"Available agent types", "agent list"),
    (r"The following skills are available", "skills list"),
    (r"(?:<system-reminder>\n)?(?:Codebase and user instructions|As you answer the user's questions|# claudeMd)", "CLAUDE.md"),
    (r"# MCP Server Instructions", "MCP instructions"),
    (r"(?:# gitStatus|This is the git status)", "git status"),
    (r"(?:<system-reminder>\n)?Attribution for git commits", "attribution"),
    (r"Today's date is", "date"),
)
SPLIT = re.compile("^(?:%s)" % "|".join("(%s)" % pattern for pattern, _ in PARTS), re.M)


class Counter(object):
    def __init__(self, url, model):
        self.url, self.model = url.rstrip("/"), model

    def _post(self, path, payload):
        request = urllib.request.Request(self.url + path, json.dumps(payload).encode(), {"Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=120) as reply:
            return json.load(reply)

    def text(self, text):
        return len(self._post("/tokenize", {"model": self.model, "content": text})["tokens"]) if text else 0

    def request(self, body):
        kept = {key: body[key] for key in ("system", "messages", "tools") if body.get(key)}
        return self._post("/v1/messages/count_tokens", dict(kept, model=self.model))["input_tokens"]


def first_request(path):
    """The first request of the session's main conversation: the first one that carries tools."""
    with open(path) as lines:
        for line in lines:
            entry = json.loads(line)
            if entry["path"].startswith("/v1/messages") and "count_tokens" not in entry["path"] and entry["body"].get("tools"):
                return entry["body"]
    raise SystemExit("no request with tools in %s" % path)


def texts(content):
    return [content] if isinstance(content, str) else [block.get("text", "") for block in content if block.get("type") == "text"]


def pieces(text, default):
    """(name, text) for each recognised part of an injected message."""
    marks = [(found.start(), PARTS[found.lastindex - 1][1]) for found in SPLIT.finditer(text)]
    if not marks or marks[0][0] > 0:
        marks.insert(0, (0, default))
    ends = [start for start, _ in marks[1:]] + [len(text)]
    return [(name, text[start:end]) for (start, name), end in zip(marks, ends)]


def breakdown(body, counter):
    """[(component, tokens)] and the total. "chat template" is what the total holds beyond the named parts."""
    total, rows = counter.request(body), {}

    def add(name, tokens):
        rows[name] = rows.get(name, 0) + tokens

    system = body.get("system") or []
    for text in texts(system):
        agent, found, preamble = text.partition("\nPROJECT: ")
        add("agent prompt" if len(agent) > 200 else "claude code header", counter.text(agent))
        if found:
            add("launcher preamble", counter.text(found + preamble))
    for message in body["messages"]:
        for text in texts(message["content"]):
            for name, piece in pieces(text, "task"):
                add(name, counter.text(piece))
    for tool in body.get("tools", []):
        others = [other for other in body["tools"] if other is not tool]
        add("tool: " + tool["name"], total - counter.request(dict(body, tools=others)))
    add("chat template", total - sum(rows.values()))
    return sorted(rows.items(), key=lambda row: -row[1]), total


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("record")
    parser.add_argument("--url", default="http://127.0.0.1:8080")
    parser.add_argument("--model", default="qwen")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    rows, total = breakdown(first_request(args.record), Counter(args.url, args.model))
    if args.json:
        print(json.dumps({"total": total, "components": dict(rows)}, indent=2))
        return
    for name, tokens in rows:
        print("%7d  %s" % (tokens, name))
    print("%7d  total" % total)


if __name__ == "__main__":
    main()
