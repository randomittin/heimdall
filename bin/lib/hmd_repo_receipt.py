#!/usr/bin/env python3
r"""hmd_repo_receipt -- the ONE definition of a repo-checks receipt: what `heimdall-repo-checks run` writes and what the push gate
(`heimdall-repo-checks status`, called by bin/heimdall-precheck-bash) accepts.

Before this file the writer and the checker each spelled out the receipt's fields on their own (two jq programs in one script), so a
field could be renamed, retyped or reformatted on one side and still pass review. Now there is a single table of fields, with a type
test and a plain-English "what it must be" for each, and BOTH sides go through it:
  build_receipt()   `run` builds the receipt here and refuses to write one the checker would reject on shape
  verify_receipt()  `status` checks shape first (the very same table), then the bindings, then the verdict
  facts()           the commit-side facts both bind to (HEAD, HEAD's tree, the declaration AS COMMITTED), read from git objects
  DECLARATION, RECEIPT  the two paths, also what bin/lib/hmd_push_target.py looks for when it classifies a repository
test/heimdall-push-gate-per-repo.test.sh walks FIELD_NAMES and CHECK_FIELD_NAMES from here: a receipt written by `run` must pass the
gate, and every field mutated on its own (deleted, retyped, given a wrong value or a malformed one) must fail it.

THE RECEIPT, exactly these fields (a receipt with another one is refused):
  schema       the number 1
  head_sha     the full object id of HEAD (40 lowercase hex digits; 64 in a sha256 repository)
  tree_sha     the full object id of HEAD's tree
  decl_sha256  the sha256 (64 lowercase hex digits) of repo-checks.json AS COMMITTED at HEAD
  dirty        true or false: whether tracked files had uncommitted changes before or after the run, or the declaration on disk was
               not the committed one
  exit_code    an integer, 0 only when every check exited 0
  finished_at  a UTC timestamp, 2026-10-13T12:00:00Z
  checks       a non-empty list of {name, cmd, exit_code, secs}

THE DECLARATION a repository commits is {"schema":1,"checks":[{"name","cmd"}, ...]}: at least one check, names unique. A managed repo (not
heimdall's own) declares two, `lint` and `use-cases` (skills/heimdall/references/use-case-tests.md), and a `use-cases` check whose command runs a
WHOLE test suite -- a bare pytest, npm test, go test ./..., mvn test, cargo test, with no path, marker or filter after the runner -- makes the
declaration invalid: the generic suite the use-case rule replaces would satisfy the gate. Other checks stay allowed (existing repos declare more);
declaration_warnings() names the ones that sweep a whole suite.

A COOPERATING-AGENT CONTROL, NOT A SECURITY BOUNDARY. Like heimdall's own .heimdall/receipts/last-sweep.json this is a plain local file:
the three bindings (commit, tree, committed declaration) catch a receipt that is stale, copied from another checkout or commit, left
over from other checks, or written by hand without them. Anyone who can write the file can also write all three values correctly, so
it does not stop a local adversary; the native hook of the repository and CI stay the backstop.

Python 3.7+, standard library only.
"""
import hashlib
import os
import re
import shlex
import stat
import subprocess

DECLARATION = ".heimdall/repo-checks.json"
RECEIPT = ".heimdall/receipts/repo-checks.json"
SCHEMA = 1
LINT, USE_CASES = "lint", "use-cases"   # the two checks a managed repo declares (use-case-tests.md); a check with any other name is an extra one
GIT_AMBIENT = ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE")  # a stray one in THIS process must not redirect git
REGULAR_MODES = (b"100644", b"100755")
MAX_BYTES = 1 << 20     # a receipt or a declaration over 1 MiB is not one: it is refused, never read whole into memory or handed to a parser
OID_RE = re.compile(r"[0-9a-f]{40}(?:[0-9a-f]{24})?")
SHA256_RE = re.compile(r"[0-9a-f]{64}")
STAMP_RE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")


def _int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _seconds(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and 0 <= value < 10 ** 9


def _text(value):
    return isinstance(value, str) and value != ""


def _matching(pattern):
    return lambda value: isinstance(value, str) and pattern.fullmatch(value) is not None


# name, test, what the value must be -- the receipt's top level, in the order it is written
FIELDS = (
    ("schema", lambda v: _int(v) and v == SCHEMA, "the number 1"),
    ("head_sha", _matching(OID_RE), "the full object id of HEAD (40 lowercase hex digits, 64 in a sha256 repository)"),
    ("tree_sha", _matching(OID_RE), "the full object id of HEAD's tree (40 lowercase hex digits, 64 in a sha256 repository)"),
    ("decl_sha256", _matching(SHA256_RE), "the sha256 (64 lowercase hex digits) of the declaration, repo-checks.json"),
    ("dirty", lambda v: isinstance(v, bool), "true or false"),
    ("exit_code", _int, "an integer"),
    ("finished_at", _matching(STAMP_RE), "a UTC timestamp like 2026-10-13T12:00:00Z"),
    ("checks", lambda v: isinstance(v, list) and len(v) > 0, "a non-empty list of recorded checks"),
)
# name, test, what the value must be -- each entry of `checks`
CHECK_FIELDS = (
    ("name", _text, "a non-empty string"),
    ("cmd", _text, "a non-empty string"),
    ("exit_code", _int, "an integer"),
    ("secs", _seconds, "a number of seconds, 0 or more"),
)
FIELD_NAMES = tuple(name for name, _, _ in FIELDS)
CHECK_FIELD_NAMES = tuple(name for name, _, _ in CHECK_FIELDS)


def shape_problem(receipt):
    """The first thing wrong with a receipt's shape (a missing, mistyped or malformed field, an unknown one), or None."""
    if not isinstance(receipt, dict):
        return "the receipt is not a JSON object"
    for name, ok, what in FIELDS:
        if name not in receipt:
            return "%s is missing (it must be %s)" % (name, what)
        if not ok(receipt[name]):
            return "%s must be %s" % (name, what)
    unknown = sorted(set(receipt) - set(FIELD_NAMES))
    if unknown:
        return "unknown field(s) %s (the schema is exactly %s)" % (", ".join(unknown), ", ".join(FIELD_NAMES))
    for i, check in enumerate(receipt["checks"]):
        if not isinstance(check, dict):
            return "checks[%d] must be an object" % i
        for name, ok, what in CHECK_FIELDS:
            if name not in check:
                return "checks[%d].%s is missing (it must be %s)" % (i, name, what)
            if not ok(check[name]):
                return "checks[%d].%s must be %s" % (i, name, what)
        unknown = sorted(set(check) - set(CHECK_FIELD_NAMES))
        if unknown:
            return "checks[%d] has unknown field(s) %s (each is exactly %s)" % (i, ", ".join(unknown), ", ".join(CHECK_FIELD_NAMES))
    return None


# ── WHOLE-SUITE RUNNERS: what a `use-cases` check must not be ─────────────────────────────────────────────────────────────────────────────────────
# A managed repo gates on `lint` + `use-cases` (skills/heimdall/references/use-case-tests.md); the second runs the use-case scenarios and only those. A
# command that runs the language's whole suite (`pytest`, `npm test`, `go test ./...`, `mvn test`, `cargo test`, nothing after the runner that names a
# path, a marker or a filter) would let the generic sweep that rule replaces satisfy the gate. whole_suite() finds that shape and declaration_problem()
# refuses it. It reads the command the way a shell does (quotes, `;` `&&` `||` `|`, `cd`), judges only the runners it knows and lets everything else
# through: a policy check on a declaration, not a security boundary (a wrapper script can hide anything).
_ASSIGNMENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")
_LAUNCHERS = ("env", "time", "exec", "nohup", "npx", "bunx")    # words that only start the runner that follows them
_LAUNCHER_PAIRS = (("uv", "run"), ("poetry", "run"), ("pipenv", "run"), ("pdm", "run"), ("python", "-m"), ("python3", "-m"), ("pnpm", "exec"),
                   ("yarn", "exec"))
_RUNNER_NAMES = {"py.test": "pytest", "mvnw": "mvn", "gradlew": "gradle"}    # a program's file name, spelled as the table below has it
# the words that name a whole-suite runner -> (other words that still mean "everything", at least one of which must be there)
_WHOLE_SUITE = {
    ("pytest",): ((), ()),
    ("jest",): ((), ()),
    ("vitest",): (("run",), ()),
    ("npm", "test"): ((), ()),
    ("npm", "t"): ((), ()),
    ("npm", "run", "test"): ((), ()),
    ("yarn", "test"): ((), ()),
    ("pnpm", "test"): ((), ()),
    ("go", "test"): (("./...", "..."), ()),
    ("cargo", "test"): ((), ()),
    ("mvn",): (("clean", "test", "verify"), ("test", "verify")),
    ("gradle",): (("clean", "test", "check"), ("test", "check")),
}
# flags that select tests (-k EXPR, -m MARKER, --tests PATTERN, -Dtest=PATTERN, --test NAME, -run NAME, ...): with one of them it is not the whole suite
_PICKS_TESTS = frozenset(("-k", "-m", "-t", "-g", "-p", "-pl", "-run", "--grep", "--tests", "--test", "--lib", "--bin", "--bins", "--doc", "--example",
                          "--package", "--filter", "--lf", "--last-failed", "--pyargs", "--deselect", "--testPathPattern", "--testNamePattern",
                          "--runTestsByPath", "-Dtest", "-Dit.test", "-Dgroups"))


def _picks_tests(flag):
    name = flag.split("=", 1)[0]
    return name in _PICKS_TESTS or name[:2] in ("-k", "-m")     # -kEXPR and -mMARKER, the value glued on


def _runs_whole_suite(words):
    """True when one simple command (its words) is a known test runner with nothing after it that selects tests."""
    words = list(words)
    while words:
        if _ASSIGNMENT.match(words[0]) or words[0] in _LAUNCHERS:
            words = words[1:]
        elif tuple(words[:2]) in _LAUNCHER_PAIRS:
            words = words[2:]
        else:
            break
    if not words:
        return False
    program = os.path.basename(words[0])
    words = [_RUNNER_NAMES.get(program, program)] + words[1:]
    for runner, (also, needs) in _WHOLE_SUITE.items():
        if tuple(words[:len(runner)]) == runner:
            rest = words[len(runner):]
            plain = [w for w in rest if not w.startswith("-")]
            return (all(w in also for w in plain) and not any(_picks_tests(w) for w in rest if w.startswith("-"))
                    and (not needs or any(w in needs for w in plain)))
    return False


def _simple_commands(command):
    """The simple commands of a shell command line, each a list of words: cut at newlines and at ; & | ( ) < >, quotes and comments honoured, and the
    descriptor of a redirection (the 2 of 2>&1) dropped. ValueError for an unbalanced quote."""
    for line in command.splitlines():
        lexer = shlex.shlex(line, posix=True, punctuation_chars=True)
        lexer.whitespace_split = True
        simple = []
        for token in lexer:
            if token and all(ch in ";&|()<>" for ch in token):
                if token[0] in "<>" and simple and simple[-1].isdigit():
                    simple.pop()
                if simple:
                    yield simple
                simple = []
            else:
                simple.append(token)
        if simple:
            yield simple


def whole_suite(command):
    """True when `command` runs a language's entire test suite: some simple command in it is a known runner (pytest, npm test, go test ./..., mvn test,
    cargo test, ...) and nothing after the runner names a path, a marker or a filter. A `cd` ahead of it is a choice of directory (`cd tests/use_cases && pytest`
    runs what is in that directory), so what follows a `cd` is not judged. A command it cannot read (an unbalanced quote) is not judged either: bash refuses
    it, and the check goes red on its own."""
    chose_a_directory = False
    try:
        for simple in _simple_commands(command):
            if simple[0] in ("cd", "pushd"):
                chose_a_directory = True
            elif not chose_a_directory and _runs_whole_suite(simple):
                return True
    except ValueError:
        return False
    return False


def declaration_problem(declaration):
    """The first thing wrong with a parsed repo-checks.json, or None. It names at least one check; names are unique; a `use-cases` check does not run a
    whole test suite (see whole_suite)."""
    if not isinstance(declaration, dict) or not _int(declaration.get("schema")) or declaration.get("schema") != SCHEMA:
        return "it must be a JSON object with \"schema\": 1"
    checks = declaration.get("checks")
    if not isinstance(checks, list) or not checks:
        return "\"checks\" must be a non-empty list"
    names = []
    for i, check in enumerate(checks):
        if not isinstance(check, dict) or not _text(check.get("name")) or not _text(check.get("cmd")):
            return "checks[%d] must be an object with a non-empty \"name\" and \"cmd\"" % i
        names.append(check["name"])
        if check["name"] == USE_CASES and whole_suite(check["cmd"]):
            return ("checks[%d] is \"use-cases\" but its command runs a whole test suite (%s): it must run only the use-case scenarios, so name their "
                    "directory, marker or script (for example pytest tests/use_cases -q, npm run test:use-cases, go test ./usecases/...), or the generic "
                    "suite the use-case rule replaces would satisfy the gate (skills/heimdall/references/use-case-tests.md)" % (i, check["cmd"]))
    if len(set(names)) != len(names):
        return "check names must be unique"
    return None


def declaration_warnings(declaration):
    """What a VALID declaration may carry that the use-case rule discourages, one line each: an extra check (neither `lint` nor `use-cases`) that runs a
    whole test suite or heimdall's own `run-all` sweep. Existing repos declare more than the two checks, so this warns and never refuses."""
    return ["check \"%s\" runs a whole test suite (%s): a managed repo gates on lint plus use-case scenarios, so this puts back the full sweep that rule "
            "removes. It is allowed; consider dropping it (skills/heimdall/references/use-case-tests.md)" % (check["name"], check["cmd"])
            for check in declaration["checks"]
            if check["name"] not in (LINT, USE_CASES) and (whole_suite(check["cmd"]) or "run-all" in check["cmd"])]


def build_receipt(head_sha, tree_sha, decl_sha256, dirty, exit_code, finished_at, checks):
    """The receipt `run` writes. ValueError when it would not pass shape_problem: a writer cannot emit what the gate would refuse."""
    receipt = {"schema": SCHEMA, "head_sha": head_sha, "tree_sha": tree_sha, "decl_sha256": decl_sha256, "dirty": dirty,
               "exit_code": exit_code, "finished_at": finished_at, "checks": checks}
    problem = shape_problem(receipt)
    if problem:
        raise ValueError(problem)
    return receipt


def verify_receipt(receipt, head_sha, tree_sha, decl_sha256, declared):
    """(True, "") when `receipt` is green AND describes exactly this commit, tree and committed declaration; else (False, why).
    `declared` is the declaration's list of {name, cmd}. Order: shape, then the three bindings, then the verdict."""
    problem = shape_problem(receipt)
    if problem:
        return False, "the receipt is malformed: %s" % problem
    if receipt["head_sha"] != head_sha:
        return False, "STALE: the receipt is for %s, HEAD is %s (commits landed since the checks ran)" % (receipt["head_sha"][:12], head_sha[:12])
    if receipt["tree_sha"] != tree_sha:
        return False, ("the receipt's tree sha (%s) is not the tree of HEAD (%s), so it does not describe this commit's content"
                       % (receipt["tree_sha"][:12], tree_sha[:12]))
    if receipt["decl_sha256"] != decl_sha256:
        return False, ("the declaration changed since the receipt was written (the committed repo-checks.json has sha256 %s, the receipt is for %s)"
                       % (decl_sha256[:12], receipt["decl_sha256"][:12]))
    if receipt["dirty"]:
        return False, "the checks ran with uncommitted tracked changes (dirty is true), so the record does not describe the commit being pushed"
    failing = [c["name"] for c in receipt["checks"] if c["exit_code"] != 0]
    if failing:
        return False, "RED - check(s) failed: %s" % ", ".join(failing)
    if receipt["exit_code"] != 0:
        return False, "RED - the receipt does not record a clean run (exit_code is %d, not 0)" % receipt["exit_code"]
    recorded = [(c["name"], c["cmd"]) for c in receipt["checks"]]
    wanted = [(c["name"], c["cmd"]) for c in declared]
    if recorded != wanted:
        return False, ("the receipt records other checks than the declared ones (the declaration lists %d, the receipt names %d)"
                       % (len(wanted), len(recorded)))
    return True, ""


PUSHED_NONE = "-"       # a push that sends no commit (a deletion)
PUSHED_UNKNOWN = "?"    # a push whose source commits cannot be listed


def render_pushed(pushed):
    """The text the resolver gives the hook and the hook gives `status --pushes`: the full object ids of the commits a push names as its
    sources, comma separated; "-" when no commit travels; "?" when `pushed` is None (the commits cannot be listed)."""
    if pushed is None:
        return PUSHED_UNKNOWN
    return ",".join(pushed) if pushed else PUSHED_NONE


def parse_pushed(text):
    """render_pushed's inverse: a list of ids, or None for "?" and for anything that is not exactly its output (an empty argument, a
    malformed or abbreviated id): what cannot be read is not modelled."""
    if text == PUSHED_NONE:
        return []
    ids = text.split(",")
    return ids if all(OID_RE.fullmatch(i) for i in ids) else None


def verify_pushed(receipt, pushed):
    """(True, "") when every commit a push names as a source is the one commit `receipt` was recorded for; else (False, why). `pushed` is
    parse_pushed's answer: None means the commits cannot be listed (--all, --mirror, --tags, a wildcard, push configuration that picks the
    refs), and a receipt that attests ONE commit cannot cover them. Call it only on a receipt verify_receipt accepted."""
    if pushed is None:
        return False, ("this push names commits that cannot be tied to the receipt (--all, --mirror, --tags, a refspec with a wildcard, an "
                       "option this cannot read, or push configuration that picks the refs); a receipt attests one commit, so push one "
                       "named branch of it, for example: git push <remote> HEAD")
    for sha in pushed:
        if sha != receipt["head_sha"]:
            return False, ("the push carries %s but the receipt is for %s: a receipt attests the one commit it was recorded for, so every "
                           "commit a push names must be it. Push that commit, or record the checks at the commit you are pushing"
                           % (sha[:12], receipt["head_sha"][:12]))
    return True, ""


def git_env(extra):
    env = dict((k, v) for k, v in os.environ.items() if k not in GIT_AMBIENT)
    env.update(GIT_OPTIONAL_LOCKS="0", GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="")      # to read is not to fetch; git before 2.44 knows only the last one
    env.update(extra)
    return env


def run_git_bytes(args, cwd, env, timeout=30):
    """(exit status, stdout bytes) of git, or None when it cannot run at all (no git, no such directory, a timeout)."""
    try:
        done = subprocess.run(["git"] + args, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, timeout=timeout)
    except (OSError, subprocess.SubprocessError):
        return None
    return done.returncode, done.stdout


def run_git(args, cwd, env, timeout=30):
    """run_git_bytes with the output decoded."""
    got = run_git_bytes(args, cwd, env, timeout)
    return None if got is None else (got[0], got[1].decode("utf-8", "replace"))


class Unreadable(Exception):
    """HEAD, its tree or its declaration cannot be read from git."""


class Unsafe(Exception):
    """A path inside the repository that must not be trusted: a link, not the kind of file it should be, or too large."""


def read_inside(top, rel, limit=MAX_BYTES):
    """The bytes of <top>/<rel>, or None when it does not exist. Every component below `top` must be a real directory (the last, a regular file),
    never a link: a `.heimdall` or `receipts` pointing outside the repository would let another checkout's record stand in for this one. The file
    is opened ONCE, with O_NOFOLLOW, and checked on the descriptor it was opened as, so there is nothing to swap between a check and the read; more
    than `limit` bytes is Unsafe, never read."""
    parts, cur = rel.split("/"), top
    for i, part in enumerate(parts):
        cur = os.path.join(cur, part)
        try:
            info = os.lstat(cur)
        except FileNotFoundError:
            return None
        except OSError as exc:
            raise Unsafe("cannot inspect %s: %s" % (cur, exc))
        last = i == len(parts) - 1
        if stat.S_ISLNK(info.st_mode):
            raise Unsafe("%s is a link, and a link is never followed" % cur)
        if not (stat.S_ISREG(info.st_mode) if last else stat.S_ISDIR(info.st_mode)):
            raise Unsafe("%s is not a regular %s" % (cur, "file" if last else "directory"))
    try:
        fd = os.open(cur, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
    except OSError as exc:
        raise Unsafe("cannot open %s: %s" % (cur, exc))
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise Unsafe("%s is not a regular file" % cur)
        if info.st_size > limit:
            raise Unsafe("%s is larger than %d bytes" % (cur, limit))
        chunks, total = [], 0
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                return b"".join(chunks)
            chunks.append(chunk)
            total += len(chunk)
            if total > limit:
                raise Unsafe("%s is larger than %d bytes" % (cur, limit))
    finally:
        os.close(fd)


class Facts(object):
    """What a receipt binds to, read from git OBJECTS (never the work tree): HEAD, HEAD's tree, and repo-checks.json as committed.
    declaration is its bytes, or None when `state` is not "ok": "absent" (HEAD has none), "irregular" (a link, a submodule, a directory) or
    "oversized" (more than MAX_BYTES)."""
    __slots__ = ("head", "tree", "declaration", "state")

    def __init__(self, head, tree, declaration, state):
        self.head, self.tree, self.declaration, self.state = head, tree, declaration, state

    @property
    def decl_sha256(self):
        return sha256_hex(self.declaration)


def sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def facts(top, pinned=None):
    """HEAD, its tree and its declaration. `pinned` is the {GIT_DIR, GIT_WORK_TREE} pair the push gate resolved: every read goes through it, git is
    never asked to discover the repository again. HEAD is named ONCE; the tree and the declaration are read from THAT commit, so a HEAD that moves
    between two reads cannot mix two commits."""
    env = git_env(pinned or {})
    head = run_git(["rev-parse", "-q", "--verify", "HEAD^{commit}"], top, env)
    if head is None or head[0] != 0 or not OID_RE.fullmatch(head[1].strip()):
        raise Unreadable("cannot read HEAD of %s (no commits yet?)" % top)
    sha = head[1].strip()
    tree = run_git(["rev-parse", "-q", "--verify", sha + "^{tree}"], top, env)
    if tree is None or tree[0] != 0 or not OID_RE.fullmatch(tree[1].strip()):
        raise Unreadable("cannot read HEAD of %s (no commits yet?)" % top)
    tree_sha = tree[1].strip()
    listed = run_git_bytes(["ls-tree", "-z", sha, "--", DECLARATION], top, env)
    if listed is None or listed[0] != 0:
        raise Unreadable("cannot list the tree of HEAD in %s" % top)
    entry = [rec for rec in listed[1].split(b"\0") if rec]
    if not entry:
        return Facts(sha, tree_sha, None, "absent")
    meta = entry[0].partition(b"\t")[0].split(b" ")
    if len(meta) != 3 or meta[1] != b"blob" or meta[0] not in REGULAR_MODES:
        return Facts(sha, tree_sha, None, "irregular")
    oid = meta[2].decode("ascii", "replace")
    size = run_git(["cat-file", "-s", oid], top, env)
    if size is None or size[0] != 0 or not size[1].strip().isdigit():
        raise Unreadable("cannot read %s at HEAD in %s" % (DECLARATION, top))
    if int(size[1].strip()) > MAX_BYTES:
        return Facts(sha, tree_sha, None, "oversized")
    blob = run_git_bytes(["cat-file", "blob", oid], top, env)
    if blob is None or blob[0] != 0:
        raise Unreadable("cannot read %s at HEAD in %s" % (DECLARATION, top))
    return Facts(sha, tree_sha, blob[1], "ok")
