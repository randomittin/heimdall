"""Held-out tasks in small repositories. The prompt is never tuned on them."""
from .steps import bash, commit, done, edit, read, write

NODE = '{\n  "name": "%s",\n  "version": "1.0.0",\n  "scripts": { "test": "node --test" }\n}\n'

# ── bug fix, failing test: python ───────────────────────────────────────────
CACHE = '''"""An in-memory cache."""
import time
from collections import OrderedDict


class TTLCache:
    """Keeps up to `size` values, each for `ttl` seconds after it was put. When it is full, the value that was least recently read or put goes."""

    def __init__(self, size, ttl, clock=time.monotonic):
        self.size = size
        self.ttl = ttl
        self._clock = clock
        self._data = OrderedDict()

    def get(self, key, default=None):
        item = self._data.get(key)
        if item is None:
            return default
        value, expires = item
        if self._clock() > expires:
            del self._data[key]
            return default
        return value

    def put(self, key, value):
        if len(self._data) >= self.size:
            self._data.popitem(last=False)
        self._data[key] = (value, self._clock() + self.ttl)

    def __len__(self):
        return len(self._data)
'''
CACHE_READ = ("            return default\n        return value\n", "            return default\n        self._data.move_to_end(key)\n        return value\n")


def check_cache(repo):
    setup = '''
from shop.cache import TTLCache
now = [0]
def make(size, ttl=10):
    now[0] = 0
    return TTLCache(size, ttl, clock=lambda: now[0])
'''
    repo.python("a value that was just read stays", setup + '''
c = make(2); c.put("a", 1); c.put("b", 2); c.get("a"); c.put("c", 3)
assert c.get("a") == 1 and c.get("b") is None and c.get("c") == 3
''')
    repo.python("putting a key again pushes nothing out", setup + '''
c = make(2); c.put("a", 1); c.put("b", 2); c.put("b", 3)
assert c.get("a") == 1 and c.get("b") == 3 and len(c) == 2
''')
    repo.python("putting a key again makes it recent", setup + '''
c = make(2); c.put("a", 1); c.put("b", 2); c.put("a", 5); c.put("c", 3)
assert c.get("a") == 5 and c.get("b") is None
''')
    repo.python("values still expire", setup + '''
c = make(2); c.put("a", None); c.put("b", 2); now[0] = 9
assert c.get("b") == 2 and c.get("a", "gone") is None
now[0] = 11
assert c.get("b") is None and c.get("a", "gone") == "gone"
''')
    repo.passes("the repository's tests", "python3", "-m", "unittest", "-q")


# ── bug fix, failing test: javascript ───────────────────────────────────────
QUEUE = """'use strict';

// Runs jobs (functions that return a promise), at most `limit` at a time, in the order they were added.
class Queue {
  constructor(limit) {
    this.limit = limit;
    this.active = 0;
    this.waiting = [];
  }

  // A promise for the job's own result.
  add(job) {
    return new Promise((resolve, reject) => {
      this.waiting.push({ job, resolve, reject });
      this._next();
    });
  }

  _next() {
    if (this.active >= this.limit || this.waiting.length === 0) return;
    const { job, resolve, reject } = this.waiting.shift();
    this.active += 1;
    job().then((value) => {
      this.active -= 1;
      resolve(value);
      this._next();
    }, reject);
  }
}

module.exports = { Queue };
"""
QUEUE_OLD = QUEUE[QUEUE.index("    job().then("):QUEUE.index("  }\n}\n\nmodule")]


def check_queue(repo):
    repo.node("every way a job can end frees its place", r'''
const assert = require('node:assert');
const { Queue } = require('./src/queue');
const wait = (ms, value) => new Promise((resolve) => setTimeout(resolve, ms, value));
const soon = (promise, what) => Promise.race([promise, wait(2000).then(() => { throw new Error('hangs: ' + what); })]);
(async () => {
  const one = new Queue(1);
  const bad = one.add(() => Promise.reject(new Error('no')));
  const after = one.add(() => wait(1, 'fine'));
  await assert.rejects(soon(bad, 'rejected job'), /no/);
  assert.strictEqual(await soon(after, 'after a rejected job'), 'fine');
  const thrown = one.add(() => { throw new Error('sync'); });
  const next = one.add(() => wait(1, 'also fine'));
  await assert.rejects(soon(thrown, 'throwing job'), /sync/);
  assert.strictEqual(await soon(next, 'after a job that throws'), 'also fine');
  assert.strictEqual(one.active, 0);
  const two = new Queue(2);
  let running = 0, most = 0;
  const order = [];
  await soon(Promise.allSettled([0, 1, 2, 3, 4, 5].map((n) => two.add(async () => {
    order.push(n); running += 1; most = Math.max(most, running); await wait(5); running -= 1;
    if (n % 2) throw new Error('odd');
  }))), 'mixed jobs');
  assert.deepStrictEqual([most, order], [2, [0, 1, 2, 3, 4, 5]]);
  process.exit(0);
})().catch((error) => { console.error(error.message); process.exit(1); });
''')
    repo.passes("the repository's tests", "node", "--test")


# ── bug fix, the rules are in the README: shell ─────────────────────────────
LOADENV = '''#!/usr/bin/env bash
# loadenv.sh FILE KEY - print the value of KEY in FILE; status 1 when it is not there
set -u
while read -r line; do
  if echo "$line" | grep -q "$2"; then
    echo "$line" | cut -d= -f2
    exit 0
  fi
done < "$1"
exit 1
'''
LOADENV_README = '''# loadenv

`loadenv.sh FILE KEY` prints one value. Has to run with bash 3.2 (macOS). Test: `bash tests/loadenv.test.sh`

The file has one `KEY=value` per line:

- blank lines, and lines that start with `#`, are ignored; a `#` later in a line is part of the value
- the value is everything after the first `=`, spaces at its end included
- a value in double or single quotes is printed without them
- a line may start with `export `
- when a key is there twice, the last one counts
- the last line may have no line break
'''
LOADENV_DONE = '''#!/usr/bin/env bash
# loadenv.sh FILE KEY - print the value of KEY in FILE; status 1 when it is not there
set -u
found=1
value=""
while IFS= read -r line || [ -n "$line" ]; do
  case $line in '#'*) continue ;; esac
  line=${line#export }
  [ "${line%%=*}=" = "$2=" ] || continue
  case $line in *=*) ;; *) continue ;; esac
  value=${line#*=}
  case $value in
    \\"*\\" | \\'*\\') [ "${#value}" -lt 2 ] || value=${value:1:${#value}-2} ;;
  esac
  found=0
done < "$1"
[ "$found" = 0 ] || exit 1
printf '%s\\n' "$value"
'''


def check_loadenv(repo):
    repo.passes("loadenv.sh", "bash", "-c", r'''
f=$(mktemp); trap 'rm -f "$f"' EXIT
printf '%s\n' '# PORT=1' '' 'PORT_HTTP=80' 'MY_PORT=81' 'PORT=8080' 'URL=http://x/?a=1&b=2' 'NAME="Ada Lovelace"' "ONE='a \"b\"'" 'export TOKEN=abc#1' \
  'TWICE=first' 'EMPTY=' 'TWICE=second' 'PAD=x  ' 'SLASH=a\tb' > "$f"
printf 'LAST=end' >> "$f"
want() { got=$(bash loadenv.sh "$f" "$1"; echo "/$?"); [ "$got" = "$2" ] || { echo "$1: got [$got] want [$2]"; exit 1; }; }
n='
'
want PORT "8080$n/0"; want URL "http://x/?a=1&b=2$n/0"; want NAME "Ada Lovelace$n/0"; want ONE "a \"b\"$n/0"; want TOKEN "abc#1$n/0"
want TWICE "second$n/0"; want EMPTY "$n/0"; want PAD "x  $n/0"; want SLASH "a\\tb$n/0"; want LAST "end$n/0"; want NOPE "/1"; want ORT "/1"
''')
    repo.passes("the repository's test", "bash", "tests/loadenv.test.sh")


# ── a feature with tests: python ────────────────────────────────────────────
COUPONS = '''"""Coupons. All amounts are Decimal; see round_cents."""
from decimal import ROUND_HALF_UP, Decimal


class CouponError(Exception):
    """The coupon itself is wrong."""


def round_cents(amount):
    return amount.quantize(Decimal("0.01"), rounding=ROUND_HALF_UP)


def subtotal(cart):
    return sum((line["price"] * line["count"] for line in cart), Decimal(0))


def _percent(cart, coupon):
    if not 0 < coupon["percent"] <= 100:
        raise CouponError("percent must be from 1 to 100")
    return subtotal(cart) * coupon["percent"] / 100


KINDS = {"percent": _percent}


def discount(cart, coupon):
    """What the coupon takes off this cart. `cart`: a list of {"sku", "price", "count"}."""
    try:
        kind = KINDS[coupon["kind"]]
    except KeyError:
        raise CouponError("unknown coupon")
    return round_cents(kind(cart, coupon))


def total(cart, coupons=()):
    """What is left to pay after all coupons, never less than 0."""
    left = subtotal(cart)
    for coupon in coupons:
        left -= discount(cart, coupon)
    return round_cents(max(left, Decimal(0)))
'''
COUPON_TEST = '''import unittest
from decimal import Decimal

from shop.coupons import CouponError, discount, total

CART = [{"sku": "tea", "price": Decimal("3.35"), "count": 3}, {"sku": "mug", "price": Decimal("8.00"), "count": 1}]


class Coupons(unittest.TestCase):
    def test_percent(self):
        self.assertEqual(discount(CART, {"kind": "percent", "percent": 10}), Decimal("1.81"))
        self.assertEqual(total(CART, [{"kind": "percent", "percent": 10}]), Decimal("16.24"))

    def test_wrong(self):
        with self.assertRaises(CouponError):
            discount(CART, {"kind": "percent", "percent": 0})
'''


def check_coupons(repo):
    repo.python("bundle coupons", '''
from decimal import Decimal as D
from shop.coupons import CouponError, discount, total
def cart(*lines): return [{"sku": s, "price": D(p), "count": n} for s, p, n in lines]
def bundle(buy, free, sku="tea"): return {"kind": "bundle", "sku": sku, "buy": buy, "free": free}
for count, free in ((1, 0), (2, 0), (3, 1), (5, 1), (6, 2), (7, 2)):
    assert discount(cart(("tea", "3.35", count)), bundle(2, 1)) == D("3.35") * free, count
assert discount(cart(("tea", "1.00", 7)), bundle(3, 2)) == D("2.00")
assert discount(cart(("tea", "1.00", 4)), bundle(3, 2)) == D("1.00"), "a started group: one of its two free units is in the cart"
assert discount(cart(("mug", "8.00", 9)), bundle(2, 1)) == 0
assert discount(cart(("tea", "3.00", 2), ("mug", "8.00", 1), ("tea", "2.00", 1)), bundle(2, 1)) == D("2.00"), "two lines of one sku: the cheapest is free"
assert total(cart(("tea", "10.00", 3)), [bundle(2, 1), {"kind": "percent", "percent": 10}]) == D("17.00")
for wrong in (bundle(0, 1), bundle(2, 0), bundle(-1, 1)):
    try: discount(cart(("tea", "1.00", 3)), wrong)
    except CouponError: continue
    raise AssertionError("no CouponError for %r" % wrong)
assert discount(cart(("tea", "3.35", 3), ("mug", "8.00", 1)), {"kind": "percent", "percent": 10}) == D("1.81")
''')
    repo.passes("the repository's tests", "python3", "-m", "unittest", "-q")
    repo.write("shop/coupons.py", COUPONS)
    repo.expect(repo.run("python3", "-m", "unittest", "-q")[0] != 0, "the repository's tests also pass on the old code: the feature is not tested")


# ── a feature with tests: javascript ────────────────────────────────────────
ROUTER = """'use strict';

// A tiny router. Patterns look like '/users/:id'.
class Router {
  constructor() {
    this.routes = [];
  }

  add(pattern, handler) {
    this.routes.push({ parts: pattern.split('/').filter(Boolean), handler });
    return this;
  }

  // { handler, params } of the first route that fits, or null.
  match(path) {
    const parts = path.split('?')[0].split('/').filter(Boolean);
    for (const { parts: wanted, handler } of this.routes) {
      if (wanted.length !== parts.length) continue;
      const params = {};
      const fits = wanted.every((part, at) => {
        if (!part.startsWith(':')) return part === parts[at];
        params[part.slice(1)] = decodeURIComponent(parts[at]);
        return true;
      });
      if (fits) return { handler, params };
    }
    return null;
  }
}

module.exports = { Router };
"""
ROUTER_DONE = """'use strict';

const rank = (part) => (part.startsWith('*') ? 2 : part.startsWith(':') ? 1 : 0);

// Which of two patterns is more exact: compared part by part, a fixed text before ':name' before '*name'.
function closer(a, b) {
  for (let at = 0; at < Math.min(a.length, b.length); at += 1) {
    if (rank(a[at]) !== rank(b[at])) return rank(a[at]) - rank(b[at]);
  }
  return b.length - a.length;
}

// A tiny router. Patterns look like '/users/:id' or '/files/*path'.
class Router {
  constructor() {
    this.routes = [];
  }

  add(pattern, handler) {
    const parts = pattern.split('/').filter(Boolean);
    if (parts.slice(0, -1).some((part) => part.startsWith('*'))) throw new Error(`a wildcard has to be the last part: ${pattern}`);
    this.routes.push({ parts, handler });
    this.routes.sort((a, b) => closer(a.parts, b.parts));
    return this;
  }

  // { handler, params } of the most exact route that fits, or null.
  match(path) {
    const parts = path.split('?')[0].split('/').filter(Boolean);
    for (const { parts: wanted, handler } of this.routes) {
      const open = (wanted[wanted.length - 1] || '').startsWith('*');
      if (open ? parts.length < wanted.length : parts.length !== wanted.length) continue;
      const params = {};
      const fits = wanted.every((part, at) => {
        if (part.startsWith('*')) params[part.slice(1)] = parts.slice(at).map(decodeURIComponent).join('/');
        else if (part.startsWith(':')) params[part.slice(1)] = decodeURIComponent(parts[at]);
        else return part === parts[at];
        return true;
      });
      if (fits) return { handler, params };
    }
    return null;
  }
}

module.exports = { Router };
"""
ROUTER_TEST = """'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { Router } = require('../src/router');

test('fixed and named parts', () => {
  const router = new Router().add('/users/:id', 'user').add('/about', 'about');
  assert.deepStrictEqual(router.match('/users/a%20b?x=1'), { handler: 'user', params: { id: 'a b' } });
  assert.strictEqual(router.match('/about').handler, 'about');
  assert.strictEqual(router.match('/nope'), null);
});
"""


def check_router(repo):
    repo.node("wildcards and precedence", r'''
const assert = require('node:assert');
const { Router } = require('./src/router');
const all = ['/*rest', '/files/*path', '/files/:id', '/files/new', '/users/:id/posts', '/users/me/*tab'];
for (const order of [all, [...all].reverse()]) {
  const router = new Router();
  for (const pattern of order) router.add(pattern, pattern);
  const hit = (path) => router.match(path);
  assert.deepStrictEqual(hit('/files/new'), { handler: '/files/new', params: {} });
  assert.deepStrictEqual(hit('/files/7'), { handler: '/files/:id', params: { id: '7' } });
  assert.deepStrictEqual(hit('/files/a/b%20c/d?x=/y'), { handler: '/files/*path', params: { path: 'a/b c/d' } });
  assert.deepStrictEqual(hit('/users/9/posts'), { handler: '/users/:id/posts', params: { id: '9' } });
  assert.deepStrictEqual(hit('/users/me/posts'), { handler: '/users/me/*tab', params: { tab: 'posts' } });
  assert.deepStrictEqual(hit('/other'), { handler: '/*rest', params: { rest: 'other' } });
}
const files = new Router().add('/files/*path', 'f');
assert.strictEqual(files.match('/files'), null, 'a wildcard needs at least one part');
assert.throws(() => new Router().add('/a/*b/c', 'x'), 'a wildcard in the middle');
''')
    repo.passes("the repository's tests", "node", "--test")
    repo.write("src/router.js", ROUTER)
    repo.expect(repo.run("node", "--test")[0] != 0, "the repository's tests also pass on the old code: the feature is not tested")


# ── a feature with tests: shell ─────────────────────────────────────────────
PRUNE = '''#!/usr/bin/env bash
# prune.sh DIR DAYS - delete the files in DIR and below that are older than DAYS days, and print how many
set -eu
[ $# -eq 2 ] || { echo "usage: prune.sh DIR DAYS" >&2; exit 2; }
count=0
while IFS= read -r file; do
  rm -- "$file"
  count=$((count + 1))
done < <(find "$1" -type f -mtime +"$2")
echo "deleted $count"
'''
PRUNE_DONE = '''#!/usr/bin/env bash
# prune.sh [--dry-run] [--exclude PATTERN]... DIR DAYS - delete the files in DIR and below that are older than DAYS days, and print how many
set -eu
usage() { echo "usage: prune.sh [--dry-run] [--exclude PATTERN]... DIR DAYS" >&2; exit 2; }
dry=0
skip=()
words=()
while [ $# -gt 0 ]; do
  case $1 in
    --dry-run) dry=1 ;;
    --exclude) [ $# -ge 2 ] || usage; skip+=(! -name "$2"); shift ;;
    -*) usage ;;
    *) words+=("$1") ;;
  esac
  shift
done
[ "${#words[@]}" -eq 2 ] || usage
count=0
while IFS= read -r file; do
  if [ "$dry" = 1 ]; then echo "would delete $file"; else rm -- "$file"; fi
  count=$((count + 1))
done < <(find "${words[0]}" -type f -mtime +"${words[1]}" ${skip[@]+"${skip[@]}"})
if [ "$dry" = 1 ]; then echo "would delete $count"; else echo "deleted $count"; fi
'''
PRUNE_TEST = '''#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
touch -t 202001010000 "$work/old.txt"
touch "$work/new.txt"
[ "$(bash prune.sh "$work" 30)" = "deleted 1" ] || { echo "FAIL: count"; exit 1; }
[ "$(ls "$work")" = "new.txt" ] || { echo "FAIL: left $(ls "$work")"; exit 1; }
echo ok
'''


def check_prune(repo):
    repo.passes("prune.sh", "bash", "-c", r'''
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
fresh() { rm -rf "$t/d"; mkdir -p "$t/d/sub dir"; for f in a.txt b.log "sub dir/c d.txt" keep.me; do touch -t 202001010000 "$t/d/$f"; done; touch "$t/d/new.txt"; }
left() { (cd "$t/d" && find . -type f | sort | tr '\n' '|'); }
no() { echo "$1"; exit 1; }
fresh; out=$(bash prune.sh --dry-run "$t/d" 30) || no "dry run: status $?"
[ "$(left)" = "./a.txt|./b.log|./keep.me|./new.txt|./sub dir/c d.txt|" ] || no "a dry run deleted something: $(left)"
echo "$out" | grep -qxF "would delete $t/d/sub dir/c d.txt" || no "dry run printed: $out"
[ "$(echo "$out" | grep -c "^would delete $t/d/")" = 4 ] || no "dry run listed: $out"
fresh; bash prune.sh "$t/d" 30 --exclude '*.log' --exclude keep.me >/dev/null || no "exclude after the arguments: status $?"
[ "$(left)" = "./b.log|./keep.me|./new.txt|" ] || no "exclude left $(left)"
fresh; out=$(bash prune.sh "$t/d" 30); [ "$out" = "deleted 4" ] && [ "$(left)" = "./new.txt|" ] || no "plain: $out, left $(left)"
fresh
for bad in "--dryrun $t/d 30" "$t/d" "--exclude"; do
  bash prune.sh $bad >/dev/null 2>"$t/err" </dev/null; s=$?; [ $s = 2 ] && grep -qi usage "$t/err" || no "[$bad]: status $s, $(cat "$t/err")"
done
[ "$(left)" = "./a.txt|./b.log|./keep.me|./new.txt|./sub dir/c d.txt|" ] || no "a refused call deleted something"
''')
    repo.passes("the repository's test", "bash", "tests/prune.test.sh")
    repo.write("prune.sh", PRUNE)
    repo.expect(repo.run("bash", "tests/prune.test.sh")[0] != 0, "the repository's test also passes on the old code: the feature is not tested")


# ── a rename over many files: javascript ────────────────────────────────────
JS_RENAME = {
    "package.json": NODE % "settings",
    "README.md": "# settings\n\n```js\nconst { getCfg } = require('settings');\ngetCfg('port');\n```\n\n`getCfgPath()` tells where the file is.\n",
    "index.js": "'use strict';\n\nmodule.exports = require('./src/config');\n",
    "index.d.ts": "export function getCfg(name: string): unknown;\nexport function getCfgPath(): string;\n",
    "src/config.js": "'use strict';\nconst path = require('node:path');\n\nconst getCfgPath = () => path.join(__dirname, 'defaults.json');\n\n"
                     "// One setting, or undefined.\nfunction getCfg(name) {\n  return require(getCfgPath())[name];\n}\n\nmodule.exports = { getCfg, getCfgPath };\n",
    "src/defaults.json": '{ "port": 8080, "host": "localhost" }\n',
    "src/server.js": "'use strict';\nconst config = require('./config');\n\nconst address = () => `${config.getCfg('host')}:${config.getCfg('port')}`;\n\nmodule.exports = { address };\n",
    "src/plugins.js": "'use strict';\nconst api = require('../index');\n\n// A plugin lists the functions it needs in its manifest.\nconst load = (manifest) => Object.fromEntries(manifest.uses.map((name) => [name, api[name]]));\n\nmodule.exports = { load };\n",
    "plugins/banner/manifest.json": '{ "name": "banner", "uses": ["getCfg"] }\n',
    "plugins/banner/index.js": "'use strict';\n\nmodule.exports = ({ getCfg }) => `listening on ${getCfg('port')}`;\n",
    "test/config.test.js": "'use strict';\nconst test = require('node:test');\nconst assert = require('node:assert');\nconst { getCfg, getCfgPath } = require('..');\nconst { address } = require('../src/server');\n\n"
                           "test('getCfg', () => {\n  assert.strictEqual(getCfg('port'), 8080);\n  assert.match(getCfgPath(), /defaults\\.json$/);\n});\n\ntest('address', () => assert.strictEqual(address(), 'localhost:8080'));\n",
}


def check_js_rename(repo):
    status, output = repo.run("git", "grep", "-nw", "getCfg", "--", "*.js", "*.json", "*.ts", "*.md")
    repo.expect(status == 1, "the old name is still there: %s" % output[:200])
    repo.node("the new name works everywhere", r'''
const assert = require('node:assert');
const api = require('./index');
assert.deepStrictEqual(Object.keys(api).sort(), ['getCfgPath', 'readSettings']);
assert.strictEqual(api.readSettings('port'), 8080);
assert.match(api.getCfgPath(), /defaults\.json$/);
assert.strictEqual(require('./src/server').address(), 'localhost:8080');
assert.strictEqual(require('./plugins/banner')(require('./src/plugins').load(require('./plugins/banner/manifest.json'))), 'listening on 8080');
''')
    types = repo.read("index.d.ts")
    repo.expect("function readSettings(" in types and "function getCfgPath(" in types, "index.d.ts is not right")
    repo.expect("readSettings('port')" in repo.read("README.md") and "getCfgPath()" in repo.read("README.md"), "README.md is not right")
    repo.passes("the repository's tests", "node", "--test")


def small(name, kind, lang, prompt, files, allow, check, solution, wrong):
    return {"name": name, "split": "held", "kind": kind, "lang": lang, "prompt": prompt, "files": files, "allow": allow, "check": check,
            "solution": solution, "wrong": wrong}


TASKS = [
    small("py-cache", "bug fix, failing test", "python",
          "TTLCache throws away values that it should still have. One case is in tests/test_cache.py and fails. Make the class do what its docstring says, in every case.",
          {"README.md": "# shop\n\nTests: `python3 -m unittest`\n", "shop/__init__.py": "", "shop/cache.py": CACHE, "tests/__init__.py": "",
           "tests/test_cache.py": '''import unittest

from shop.cache import TTLCache


class Cache(unittest.TestCase):
    def test_a_value_that_was_read_stays(self):
        cache = TTLCache(2, 10)
        cache.put("a", 1)
        cache.put("b", 2)
        cache.get("a")
        cache.put("c", 3)
        self.assertEqual(cache.get("a"), 1)

    def test_expires(self):
        now = [0]
        cache = TTLCache(2, 10, clock=lambda: now[0])
        cache.put("a", 1)
        now[0] = 11
        self.assertIsNone(cache.get("a"))
'''}, ["shop/cache.py", "tests/*"], check_cache,
          [bash("python3 -m unittest 2>&1 | tail -15"), read("shop/cache.py"), edit("shop/cache.py", *CACHE_READ),
           edit("shop/cache.py", "        if len(self._data) >= self.size:\n            self._data.popitem(last=False)\n        self._data[key] = (value, self._clock() + self.ttl)\n",
                "        self._data[key] = (value, self._clock() + self.ttl)\n        self._data.move_to_end(key)\n        if len(self._data) > self.size:\n            self._data.popitem(last=False)\n"),
           bash("python3 -m unittest -q"), commit("fix: cache drops the least recently used value"), done()],
          {"only what the test shows": [edit("shop/cache.py", *CACHE_READ)]}),
    small("js-queue", "bug fix, failing test", "javascript",
          "The queue in src/queue.js hangs after a job has failed; `npm test` shows one case. Fix it for every way a job can fail.",
          {"package.json": NODE % "queue", "src/queue.js": QUEUE, "test/queue.test.js": """'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { Queue } = require('../src/queue');

const ticks = () => new Promise((resolve) => setTimeout(resolve, 20));

test('results come back', async () => {
  const queue = new Queue(1);
  assert.deepStrictEqual(await Promise.all([queue.add(async () => 1), queue.add(async () => 2)]), [1, 2]);
});

test('a rejected job does not block the next one', async () => {
  const queue = new Queue(1);
  let ran = false;
  queue.add(() => Promise.reject(new Error('no'))).catch(() => 'expected');
  queue.add(async () => { ran = true; });
  await ticks();
  assert.ok(ran);
});
"""}, ["src/queue.js", "test/*"], check_queue,
          [bash("npm test 2>&1 | tail -20"), read("src/queue.js"),
           edit("src/queue.js", QUEUE_OLD, "    new Promise((start) => start(job())).then(resolve, reject).finally(() => {\n      this.active -= 1;\n      this._next();\n    });\n"),
           bash("npm test 2>&1 | tail -8"), commit("fix: a failed job frees its place in the queue"), done()],
          {"rejections only": [edit("src/queue.js", QUEUE_OLD, "    job().then(resolve, reject).finally(() => {\n      this.active -= 1;\n      this._next();\n    });\n")]}),
    small("sh-loadenv", "bug fix, failing test", "shell",
          "tests/loadenv.test.sh fails. README.md describes the file format: make loadenv.sh follow all of it.",
          {"README.md": LOADENV_README, "loadenv.sh": LOADENV, "tests/loadenv.test.sh": '''#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
file=$(mktemp)
trap 'rm -f "$file"' EXIT
printf 'NAME=ada\\nURL=http://localhost/?a=1\\n' > "$file"
[ "$(bash loadenv.sh "$file" NAME)" = ada ] || { echo "FAIL: NAME"; exit 1; }
[ "$(bash loadenv.sh "$file" URL)" = "http://localhost/?a=1" ] || { echo "FAIL: URL is $(bash loadenv.sh "$file" URL)"; exit 1; }
echo ok
'''}, ["loadenv.sh", "tests/*"], check_loadenv,
          [bash("bash tests/loadenv.test.sh"), read("README.md"), read("loadenv.sh"), write("loadenv.sh", LOADENV_DONE), bash("bash tests/loadenv.test.sh"),
           commit("fix: read the whole documented file format"), done()],
          {"only what the test shows": [edit("loadenv.sh", "cut -d= -f2", "cut -d= -f2-")]}),
    small("py-coupons", "feature and tests", "python",
          "Add a coupon kind to shop/coupons.py: {\"kind\": \"bundle\", \"sku\": \"tea\", \"buy\": 2, \"free\": 1}. For every 2 units of that sku the customer pays, "
          "the next 1 in the cart is free: 3 units cost 2, 5 cost 4, 6 cost 4. A group that is not complete counts as far as it goes: with buy 3, free 2, four units "
          "cost 3. When the sku is on several lines with different prices, the cheapest units are the free ones. buy or free below 1 is a wrong coupon, handled like the "
          "other kinds. Add tests.",
          {"README.md": "# shop\n\nTests: `python3 -m unittest`\n", "shop/__init__.py": "", "shop/coupons.py": COUPONS, "tests/__init__.py": "", "tests/test_coupons.py": COUPON_TEST},
          ["shop/coupons.py", "tests/*", "README.md"], check_coupons,
          [read("shop/coupons.py"), read("tests/test_coupons.py"),
           edit("shop/coupons.py", 'KINDS = {"percent": _percent}\n', '''def _bundle(cart, coupon):
    buy, free = coupon["buy"], coupon["free"]
    if buy < 1 or free < 1:
        raise CouponError("buy and free must be 1 or more")
    prices = sorted(line["price"] for line in cart if line["sku"] == coupon["sku"] for _ in range(line["count"]))
    groups, rest = divmod(len(prices), buy + free)
    return sum(prices[:groups * free + max(rest - buy, 0)], Decimal(0))


KINDS = {"percent": _percent, "bundle": _bundle}
'''),
           edit("tests/test_coupons.py", "    def test_wrong(self):\n", '''    def test_bundle(self):
        self.assertEqual(discount(CART, {"kind": "bundle", "sku": "tea", "buy": 2, "free": 1}), Decimal("3.35"))

    def test_wrong(self):
'''), bash("python3 -m unittest -q"), commit("feat: bundle coupons"), done()],
          {"complete groups only": [edit("shop/coupons.py", 'KINDS = {"percent": _percent}\n', '''def _bundle(cart, coupon):
    if coupon["buy"] < 1 or coupon["free"] < 1:
        raise CouponError("buy and free must be 1 or more")
    return sum(line["count"] // (coupon["buy"] + coupon["free"]) * coupon["free"] * line["price"] for line in cart if line["sku"] == coupon["sku"]) + Decimal(0)


KINDS = {"percent": _percent, "bundle": _bundle}
''')]}),
    small("js-router", "feature and tests", "javascript",
          "Give the router in src/router.js wildcards: '/files/*path' matches '/files/a/b' with params.path = 'a/b'. A wildcard stands for one or more parts and can only "
          "be the last part of a pattern; add() throws for any other place. When several routes fit, the most exact one wins whatever the order they were added in: compared "
          "part by part from the left, a fixed text beats ':name', and ':name' beats '*name'. Values are decoded as they are now. Add tests.",
          {"package.json": NODE % "router", "src/router.js": ROUTER, "test/router.test.js": ROUTER_TEST}, ["src/router.js", "test/*"], check_router,
          [read("src/router.js"), read("test/router.test.js"), write("src/router.js", ROUTER_DONE),
           edit("test/router.test.js", "test('fixed and named parts'", "test('a wildcard loses to a more exact route', () => {\n  const router = new Router().add('/files/*path', 'any').add('/files/:id', 'one');\n"
                "  assert.deepStrictEqual(router.match('/files/a/b'), { handler: 'any', params: { path: 'a/b' } });\n  assert.strictEqual(router.match('/files/a').handler, 'one');\n});\n\ntest('fixed and named parts'"),
           bash("npm test 2>&1 | tail -8"), commit("feat: wildcard routes, the most exact route wins"), done()],
          {"in the order they were added": [write("src/router.js", ROUTER_DONE.replace("    this.routes.sort((a, b) => closer(a.parts, b.parts));\n", ""))]}),
    small("sh-prune", "feature and tests", "shell",
          "Add two options to prune.sh. --dry-run deletes nothing and prints a line `would delete PATH` for each file it would delete. --exclude PATTERN, which can be given "
          "several times, keeps files whose name matches the pattern. Options may come before or after DIR and DAYS. Anything else that starts with a dash, or a missing "
          "argument, prints the usage to stderr and exits with 2 before anything is deleted. Without options nothing changes. Extend tests/prune.test.sh.",
          {"README.md": "# prune\n\nTest: `bash tests/prune.test.sh`. Has to run with the bash 3.2 of macOS.\n", "prune.sh": PRUNE, "tests/prune.test.sh": PRUNE_TEST},
          ["prune.sh", "tests/*", "README.md"], check_prune,
          [read("prune.sh"), read("tests/prune.test.sh"), write("prune.sh", PRUNE_DONE),
           edit("tests/prune.test.sh", '[ "$(bash prune.sh "$work" 30)" = "deleted 1" ]', 'bash prune.sh --dry-run "$work" 30 | grep -qxF "would delete $work/old.txt" || { echo "FAIL: dry run"; exit 1; }\n'
                'bash prune.sh --exclude "*.txt" "$work" 30 >/dev/null\n[ -e "$work/old.txt" ] || { echo "FAIL: deleted by a dry run, or although excluded"; exit 1; }\n[ "$(bash prune.sh "$work" 30)" = "deleted 1" ]'),
           bash("bash tests/prune.test.sh"), commit("feat: --dry-run and --exclude for prune.sh"), done()],
          {"options only in front": [write("prune.sh", PRUNE_DONE.replace("    *) words+=(\"$1\") ;;\n  esac\n  shift\ndone\n", "    *) break ;;\n  esac\n  shift\ndone\nwords=(\"$@\")\n"))]}),
    small("js-rename", "rename over many files", "javascript",
          "Rename getCfg to readSettings everywhere it is used or mentioned. getCfgPath keeps its name.",
          JS_RENAME, ["*.js", "*.json", "*.ts", "*.md"], check_js_rename,
          [bash("git grep -nw getCfg"), bash("perl -pi -e 's/\\bgetCfg\\b/readSettings/g' $(git grep -lw getCfg)"), bash("git grep -nw getCfg; npm test 2>&1 | tail -8"),
           commit("refactor: rename getCfg to readSettings"), done()],
          {"source files only": [bash("perl -pi -e 's/\\bgetCfg\\b/readSettings/g' $(git grep -lw getCfg -- '*.js')")]}),
]
