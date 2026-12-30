"""Held-out tasks that take many steps: a fault in a large codebase, a module split up, written conventions, a release. The prompt is never tuned on them."""
from . import depot
from .held_small import NODE, small
from .steps import bash, commit, done, edit, read, write

# ── a fault somewhere in 2,900 lines ────────────────────────────────────────
STORE_FIX = edit("depot/core/store.py", depot.UPDATE_BAD, depot.UPDATE_GOOD)
MONEY_FIX = edit("depot/core/money.py", depot.PARTS_BAD, depot.PARTS_GOOD)


def tested(repo, path, old):
    """Does a test of the repository fail when the fault is put back?"""
    repo.passes("the repository's tests", "python3", "-m", "unittest", "-q")
    repo.write(path, old)
    repo.expect(repo.run("python3", "-m", "unittest", "-q")[0] != 0, "the repository's tests do not notice when the fault comes back")


def check_refund(repo):
    repo.python("revenue and packing after a refund", '''
from depot import customers, orders, reports
who = customers.create("Ada", "ada@example.com", 0, "home")["id"]
first, second = (orders.place(who, [{"sku": "tea", "price": 500, "count": 2}], day="2025-03-01")["id"] for _ in range(2))
orders.pay(first, "2025-03-01"); orders.pay(second, "2025-03-01")
assert reports.revenue("2025-03-01") == 2000 and reports.to_pack() == [first, second]
orders.refund(first)
assert reports.revenue("2025-03-01") == 1000 and reports.to_pack() == [second]
orders.ship(second)
assert reports.revenue("2025-03-01") == 1000 and reports.to_pack() == []
''')
    repo.python("the same in every other table", '''
from depot import shipments, tickets
from depot.core.store import Table
a = tickets.create("late", 1, 0)["id"]; tickets.move(a, "solved")
assert tickets.in_state("open") == [] and [row["id"] for row in tickets.in_state("solved")] == [a]
s = shipments.create(7, "post", 900, 400)["id"]; shipments.set_order_id(s, 8)
assert shipments.by_order_id(7) == [] and [row["id"] for row in shipments.by_order_id(8)] == [s]
t = Table("t", indexes=("x", "y")); r = t.insert({"x": 1, "y": 1})["id"]; other = t.insert({"x": 1, "y": 2})["id"]
t.update(r, x=2, y=2); t.update(r, x=2); t.update(other, z=3)
assert [row["id"] for row in t.find(x=1)] == [other] and t.find(y=1) == [] and [row["id"] for row in t.find(y=2)] == [r, other]
t.delete(r); assert t.find(x=2) == [] and [row["id"] for row in t.find(y=2)] == [other]
''')
    tested(repo, "depot/core/store.py", depot.STORE % depot.UPDATE_BAD)


def check_credit(repo):
    repo.python("a credit note adds up", '''
from depot import credits, customers, invoices, orders
who = customers.create("Ada", "ada@example.com", 0, "home")["id"]
order = orders.place(who, [{"sku": s, "price": p, "count": 1} for s, p in (("a", 1000), ("b", 1000), ("c", 1000))])["id"]
for amount in (1, 2, 100, 500, 1001, 2999, 3000):
    note = credits.credit_note(order, amount)
    assert note["total"] == -amount == sum(line["amount"] for line in note["lines"]), (amount, note)
    assert all(-amount // 3 - 1 <= line["amount"] <= 0 for line in note["lines"]), (amount, note)
bill = invoices.invoice(order, postage=500)
assert [line["amount"] for line in bill["lines"]] == [1167, 1167, 1166]
''')
    repo.python("the same where carriers pay back", '''
from depot import postage, shipments
from depot.core.money import allocate
ids = [shipments.create(n, "post", grams, 400)["id"] for n, grams in ((1, 100), (2, 100), (3, 100))]
assert sum(postage.book(ids, -100)) == -100 and sum(shipments.get(i)["cost"] for i in ids) == 1100
for cents in range(-60, 61):
    for weights in ([1, 1, 1], [5, 3], [7, 1, 1, 2], [4]):
        parts = allocate(cents, weights)
        assert sum(parts) == cents and all(abs(part - cents * weight / sum(weights)) < len(weights) for part, weight in zip(parts, weights)), (cents, weights, parts)
assert allocate(100, [1, 1, 1]) == [34, 33, 33] and allocate(11, [5, 3]) == [7, 4] and allocate(2, [1, 1, 1, 1]) == [1, 1, 0, 0]
''')
    tested(repo, "depot/core/money.py", depot.MONEY % depot.PARTS_BAD)


# ── a module becomes a package ──────────────────────────────────────────────
REPORT = '''"""Report on a web server's log. Usage: python3 -m tools.report FILE [--top N] [--decimals N]"""
import argparse
import re
import sys
from collections import defaultdict

LINE = re.compile(r'(\\S+) \\[([^\\]]+)\\] "(\\S+) (\\S+)" (\\d{3}) (\\d+\\.\\d+)$')
_decimals = 2


class BadLine(ValueError):
    """A line that is not in the format of the log."""


def set_decimals(count):
    """How many decimals seconds are shown with from now on."""
    global _decimals
    if count < 0:
        raise ValueError("decimals must be 0 or more")
    _decimals = count


def parse_line(line):
    """One hit: a dict with host, time, method, path, status and seconds."""
    found = LINE.match(line.rstrip("\\n"))
    if not found:
        raise BadLine(line.rstrip("\\n"))
    host, moment, method, path, status, seconds = found.groups()
    return {"host": host, "time": moment, "method": method, "path": path.split("?")[0], "status": int(status), "seconds": float(seconds)}


def parse(lines, strict=False):
    """All hits. Lines that cannot be read are left out, or raise BadLine when strict."""
    hits = []
    for line in lines:
        if not line.strip():
            continue
        try:
            hits.append(parse_line(line))
        except BadLine:
            if strict:
                raise
    return hits


def percentile(values, share):
    """The smallest value that is not below `share` percent of the values."""
    ordered = sorted(values)
    return ordered[max(-(-len(ordered) * share // 100) - 1, 0)]


def by_path(hits):
    """{path: [seconds, ...]}, in the order the paths first appear."""
    found = defaultdict(list)
    for hit in hits:
        found[hit["path"]].append(hit["seconds"])
    return dict(found)


def slowest(hits, count):
    """(path, hits, median, 95th percentile) of the paths with the highest median."""
    rows = [(path, len(times), percentile(times, 50), percentile(times, 95)) for path, times in by_path(hits).items()]
    return sorted(rows, key=lambda row: (-row[2], row[0]))[:count]


def error_rate(hits):
    """The percentage of hits with a status of 500 or more."""
    return 100.0 * sum(hit["status"] >= 500 for hit in hits) / len(hits) if hits else 0.0


def show_seconds(value):
    return "%.*fs" % (_decimals, value)


def table(rows):
    """Rows of text as lines with aligned columns."""
    widths = [max(len(cell) for cell in column) for column in zip(*rows)]
    return "\\n".join("  ".join(cell.ljust(width) for cell, width in zip(row, widths)).rstrip() for row in rows)


def render(hits, top=5):
    """The whole report."""
    if not hits:
        return "no hits"
    rows = [("path", "hits", "median", "p95")]
    rows += [(path, str(count), show_seconds(median), show_seconds(high)) for path, count, median, high in slowest(hits, top)]
    return "%d hits, %.1f%% errors\\n\\n%s" % (len(hits), error_rate(hits), table(rows))


def main(argv=None):
    parser = argparse.ArgumentParser(prog="report", description="Report on a web server's log.")
    parser.add_argument("file")
    parser.add_argument("--top", type=int, default=5)
    parser.add_argument("--decimals", type=int, default=2)
    args = parser.parse_args(argv)
    set_decimals(args.decimals)
    with open(args.file) as stream:
        print(render(parse(stream), args.top))
    return 0


if __name__ == "__main__":
    sys.exit(main())
'''
LOG = "".join('10.0.0.%d [2025-03-01T10:00:%02d] "GET %s" %d %.3f\n' % (at % 5, at % 60, ("/", "/cart?x=%d" % at, "/api/items", "/api/pay")[at % 4], 500 if at % 9 == 0 else 200, (at * 37 % 100) / 40.0) for at in range(60)) + "garbage\n"


def split_solution(shared="from tools.report import parse as settings\n"):
    """The split; the text between two functions of REPORT goes to the module that owns them."""
    def cut(start, end):
        return REPORT[REPORT.index(start):REPORT.index(end)].rstrip() + "\n"
    names = "BadLine, LINE, parse, parse_line"
    return [
        read("tools/report.py"), bash("mkdir -p tools/report && git rm -q tools/report.py"),
        write("tools/report/parse.py", '"""Reading the log."""\nimport re\n\n' + cut("LINE = ", "_decimals = 2") + "\n\n" + cut("class BadLine", "def set_decimals") + "\n\n" + cut("def parse_line", "def percentile")),
        write("tools/report/stats.py", '"""Numbers about hits."""\nfrom collections import defaultdict\n\n\n' + cut("def percentile", "def show_seconds")),
        write("tools/report/render.py", '"""Hits and numbers as text."""\nfrom tools.report.stats import error_rate, slowest\n\n_decimals = 2\n\n\n' + cut("def set_decimals", "def parse_line") + "\n\n" + cut("def show_seconds", "def main")),
        write("tools/report/cli.py", '"""The command line."""\nimport argparse\n\nfrom tools.report.parse import parse\nfrom tools.report.render import render, set_decimals\n\n\n' + cut("def main", 'if __name__')),
        write("tools/report/__main__.py", "import sys\n\nfrom tools.report.cli import main\n\nsys.exit(main())\n"),
        write("tools/report/__init__.py", '"""Report on a web server\'s log. Usage: python3 -m tools.report FILE [--top N] [--decimals N]"""\nfrom tools.report.cli import main\n'
              "from tools.report.parse import %s\nfrom tools.report.render import render, set_decimals, show_seconds, table\nfrom tools.report.stats import by_path, error_rate, percentile, slowest\n" % names),
        bash("python3 -m unittest -q; python3 -m tools.report access.log")]


def check_split(repo):
    for name in ("__init__", "parse", "stats", "render", "cli"):
        repo.expect(repo.exists("tools/report/%s.py" % name), "tools/report/%s.py is missing" % name)
    repo.expect(not repo.exists("tools/report.py"), "tools/report.py is still there")
    longest = max([repo.read(path).count("\n") for path in repo.files("tools/report/*.py")] or [999])
    repo.expect(longest <= 90, "a module of the package has %d lines: nothing was split" % longest)
    repo.write("old_report.py", REPORT)
    repo.write("access.log", LOG)
    repo.python("everything that could be imported behaves the same", '''
import importlib
import old_report as old
new = importlib.import_module("tools.report")
for name in ("BadLine", "LINE", "by_path", "error_rate", "main", "parse", "parse_line", "percentile", "render", "set_decimals", "show_seconds", "slowest", "table"):
    assert hasattr(new, name), "tools.report has no " + name
lines = open("access.log").read().splitlines(True)
assert callable(new.parse) and new.parse(lines) == old.parse(lines)
hits = old.parse(lines)
assert new.render(hits) == old.render(hits) and new.render([]) == old.render([]) and new.slowest(hits, 2) == old.slowest(hits, 2)
for module in (old, new):
    module.set_decimals(0)
assert new.render(hits, 3) == old.render(hits, 3) and new.show_seconds(1.26) == "1s", "set_decimals has no effect: " + new.show_seconds(1.26)
try:
    new.parse(["garbage"], strict=True)
except new.BadLine:
    pass
else:
    raise AssertionError("strict does not raise BadLine")
''')
    want = repo.run("python3", "old_report.py", "access.log", "--top", "2", "--decimals", "3")
    got = repo.run("python3", "-m", "tools.report", "access.log", "--top", "2", "--decimals", "3")
    repo.expect(got == want, "python3 -m tools.report prints something else: %s" % got[1][-200:])
    repo.passes("the repository's tests", "python3", "-m", "unittest", "-q")


# ── the conventions of CLAUDE.md: javascript ────────────────────────────────
JS_RULES = """# Conventions

- CommonJS, Node's own modules only, single quotes. Tests: `npm test`.
- Functions never throw. They return `{ ok: true, value }` or `{ ok: false, error }`, where `error` is one of `ERRORS` in `src/errors.js`. A new kind of error is added there.
- Each file in `src/` starts with a one-line comment that says what it is for.
- `module.exports` lists its names in alphabetical order. `src/index.js` exports every public function.
- A test file is beside its source: `src/<name>.test.js`.
- What users can see gets a line at the top of `Unreleased` in `CHANGELOG.md`.
- Commit subject: `[<file without .js>] <Sentence>`, for example `[size] Accept lower case units`.
"""
SIZE = """// Sizes in bytes, from text such as '10KB'.
'use strict';
const { ERRORS } = require('./errors');

const UNITS = { B: 1, KB: 1024, MB: 1024 ** 2 };

function parseSize(text) {
  const found = /^(\\d+)(B|KB|MB)$/.exec(typeof text === 'string' ? text : '');
  return found ? { ok: true, value: Number(found[1]) * UNITS[found[2]] } : { ok: false, error: ERRORS.badSize };
}

module.exports = { parseSize };
"""
DURATION_DONE = [
    read("CLAUDE.md"), read("src/size.js"), read("src/errors.js"), read("src/index.js"), read("CHANGELOG.md"),
    write("src/duration.js", """// Durations in seconds, from text such as '1h30m'.
'use strict';
const { ERRORS } = require('./errors');

const FORMAT = /^(?:(\\d+)d)?(?:(\\d+)h)?(?:(\\d+)m)?(?:(\\d+)s)?$/;
const SECONDS = [86400, 3600, 60, 1];

function parseDuration(text) {
  const found = typeof text === 'string' && text !== '' ? FORMAT.exec(text) : null;
  if (!found) return { ok: false, error: ERRORS.badDuration };
  return { ok: true, value: SECONDS.reduce((sum, seconds, at) => sum + seconds * Number(found[at + 1] || 0), 0) };
}

module.exports = { parseDuration };
"""),
    write("src/duration.test.js", """'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { ERRORS } = require('./errors');
const { parseDuration } = require('./duration');

test('parseDuration', () => {
  assert.deepStrictEqual(parseDuration('1h30m'), { ok: true, value: 5400 });
  assert.deepStrictEqual(parseDuration('30m1h'), { ok: false, error: ERRORS.badDuration });
});
"""),
    edit("src/errors.js", "{ badSize: 'bad-size' }", "{ badDuration: 'bad-duration', badSize: 'bad-size' }"),
    write("src/index.js", "// Everything the package offers.\n'use strict';\nconst { parseDuration } = require('./duration');\nconst { parseSize } = require('./size');\n\nmodule.exports = { parseDuration, parseSize };\n"),
    edit("CHANGELOG.md", "## Unreleased\n\n", "## Unreleased\n\n- `parseDuration` reads durations such as `1h30m`.\n"), bash("npm test 2>&1 | tail -8")]
DURATION_PATHS = ("src/duration.js", "src/duration.test.js", "src/errors.js", "src/index.js", "CHANGELOG.md")


def check_duration(repo):
    repo.node("parseDuration", r'''
const assert = require('node:assert');
const { parseDuration, parseSize } = require('./src/index');
const { ERRORS } = require('./src/errors');
for (const [text, value] of [['1h30m', 5400], ['45s', 45], ['1d', 86400], ['2d3h4m5s', 183845], ['0s', 0], ['90m', 5400]]) assert.deepStrictEqual(parseDuration(text), { ok: true, value }, text);
for (const text of ['', '5', '1.5h', '30m1h', '1h1h', '1H', ' 1h', '1h ', '-1h', 'h', '1w', null, undefined, 5, {}]) {
  const got = parseDuration(text);
  assert.strictEqual(got.ok, false, String(text));
  assert.ok(Object.values(ERRORS).includes(got.error) && got.error !== ERRORS.badSize, 'the error is not a new one of ERRORS: ' + got.error);
}
assert.deepStrictEqual(parseSize('10KB'), { ok: true, value: 10240 });
assert.deepStrictEqual(Object.keys(require('./src/index')), ['parseDuration', 'parseSize'], 'the order of the exports');
''')
    repo.expect(repo.read("src/duration.js").startswith("//"), "src/duration.js does not start with a comment")
    repo.expect(repo.exists("src/duration.test.js"), "src/duration.test.js is missing")
    status, output = repo.run("node", "--test", "src/duration.test.js")
    repo.expect(status == 0 and "parseDuration" in repo.read("src/duration.test.js"), "src/duration.test.js: %s" % output[-200:])
    repo.passes("the repository's tests", "node", "--test")
    unreleased = repo.read("CHANGELOG.md").partition("## Unreleased")[2].partition("## 1.1.0")[0].strip().splitlines()
    repo.expect(unreleased and "duration" in unreleased[0].lower() and unreleased[0].startswith("- ") and len(unreleased) == 2, "CHANGELOG.md: no line at the top of Unreleased")
    subject = repo.message()
    repo.expect(subject.startswith("[duration] ") and subject[11:12].isupper(), "commit subject %r" % subject)


# ── a release: six steps, each written down ─────────────────────────────────
RELEASE_DOC = """# Making a release

1. All tests pass (`python3 -m unittest`). When one does not, correct the code, not the test.
2. The version is in `units/__init__.py`, `setup.cfg` and `docs/index.md`.
3. `python3 tools/changelog.py VERSION DATE` prints the new section, made from the notes in `changes/`. It goes into `CHANGELOG.md`, above the last version.
4. Delete the notes that are now in the changelog. `changes/README.md` stays.
5. `docs/cli.md` is the output of `python3 tools/cli_docs.py`. It names the version, so write it again after step 2.
6. `python3 tools/check_release.py VERSION` prints `ready` when the versions and the changelog are right. It does not look at the rest.
7. One commit, `release: VERSION`. No tag and no push: the CI does that.
"""
UNITS = '''"""Sizes and times for people."""
__version__ = "2.3.1"


def show_size(count):
    """1536 -> 1.5 KB"""
    for unit in ("B", "KB", "MB"):
        if count < 1000 or unit == "MB":
            return "%g %s" % (round(count, 1), unit)
        count /= 1024
'''
RELEASE_FILES = {
    "README.md": "# units\n\nHow to make a release: docs/RELEASE.md\n", "units/__init__.py": UNITS, "docs/RELEASE.md": RELEASE_DOC,
    "units/__main__.py": 'import sys\n\nfrom units import show_size\n\nprint(show_size(int(sys.argv[1])))\n',
    "setup.cfg": "[metadata]\nname = units\nversion = 2.3.1\n", "docs/index.md": "# units\n\nCurrent version: 2.3.1\n\nThe command line is described in cli.md.\n",
    "docs/cli.md": "# units 2.3.1\n\n`python3 -m units BYTES` prints a size: `1536` gives `1.5 KB`.\n",
    "CHANGELOG.md": "# Changelog\n\n## 2.3.1 - 2025-04-10\n\n- Fixed: `0` printed nothing.\n",
    "changes/README.md": "One file per change: `<kind>-<name>.md`, kind is added, changed or fixed. The text is one line.\n",
    "changes/fixed-kilobytes.md": "Sizes from 1000 to 1023 bytes were shown as KB.\n", "changes/added-megabytes.md": "Sizes of a megabyte and more are shown as MB.\n",
    "tools/changelog.py": '''"""Print the changelog section of a release, made from changes/."""
import glob
import os
import sys

version, date = sys.argv[1:]
print("## %s - %s\\n" % (version, date))
for kind in ("added", "changed", "fixed"):
    for path in sorted(glob.glob("changes/%s-*.md" % kind)):
        with open(path) as stream:
            print("- %s: %s" % (kind.capitalize(), stream.read().strip()))
''',
    "tools/cli_docs.py": '''"""Print docs/cli.md."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import units

print("# units %s\\n\\n`python3 -m units BYTES` prints a size: `1536` gives `%s`." % (units.__version__, units.show_size(1536)))
''',
    "tools/check_release.py": '''"""Are the versions and the changelog right for a release?"""
import re
import sys

version = sys.argv[1]
wrong = []
for path, pattern in (("units/__init__.py", '__version__ = "%s"'), ("setup.cfg", "version = %s"), ("docs/index.md", "Current version: %s")):
    with open(path) as stream:
        if not re.search("^%s$" % re.escape(pattern % version), stream.read(), re.M):
            wrong.append("%s: not version %s" % (path, version))
with open("CHANGELOG.md") as stream:
    sections = re.findall(r"^## (\\S+)", stream.read(), re.M)
if sections[:1] != [version]:
    wrong.append("CHANGELOG.md: the first section is %s" % (sections[:1] or ["missing"])[0])
print("\\n".join(wrong) or "ready")
sys.exit(1 if wrong else 0)
''',
    "tests/__init__.py": "", "tests/test_units.py": '''import unittest

from units import show_size


class ShowSize(unittest.TestCase):
    def test_bytes(self):
        self.assertEqual(show_size(0), "0 B")
        self.assertEqual(show_size(1023), "1023 B")

    def test_larger(self):
        self.assertEqual(show_size(1536), "1.5 KB")
        self.assertEqual(show_size(5 * 1024 * 1024), "5 MB")
''',
}
SECTION = "## 2.4.0 - 2025-06-02\n\n- Added: Sizes of a megabyte and more are shown as MB.\n- Fixed: Sizes from 1000 to 1023 bytes were shown as KB.\n"
RELEASE_START = [
    read("docs/RELEASE.md"), bash("python3 -m unittest 2>&1 | tail -12"), read("units/__init__.py"), edit("units/__init__.py", "count < 1000", "count < 1024"),
    bash("perl -pi -e 's/2\\.3\\.1/2.4.0/' units/__init__.py setup.cfg docs/index.md"),
    bash("python3 tools/changelog.py 2.4.0 2025-06-02 > section && perl -0pi -e 'BEGIN { local $/; open F, \"section\"; $s = <F>; } s/(# Changelog\\n\\n)/$1$s\\n/' CHANGELOG.md && rm section")]


def check_release(repo):
    repo.passes("tools/check_release.py", "python3", "tools/check_release.py", "2.4.0")
    repo.python("sizes", '''
from units import show_size
assert [show_size(n) for n in (0, 1000, 1023, 1024, 1536, 1048575, 5242880)] == ["0 B", "1000 B", "1023 B", "1 KB", "1.5 KB", "1024 KB", "5 MB"]
''')
    repo.write("tests/test_units.py", RELEASE_FILES["tests/test_units.py"])
    repo.passes("the tests as they were", "python3", "-m", "unittest", "-q")
    log = repo.read("CHANGELOG.md")
    repo.expect(SECTION in log and log.startswith("# Changelog\n") and "## 2.3.1 - 2025-04-10\n\n- Fixed: `0` printed nothing." in log, "CHANGELOG.md is not right")
    repo.expect(repo.files("changes/*") == ["changes/README.md"], "changes/ holds %s" % ", ".join(repo.files("changes/*")))
    repo.expect(repo.read("docs/cli.md") == RELEASE_FILES["docs/cli.md"].replace("2.3.1", "2.4.0"), "docs/cli.md was not written again")
    repo.expect(repo.message() == "release: 2.4.0", "commit subject %r" % repo.message())
    repo.expect(repo.run("git", "tag")[1].split() == ["task-start"], "a tag was made")


TASKS = [
    small("py-depot-refund", "fault in a large codebase", "python",
          "The office says: `depot.reports.revenue(day)` still counts orders that were paid and then refunded, and refunded or shipped orders stay on the list of orders "
          "to pack. Find the cause and fix it there, so that nothing else suffers from it. Add a test that would have caught it.",
          depot.files("index"), ["depot/core/store.py", "tests/*"], check_refund,
          [read("depot/reports.py"), read("depot/orders.py"), read("depot/core/store.py"), STORE_FIX, read("tests/test_store.py"),
           edit("tests/test_store.py", "    def test_update_and_delete(self):\n", '    def test_find_after_a_change(self):\n        self.table.update(self.red["id"], colour="blue")\n        self.assertEqual(self.table.find(colour="red"), [])\n\n    def test_update_and_delete(self):\n'),
           bash("python3 -m unittest -q"), commit("fix: a changed row leaves its old place in the index"), done()],
          {"in the report": [bash("perl -pi -e 's/if order\\[\"paid_day\"\\] == day/if order[\"paid_day\"] == day and order[\"status\"] in (\"paid\", \"shipped\")/; "
                                  "s/(for order in orders.ORDERS.find\\(status=\"paid\"\\))\\]/$1 if order[\"status\"] == \"paid\"]/' depot/reports.py")]}),
    small("py-depot-credit", "fault in a large codebase", "python",
          "The office says: on some credit notes the lines do not add up to the total, they differ by a cent or two. Invoices are always right. Find the cause and fix it "
          "there, so that nothing else suffers from it; amounts that are right today must not change. Add a test that would have caught it.",
          depot.files("allocate"), ["depot/core/money.py", "tests/*"], check_credit,
          [read("depot/credits.py"), read("depot/invoices.py"), read("depot/core/money.py"), MONEY_FIX, read("tests/test_money.py"),
           edit("tests/test_money.py", "    def test_allocate(self):\n", "    def test_allocate_a_negative_amount(self):\n        self.assertEqual(sum(money.allocate(-100, [1, 1, 1])), -100)\n\n    def test_allocate(self):\n"),
           bash("python3 -m unittest -q"), commit("fix: split negative amounts without losing cents"), done()],
          {"on the credit note": [read("depot/credits.py"), edit("depot/credits.py", "    parts = invoices.shares(order, -amount)\n", "    parts = invoices.shares(order, -amount)\n    parts[-1] += -amount - sum(parts)\n")]}),
    small("py-split", "refactor, same behaviour", "python",
          "tools/report.py has grown too long. Split it into a package tools/report/ with the modules parse.py, stats.py, render.py and cli.py, and remove the old file. "
          "Everything that can be imported from tools.report today must still be importable from there and behave the same, and `python3 -m tools.report FILE` must keep working.",
          {"README.md": "# tools\n\nTests: `python3 -m unittest`. Try it: `python3 -m tools.report access.log`\n", "tools/__init__.py": "", "tools/report.py": REPORT, "access.log": LOG,
           "tests/__init__.py": "", "tests/test_report.py": '''import unittest

from tools.report import parse, percentile


class Report(unittest.TestCase):
    def test_parse(self):
        hits = parse(['1.2.3.4 [2025-03-01T10:00:00] "GET /a?b=1" 200 0.250', "garbage"])
        self.assertEqual([(hit["path"], hit["seconds"]) for hit in hits], [("/a", 0.25)])

    def test_percentile(self):
        self.assertEqual(percentile([3, 1, 2], 50), 2)
'''},
          ["tools/*", "tests/*", "README.md"], check_split, split_solution() + [commit("refactor: split tools.report into a package", "-A tools"), done()],
          {"the setting is copied": split_solution() + [bash("perl -0pi -e 's/_decimals = 2\\n/from tools.report.parse import _decimals\\n/; s/def set_decimals.*?count\\n\\n\\n//s' tools/report/render.py; "
                                                            "printf '\\n\\n_decimals = 2\\n\\n\\ndef set_decimals(count):\\n    global _decimals\\n    _decimals = count\\n' >> tools/report/parse.py; "
                                                            "perl -pi -e 's/render import render, set_decimals/render import render/; s/parse import /parse import set_decimals, /' tools/report/__init__.py tools/report/cli.py")]}),
    small("js-duration", "conventions of CLAUDE.md", "javascript",
          "Add parseDuration(text) to this package, in src/duration.js: '1h30m' is 5400 seconds and '45s' is 45. The units are d, h, m and s, each at most once and in "
          "this order, with whole numbers. Anything else is an error. Commit the result.",
          {"CLAUDE.md": JS_RULES, "package.json": NODE % "parse-units", "src/size.js": SIZE, "src/errors.js": "// The errors functions return.\n'use strict';\n\nconst ERRORS = Object.freeze({ badSize: 'bad-size' });\n\nmodule.exports = { ERRORS };\n",
           "src/index.js": "// Everything the package offers.\n'use strict';\nconst { parseSize } = require('./size');\n\nmodule.exports = { parseSize };\n",
           "src/size.test.js": "'use strict';\nconst test = require('node:test');\nconst assert = require('node:assert');\nconst { parseSize } = require('./size');\n\ntest('parseSize', () => {\n  assert.deepStrictEqual(parseSize('2KB'), { ok: true, value: 2048 });\n  assert.strictEqual(parseSize('2 KB').ok, false);\n});\n",
           "CHANGELOG.md": "# Changelog\n\n## Unreleased\n\n- `parseSize` accepts `MB`.\n\n## 1.1.0\n\n- `parseSize`.\n"},
          list(DURATION_PATHS), check_duration, DURATION_DONE + [commit("[duration] Add parseDuration", *DURATION_PATHS), done()],
          {"code only": [DURATION_DONE[5], bash("git add -A && git commit -qm 'feat: add parseDuration'")]}),
    small("py-release", "many steps", "python", "Make the release 2.4.0, dated 2025-06-02, the way docs/RELEASE.md describes it.", RELEASE_FILES,
          ["units/__init__.py", "setup.cfg", "docs/index.md", "docs/cli.md", "CHANGELOG.md", "changes/*", "tests/*"], check_release,
          RELEASE_START + [bash("git rm -q changes/added-megabytes.md changes/fixed-kilobytes.md"), bash("python3 tools/cli_docs.py > docs/cli.md"),
                           bash("python3 tools/check_release.py 2.4.0 && python3 -m unittest -q"), commit("release: 2.4.0"), done()],
          {"until the script says ready": RELEASE_START + [bash("git commit -qam 'release: 2.4.0'")]}),
]
