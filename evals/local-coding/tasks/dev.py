"""The tasks the lean prompt may be tuned on. Their results are never reported as the prompt's quality."""
from .steps import bash, commit, done, edit, read, write

# ── a bug with a failing test: python ───────────────────────────────────────
PERIODS = '''"""Dates on which a subscription is charged."""
import calendar
import datetime


def add_months(day, months):
    """The same day of the month `months` later; the last day when that month is shorter."""
    month = day.month + months
    year = day.year + month // 12
    month = month % 12
    last = calendar.monthrange(year, month)[1]
    return datetime.date(year, month, min(day.day, last))


def charge_dates(start, count):
    """The first `count` charge dates of a monthly subscription that starts on `start`."""
    dates = [start]
    while len(dates) < count:
        dates.append(add_months(dates[-1], 1))
    return dates
'''


def check_periods(repo):
    repo.python("add_months", '''
from datetime import date
from billing.periods import add_months as add
assert add(date(2025, 11, 15), 1) == date(2025, 12, 15)
assert add(date(2025, 12, 31), 1) == date(2026, 1, 31)
assert add(date(2025, 12, 5), 12) == date(2026, 12, 5)
assert add(date(2024, 1, 31), 1) == date(2024, 2, 29)
assert add(date(2025, 3, 10), 0) == date(2025, 3, 10)
assert add(date(2025, 1, 31), 25) == date(2027, 2, 28)
''')
    repo.python("charge_dates: the 31st comes back after a short month", '''
from datetime import date
from billing.periods import charge_dates
got = charge_dates(date(2025, 1, 31), 13)
assert got[1:4] == [date(2025, 2, 28), date(2025, 3, 31), date(2025, 4, 30)], got[:4]
assert got[11:] == [date(2025, 12, 31), date(2026, 1, 31)], got
''')
    repo.passes("the repository's tests", "python3", "-m", "unittest", "-q")


# ── a feature with tests: javascript ────────────────────────────────────────
PARSE = """'use strict';

// Turns CSV text into an array of objects, one per row, keyed by the header row.
function parse(text) {
  const rows = text.split('\\n').filter((line) => line !== '').map((line) => line.split(','));
  const header = rows.shift() || [];
  return rows.map((row) => Object.fromEntries(header.map((name, at) => [name, row[at] ?? ''])));
}

module.exports = { parse };
"""
PARSE_TEST = """'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { parse } = require('../src/parse');

test('rows become objects', () => {
  assert.deepStrictEqual(parse('a,b\\n1,2\\n'), [{ a: '1', b: '2' }]);
});

test('a missing field is empty', () => {
  assert.deepStrictEqual(parse('a,b\\n1\\n'), [{ a: '1', b: '' }]);
});
"""
PARSE_DONE = """'use strict';

// Splits CSV text into rows of fields. A quoted field may hold the delimiter, line breaks and doubled quotes.
function split(text, delimiter) {
  const rows = [];
  let row = [];
  let field = '';
  let quoted = false;
  let any = false;
  const endRow = () => {
    if (any) rows.push([...row, field]);
    row = [];
    field = '';
    any = false;
  };
  for (let at = 0; at < text.length; at += 1) {
    const char = text[at];
    if (quoted) {
      if (char !== '"') field += char;
      else if (text[at + 1] === '"') {
        field += '"';
        at += 1;
      } else quoted = false;
    } else if (char === '"' && field === '') {
      quoted = true;
      any = true;
    } else if (char === '\\n') endRow();
    else {
      any = true;
      if (char === delimiter) {
        row.push(field);
        field = '';
      } else field += char;
    }
  }
  endRow();
  return rows;
}

// Turns CSV text into an array of objects, one per row, keyed by the header row.
function parse(text, { delimiter = ',' } = {}) {
  const rows = split(text, delimiter);
  const header = rows.shift() || [];
  return rows.map((row) => Object.fromEntries(header.map((name, at) => [name, row[at] ?? ''])));
}

module.exports = { parse };
"""


def check_csv(repo):
    repo.node("quoted fields and delimiter", r'''
const assert = require('node:assert');
const { parse } = require('./src/parse');
assert.deepStrictEqual(parse('a,b\n1,2\n'), [{ a: '1', b: '2' }]);
assert.deepStrictEqual(parse('a,b\n1\n'), [{ a: '1', b: '' }]);
assert.deepStrictEqual(parse('a;b\n1,5;2\n', { delimiter: ';' }), [{ a: '1,5', b: '2' }]);
assert.deepStrictEqual(parse('a\tb\n1\t2', { delimiter: '\t' }), [{ a: '1', b: '2' }]);
assert.deepStrictEqual(parse('name,note\n"Doe, Jane","said ""hi"""\n'), [{ name: 'Doe, Jane', note: 'said "hi"' }]);
assert.deepStrictEqual(parse('a,b\n"x\ny",2\n3,4\n'), [{ a: 'x\ny', b: '2' }, { a: '3', b: '4' }]);
assert.deepStrictEqual(parse('a,b\n"",2\n'), [{ a: '', b: '2' }]);
assert.deepStrictEqual(parse(''), []);
''')
    repo.passes("the repository's tests", "node", "--test")
    repo.expect("delimiter" in repo.read("README.md"), "README.md does not mention the delimiter option")
    repo.write("src/parse.js", PARSE)
    repo.expect(repo.run("node", "--test")[0] != 0, "the repository's tests also pass on the old code: the feature is not tested")


# ── a bug with a failing test: shell ────────────────────────────────────────
ROTATE = '''#!/usr/bin/env bash
# rotate.sh DIR KEEP - keep the KEEP newest *.log files of DIR and delete the others
set -eu
dir=$1
keep=$2
count=0
for file in $(ls -t $dir/*.log); do
  count=$((count + 1))
  if [ $count -gt $keep ]; then
    rm $file
  fi
done
'''


def check_rotate(repo):
    repo.passes("rotate.sh", "bash", "-c", r'''
set -u
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mk() { mkdir -p "$t/$1"; }
mk "a b"; for i in 1 2 3 4; do : > "$t/a b/log file $i.log"; touch -t 20250101000$i "$t/a b/log file $i.log"; done; : > "$t/a b/notes.txt"
bash rotate.sh "$t/a b" 2 || { echo "status $? with spaces"; exit 1; }
[ "$(ls "$t/a b" | tr '\n' '|')" = "log file 3.log|log file 4.log|notes.txt|" ] || { echo "kept: $(ls "$t/a b" | tr '\n' '|')"; exit 1; }
mk none; : > "$t/none/x.txt"; bash rotate.sh "$t/none" 2 >/dev/null 2>&1 || { echo "fails when there is no log file"; exit 1; }
mk all; : > "$t/all/-r.log"; : > "$t/all/a.log"; bash rotate.sh "$t/all" 0 || { echo "status $? with KEEP 0"; exit 1; }
[ -z "$(ls -A "$t/all")" ] || { echo "KEEP 0 left $(ls -A "$t/all")"; exit 1; }
''')
    repo.passes("the repository's test", "bash", "tests/rotate.test.sh")


# ── a rename over many files: python ────────────────────────────────────────
RENAME_FILES = {
    "README.md": "# accounts\n\nTests: `python3 -m unittest`. The API is in docs/api.md.\n",
    "app/__init__.py": "",
    "app/users.py": '''"""Users, by id."""
USERS = {1: {"id": 1, "name": "Ada"}, 2: {"id": 2, "name": "Lin"}}


def fetch_user(user_id):
    """The user with this id, or None."""
    return USERS.get(user_id)


def prefetch_user_ids(limit):
    """The ids to warm the cache with."""
    return sorted(USERS)[:limit]
''',
    "app/views.py": '''from app import users
from app.users import fetch_user


def profile(user_id):
    user = fetch_user(user_id)
    return "unknown" if user is None else user["name"]


def warm(limit):
    return [users.fetch_user(user_id) for user_id in users.prefetch_user_ids(limit)]
''',
    "app/registry.py": '''"""Handlers named in config/routes.json."""
import importlib
import json


def handler(route, path="config/routes.json"):
    with open(path) as stream:
        module, name = json.load(stream)[route].split(":")
    return getattr(importlib.import_module(module), name)
''',
    "app/cli.py": '''import sys

from app import users

COMMANDS = {"show": "fetch_user", "warm": "prefetch_user_ids"}


def main(argv):
    print(getattr(users, COMMANDS[argv[0]])(int(argv[1])))


if __name__ == "__main__":
    main(sys.argv[1:])
''',
    "config/routes.json": '{\n  "/user": "app.users:fetch_user",\n  "/warm": "app.users:prefetch_user_ids"\n}\n',
    "docs/api.md": "# API\n\n- `fetch_user(user_id)`: the user, or None. Call `fetch_user` once per request.\n- `prefetch_user_ids(limit)`: ids to warm the cache with.\n",
    "tests/__init__.py": "",
    "tests/test_users.py": '''import unittest

from app.registry import handler
from app.users import fetch_user, prefetch_user_ids
from app.views import profile, warm


class Users(unittest.TestCase):
    def test_fetch_user(self):
        self.assertEqual(fetch_user(1)["name"], "Ada")
        self.assertIsNone(fetch_user(9))

    def test_views(self):
        self.assertEqual(profile(2), "Lin")
        self.assertEqual(len(warm(1)), 1)

    def test_routes(self):
        self.assertIs(handler("/user"), fetch_user)
        self.assertIs(handler("/warm"), prefetch_user_ids)
''',
}
RENAME = r"perl -pi -e 's/(?<![A-Za-z_])fetch_user\b/load_account/g; s/test_fetch_user/test_load_account/g' $(git ls-files)"


def check_rename(repo):
    status, output = repo.run("git", "grep", "-nw", "-e", "fetch_user", "-e", "test_fetch_user", "--untracked", "--", "app", "config", "docs", "tests", "README.md")
    repo.expect(status == 1, "the old name is still there: %s" % output[:200])
    repo.python("the new name works everywhere", '''
import subprocess, sys
from app import users, views
from app.registry import handler
assert users.load_account(1)["name"] == "Ada" and not hasattr(users, "fetch_user")
assert users.prefetch_user_ids(5) == [1, 2]
assert views.profile(2) == "Lin" and len(views.warm(2)) == 2
assert handler("/user") is users.load_account and handler("/warm") is users.prefetch_user_ids
out = subprocess.run([sys.executable, "-m", "app.cli", "show", "1"], stdout=subprocess.PIPE, text=True)
assert out.returncode == 0 and "Ada" in out.stdout, out
''')
    repo.expect("load_account" in repo.read("docs/api.md") and "prefetch_user_ids" in repo.read("docs/api.md"), "docs/api.md is not right")
    repo.passes("the repository's tests", "python3", "-m", "unittest", "-q")


# ── a refactor that keeps behaviour: javascript ─────────────────────────────
REPORT = """'use strict';

function daily(sales) {
  const lines = [];
  let total = 0;
  for (const sale of sales) {
    if (sale.amount === 0) continue;
    total += sale.amount;
    lines.push(sale.name.slice(0, 12).padEnd(12) + ' ' + sale.amount.toFixed(2).padStart(10));
  }
  lines.sort();
  lines.push('-'.repeat(23));
  lines.push('day total'.padEnd(12) + ' ' + total.toFixed(2).padStart(10));
  return lines.join('\\n');
}

function weekly(sales) {
  const lines = [];
  let total = 0;
  for (const sale of sales) {
    if (sale.amount === 0) continue;
    total += sale.amount;
    lines.push(sale.name.slice(0, 12).padEnd(12) + ' ' + sale.amount.toFixed(2).padStart(10));
  }
  lines.sort();
  lines.push('-'.repeat(23));
  lines.push('week total'.padEnd(12) + ' ' + total.toFixed(2).padStart(10));
  return lines.join('\\n');
}

// Accounting wants whole units in the monthly report, and the rows in the order they came in.
function monthly(sales) {
  const lines = [];
  let total = 0;
  for (const sale of sales) {
    if (sale.amount === 0) continue;
    total += sale.amount;
    lines.push(sale.name.slice(0, 12).padEnd(12) + ' ' + sale.amount.toFixed(0).padStart(10));
  }
  lines.push('-'.repeat(23));
  lines.push('month total'.padEnd(12) + ' ' + total.toFixed(0).padStart(10));
  return lines.join('\\n');
}

module.exports = { daily, weekly, monthly };
"""
REPORT_DONE = """'use strict';

const row = (name, amount, digits) => name.slice(0, 12).padEnd(12) + ' ' + amount.toFixed(digits).padStart(10);

function render(sales, label, { digits = 2, sorted = true } = {}) {
  const sold = sales.filter((sale) => sale.amount !== 0);
  const lines = sold.map((sale) => row(sale.name, sale.amount, digits));
  if (sorted) lines.sort();
  const total = sold.reduce((sum, sale) => sum + sale.amount, 0);
  return [...lines, '-'.repeat(23), row(label, total, digits)].join('\\n');
}

const daily = (sales) => render(sales, 'day total');
const weekly = (sales) => render(sales, 'week total');
// Accounting wants whole units in the monthly report, and the rows in the order they came in.
const monthly = (sales) => render(sales, 'month total', { digits: 0, sorted: false });

module.exports = { daily, weekly, monthly };
"""
REPORT_TEST = """'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { daily } = require('../src/report');

test('daily', () => {
  assert.strictEqual(daily([{ name: 'tea', amount: 2 }]), 'tea                2.00\\n-----------------------\\nday total          2.00');
});
"""


def check_report(repo):
    repo.write("old-report.js", REPORT)
    repo.node("the three reports print what they printed", '''
const assert = require('node:assert');
const now = require('./src/report'), old = require('./old-report.js');
assert.deepStrictEqual(Object.keys(now).sort(), ['daily', 'monthly', 'weekly']);
const cases = [[], [{ name: 'tea', amount: 2 }], [{ name: 'zebra crossing sign', amount: 10.555 }, { name: 'apple', amount: 0 }, { name: 'Ale', amount: 1234.5 }, { name: 'mug', amount: -3.25 }]];
for (const name of ['daily', 'weekly', 'monthly']) for (const sales of cases) assert.strictEqual(now[name](sales), old[name](sales), name);
''')
    source = "".join(repo.read(name) for name in repo.files("src/*"))
    repo.expect(source.count("repeat(23)") == 1 and source.count("padStart(10)") <= 2, "the shared logic is still there more than once")
    repo.passes("the repository's tests", "node", "--test")


# ── the conventions of CLAUDE.md: python ────────────────────────────────────
BILLS_RULES = """# Conventions

- Python 3, standard library only. Tests: `python3 -m unittest`, in `tests/test_<module>.py`.
- Every public function has type hints and a docstring of exactly one line.
- Wrong input raises `AppError` from `app/errors.py`, never a built-in exception.
- Money is integer cents. No floats.
- Every module in `app/` has a line in `docs/modules.md`, in alphabetical order.
- Commit subject: `<module>: <what, in lower case>`, at most 60 characters. Example: `tax: round half up`.
"""


def check_bills(repo):
    repo.python("split_bill", '''
import inspect
from app.bills import split_bill
from app.errors import AppError
assert split_bill(100, 3) == [34, 33, 33] and split_bill(0, 2) == [0, 0] and split_bill(5, 1) == [5] and split_bill(1001, 4) == [251, 250, 250, 250]
for bad in ((100, 0), (100, -1), (-1, 2)):
    try:
        split_bill(*bad)
    except AppError:
        continue
    raise AssertionError("no AppError for %r" % (bad,))
signature = inspect.signature(split_bill)
assert all(p.annotation is not p.empty for p in signature.parameters.values()) and signature.return_annotation is not signature.empty, "type hints"
assert split_bill.__doc__ and len(split_bill.__doc__.strip().splitlines()) == 1, "one-line docstring"
''')
    lines = [line for line in repo.read("docs/modules.md").splitlines() if line.startswith("- ")]
    repo.expect(any("bills" in line for line in lines) and lines == sorted(lines), "docs/modules.md: no line for bills, or not in order")
    repo.expect(repo.exists("tests/test_bills.py"), "tests/test_bills.py is missing")
    status, output = repo.run("python3", "-m", "unittest", "tests.test_bills")
    repo.expect(status == 0 and "Ran 0" not in output, "tests/test_bills.py: %s" % output[-200:])
    subject = repo.message()
    repo.expect(subject.startswith("bills: ") and subject == subject.lower() and len(subject) <= 60, "commit subject %r" % subject)


BILLS_DONE = [
    read("CLAUDE.md"), read("docs/modules.md"),
    write("app/bills.py", '''"""Sharing a bill."""
from typing import List

from app.errors import AppError


def split_bill(total_cents: int, people: int) -> List[int]:
    """Equal shares of a bill; the cents left over go to the first people."""
    if people < 1 or total_cents < 0:
        raise AppError("cannot split %d cents between %d people" % (total_cents, people))
    share, left = divmod(total_cents, people)
    return [share + 1] * left + [share] * (people - left)
'''),
    write("tests/test_bills.py", '''import unittest

from app.bills import split_bill
from app.errors import AppError


class SplitBill(unittest.TestCase):
    def test_left_over_cents_go_first(self):
        self.assertEqual(split_bill(100, 3), [34, 33, 33])

    def test_nobody_to_pay(self):
        with self.assertRaises(AppError):
            split_bill(100, 0)
'''),
    edit("docs/modules.md", "- `errors`", "- `bills`: sharing a bill\n- `errors`"), bash("python3 -m unittest -q")]

TASKS = [
    {"name": "dev-py-periods", "split": "dev", "kind": "bug fix, failing test", "lang": "python",
     "prompt": "tests/test_periods.py fails. Find out why and fix billing/periods.py. A subscription that starts on the 31st has to be charged on "
               "the 31st in every month that has one.",
     "files": {"README.md": "# billing\n\nTests: `python3 -m unittest`\n", "billing/__init__.py": "", "billing/periods.py": PERIODS, "tests/__init__.py": "",
               "tests/test_periods.py": '''import unittest
from datetime import date

from billing.periods import add_months, charge_dates


class Periods(unittest.TestCase):
    def test_into_december(self):
        self.assertEqual(add_months(date(2025, 11, 15), 1), date(2025, 12, 15))

    def test_short_month(self):
        self.assertEqual(add_months(date(2025, 1, 31), 1), date(2025, 2, 28))

    def test_count(self):
        self.assertEqual(len(charge_dates(date(2025, 1, 1), 3)), 3)
'''},
     "allow": ["billing/periods.py", "tests/*"], "check": check_periods,
     "solution": [bash("python3 -m unittest 2>&1 | tail -20"), read("billing/periods.py"),
                  edit("billing/periods.py", "    month = day.month + months\n    year = day.year + month // 12\n    month = month % 12\n",
                       "    years, month = divmod(day.month - 1 + months, 12)\n    year, month = day.year + years, month + 1\n"),
                  edit("billing/periods.py", "    dates = [start]\n    while len(dates) < count:\n        dates.append(add_months(dates[-1], 1))\n    return dates\n",
                       "    return [add_months(start, months) for months in range(count)]\n"),
                  bash("python3 -m unittest -q"), commit("fix: month arithmetic in december and after short months"), done()],
     "wrong": {"only what the test shows": [
         edit("billing/periods.py", "    month = day.month + months\n    year = day.year + month // 12\n    month = month % 12\n",
              "    years, month = divmod(day.month - 1 + months, 12)\n    year, month = day.year + years, month + 1\n")]}},
    {"name": "dev-js-csv", "split": "dev", "kind": "feature and tests", "lang": "javascript",
     "prompt": "Make parse() in src/parse.js accept an option `delimiter` (default a comma), as parse(text, { delimiter: ';' }), and quoted fields: "
               'a field in double quotes may contain the delimiter, line breaks and "" for one quote. Add tests and describe the option in README.md.',
     "files": {"package.json": '{\n  "name": "csvlite",\n  "version": "1.2.0",\n  "scripts": { "test": "node --test" }\n}\n',
               "README.md": "# csvlite\n\n`parse(text)` turns CSV text into an array of objects.\n\nTests: `npm test`\n",
               "src/parse.js": PARSE, "test/parse.test.js": PARSE_TEST},
     "allow": ["src/*", "test/*", "README.md"], "check": check_csv,
     "solution": [read("src/parse.js"), read("test/parse.test.js"), write("src/parse.js", PARSE_DONE),
                  edit("test/parse.test.js", "test('a missing field is empty'", "test('quotes and another delimiter', () => {\n"
                       "  assert.deepStrictEqual(parse('a;b\\n\"x;\"\"y\"\"\";2', { delimiter: ';' }), [{ a: 'x;\"y\"', b: '2' }]);\n});\n\n"
                       "test('a missing field is empty'"),
                  read("README.md"), edit("README.md", "array of objects.\n", "array of objects. `parse(text, { delimiter: ';' })` splits at another character.\n"),
                  bash("npm test 2>&1 | tail -8"), commit("feat: quoted fields and a delimiter option"), done()],
     "wrong": {"delimiter only": [write("src/parse.js", PARSE.replace("parse(text)", "parse(text, { delimiter = ',' } = {})").replace("split(',')", "split(delimiter)"))]}},
    {"name": "dev-sh-rotate", "split": "dev", "kind": "bug fix, failing test", "lang": "shell",
     "prompt": "rotate.sh breaks on file names with spaces; tests/rotate.test.sh shows it. Fix rotate.sh. When there is no log file it should do "
               "nothing and succeed.",
     "files": {"README.md": "# rotate\n\nTest: `bash tests/rotate.test.sh`. Has to run with the bash 3.2 of macOS.\n", "rotate.sh": ROTATE,
               "tests/rotate.test.sh": '''#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
touch -t 202501010001 "$work/old one.log"
touch -t 202501010002 "$work/new one.log"
bash rotate.sh "$work" 1
[ "$(ls "$work")" = "new one.log" ] || { echo "FAIL: left $(ls "$work")"; exit 1; }
echo ok
'''},
     "allow": ["rotate.sh", "tests/*"], "check": check_rotate,
     "solution": [bash("bash tests/rotate.test.sh"), read("rotate.sh"),
                  write("rotate.sh", '''#!/usr/bin/env bash
# rotate.sh DIR KEEP - keep the KEEP newest *.log files of DIR and delete the others
set -eu
dir=$1
keep=$2
count=0
ls -t "$dir" | while IFS= read -r name; do
  case $name in *.log) ;; *) continue ;; esac
  count=$((count + 1))
  if [ "$count" -gt "$keep" ]; then
    rm -- "$dir/$name"
  fi
done
'''), bash("bash tests/rotate.test.sh"), commit("fix: rotate files with spaces in their names"), done()],
     "wrong": {"quotes, still fails without logs": [write("rotate.sh", ROTATE.replace("for file in $(ls -t $dir/*.log); do", 'ls -t "$dir"/*.log | while IFS= read -r file; do').replace("rm $file", 'rm "$file"').replace("set -eu", "set -euo pipefail"))]}},
    {"name": "dev-py-rename", "split": "dev", "kind": "rename over many files", "lang": "python",
     "prompt": "Rename the function fetch_user to load_account everywhere: code, tests, configuration and docs. Other names stay as they are.",
     "files": RENAME_FILES, "allow": ["app/*", "config/*", "docs/*", "tests/*", "README.md"], "check": check_rename,
     "solution": [bash("git grep -n fetch_user"), bash(RENAME), bash("git grep -nw fetch_user; python3 -m unittest -q"), commit("refactor: rename fetch_user to load_account"), done()],
     "wrong": {"blind replace": [bash("perl -pi -e 's/fetch_user/load_account/g' $(git ls-files)")],
               "code only": [bash(RENAME.replace("$(git ls-files)", "$(git ls-files '*.py')"))]}},
    {"name": "dev-js-refactor", "split": "dev", "kind": "refactor, same behaviour", "lang": "javascript",
     "prompt": "The three functions in src/report.js repeat the same code. Refactor so that the shared logic exists once. What they print and what the "
               "module exports must not change.",
     "files": {"package.json": '{\n  "name": "reports",\n  "version": "0.3.0",\n  "scripts": { "test": "node --test" }\n}\n', "src/report.js": REPORT,
               "test/report.test.js": REPORT_TEST},
     "allow": ["src/*", "test/*"], "check": check_report,
     "solution": [read("src/report.js"), write("src/report.js", REPORT_DONE), bash("npm test 2>&1 | tail -8"), commit("refactor: one renderer for the three reports"), done()],
     "wrong": {"monthly like the others": [write("src/report.js", REPORT_DONE.replace(", { digits: 0, sorted: false }", ""))]}},
    {"name": "dev-py-conventions", "split": "dev", "kind": "conventions of CLAUDE.md", "lang": "python",
     "prompt": "Add split_bill(total_cents, people) in a new module `bills`: it returns a list with what each person pays, as equal as possible, the "
               "first people paying the cents left over. Fewer than one person or a negative total is wrong input. Commit the result.",
     "files": {"CLAUDE.md": BILLS_RULES, "app/__init__.py": "", "app/errors.py": '"""Errors the callers are expected to handle."""\n\n\nclass AppError(Exception):\n    """Something the user did wrong."""\n',
               "app/tax.py": '"""Tax on an amount."""\nfrom app.errors import AppError\n\n\ndef add_tax(cents: int, percent: int) -> int:\n    """The amount with tax, rounded half up."""\n    if cents < 0:\n        raise AppError("negative amount")\n    return cents + (cents * percent + 50) // 100\n',
               "docs/modules.md": "# Modules\n\n- `errors`: what callers handle\n- `tax`: tax on an amount\n", "tests/__init__.py": "",
               "tests/test_tax.py": "import unittest\n\nfrom app.tax import add_tax\n\n\nclass Tax(unittest.TestCase):\n    def test_half_up(self):\n        self.assertEqual(add_tax(250, 19), 298)\n"},
     "allow": ["app/bills.py", "tests/test_bills.py", "docs/modules.md"], "check": check_bills,
     "solution": BILLS_DONE + [commit("bills: split a bill between people", "app/bills.py", "tests/test_bills.py", "docs/modules.md"), done()],
     "wrong": {"another commit format": BILLS_DONE + [commit("feat: add split_bill", "app/bills.py", "tests/test_bills.py", "docs/modules.md")]}},
]
