"""Lint: every place the plugin starts python must keep the current directory (the open repository) off sys.path.

usage: python3 -I test/python_isolation_lint.py ROOT   (prints one finding per line, exit 1 when there is any)

THE RULE: the current directory never reaches sys.path.
  * Inline code (-c, -, -m, a program on stdin) runs with -I.
  * Where installed packages must stay visible (cryptography and friends, or the caller's PYTHONPATH) -I is left off, and the
    code then starts with PRELUDE, which drops the current directory before anything else is imported. Such a run also
    needs -E, or the GUARD line earlier in the same script: an empty or relative PYTHONPATH entry is the current directory
    again, and python imports sitecustomize from it before any code of ours. -m has no place for a prelude: -I, or runpy
    from -c after PRELUDE.
  * A plugin file is run by its absolute path (its own directory goes on sys.path, never the current one). A script
    generated in a temporary directory runs with -I: that directory is shared, and is no plugin's.
  * PYTHONPATH is never built with an empty entry, and a script that keeps the caller's entries carries the GUARD line.
  * Python that starts python (argv lists, shell strings) follows the same rule.
"""
import ast
import json
import os
import re
import sys

SCAN_DIRS = ("bin", "hooks", "sentinels", "sidecars")
PRELUDE = "import sys; sys.path[:] = [p for p in sys.path if p]"
GUARD = 'case ":${PYTHONPATH-}:" in *::*|*:[!/]*) unset PYTHONPATH ;; esac'

# (path, text the offending line contains, why the current directory is never a repository there)
ALLOW = (
    ("bin/heimdall-doctor-install", "then: python3 -m pip install --user cryptography", "advice printed to the person, never executed"),
    ("bin/heimdall-team-converge", "_VENV_FIX = (", "advice printed to the person, never executed"),
    ("bin/lib/module_preflight.sh", "python3 -m pip install --user pipx", "advice printed to the person, never executed"),
    ("bin/lib/module_preflight.sh", "python3 -m ensurepip --upgrade", "advice printed to the person, never executed"),
    ("bin/lib/symbolgraph.py", "Install: python3 -m pip install", "advice printed to the person, never executed"),
    ("bin/lib/fg_repo.py", ".venv/bin/python -m pytest", "text of a generated benchmark task, run inside that generated repository by design"),
    ("bin/lib/issue_evidence.py", '"python3 -m pytest " + node', "builds the test command of the repository under repair, whose tests it runs by design"),
    ("bin/lib/issue_evidence.py", '"python3 -m unittest " + dotted', "builds the test command of the repository under repair, whose tests it runs by design"),
    ("bin/lib/hmd_secret_read.py", '"python -m json.tool"', "names a command being classified, never executes it"),
    ("bin/heimdall-doctor-install", "-m pip install --user cr", "advice printed to the person, never executed"),
    ("bin/heimdall-presence-doctor", "auto-install failed", "advice printed to the person, never executed"),
    ("bin/lib/hmd_repo_receipt.py", '("python3", "-m"), ("pnpm", "exec")', "a table of command words used to read a declaration, nothing is started"),
    ("bin/lib/lean_context_parity.py", "is re-recorded, after review", "advice printed to the person, never executed"),
    ("bin/heimdall-cleanup", "a bare python3 - command line carries no attribution", "a sentence printed to the person, never executed"),
    ("bin/heimdall-render-agy", 'hook_cmd = "python3 -E ./bin/heimdall-agy-hook"', "Antigravity runs a plugin's hooks with the plugin root as current directory"),
)

# (path, text the offending line contains) in copies vendored from another repository (vendor/vendor.lock.json): they are not edited
# here. Each is fixed where it comes from and then leaves this list; until then their callers start them away from any repository
# where they can (the register scripts, from /).
VENDORED = (
    ("bin/heimdall-statusline", 'printf \'%s\' "$blob" | "$PY3" -c \''),
    ("sentinels/hmd-subagent-statusline.sh", 'HMD_JSON="$JSON" python3 - <<'),
    ("bin/heimdall-statusline-register", "settings_py() {"),
    ("bin/heimdall-statusline-register-cursor", "settings_py() {"),
)

# A python interpreter: the word itself, a variable that holds one by its name, or the shared resolver.
NAMED = r"\$\{?(?:[A-Za-z0-9]*_)*(?:PY|py|PYTHON|python|Python)\d?(?:_[A-Za-z0-9]+)*(?::-[^}]*)?\}?"
WORD = r"(?:(?:/[\w.-]+)*/)?python(?:3(?:\.\d+)?)?(?![\w.=/:-])"
ASSIGNED = re.compile(r"(?:^|[\s;&(])(?:local\s+|export\s+)?([A-Za-z_]\w*)=\"?(?:\$\(command -v python3?\b|\$\(hmd_python|python3?\b|\$\{?PY\b)")
ENDS = ("]", "]]", "&&", "||", ";", ";;", ")", "|", "then", "do", "&", "}")
FLAGS = re.compile(r"-[bBdEhiIOPqRsSuvx]+$")
MODE = re.compile(r"-([bBdEiIOPqsSuvx]*)([cm])$")
# -I and -E also drop PYTHONDONTWRITEBYTECODE: a program that loads hmd modules hands it on, so that nothing is written into
# hmd's own tree for someone who asked for that.
BYTECODE = "${PYTHONDONTWRITEBYTECODE:+-B}"
LOADS = re.compile(r"sys\.path\.(?:insert|append|extend)\b|sys\.path\s*(?:\+=|=(?!=))|spec_from_file_location|SourceFileLoader|run_path\b")
UNPASSED = "isolated python that loads hmd modules must hand PYTHONDONTWRITEBYTECODE on: " + BYTECODE


LOADING = {}   # basename of every python file in SCAN_DIRS -> whether running it imports another hmd module


def map_modules(root):
    """Fill LOADING: which hmd python files import hmd modules when run."""
    sources = {}
    for top in SCAN_DIRS:
        for here, _, files in os.walk(os.path.join(root, top)):
            for name in files:
                if name.endswith(".py"):
                    with open(os.path.join(here, name), errors="replace") as handle:
                        sources[name] = handle.read()
    sibling = re.compile(r"(?m)^\s*(?:from|import)\s+(?:%s)\b" % "|".join(sorted(re.escape(n[:-3]) for n in sources)))
    for name, source in sources.items():
        LOADING[name] = bool(LOADS.search(source) or sibling.search(source))


def program_of(line, lines, last, text):
    """The program an interpreter on this line runs: its quoted -c argument or its heredoc, else the whole script."""
    quoted = re.search(r"\s-[A-Za-z]*c\s+([\"'])", line)
    if quoted:
        quote, rest = quoted.group(1), line[quoted.end():]
        closing = re.compile(r"(?<!\\)" + quote)
        for later in lines[last + 1:]:
            if closing.search(rest):
                break
            rest += "\n" + later
        body = closing.split(rest)[0]
        return text if body.startswith("$") else body
    here = re.search(r"<<-?\s*[\"']?(\w+)", line)
    if here:
        end = next((i for i in range(last + 1, len(lines)) if lines[i].strip() == here.group(1)), len(lines))
        return "\n".join(lines[last + 1:end])
    return text


def token_re(extra):
    names = "".join(r"|\$\{?%s\}?" % re.escape(n) for n in sorted(extra))
    probe = r"\"\$\{?\w+\}?\"(?=\s+(?:-[bBEIsS]+\s+)*-[bBEIsS]*c\s+[\"']?(?:pass|import|from)\b)"    # an interpreter under any name
    return re.compile(r"(?<![\w$.{/-])(?:%s|%s|%s|\$\(hmd_python(?:_cached)?\)%s)(?![\w])[\"']?" % (WORD, NAMED, probe, names))


def words_after(rest):
    """The words following an interpreter on its logical line, redirections dropped, a stdin program marked '<'."""
    out = []
    for m in re.finditer(r"\d?>>?\s*&?\s*[^\s;|&()]+|<<-?\s*[\"']?\w+[\"']?|<<<|(?<!<)<(?![<A-Za-z_/])|\|\||&&|[;|&()]|\"[^\"]*\"?|'[^']*'?|[^\s;|&()<>]+", rest):
        w = m.group(0)
        if re.match(r"\d?>", w):
            continue
        out.append("<" if w.startswith("<") else w)
    return out


def invocation(before, rest):
    """(mode, flags) for the interpreter followed by `rest`; None when the line does not start python there."""
    flags = ""
    words = words_after(rest)
    k = 0
    while k < len(words):
        w = words[k]
        bare = w.strip("\"'")
        if bare in ENDS:
            break
        if bare in ("-X", "-W"):
            k += 2
            continue
        if bare in ("-V", "--version"):
            return None
        if bare == BYTECODE:
            flags += "B"
            k += 1
            continue
        if FLAGS.match(bare):
            flags += bare[1:]
        elif MODE.match(bare):
            found = MODE.match(bare)
            return (found.group(2), flags + found.group(1), words[k + 1:])
        elif bare in ("-", "<"):
            return ("stdin", flags, words[k + 1:])
        elif w[:1] not in "\"'$-" and ("/" in bare or bare.endswith(".py")) and not bare.startswith("/"):
            return ("relative", flags, [])
        elif w == '"$@"':
            return ("forwarded", flags, [])
        else:
            return ("file", flags, [w])
        k += 1
    if re.search(r"(?<!\|)\|\s*(?:[A-Za-z_]\w*=\S*\s+)*[\"']?$", before):
        return ("stdin", flags, [])
    return None


def logical_lines(text):
    """(number of first physical line, joined line, index of the last physical line) with whole-line comments removed."""
    lines = text.split("\n")
    i = 0
    while i < len(lines):
        start, line = i, lines[i]
        if line.lstrip().startswith("#"):
            i += 1
            continue
        while line.endswith("\\") and i + 1 < len(lines):
            i += 1
            line = line[:-1] + " " + lines[i]
        yield start + 1, line, i
        i += 1


def handed_over(token, before):
    """True when the command this word sits in already started an interpreter, so the word is one of its arguments."""
    segment = re.split(r"[;|&()]|\bthen\b|\bdo\b|\belse\b", before)[-1]
    return any(not re.search(r"=[\"']?$", segment[:m.start()]) for m in token.finditer(segment))


def has_prelude(mode, after, lines, last):
    if mode == "c":
        code = " ".join(after).lstrip("\"'")
        if code.strip() == "":
            code = next((x for x in lines[last + 1:] if x.strip()), "")
        return code.lstrip("\"' ").startswith(PRELUDE)
    body = next((x for x in lines[last + 1:] if x.strip()), "")
    return body.strip().startswith(PRELUDE)


def shell_findings(text, base=0):
    lines = text.split("\n")
    guarded = next((i for i, x in enumerate(lines) if x.strip().startswith(GUARD)), len(lines))
    token = token_re(set(ASSIGNED.findall(text)) - {"PY", "py"})
    made = re.findall(r'\b([A-Za-z_]\w*)="?\$\((?:command )?mktemp\b', text)
    temporary = re.compile("|".join([r"\$\{?TMPDIR\b", r"^[\"']?/tmp/"] + [r"\$\{?%s\b" % v for v in made]))
    for number, line, last in logical_lines(text):
        for m in token.finditer(line):
            if handed_over(token, line[:m.start()]):
                continue                                     # a word handed to another python (a script held in $X_PY)
            got = invocation(line[:m.start()], line[m.end():])
            if got is None:
                continue
            mode, flags, after = got
            if mode in ("c", "stdin") and ("I" in flags or "E" in flags) and "B" not in flags:
                program = program_of(line, lines, last, text)
                if LOADS.search(program) and "sys.dont_write_bytecode = True" not in program:
                    yield base + number, line.strip(), UNPASSED
            if mode == "file" and ("I" in flags or "E" in flags) and "B" not in flags:
                named = re.search(r"[\w-]+\.py\b", line[m.end():])
                if LOADING.get(named.group(0) if named else "", True):    # a name held in a variable: assume it does
                    yield base + number, line.strip(), UNPASSED
            if mode == "file":
                if "I" in flags or not temporary.search(after[0]):
                    continue
                why = "runs a generated script from a temporary directory without -I"
            elif mode == "relative":
                why = "runs a script by a path relative to the current directory"
            elif mode == "forwarded":
                why = "forwards unknown arguments to python; isolate here"
            elif "I" in flags:
                continue
            elif mode == "m":
                why = "-m without -I"
            elif not has_prelude(mode, after, lines, last):
                why = "inline python without -I (or the prelude)"
            elif "E" in flags or guarded < last:
                continue
            else:
                why = "prelude without -E needs the PYTHONPATH guard line earlier in the script"
            yield base + number, line.strip(), why
        found = re.search(r"\bPYTHONPATH=(\"[^\"]*\"|'[^']*'|\S*)", line)
        if found:
            value = found.group(1).strip("\"'")
            safe = re.sub(r"\$\{PYTHONPATH:\+:?\$PYTHONPATH:?\}", "", value)
            if "PYTHONPATH" in safe or safe.startswith(":") or safe.endswith(":") or "::" in safe:
                yield base + number, line.strip(), "PYTHONPATH built so that it can hold an empty entry"
            elif safe != value and guarded > last:
                yield base + number, line.strip(), "keeps the caller's PYTHONPATH without the guard line earlier in the script"


def is_interpreter(node):
    if isinstance(node, ast.Attribute):
        return node.attr == "executable" and getattr(node.value, "id", "") == "sys"
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return re.fullmatch(WORD, node.value) is not None
    name = getattr(node, "id", "")
    return re.fullmatch(r"(?i)(py|python|python3|py_?exe|python_?(exe|bin|path))", name) is not None


def argv_findings(tree, lines, text):
    for node in ast.walk(tree):
        if not isinstance(node, (ast.List, ast.Tuple)):
            continue
        for i, element in enumerate(node.elts):
            if not is_interpreter(element):
                continue
            flags = ""
            for j in range(i + 1, len(node.elts)):
                if isinstance(node.elts[j], ast.Starred) and "-B" in ast.unparse(node.elts[j]):
                    flags += "B"
                    continue
                value = node.elts[j].value if isinstance(node.elts[j], ast.Constant) else None
                if not isinstance(value, str) or not value.startswith("-"):
                    if ("I" in flags or "E" in flags) and "B" not in flags:    # running a file
                        named = [c.value for c in ast.walk(node.elts[j]) if isinstance(c, ast.Constant) and str(c.value).endswith(".py")]
                        if LOADING.get(os.path.basename(named[-1]) if named else "", True):
                            yield node.lineno, lines[node.lineno - 1].strip(), UNPASSED
                    break
                if value == "-" or MODE.match(value):
                    mode = "stdin" if value == "-" else value[-1]
                    flags += value[1:-1]
                    code = node.elts[j + 1] if j + 1 < len(node.elts) else None
                    drops = isinstance(code, ast.Constant) and str(code.value).startswith(PRELUDE)
                    program = str(code.value) if isinstance(code, ast.Constant) else text
                    if ("I" in flags or "E" in flags) and "B" not in flags and LOADS.search(program):
                        yield node.lineno, lines[node.lineno - 1].strip(), UNPASSED
                    if "I" not in flags and not (mode == "c" and "E" in flags and drops):
                        yield node.lineno, lines[node.lineno - 1].strip(), "python-from-python without -I (or -E and the prelude)"
                    break
                flags += value[1:]


def python_findings(text, path):
    try:
        tree = ast.parse(text)
    except SyntaxError as exc:
        yield exc.lineno or 0, "", "cannot be parsed, so it cannot be checked"
        return
    lines = text.split("\n")
    yield from argv_findings(tree, lines, text)
    docstrings = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)) and node.body:
            first = node.body[0]
            if isinstance(first, ast.Expr) and isinstance(first.value, ast.Constant):
                docstrings.add(id(first.value))
    for node in ast.walk(tree):
        if isinstance(node, ast.Constant) and isinstance(node.value, str) and id(node) not in docstrings and "python" in node.value:
            for number, _, why in shell_findings(node.value):
                yield node.lineno, lines[node.lineno - 1].strip(), why
    for number, line in enumerate(lines, 1):
        if line.lstrip().startswith("#"):
            continue
        if re.search(r"[\[(]\s*[\"']PYTHONPATH[\"']\s*\]\s*=|\bPYTHONPATH\s*=\s*[^\"'\s]", line) and re.search(r"get\(\s*[\"']PYTHONPATH[\"']\s*,\s*[\"'][\"']", line):
            yield number, line.strip(), "PYTHONPATH built so that it can hold an empty entry"


def json_findings(text, path):
    data = json.loads(text)
    stack = [data]
    while stack:
        item = stack.pop()
        if isinstance(item, dict):
            command, args = item.get("command"), item.get("args")
            if isinstance(command, str) and re.fullmatch(WORD, command):
                first = [a for a in (args or []) if isinstance(a, str)][:1]
                if not first or not re.match(r"-[bBsSuO]*[IE]", first[0]):
                    yield 0, "%s %s" % (command, args), "python started without -I or -E"
            stack.extend(item.values())
        elif isinstance(item, list):
            stack.extend(item)
        elif isinstance(item, str):
            yield from shell_findings(item)


def findings(path, rel):
    with open(path, "rb") as handle:
        raw = handle.read()
    if b"\0" in raw:
        return []
    text = raw.decode("utf-8", "replace")
    head = text.split("\n", 1)[0]
    if rel.endswith(".py") or (head.startswith("#!") and "python" in head):
        return list(python_findings(text, rel))
    if rel.endswith(".json"):
        return list(json_findings(text, rel))
    if rel.endswith((".sh", ".conf")) or head.startswith("#!") and re.search(r"\b(ba|da|z)?sh\b", head) or "." not in os.path.basename(rel):
        found = list(shell_findings(text))
        for body in re.finditer(r"<<-?\s*[\"']?(PY\w*)[\"']?[^\n]*\n(.*?)\n\s*\1\b", text, re.S):
            try:
                tree = ast.parse(body.group(2))
            except SyntaxError:
                continue
            offset = text[:body.start(2)].count("\n")
            found += [(offset + n, what, why) for n, what, why in argv_findings(tree, body.group(2).split("\n"), body.group(2))]
        return found
    return []


def locked_paths(root):
    try:
        with open(os.path.join(root, "vendor", "vendor.lock.json")) as handle:
            return {path for repo in json.load(handle)["repos"] for path in repo["paths"]}
    except FileNotFoundError:
        return set()


def main(root):
    map_modules(root)
    bad = []
    locked = locked_paths(root)
    for top in SCAN_DIRS:
        for folder, _, names in os.walk(os.path.join(root, top)):
            if "__pycache__" in folder:
                continue
            for name in sorted(names):
                path = os.path.join(folder, name)
                rel = os.path.relpath(path, root)
                if os.path.islink(path) or name.endswith((".pyc", ".md", ".txt", ".html", ".tsv", ".c", ".pl", ".jq")):
                    continue
                for number, line, why in findings(path, rel):
                    if not any(rel == p and part in line for p, part, _ in ALLOW) and not (rel in locked and any(rel == p and part in line for p, part in VENDORED)):
                        bad.append("%s:%d: %s: %s" % (rel, number, why, line[:150]))
    for line in sorted(set(bad)):
        print(line)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
