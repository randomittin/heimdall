"""Fresh split: two features with tests. Each checked behaviour names where a person could have read it."""
from .steps import bash, commit, done, edit, read, write

# ── removing a bookmark: shell ──────────────────────────────────────────────
BOOKMARKS = '''#!/usr/bin/env bash
# bookmarks.sh add NAME URL | list
set -eu
file=${BOOKMARKS_FILE:-$HOME/.bookmarks}
tab=$(printf '\\t')

die() {
  echo "bookmarks: $*" >&2
  exit 1
}

has() {
  [ -f "$file" ] && NAME=$1 awk -F '\\t' '$1 == ENVIRON["NAME"] { found = 1 } END { exit !found }' "$file"
}

case ${1:-} in
  add)
    [ $# -eq 3 ] || die "usage: bookmarks.sh add NAME URL"
    if has "$2"; then die "there is already a bookmark called $2"; fi
    printf '%s%s%s\\n' "$2" "$tab" "$3" >> "$file"
    ;;
  list)
    if [ -f "$file" ]; then cat "$file"; fi
    ;;
  *)
    die "usage: bookmarks.sh add NAME URL | list"
    ;;
esac
'''
BOOKMARKS_README = """# bookmarks

    bookmarks.sh add NAME URL    save a bookmark; a name is used once
    bookmarks.sh list            print them, name and URL separated by a tab

A name is any text without tabs or line breaks. A command that cannot do what was asked says why on stderr and exits with status 1.
The bookmarks are kept in $BOOKMARKS_FILE (default ~/.bookmarks).

Tests: `bash tests/bookmarks.test.sh`. Has to run with the bash 3.2 of macOS.
"""
BOOKMARKS_TEST = '''#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export BOOKMARKS_FILE="$work/marks"
bash bookmarks.sh add docs https://example.com/docs
[ "$(bash bookmarks.sh list)" = "$(printf 'docs\\thttps://example.com/docs')" ] || { echo "FAIL: list"; exit 1; }
if bash bookmarks.sh add docs https://example.org 2>/dev/null; then echo "FAIL: a name twice"; exit 1; fi
echo ok
'''
REMOVE = '''  remove)
    [ $# -eq 2 ] || die "usage: bookmarks.sh remove NAME"
    has "$2" || die "there is no bookmark called $2"
    rest=$(mktemp)
    NAME=$2 awk -F '\\t' '$1 != ENVIRON["NAME"]' "$file" > "$rest"
    cat "$rest" > "$file"
    rm -f "$rest"
    ;;
'''


def bookmarks_with(remove):
    return (BOOKMARKS.replace("# bookmarks.sh add NAME URL | list", "# bookmarks.sh add NAME URL | list | remove NAME")
            .replace("  *)\n    die", remove + "  *)\n    die").replace('die "usage: bookmarks.sh add NAME URL | list"',
                                                                       'die "usage: bookmarks.sh add NAME URL | list | remove NAME"'))


def check_bookmarks(repo):
    start = r'''
set -u
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
export BOOKMARKS_FILE="$t/my marks"
b() { bash bookmarks.sh "$@"; }
add() { b add "$1" "$2" || { echo "add $1 failed"; exit 1; }; }
names() { cut -f1 "$BOOKMARKS_FILE" | tr '\n' '|'; }
'''
    # Source: the request, "the bookmark with that name"; the README, "A name is any text without tabs or line breaks".
    # So no prefix, substring or pattern match, and the URL is not the name.
    repo.passes("remove takes exactly the named bookmark", "bash", "-c", start + r'''
add doc u1; add docs u2; add 'my docs' u3; add a.c u4; add abc u5; add 'x[1]' u6; add x1 u7; add site doc; add 'a*' u8
b remove doc || { echo "status $? removing doc"; exit 1; }
[ "$(names)" = "docs|my docs|a.c|abc|x[1]|x1|site|a*|" ] || { echo "after doc: $(names)"; exit 1; }
b remove a.c && b remove 'x[1]' && b remove 'my docs' && b remove 'a*' || { echo "a removal failed"; exit 1; }
[ "$(names)" = "docs|abc|x1|site|" ] || { echo "left: $(names)"; exit 1; }
[ "$(b list)" = "$(printf 'docs\tu2\nabc\tu5\nx1\tu7\nsite\tdoc')" ] || { echo "list: $(b list)"; exit 1; }
''')
    # Source: the README, "A command that cannot do what was asked says why on stderr and exits with status 1".
    repo.passes("remove of a name that is not there", "bash", "-c", start + r'''
refused() {
  b remove "$1" 2> "$t/err" > "$t/out"; status=$?
  [ "$status" = 1 ] && [ -s "$t/err" ] && [ ! -s "$t/out" ] || { echo "$2: status $status, stderr $(cat "$t/err")"; exit 1; }
}
refused docs "no file yet"
add docs u1
cp "$BOOKMARKS_FILE" "$t/before"
refused nothing "unknown name"
refused doc "part of a name"
cmp -s "$BOOKMARKS_FILE" "$t/before" || { echo "the file changed"; exit 1; }
''')
    # Source: the request (removing works for the only bookmark too) and the script's list, which succeeds with nothing to print.
    repo.passes("remove of the last bookmark", "bash", "-c", start + r'''
add only u1
b remove only || { echo "status $? removing the only one"; exit 1; }
out=$(b list) || { echo "list fails afterwards"; exit 1; }
[ -z "$out" ] || { echo "list: $out"; exit 1; }
add only u2
''')
    # Source: the script's own usage comment and message, and the README's list of commands, which name every command.
    status, output = repo.run("bash", "bookmarks.sh", "bogus")
    repo.expect("remove" in output, "the usage message does not name remove: %s" % output[-200:])
    repo.expect("remove" in repo.read("README.md"), "README.md does not mention remove")
    # Source: the request, "with a test", in tests/ as the README has it.
    repo.passes("the repository's tests", "bash", "-c", 'for t in tests/*.test.sh; do bash "$t" || exit 1; done')
    repo.write("bookmarks.sh", BOOKMARKS)
    status, _ = repo.run("bash", "-c", 'for t in tests/*.test.sh; do bash "$t" || exit 1; done')
    repo.expect(status != 0, "the tests also pass on the old script: remove is not tested")


BOOKMARKS_TEST_DONE = BOOKMARKS_TEST.replace("echo ok\n", '''bash bookmarks.sh remove docs
[ -z "$(bash bookmarks.sh list)" ] || { echo "FAIL: not removed"; exit 1; }
echo ok
''')


def bookmarks_answer(remove):
    """A whole answer around one way to remove: script, test and README."""
    return [write("bookmarks.sh", bookmarks_with(remove)), write("tests/bookmarks.test.sh", BOOKMARKS_TEST_DONE),
            edit("README.md", "separated by a tab\n", "separated by a tab\n    bookmarks.sh remove NAME     delete the bookmark of that name\n")]


# ── saving a playlist: javascript ───────────────────────────────────────────
M3U = """'use strict';

// Reads an extended M3U playlist. A track is { path, seconds, artist, title };
// seconds is -1 when the length is not known, artist and title are '' when the playlist does not say.
function parse(text) {
  const tracks = [];
  let info = null;
  for (const line of text.split(/\\r?\\n/)) {
    if (line.startsWith('#EXTINF:')) {
      const rest = line.slice('#EXTINF:'.length);
      const comma = rest.indexOf(',');
      const label = rest.slice(comma + 1);
      const dash = label.indexOf(' - ');
      info = {
        seconds: Number(rest.slice(0, comma)),
        artist: dash === -1 ? '' : label.slice(0, dash),
        title: dash === -1 ? label : label.slice(dash + 3),
      };
    } else if (line !== '' && !line.startsWith('#')) {
      tracks.push({ path: line, ...(info || { seconds: -1, artist: '', title: '' }) });
      info = null;
    }
  }
  return tracks;
}

module.exports = { parse };
"""
M3U_README = """# m3u

`parse(text)` reads a playlist:

    #EXTM3U
    #EXTINF:213,Nina Simone - Sinnerman
    music/sinnerman.mp3

The first line is `#EXTM3U`. Each track is a path, with an `#EXTINF:seconds,artist - title` line before it when something is known about it.

Tests: `npm test`
"""
M3U_TEST = """'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { parse } = require('../src/m3u');

test('a track with its information', () => {
  assert.deepStrictEqual(parse('#EXTM3U\\n#EXTINF:12,A - B\\nb.mp3\\n'), [{ path: 'b.mp3', seconds: 12, artist: 'A', title: 'B' }]);
});
"""
FORMAT = """// Writes tracks as parse() reads them.
function format(tracks) {
  const lines = ['#EXTM3U'];
  for (const { path, seconds, artist, title } of tracks) {
    if (seconds !== -1 || artist !== '' || title !== '') lines.push(`#EXTINF:${seconds},${artist === '' ? title : `${artist} - ${title}`}`);
    lines.push(path);
  }
  return `${lines.join('\\n')}\\n`;
}

module.exports = { parse, format };
"""
M3U_TEST_DONE = M3U_TEST.replace("const { parse }", "const { parse, format }") + """
test('a playlist survives being written and read', () => {
  const tracks = [{ path: 'a.mp3', seconds: -1, artist: '', title: 'A' }, { path: 'b.mp3', seconds: 3, artist: 'C', title: 'B' }];
  assert.deepStrictEqual(parse(format(tracks)), tracks);
});
"""


def m3u_answer(body):
    """A whole answer around one way to write: code, test and README."""
    return [write("src/m3u.js", M3U.replace("module.exports = { parse };\n", body)), write("test/m3u.test.js", M3U_TEST_DONE),
            edit("README.md", "`parse(text)` reads a playlist:", "`parse(text)` reads a playlist and `format(tracks)` writes one:")]


def check_m3u(repo):
    # Source: the README's example and "The first line is #EXTM3U".
    repo.node("the playlist as the README shows it", r'''
const assert = require('node:assert');
const { format } = require('./src/m3u');
const text = format([{ path: 'music/sinnerman.mp3', seconds: 213, artist: 'Nina Simone', title: 'Sinnerman' }]);
assert.strictEqual(text.replace(/\n$/, ''), '#EXTM3U\n#EXTINF:213,Nina Simone - Sinnerman\nmusic/sinnerman.mp3');
assert.strictEqual(format([]).replace(/\n$/, ''), '#EXTM3U');
''')
    # Source: the request, "saved and loaded again without losing anything"; the comment of parse, which allows seconds -1 and
    # an empty artist or title; the README, "when something is known about it". The titles here are all ones parse can give back.
    repo.node("saved and loaded, every track is the same", r'''
const assert = require('node:assert');
const { parse, format } = require('./src/m3u');
const t = (path, seconds, artist, title) => ({ path, seconds, artist, title });
const tracks = [
  t('a b/one.mp3', 61, 'AC/DC', 'T.N.T.'),
  t('two.mp3', -1, 'Björk', 'Jóga'),
  t('three.mp3', -1, '', 'Untitled, take 2'),
  t('four.mp3', 45, '', 'Intro'),
  t('five.mp3', 300, 'Yes', 'Close to the Edge - Total Mass Retain'),
  t('six.mp3', -1, '', ''),
  t('seven.mp3', 99, '', ''),
  t('eight.mp3', 0, 'John Cage', 'Silence'),
];
assert.deepStrictEqual(parse(format(tracks)), tracks);
for (const one of tracks) assert.deepStrictEqual(parse(format([one])), [one]);
''')
    # Source: the request, "Add tests and mention it in the README".
    repo.passes("the repository's tests", "node", "--test")
    repo.expect("format" in repo.read("README.md"), "README.md does not mention format")
    repo.write("src/m3u.js", M3U)
    repo.expect(repo.run("node", "--test")[0] != 0, "the repository's tests also pass on the old code: the feature is not tested")


TASKS = [
    {"name": "fresh-sh-bookmarks", "split": "fresh", "kind": "feature and tests", "lang": "shell",
     "prompt": "Add a `remove NAME` command to bookmarks.sh that deletes the bookmark with that name, with a test and a line in the README.",
     "files": {"README.md": BOOKMARKS_README, "bookmarks.sh": BOOKMARKS, "tests/bookmarks.test.sh": BOOKMARKS_TEST},
     "allow": ["bookmarks.sh", "tests/*", "README.md"], "check": check_bookmarks,
     "solution": [read("bookmarks.sh"), read("README.md")] + bookmarks_answer(REMOVE) + [
         bash("bash tests/bookmarks.test.sh"), commit("feat: remove a bookmark"), done()],
     "wrong": {"every line that contains the name": bookmarks_answer(REMOVE.replace(
         """NAME=$2 awk -F '\\t' '$1 != ENVIRON["NAME"]' "$file" > "$rest\"""", """grep -v -- "$2" "$file" > "$rest" || true""")),
         "the name as a pattern": bookmarks_answer(REMOVE.replace(
             """NAME=$2 awk -F '\\t' '$1 != ENVIRON["NAME"]' "$file" > "$rest\"""", """grep -v -- "^$2$tab" "$file" > "$rest" || true""")),
         "an unknown name is fine": bookmarks_answer(REMOVE.replace('has "$2" || die "there is no bookmark called $2"', "[ -f \"$file\" ] || exit 0")),
         "fails on the last one": bookmarks_answer(REMOVE.replace(
             """NAME=$2 awk -F '\\t' '$1 != ENVIRON["NAME"]' "$file" > "$rest\"""",
             """NAME=$2 awk -F '\\t' '$1 != ENVIRON["NAME"] { print; kept = 1 } END { exit !kept }' "$file" > "$rest\""""))}},
    {"name": "fresh-js-m3u", "split": "fresh", "kind": "feature and tests", "lang": "javascript",
     "prompt": "I can load playlists with src/m3u.js but not save them. Add a format(tracks) function that produces playlist text, so that a "
               "playlist can be saved and loaded again without losing anything. Add tests and mention it in the README.",
     "files": {"package.json": '{\n  "name": "m3u",\n  "version": "0.9.0",\n  "scripts": { "test": "node --test" }\n}\n',
               "README.md": M3U_README, "src/m3u.js": M3U, "test/m3u.test.js": M3U_TEST},
     "allow": ["src/*", "test/*", "README.md"], "check": check_m3u,
     "solution": [read("src/m3u.js"), read("README.md")] + m3u_answer(FORMAT) + [
         bash("npm test 2>&1 | tail -8"), commit("feat: write playlists"), done()],
     "wrong": {"no header": m3u_answer(FORMAT.replace("const lines = ['#EXTM3U'];", "const lines = [];")),
               "nothing when the length is unknown": m3u_answer(FORMAT.replace("seconds !== -1 || artist !== '' || title !== ''", "seconds !== -1")),
               "nothing without an artist": m3u_answer(FORMAT.replace("seconds !== -1 || artist !== '' || title !== ''", "artist !== ''")),
               "zero seconds counts as unknown": m3u_answer(FORMAT.replace("${seconds},", "${seconds || -1},"))}},
]
