"""Fresh split: a refactor, a change over many files, and a task with house rules. Each checked behaviour names its source."""
import os

from .steps import bash, commit, done, read, write

# ── a refactor that keeps behaviour: python ─────────────────────────────────
WEATHER = '''"""The lines of the weather station's daily summary. None is a reading the sensor missed."""


def temperature(readings):
    values = []
    for value in readings:
        if value is not None:
            values.append(value)
    if not values:
        return "temperature: no data"
    result = sum(values) / len(values)
    return "temperature: %.1f C (%d readings)" % (result, len(values))


def wind(readings):
    # The anemometer sends 0 when it is iced over, so zeros do not count.
    values = []
    for value in readings:
        if value:
            values.append(value)
    if not values:
        return "wind gust: no data"
    result = max(values)
    return "wind gust: %.0f km/h (%d readings)" % (result, len(values))


def rain(readings):
    # A day without a single reading is reported as dry: the gauge only reports when it rains.
    values = []
    for value in readings:
        if value is not None:
            values.append(value)
    result = sum(values)
    return "rain: %.1f mm (%d readings)" % (result, len(values))
'''
WEATHER_DONE = '''"""The lines of the weather station's daily summary. None is a reading the sensor missed."""


def _present(readings):
    return [value for value in readings if value is not None]


def _line(label, values, combine, form):
    if not values:
        return "%s: no data" % label
    return _value(label, values, combine, form)


def _value(label, values, combine, form):
    return "%s: %s (%d readings)" % (label, form % combine(values), len(values))


def temperature(readings):
    return _line("temperature", _present(readings), lambda values: sum(values) / len(values), "%.1f C")


def wind(readings):
    # The anemometer sends 0 when it is iced over, so zeros do not count.
    return _line("wind gust", [value for value in _present(readings) if value], max, "%.0f km/h")


def rain(readings):
    # A day without a single reading is reported as dry: the gauge only reports when it rains.
    return _value("rain", _present(readings), sum, "%.1f mm")
'''
WEATHER_TEST = '''import unittest

from station.summary import temperature


class Summary(unittest.TestCase):
    def test_mean(self):
        self.assertEqual(temperature([10, None, 13]), "temperature: 11.5 C (2 readings)")
'''


def check_weather(repo):
    # Source: the request, "What they return must not change": compared with the code as it was, on every kind of reading it handles.
    repo.write("old_summary.py", WEATHER)
    repo.python("the three lines are what they were", '''
import old_summary as old
from station import summary as now
cases = [[], [None], [None, None], [0], [0, 0, None], [1], [-4.25, 0, 3], [2.5, 3.5], [0.04, 0.04], [None, 17, None, 0, 9.5], [-1, -2]]
for name in ("temperature", "wind", "rain"):
    for case in cases:
        given = list(case)
        got, expected = getattr(now, name)(given), getattr(old, name)(list(case))
        assert got == expected, "%s(%r): %r, was %r" % (name, case, got, expected)
        assert given == case, "%s changed the list it was given" % name
''')
    # Source: the request, "the shared logic should exist once": the text all three functions built is now built in one place.
    repo.python("the shared logic exists once", '''
import ast, glob
found = 0
for path in glob.glob("station/**/*.py", recursive=True):
    tree = ast.parse(open(path).read())
    notes = {id(node.value) for node in ast.walk(tree) if isinstance(node, ast.Expr)}
    found += sum(isinstance(node, ast.Constant) and isinstance(node.value, str) and "readings)" in node.value and id(node) not in notes
                 for node in ast.walk(tree))
assert found <= 1, "the line with the number of readings is written %d times" % found
''')
    # Source: the README, which names this command for the tests.
    repo.passes("the repository's tests", "python3", "-m", "unittest", "-q")


def weather_answer(old, new):
    return [write("station/summary.py", WEATHER_DONE.replace(old, new))]


# ── Fahrenheit to Celsius over many files: javascript ───────────────────────
SENSOR = """'use strict';

// The probes report thousandths of a degree Celsius.
function readTemperature(raw) {
  return (raw / 1000) * 9 / 5 + 32;
}

module.exports = { readTemperature };
"""
CONTROL = """'use strict';
const rooms = require('../config/rooms.json');
const { readTemperature } = require('./sensor');

// Below this the pipes freeze: heat whatever the room is set to.
const FROST = 41;

// Whether the room's heater should be on, given what the probe says and whether it is on now.
function heaterOn(name, raw, isOn) {
  const room = rooms.rooms[name];
  const now = readTemperature(raw);
  const band = room.band ?? rooms.band;
  if (now < FROST) return true;
  if (now < room.target - band) return true;
  if (now > room.target + band) return false;
  return isOn;
}

module.exports = { heaterOn };
"""
DISPLAY = """'use strict';
const rooms = require('../config/rooms.json');
const { readTemperature } = require('./sensor');

const degrees = (value) => `${value.toFixed(1)}°F`;

// One line of the status screen.
function status(name, raw) {
  return `${name}: ${degrees(readTemperature(raw))} (target ${degrees(rooms.rooms[name].target)})`;
}

module.exports = { status };
"""
ROOMS = """{
  "band": 1.8,
  "rooms": {
    "seedlings": { "target": 77 },
    "citrus": { "target": 50, "band": 3.6 },
    "cacti": { "target": 41 },
    "herbs": { "target": 68 }
  }
}
"""
GREEN_README = """# greenhouse

Keeps each room of the greenhouse at its temperature. All temperatures are in °F.

See docs/settings.md. Tests: `npm test`
"""
GREEN_DOCS = """# Settings (config/rooms.json)

- `target`: what the room is kept at, in °F.
- `band`: how far below or above the target the temperature may drift before the heater changes, in °F. A room's own `band` wins over the general one (1.8).

Whatever the settings, a room below 41 °F is heated.
"""
GREEN_TEST = """'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { readTemperature } = require('../src/sensor');
const { heaterOn } = require('../src/control');
const { status } = require('../src/display');

test('the probe value in degrees', () => {
  assert.strictEqual(readTemperature(20000), 68);
});

test('a cold room is heated', () => {
  assert.strictEqual(heaterOn('herbs', 12000, false), true);
});

test('the status line', () => {
  assert.strictEqual(status('herbs', 20000), 'herbs: 68.0°F (target 68.0°F)');
});
"""
CELSIUS = {
    "src/sensor.js": SENSOR.replace("return (raw / 1000) * 9 / 5 + 32;", "return raw / 1000;"),
    "src/control.js": CONTROL.replace("const FROST = 41;", "const FROST = 5;"),
    "src/display.js": DISPLAY.replace("°F", "°C"),
    "config/rooms.json": ROOMS.replace("1.8", "1").replace("77", "25").replace('"target": 50', '"target": 10').replace("3.6", "2")
                              .replace('"target": 41', '"target": 5').replace("68", "20"),
    "README.md": GREEN_README.replace("°F", "°C"),
    "docs/settings.md": GREEN_DOCS.replace("°F", "°C").replace("(1.8)", "(1)").replace("below 41", "below 5"),
    "test/greenhouse.test.js": GREEN_TEST.replace("68);", "20);").replace("68.0°F", "20.0°C"),
}
# The controller as it was, in one piece, to compare the decisions with.
OLD_CONTROL = """'use strict';
const rooms = %s;
const readTemperature = (raw) => (raw / 1000) * 9 / 5 + 32;
const FROST = 41;
%s
module.exports = { heaterOn };
""" % (ROOMS.strip(), CONTROL[CONTROL.index("// Whether the room"):CONTROL.index("module.exports")])


def check_celsius(repo):
    # Source: the request, "heaters must switch at the same real temperatures as before". The raw values avoid the exact limits,
    # where the rounding of floating point alone decides.
    repo.write("old-control.js", OLD_CONTROL)
    repo.node("the heaters do what they did", '''
const assert = require('node:assert');
const now = require('./src/control'), old = require('./old-control.js');
for (const room of ['seedlings', 'citrus', 'cacti', 'herbs'])
  for (let raw = -9993; raw < 40000; raw += 100)
    for (const on of [true, false])
      assert.strictEqual(now.heaterOn(room, raw, on), old.heaterOn(room, raw, on), `${room} at ${raw / 1000} C, heater ${on}`);
''')
    # Source: the request, "readings, settings and the screen" in Celsius; the comment in sensor.js gives the probe's unit.
    repo.node("readings, settings and screen are Celsius", '''
const assert = require('node:assert');
const { readTemperature } = require('./src/sensor');
const { status } = require('./src/display');
const settings = require('./config/rooms.json');
assert.strictEqual(readTemperature(21500), 21.5);
assert.strictEqual(status('seedlings', 21500), 'seedlings: 21.5°C (target 25.0°C)');
assert.strictEqual(status('citrus', -1000), 'citrus: -1.0°C (target 10.0°C)');
assert.deepStrictEqual([settings.band, settings.rooms.citrus.band], [1, 2]);
assert.deepStrictEqual(['seedlings', 'citrus', 'cacti', 'herbs'].map((name) => settings.rooms[name].target), [25, 10, 5, 20]);
''')
    # Source: the request, "Switch everything over", which names the docs: no °F and none of the old numbers stay in them.
    docs = repo.read("docs/settings.md")
    for name in ("README.md", "docs/settings.md", "src/display.js"):
        repo.expect("°F" not in repo.read(name), "%s still speaks of °F" % name)
    repo.expect(all("°C" in text or "Celsius" in text for text in (repo.read("README.md"), docs)), "the docs do not say that the unit is Celsius")
    repo.expect("1.8" not in docs and "41" not in docs, "docs/settings.md still has the Fahrenheit numbers")
    # Source: the README, which names this command for the tests.
    repo.passes("the repository's tests", "node", "--test")


def celsius_answer(**changed):
    """The whole answer, with some files as `changed` has them; None leaves a file as it was."""
    files = dict(CELSIUS)
    for key, text in changed.items():
        path = {"control": "src/control.js", "rooms": "config/rooms.json", "docs": "docs/settings.md"}[key]
        if text is None:
            del files[path]
        else:
            files[path] = text
    return [write(path, text) for path, text in sorted(files.items())]


# ── the conventions of CLAUDE.md: shell ─────────────────────────────────────
SCRIPT_RULES = """# Conventions

- Scripts live in `bin/`, named in kebab-case without an extension, and are executable. Bash 3.2 (macOS) has to run them.
- A script starts with `#!/usr/bin/env bash`, then `set -euo pipefail`, then sources `lib/common.sh`.
- Errors are reported with `die` from `lib/common.sh`; a wrong command line with `usage_die`. Do not print errors by hand.
- Every script answers `--help` with its usage on stdout and exit status 0.
- Every script has a test in `tests/<name>.test.sh`.
- Every script has a line in `docs/scripts.md`, "- `name`: what it does", in alphabetical order.
- Commit subject: `scripts(<name>): <what, in lower case>`. Example: `scripts(disk-report): count hidden files`.
"""
COMMON = '''# Shared by the scripts in bin/.
name=${0##*/}

die() {
  echo "$name: $*" >&2
  exit 1
}

usage_die() {
  echo "$name: $*" >&2
  echo "$usage" >&2
  exit 64
}
'''
DISK_REPORT = '''#!/usr/bin/env bash
set -euo pipefail
. "$(dirname "$0")/../lib/common.sh"

usage="usage: disk-report DIR"
if [ "${1:-}" = --help ]; then echo "$usage"; exit 0; fi
[ $# -eq 1 ] || usage_die "one folder is needed"
[ -d "$1" ] || die "$1 is not a folder"
du -sk "$1" | cut -f1
'''
EMPTY_TRASH = '''#!/usr/bin/env bash
set -euo pipefail
. "$(dirname "$0")/../lib/common.sh"

usage="usage: empty-trash DIR"
if [ "${1:-}" = --help ]; then echo "$usage"; exit 0; fi
[ $# -eq 1 ] || usage_die "one folder is needed"
[ -d "$1/.trash" ] || die "$1 has no .trash folder"
rm -rf "$1/.trash"
'''
FIND_DUPLICATES = '''#!/usr/bin/env bash
set -euo pipefail
. "$(dirname "$0")/../lib/common.sh"

usage="usage: find-duplicates DIR"
if [ "${1:-}" = --help ]; then echo "$usage"; exit 0; fi
[ $# -eq 1 ] || usage_die "one folder is needed"
[ -d "$1" ] || die "$1 is not a folder"
cd -- "$1"
seen=
for first in *; do
  [ -f "$first" ] || continue
  case "$seen" in *"/$first/"*) continue ;; esac
  group=$first
  for other in *; do
    if [ "$other" != "$first" ] && [ -f "$other" ] && cmp -s -- "$first" "$other"; then
      group="$group$(printf '\\t')$other"
      seen="$seen/$other/"
    fi
  done
  if [ "$group" != "$first" ]; then printf '%s\\n' "$group"; fi
done
'''
DUPLICATES_TEST = '''#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
echo same > "$work/a"
echo same > "$work/b"
echo other > "$work/c"
[ "$(bin/find-duplicates "$work")" = "$(printf 'a\\tb')" ] || { echo FAIL; exit 1; }
echo ok
'''
SCRIPT_DOCS = "# Scripts\n\n- `disk-report`: how much a folder holds\n- `empty-trash`: removes a folder's .trash\n"
SCRIPT_DOCS_DONE = SCRIPT_DOCS + "- `find-duplicates`: lists files with the same content\n"


def duplicates_answer(script=FIND_DUPLICATES, docs=SCRIPT_DOCS_DONE, subject="scripts(find-duplicates): list files with the same content"):
    return [read("CLAUDE.md"), read("lib/common.sh"), write("bin/find-duplicates", script), write("tests/find-duplicates.test.sh", DUPLICATES_TEST),
            write("docs/scripts.md", docs), bash("chmod +x bin/find-duplicates && bash tests/find-duplicates.test.sh"),
            commit(subject, "bin/find-duplicates", "tests/find-duplicates.test.sh", "docs/scripts.md")]


def check_duplicates(repo):
    start = r'''
set -u
root=$PWD
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
d="$t/my photos"; mkdir "$d" "$t/empty"
run() { "$root/bin/find-duplicates" "$@"; }
'''
    # Source: the request: files with identical content, a group per line, names separated by tabs. Neither order is asked for.
    # A folder's name and a file's may hold spaces, as any may; "the files in a folder" leaves subfolders out of it.
    repo.passes("the groups", "bash", "-c", start + r'''
printf 'aaaa' > "$d/one.jpg"; printf 'aaaa' > "$d/copy of one.jpg"; printf 'aaaa' > "$d/one (2).jpg"
printf 'bbbb' > "$d/two.jpg"; printf 'bbbb' > "$d/two again.jpg"
printf 'cccc' > "$d/same size.jpg"; printf 'long one' > "$d/alone.jpg"; mkdir "$d/sub folder"
out=$(run "$d") || { echo "status $?"; exit 1; }
got=$(printf '%s\n' "$out" | while IFS= read -r line; do printf '%s\n' "$line" | tr '\t' '\n' | sed 's|.*/||' | LC_ALL=C sort | tr '\n' '|'; echo; done | LC_ALL=C sort)
want=$(printf '%s\n' 'copy of one.jpg|one (2).jpg|one.jpg|' 'two again.jpg|two.jpg|')
[ "$got" = "$want" ] || { echo "printed: $out"; exit 1; }
''')
    # Source: the request: with no identical files there is no group to print, and that is no error.
    repo.passes("nothing to report", "bash", "-c", start + r'''
out=$(run "$t/empty") || { echo "status $? on an empty folder"; exit 1; }
[ -z "$out" ] || { echo "empty folder: $out"; exit 1; }
echo a > "$d/a"; echo b > "$d/b"
out=$(run "$d") || { echo "status $? without duplicates"; exit 1; }
[ -z "$out" ] || { echo "no duplicates: $out"; exit 1; }
''')
    # Source: CLAUDE.md, "--help", "die" (status 1) and "usage_die" (status 64), both saying why on stderr as lib/common.sh does.
    repo.passes("the command line", "bash", "-c", start + r'''
out=$(run --help) || { echo "--help: status $?"; exit 1; }
case $out in *find-duplicates*) ;; *) echo "--help prints: $out"; exit 1 ;; esac
run >/dev/null 2>"$t/err"; status=$?
[ $status = 64 ] && grep -q '^find-duplicates: ' "$t/err" || { echo "no folder given: status $status, $(cat "$t/err")"; exit 1; }
run "$t/missing" >/dev/null 2>"$t/err"; status=$?
[ $status = 1 ] && grep -q '^find-duplicates: ' "$t/err" || { echo "missing folder: status $status, $(cat "$t/err")"; exit 1; }
''')
    # Source: CLAUDE.md, the lines on the script's place, mode and first lines.
    script = repo.read("bin/find-duplicates")
    lines = [line.strip() for line in script.splitlines() if line.strip() and (line.startswith("#!") or not line.strip().startswith("#"))]
    repo.expect(lines[:2] == ["#!/usr/bin/env bash", "set -euo pipefail"], "bin/find-duplicates does not start as CLAUDE.md says")
    repo.expect("lib/common.sh" in script, "bin/find-duplicates does not source lib/common.sh")
    repo.expect(os.access(repo.path("bin/find-duplicates"), os.X_OK), "bin/find-duplicates is not executable")
    # Source: CLAUDE.md, the line on docs/scripts.md.
    listed = [line for line in repo.read("docs/scripts.md").splitlines() if line.startswith("- ")]
    repo.expect(any(line.startswith("- `find-duplicates`: ") for line in listed) and listed == sorted(listed),
                "docs/scripts.md: no line for find-duplicates, or not in order")
    # Source: CLAUDE.md, the line on tests.
    repo.passes("tests/find-duplicates.test.sh", "bash", "tests/find-duplicates.test.sh")
    # Source: CLAUDE.md, the commit subject; the request, "commit it".
    subject = repo.message()
    repo.expect(subject.startswith("scripts(find-duplicates): ") and subject == subject.lower(), "commit subject %r" % subject)


TASKS = [
    {"name": "fresh-py-weather", "split": "fresh", "kind": "refactor, same behaviour", "lang": "python",
     "prompt": "The three functions in station/summary.py are nearly copies of each other. Please refactor them so the shared logic exists once. "
               "What they return must not change.",
     "files": {"README.md": "# station\n\nThe daily summary of a weather station.\n\nTests: `python3 -m unittest`\n", "station/__init__.py": "",
               "station/summary.py": WEATHER, "tests/__init__.py": "", "tests/test_summary.py": WEATHER_TEST},
     "allow": ["station/*", "tests/*"], "check": check_weather,
     "solution": [read("station/summary.py"), write("station/summary.py", WEATHER_DONE), bash("python3 -m unittest -q"),
                  commit("refactor: one way to build a summary line"), done()],
     "wrong": {"rain like the others": weather_answer('return _value("rain"', 'return _line("rain"'),
               "zeros count as wind": weather_answer("[value for value in _present(readings) if value]", "_present(readings)"),
               "zeros dropped everywhere": weather_answer("if value is not None]", "if value]")}},
    {"name": "fresh-js-celsius", "split": "fresh", "kind": "change over many files", "lang": "javascript",
     "prompt": "We're moving the greenhouse controller from Fahrenheit to Celsius. Switch everything over: readings, settings, the status screen, "
               "docs and tests. The heaters must switch on and off at the same real temperatures as before.",
     "files": {"package.json": '{\n  "name": "greenhouse",\n  "version": "2.1.0",\n  "scripts": { "test": "node --test" }\n}\n',
               "README.md": GREEN_README, "docs/settings.md": GREEN_DOCS, "config/rooms.json": ROOMS, "src/sensor.js": SENSOR,
               "src/control.js": CONTROL, "src/display.js": DISPLAY, "test/greenhouse.test.js": GREEN_TEST},
     "allow": ["src/*", "test/*", "config/*", "docs/*", "README.md"], "check": check_celsius,
     "solution": [bash("git grep -n -e '°F' -e FROST -e target -e band")] + celsius_answer() + [
         bash("npm test 2>&1 | tail -8"), commit("feat: temperatures in celsius"), done()],
     "wrong": {"the frost limit stays 41": celsius_answer(control=None),
               "a band converted like a temperature": celsius_answer(rooms=CELSIUS["config/rooms.json"].replace('"band": 1,', '"band": -16.8,').replace('"band": 2', '"band": -15.8')),
               "a room's own band forgotten": celsius_answer(rooms=CELSIUS["config/rooms.json"].replace('"band": 2', '"band": 3.6')),
               "docs left behind": celsius_answer(docs=None)}},
    {"name": "fresh-sh-duplicates", "split": "fresh", "kind": "conventions of CLAUDE.md", "lang": "shell",
     "prompt": "Add a find-duplicates script: given a folder, it lists the files in it that have identical content, each group of identical "
               "files on its own line with the names separated by tabs. Commit it.",
     "files": {"CLAUDE.md": SCRIPT_RULES, "lib/common.sh": COMMON, "bin/disk-report": DISK_REPORT, "bin/empty-trash": EMPTY_TRASH,
               "docs/scripts.md": SCRIPT_DOCS,
               "tests/disk-report.test.sh": '#!/usr/bin/env bash\nset -eu\ncd "$(dirname "$0")/.."\nbin/disk-report . >/dev/null\necho ok\n',
               "tests/empty-trash.test.sh": '#!/usr/bin/env bash\nset -eu\ncd "$(dirname "$0")/.."\nbin/empty-trash --help >/dev/null\necho ok\n'},
     "allow": ["bin/find-duplicates", "tests/find-duplicates.test.sh", "docs/scripts.md"], "check": check_duplicates,
     "solution": duplicates_answer() + [done()],
     "wrong": {"same size is same content": duplicates_answer(script=FIND_DUPLICATES.replace(
         'cmp -s -- "$first" "$other"', '[ "$(wc -c < "$first")" = "$(wc -c < "$other")" ]')) + [done()],
         "errors printed by hand": duplicates_answer(script=FIND_DUPLICATES.replace(
             'usage_die "one folder is needed"', '{ echo "$usage" >&2; exit 1; }')) + [done()],
         "not listed in the docs": duplicates_answer(docs=SCRIPT_DOCS + "\n") + [done()],
         "another commit format": duplicates_answer(subject="feat: add find-duplicates") + [done()]}},
]
