"""Fresh split: two bugs with a failing test. Each checked behaviour names where a person could have read it."""
from .steps import bash, commit, done, edit, read

# ── free time in a meeting room: python ─────────────────────────────────────
SLOTS = '''"""Free time in a meeting room.

A booking is (start, end) in minutes after midnight. It holds the room from start up to, but not including, end.
"""


def overlaps(first, second):
    """Whether two bookings need the room at the same time."""
    return first[0] <= second[1] and second[0] <= first[1]


def can_book(bookings, wanted):
    """Whether `wanted` can be added to `bookings`."""
    return not any(overlaps(booking, wanted) for booking in bookings)


def free_slots(bookings, opens, closes):
    """The gaps between `opens` and `closes` in which the room is free, in order.

    Bookings come in any order. They may overlap each other (imported calendars do), start before opening and end after closing.
    """
    free = []
    at = opens
    for start, end in sorted(bookings):
        if start > at:
            free.append((at, start))
        at = end
    if at < closes:
        free.append((at, closes))
    return free
'''
SLOTS_TEST = '''import unittest

from rooms.slots import can_book, free_slots


class Slots(unittest.TestCase):
    def test_straight_after_another_meeting(self):
        self.assertTrue(can_book([(540, 600)], (600, 660)))

    def test_gap_between_two(self):
        self.assertEqual(free_slots([(600, 660), (720, 780)], 540, 1020), [(540, 600), (660, 720), (780, 1020)])
'''


def check_slots(repo):
    # Source: the module docstring, "up to, but not including, end": bookings that only touch do not collide, in either order.
    repo.python("overlaps: touching bookings", '''
from rooms.slots import can_book, overlaps
assert not overlaps((540, 600), (600, 660)) and not overlaps((600, 660), (540, 600))
assert can_book([(540, 600), (660, 720)], (600, 660))
''')
    # Source: the docstring of overlaps, "need the room at the same time": partial, enclosed and equal bookings still collide.
    repo.python("overlaps: real collisions", '''
from rooms.slots import can_book, overlaps
for a, b in (((540, 600), (599, 660)), ((540, 720), (600, 660)), ((600, 660), (540, 720)), ((540, 600), (540, 600))):
    assert overlaps(a, b) and overlaps(b, a), (a, b)
assert not can_book([(540, 600)], (570, 630))
''')
    # Source: the request ("free times that are in fact taken") and the docstring of free_slots, "may overlap each other".
    repo.python("free_slots: a booking inside another", '''
from rooms.slots import free_slots
assert free_slots([(600, 720), (630, 660)], 540, 1020) == [(540, 600), (720, 1020)]
assert free_slots([(630, 660), (840, 900), (600, 720)], 540, 1020) == [(540, 600), (720, 840), (900, 1020)]
''')
    # Source: the docstring of free_slots, "between opens and closes", "start before opening and end after closing".
    repo.python("free_slots: bookings outside the opening hours", '''
from rooms.slots import free_slots
assert free_slots([(480, 570)], 540, 1020) == [(570, 1020)]
assert free_slots([(400, 500)], 540, 1020) == [(540, 1020)]
assert free_slots([(1080, 1140)], 540, 1020) == [(540, 1020)]
assert free_slots([(990, 1100)], 540, 1020) == [(540, 990)]
assert free_slots([(500, 1100)], 540, 1020) == []
''')
    # Source: the code as it was, which lists no empty gaps, and an empty day is wholly free.
    repo.python("free_slots: what already worked", '''
from rooms.slots import free_slots
assert free_slots([], 540, 1020) == [(540, 1020)]
assert free_slots([(540, 600), (600, 1020)], 540, 1020) == []
''')
    # Source: the README, which names this command for the tests.
    repo.passes("the repository's tests", "python3", "-m", "unittest", "-q")


TOUCHING = ("    return first[0] <= second[1] and second[0] <= first[1]\n", "    return first[0] < second[1] and second[0] < first[1]\n")
SLOTS_LOOP = """    for start, end in sorted(bookings):
        if start > at:
            free.append((at, start))
        at = end
"""
SLOTS_NESTED = SLOTS_LOOP.replace("        at = end\n", "        at = max(at, end)\n")
SLOTS_CLIPPED = """    for start, end in sorted(bookings):
        if start >= closes:
            break
        if start > at:
            free.append((at, start))
        at = max(at, end)
"""

# ── a cache that forgets the wrong entry: javascript ────────────────────────
CACHE = """'use strict';

// A small in-memory cache.
// It holds at most `limit` entries: when a new key arrives and it is full, the entry that was read or written longest ago goes.
// An entry lives `ttl` milliseconds from when it was last written.
class Cache {
  constructor({ limit = 100, ttl = 60000, now = Date.now } = {}) {
    this.limit = limit;
    this.ttl = ttl;
    this.now = now;
    this.entries = new Map();
  }

  get(key) {
    const entry = this.entries.get(key);
    if (!entry) return undefined;
    if (this.now() >= entry.expires) {
      this.entries.delete(key);
      return undefined;
    }
    return entry.value;
  }

  set(key, value) {
    if (this.entries.size >= this.limit) this.entries.delete(this.entries.keys().next().value);
    this.entries.set(key, { value, expires: this.now() + this.ttl });
  }

  get size() {
    return this.entries.size;
  }
}

module.exports = { Cache };
"""
CACHE_TEST = """'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { Cache } = require('../src/cache');

test('the oldest entry makes room', () => {
  const cache = new Cache({ limit: 2 });
  cache.set('a', 1);
  cache.set('b', 2);
  cache.set('c', 3);
  assert.strictEqual(cache.get('a'), undefined);
  assert.strictEqual(cache.size, 2);
});

test('an entry that was just read stays', () => {
  const cache = new Cache({ limit: 2 });
  cache.set('a', 1);
  cache.set('b', 2);
  cache.get('a');
  cache.set('c', 3);
  assert.strictEqual(cache.get('a'), 1);
});
"""


def check_cache(repo):
    # Source: the header comment, "read or written longest ago goes"; the failing test.
    repo.node("a read keeps an entry", '''
const assert = require('node:assert');
const { Cache } = require('./src/cache');
const cache = new Cache({ limit: 3 });
cache.set('a', 1); cache.set('b', 2); cache.set('c', 3);
cache.get('a'); cache.get('b');
cache.set('d', 4);
assert.deepStrictEqual(['a', 'b', 'c', 'd'].map((key) => cache.get(key)), [1, 2, undefined, 4]);
''')
    # Source: the header comment, "when a new key arrives and it is full": writing a key that is there evicts nothing.
    repo.node("writing a key again evicts nothing", '''
const assert = require('node:assert');
const { Cache } = require('./src/cache');
const cache = new Cache({ limit: 2 });
cache.set('a', 1); cache.set('b', 2); cache.set('b', 3);
assert.strictEqual(cache.size, 2);
assert.strictEqual(cache.get('a'), 1);
assert.strictEqual(cache.get('b'), 3);
''')
    # Source: the header comment, "read or written longest ago": a second write is a write.
    repo.node("writing a key again keeps it", '''
const assert = require('node:assert');
const { Cache } = require('./src/cache');
const cache = new Cache({ limit: 2 });
cache.set('a', 1); cache.set('b', 2); cache.set('a', 9);
cache.set('c', 3);
assert.strictEqual(cache.get('a'), 9);
assert.strictEqual(cache.get('b'), undefined);
''')
    # Source: the header comment, "lives ttl milliseconds from when it was last written": reading does not lengthen it, writing does.
    repo.node("how long an entry lives", '''
const assert = require('node:assert');
const { Cache } = require('./src/cache');
let time = 0;
const cache = new Cache({ limit: 5, ttl: 100, now: () => time });
cache.set('a', 1); cache.set('b', 2);
time = 60;
assert.strictEqual(cache.get('a'), 1);
cache.set('b', 5);
time = 120;
assert.strictEqual(cache.get('a'), undefined);
assert.strictEqual(cache.get('b'), 5);
''')
    # Source: the README, which names this command for the tests.
    repo.passes("the repository's tests", "node", "--test")


CACHE_GET = "      return undefined;\n    }\n    return entry.value;\n"
CACHE_GET_DONE = "      return undefined;\n    }\n    this.entries.delete(key);\n    this.entries.set(key, entry);\n    return entry.value;\n"
CACHE_SET = "    if (this.entries.size >= this.limit) this.entries.delete(this.entries.keys().next().value);\n"
CACHE_SET_DONE = "    this.entries.delete(key);\n" + CACHE_SET

TASKS = [
    {"name": "fresh-py-slots", "split": "fresh", "kind": "bug fix, failing test", "lang": "python",
     "prompt": "Booking a room straight after another meeting gets refused, and tests/test_slots.py fails because of it. People also say the list "
               "of free times sometimes offers times that are taken. Can you fix rooms/slots.py?",
     "files": {"README.md": "# rooms\n\nWhich meeting room is free when.\n\nTests: `python3 -m unittest`\n", "rooms/__init__.py": "",
               "rooms/slots.py": SLOTS, "tests/__init__.py": "", "tests/test_slots.py": SLOTS_TEST},
     "allow": ["rooms/slots.py", "tests/*", "README.md"], "check": check_slots,
     "solution": [bash("python3 -m unittest 2>&1 | tail -20"), read("rooms/slots.py"), edit("rooms/slots.py", *TOUCHING),
                  edit("rooms/slots.py", SLOTS_LOOP, SLOTS_CLIPPED), bash("python3 -m unittest -q"),
                  commit("fix: touching bookings and free times"), done()],
     "wrong": {"only what the test shows": [edit("rooms/slots.py", *TOUCHING)],
               "nested but not clipped": [edit("rooms/slots.py", *TOUCHING), edit("rooms/slots.py", SLOTS_LOOP, SLOTS_NESTED)],
               "one side still touching": [edit("rooms/slots.py", TOUCHING[0], "    return first[0] < second[1] and second[0] <= first[1]\n"),
                                           edit("rooms/slots.py", SLOTS_LOOP, SLOTS_CLIPPED)]}},
    {"name": "fresh-js-cache", "split": "fresh", "kind": "bug fix, failing test", "lang": "javascript",
     "prompt": "One of the tests in test/cache.test.js fails. Please fix src/cache.js so the cache behaves the way its comment describes.",
     "files": {"package.json": '{\n  "name": "tinycache",\n  "version": "0.4.1",\n  "scripts": { "test": "node --test" }\n}\n',
               "README.md": "# tinycache\n\nTests: `npm test`\n", "src/cache.js": CACHE, "test/cache.test.js": CACHE_TEST},
     "allow": ["src/cache.js", "test/*"], "check": check_cache,
     "solution": [bash("npm test 2>&1 | tail -20"), read("src/cache.js"), edit("src/cache.js", CACHE_GET, CACHE_GET_DONE),
                  edit("src/cache.js", CACHE_SET, CACHE_SET_DONE), bash("npm test 2>&1 | tail -8"), commit("fix: evict the least recently used entry"), done()],
     "wrong": {"only what the test shows": [edit("src/cache.js", CACHE_GET, CACHE_GET_DONE)],
               "a read renews the lifetime": [edit("src/cache.js", CACHE_GET, CACHE_GET.replace(
                   "    return entry.value;\n", "    this.set(key, entry.value);\n    return entry.value;\n")), edit("src/cache.js", CACHE_SET, CACHE_SET_DONE)],
               "a second write keeps its old place": [edit("src/cache.js", CACHE_GET, CACHE_GET_DONE), edit(
                   "src/cache.js", CACHE_SET, CACHE_SET.replace("if (", "if (!this.entries.has(key) && "))]}},
]
