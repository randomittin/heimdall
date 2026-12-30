#!/usr/bin/env python3
r"""hmd_secret_read -- which files would this Bash command read out?

bin/secret-read-guard used to split a command on spaces, so `cat "/p/.env"` kept its quotes, matched no name and was allowed,
while the unquoted form was refused. So the command is read here the way a shell reads it, with the lexer hmd_kill_guard has:
quotes and escapes come off ($'..' too), substitutions, heredocs, wrappers and shells are followed, and a variable given a
literal value in the same command is filled in. Only what a command READS OUT counts: naming a file (ls, test -f, stat, chmod,
git check-ignore), a grep pattern, a commit message and a heredoc that mentions a file are not reads.

THIS FILE SAYS WHAT IS READ, NEVER WHAT IS SECRET: the one deny list is the guard's. The guard hands it over, so the thousands
of files a glob can name are matched here in one pass, and only those it would refuse go back for it to decide.

A GUARD AGAINST ACCIDENTS, NOT A SANDBOX. A shell can build a name at run time and a program can open any file; this catches the
ways an agent really reaches for one.

Protocol: the command on stdin; argv: the session's cwd, then the guard's safe names, secret names, secret paths, safe ~/.ssh
names (each space-separated globs) and private-key pattern. stdout is one `kind<TAB>who<TAB>path` line each, exit 0:
  read   check the file by name and by content (a path still holding a $ or a backtick: the guard's hint rule applies)
  name   check this word by name only
  under  a literal file name under an unknown directory: check the name, and apply the hint rule to the directory
  deny   refuse outright (files of a credential directory fed to a reader)
Any other exit status means this file failed, and the guard then checks every word of the command by name.
"""
import fnmatch
import glob
import os
import re
import stat
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from hmd_kill_guard import (ASSIGN, LOOKUP, RESERVED, SHELLS, U_SYNTAX, WRAPPERS, Cmd, Lexer, Word, arm,  # noqa: E402
                            plain, skip_options)

MAX_DEPTH = 8
MAX_VALUES = 64    # what one word can expand to (loop items, braces)
MAX_MATCHES = 20000  # files the globs of one command may have opened; past it only their names are judged
TIMEOUT_S = 5.0

ANSI_C = re.compile(r"\$'((?:[^'\\]|\\.)*)'", re.S)
LOCALE_QUOTE = re.compile(r'(?<![\\$])\$(?=")')  # $"..." is "..." with a translation lookup
VARREF = re.compile(r"\$\{([A-Za-z_]\w*)(?:\[[^\]]*\])?(:?[-=+?][^{}]*)?\}|\$([A-Za-z_]\w*)")
REFS = re.compile(r"\$\{([A-Za-z_]\w*)([^}]*)\}|\$([A-Za-z_]\w*)")
BRACE = re.compile(r"(?<!\$)\{([^{}]*,[^{}]*)\}")
GLOB = re.compile(r"[*?\[]")
ARRAY = re.compile(r"(?<![\w$])([A-Za-z_]\w*)\+?=\(([^()]*)\)")
SENSITIVE_DIR = re.compile(r"(^|/)\.(ssh|aws|omniroute|heimdall)(/|$)")
# Words worth handing the guard when a command cannot be read: a superset of its deny list, which makes the real decision.
TOKEN = re.compile(r"[^\s`$(){}<>|;&=,:]+")
HINT = re.compile(r"env|\.pem|\.key|id_|credential|service-account|\.p12|\.pfx|\.keystore|\.jks|fallback|management-password|"
                  r"team\.json|\.ssh|\.aws|omniroute", re.I)
# Variables that describe the session: a loaded file is not where their value came from.
SAFE_VARS = frozenset("HOME PWD OLDPWD PATH USER LOGNAME SHELL TERM LANG TMPDIR RANDOM SECONDS LINENO HOSTNAME BASH_SOURCE".split())

CLASSIC = frozenset("cat less more tac head tail strings xxd hexdump od base64 grep egrep fgrep sed awk cp".split())
PLAIN = frozenset("cat less more most tac head tail strings xxd hexdump od base64 base32 uuencode nl rev bat batcat zcat gzcat "
                  "bzcat xzcat zstdcat fold fmt pr expand unexpand column paste sort uniq shuf".split())
GREPS = frozenset("grep egrep fgrep zgrep zegrep zfgrep rg ag ack".split())
AWKS = frozenset("awk gawk mawk nawk".split())
DIFFS = frozenset("diff sdiff colordiff cmp comm join diff3".split())
COPIES = frozenset("cp gcp install ditto".split())
KEEPERS = frozenset("export declare typeset local readonly source . test [ [[ read mapfile readarray".split())
PRINTERS = frozenset("echo printf print cat tee head tail".split())
SHOWERS = PLAIN | GREPS | AWKS | frozenset("sed cut tr tee xargs jq yq".split())  # these pass their input on to the terminal
# Commands that take a file on stdin and do not show it back.
CONSUMERS = frozenset("gh docker podman kubectl helm wc md5 md5sum shasum sha1sum sha224sum sha256sum sha384sum sha512sum cksum "
                      "b2sum ssh mysql psql sqlite3 pbcopy xclip xsel wl-copy hmd heimdall heimdall-secret test [ [[ curl wget "
                      "age gpg vercel wrangler supabase heroku netlify railway flyctl fly aws gcloud az doctl op vault doppler "
                      "infisical sops firebase".split())
CONTAINERS = frozenset("docker podman nerdctl kubectl docker-compose".split())
OPENSSL_PRINTS = frozenset("enc base64 rsa ec dsa dh pkey pkcs8 pkcs12 pkcs7 asn1parse".split())
INTERPRETER = re.compile(r"^(python[0-9.]*|pypy[0-9.]*|node|nodejs|deno|bun|ruby|irb|perl|php|lua|osascript)$")
READER_WORD = re.compile(r"(?<![\w.-])(cat|less|more|tac|head|tail|strings|xxd|hexdump|od|base64|grep|sed|awk|cp)(?![\w-])")
PROBE = Word("{}")  # stands for "a file operand": does this command line read one?
# A command word held in a variable nothing in the command sets: the program its name says it holds ($REAL_GIT, $PAGER).
HELD = dict({name: "cat" for name in ("pager", "editor", "visual", "viewer", "reader")}, git="git", shell="sh", bash="bash",
            sh="sh", cat="cat", less="less", head="head", tail="tail", grep="grep", sed="sed", awk="awk", bat="bat",
            python="python3", node="node")

# One-liners: what reads, what only names or writes, and where the file name is.
NAMING = re.compile(r"(?:os\.path\.\w+|os\.(?:stat|lstat|chmod|remove|unlink|access|rename|utime)|(?:fs\.)?(?:existsSync|statSync|"
                    r"chmodSync|unlinkSync|accessSync|renameSync)|File\.(?:exist\?|exists\?|file\?|size\?|size|chmod|delete))"
                    r"\s*\([^()]*\)|Path\([^()]*\)\.(?:exists|is_file|stat|chmod|unlink|touch)\s*\([^()]*\)")
WRITING = re.compile(r"\bopen\s*\([^()]*,\s*(?:mode\s*=\s*)?['\"][bt+]*[wax][bt+]*['\"][^()]*\)|"
                     r"\b(?:writeFileSync|appendFileSync|writeFile|appendFile|File\.write)\s*\([^()]*\)|"
                     r"Path\([^()]*\)\.write_(?:text|bytes)\s*\([^()]*\)")
READ_CALL = re.compile(r"\bopen\s*\(|\breadFile(?:Sync)?\b|\bcreateReadStream\b|\.(?:read|read_text|read_bytes|readlines|"
                       r"readline|open)\b|\bFile\.(?:read|readlines|foreach|binread|new)\b|\bIO\.(?:read|readlines|foreach|"
                       r"binread)\b|\b(?:load_dotenv|dotenv_values|dotenv|fileinput|linecache|file_get_contents|readfile|slurp)\b|"
                       r"\bshutil\.(?:copy\w*|move)\b|\b(?:subprocess|child_process|execSync|spawnSync|os\.system|os\.popen|"
                       r"os\.exec\w*)\b|<>|<STDIN>|\bARGF\b")
SITE = re.compile(r"(?:\bopen|\breadFileSync|\breadFile|\bcreateReadStream|\bFile\.(?:read|open|readlines|foreach|binread)|"
                  r"\bIO\.(?:read|readlines|foreach)|\bfile_get_contents)\s*\(\s*[rbuf]{0,2}(['\"])((?:\\.|(?!\1)[^\\\n])*)\1"
                  r"[^()]*\)?(?:\s*\.(?:read|read_text|readlines|readline)\b)?|"
                  r"\bPath\(\s*(['\"])((?:\\.|(?!\3)[^\\\n])*)\3\s*\)\s*\.(?:read_text|read_bytes|open)\b")
STRING = re.compile(r"""'((?:\\.|[^'\\\n])*)'|"((?:\\.|[^"\\\n])*)"|`((?:\\.|[^`\\])*)`""")
SPAWN = re.compile(r"\b(?:subprocess|child_process|execSync|spawnSync|os\.system|os\.popen|os\.exec\w*|system|exec)\b")
DOTENV = re.compile(r"load_dotenv\s*\(\s*\)|require\(\s*['\"]dotenv(?:/config)?['\"]\s*\)|import\s+['\"]dotenv/config['\"]")
PRINTS_ENV = re.compile(r"(?:print|console\.log|puts|echo|stdout\.write)\b[^\n;]*(?:environ|getenv|process\.env|\bENV\b)")


class Sub(object):
    """One substitution ($(..), backticks, <(..)): its text, its commands and the substitutions inside those."""
    __slots__ = ("text", "cmds", "owned")

    def __init__(self, text, cmds, owned):
        self.text, self.cmds, self.owned = text, cmds, owned


class ReadLexer(Lexer):
    """The kill guard's lexer, made to keep what a read check needs: each substitution's commands apart (filed under the index of
    the command that holds it), $'..' whole, and the text of the substitutions inside ${..} and unquoted heredoc bodies."""

    def __init__(self, text):
        super().__init__(text)
        self.owned, self.hidden, self.raw_bodies, self.quoted = {}, [], {}, False

    def commands(self, stop):
        quoted, self.quoted = self.quoted, False
        if stop is None:
            super().commands(stop)
        else:
            cmds, owned, start = self.cmds, self.owned, self.i
            self.cmds, self.owned = [], {}
            super().commands(stop)
            sub = Sub(self.s[start:self.i], self.cmds, self.owned)
            self.cmds, self.owned = cmds, owned
            owned.setdefault(len(cmds), []).append(sub)
        self.quoted = quoted

    def dquote(self):
        quoted, self.quoted = self.quoted, True
        try:
            return super().dquote()
        finally:
            self.quoted = quoted

    def expansion(self, i):
        if self.s[i + 1:i + 2] == "'":
            if self.quoted:
                return i + 1  # inside double quotes $' is two literal characters
            found = ANSI_C.match(self.s, i)
            if found:
                return found.end()  # the word keeps $'..' whole; it is decoded when the word is used
        return super().expansion(i)

    def braces(self, i):
        before, self.unparsed = self.unparsed, None
        end = super().braces(i)
        if self.unparsed == U_SYNTAX:  # a substitution inside ${..} runs: keep its text to read
            self.unparsed = None
            self.hidden.append(self.s[i + 2:end - 1])
        self.unparsed = before or self.unparsed
        return end

    def heredoc_body(self, delim, tabs):
        body, found = super().heredoc_body(delim, tabs)
        if not found or ("$(" not in body and "`" not in body):
            return body, found
        if re.search(r"<<-?[ \t]*" + re.escape(delim) + r"(?![\w'\"\\])", self.s):  # unquoted delimiter: the shell runs them
            self.hidden.append(body)
        inert = body.replace("$(", "$\0(").replace("`", "\0")  # read here, so the base lexer need not give up
        self.raw_bodies[inert] = body
        return inert, found


class State(object):
    """What the commands read so far have set up in the shell."""

    def __init__(self):
        self.vars = {}       # name -> the values it can have
        self.arrays = set()  # names among them that hold an array
        self.loaded = []     # files sourced or loaded into the shell
        self.tainted = {}    # name -> the files its value was read from
        self.cwd = None      # set by `cd`: where relative names now resolve
        self.xtrace = False  # set -x / set -v: assignments are printed


def ansi_c(found):
    try:
        return found.group(1).encode("latin-1", "backslashreplace").decode("unicode_escape")
    except (UnicodeError, ValueError):
        return found.group(1)


def braced(text):
    """The words brace expansion makes of `text` (a,b lists only), at most MAX_VALUES of them."""
    todo, done = [text], []
    while todo and len(done) < MAX_VALUES:
        current = todo.pop()
        found = BRACE.search(current)
        if not found:
            done.append(current)
            continue
        head, tail = current[:found.start()], current[found.end():]
        todo.extend(head + part + tail for part in reversed(found.group(1).split(",")))
    return done


def peel(args):
    """(the word naming the command that runs, or None; its arguments; fed by xargs; leading assignments). None for `hmd secret`
    used for anything but `run -- CMD`, and for `command -v`: nothing is read there."""
    assigns, xargs = [], False
    while args:
        text = args[0].text
        base = os.path.basename(text).lower().lstrip("=")
        if ASSIGN.match(text):
            assigns.append(args[0])
            args = args[1:]
        elif text in RESERVED or text in ("noglob", "nocorrect", "-"):
            args = args[1:]
        elif text == "function":
            args = args[2:]
        elif base in ("hmd", "heimdall", "heimdall-secret"):
            at = 1 if base == "heimdall-secret" else 2
            if at == 2 and [w.text for w in args[1:2]] != ["secret"]:
                break
            if [w.text for w in args[at:at + 1]] != ["run"]:
                return None
            dashes = next((k for k, w in enumerate(args) if k > at and w.text == "--"), len(args))
            args = args[dashes + 1:]
        elif base == "busybox":
            args = args[1:]
        elif base in WRAPPERS:
            if base == "command" and len(args) > 1 and LOOKUP.match(args[1].text):
                return None
            rest = skip_options(base, args[1:])
            while base == "env" and len(rest) > 1 and rest[0].text.startswith(("$(", "`")):
                rest = rest[1:]  # env $(cat .env) cmd: those words become cmd's environment
            if not rest and base == "env":
                break  # env alone prints the environment
            xargs = xargs or base == "xargs"
            args = rest
        else:
            break
    if not args:
        return None, [], xargs, assigns
    return args[0], args[1:], xargs, assigns


def held_program(text):
    """$REAL_GIT -> git, $PAGER -> cat: the program a bare variable's name says it holds, or None."""
    found = re.fullmatch(r"\$\{?([A-Za-z_]\w*)\}?", text)
    parts = found.group(1).lower().split("_") if found else []
    return next((HELD[part] for part in reversed(parts) if part in HELD), None)


def base_of(cmd):
    """The literal name of the command `cmd` runs, or ''."""
    peeled = peel(plain(cmd.words))
    return os.path.basename(peeled[0].text).lower() if peeled and peeled[0] is not None else ""


def operands(rest, takes=(), long_values=False):
    """The words that are not options. `takes`: options whose value is the next word; `long_values`: --opt=FILE counts."""
    out, k, only = [], 0, False
    while k < len(rest):
        text = rest[k].text
        if only or text == "-" or not text.startswith("-"):
            out.append(rest[k])
        elif text == "--":
            only = True
        elif long_values and text.startswith("--") and "=" in text:
            out.append(Word(text.split("=", 1)[1], rest[k].dynamic))
        elif text in takes:
            k += 1
        k += 1
    return out


def cut_files(rest):
    """cut's operands, unless it keeps only what is left of each `=`: the names, never the values."""
    line = " ".join(w.text for w in rest)
    if re.search(r"(^| )(-d ?=|--delimiter==)( |$)", line) and re.search(r"(^| )(-f ?1|--fields=1)( |$)", line):
        return []
    return operands(rest, takes=("-d", "-f", "-b", "-c"))


def grep_files(base, rest):
    """grep/rg/ag: the files searched, not the pattern; none at all when only names or counts come out (-q -c -l)."""
    ripgrep = base in ("rg", "ag", "ack")
    takes = "efmABCdD" + ("gtTMrE" if ripgrep else "")
    hidden = "qcl" if base == "rg" else "qclL"
    pattern_given = quiet = False
    recursive = base == "rg"
    files, globs, ops, k = [], [], [], 0
    while k < len(rest):
        text = rest[k].text
        if text == "--":
            ops += rest[k + 1:]
            break
        if text.startswith("--"):
            name, eq, value = text.partition("=")
            if name in ("--quiet", "--silent", "--count", "--count-matches", "--files-with-matches", "--files-without-match",
                        "--files-without-matches", "--files"):
                quiet = True
            elif name == "--recursive":
                recursive = True
            elif name in ("--regexp", "--file", "--include", "--exclude", "--exclude-dir", "--glob", "--iglob", "--type",
                          "--type-not", "--max-count", "--context", "--after-context", "--before-context", "--label"):
                if not eq:
                    k += 1
                    value = rest[k].text if k < len(rest) else ""
                if name == "--regexp":
                    pattern_given = True
                elif name == "--file":
                    pattern_given = True
                    files.append(Word(value))
                elif name in ("--include", "--glob", "--iglob") and not value.startswith("!"):
                    globs.append(value)
        elif text.startswith("-") and len(text) > 1:
            for j in range(1, len(text)):
                flag = text[j]
                quiet = quiet or flag in hidden
                recursive = recursive or (flag in "rR" and not ripgrep)
                if flag not in takes:
                    continue
                value = text[j + 1:]
                if not value:
                    k += 1
                    value = rest[k].text if k < len(rest) else ""
                if flag == "e":
                    pattern_given = True
                elif flag == "f":
                    pattern_given = True
                    files.append(Word(value))
                elif flag == "g" and not value.startswith("!"):
                    globs.append(value)
                break
        else:
            ops.append(rest[k])
        k += 1
    if quiet:
        return []
    if not pattern_given:
        ops = ops[1:]
    if recursive:
        files += [Word(part) for pattern in globs for part in (pattern, pattern.strip("*"))]
    return files + ops


def sed_files(rest):
    """sed: its input files, a -f script file and any `r file` in the script; the script itself is not a file."""
    scripts, files, ops, k = [], [], [], 0
    while k < len(rest):
        text = rest[k].text
        following = rest[k + 1] if k + 1 < len(rest) else None
        if text == "--":
            ops += rest[k + 1:]
            break
        if text == "-i" and following is not None and following.text == "":
            k += 2  # BSD sed takes the -i suffix as its own word
            continue
        if text.startswith("-") and len(text) > 1:
            short = not text.startswith("--")
            is_script = text.startswith("--expression") or (short and text.endswith("e"))
            is_file = text.startswith("--file") or (short and text.endswith("f"))
            if is_script or is_file:
                value = Word(text.split("=", 1)[1]) if "=" in text else following
                if value is not None:
                    (files if is_file else scripts).append(value)
                    if is_file:
                        scripts.append(Word(""))  # the script is in a file: no positional script follows
                k += 1 if "=" in text else 2
                continue
        else:
            ops.append(rest[k])
        k += 1
    if not scripts:
        scripts, ops = ops[:1], ops[1:]
    for script in scripts:
        files += [Word(name.strip()) for name in re.findall(r"(?:^|[;{}\n$,]|[0-9/])\s*[rR][ \t]+([^;\n}]+)", script.text)]
    return files + ops


def awk_files(rest):
    """awk: its input files and a -f program; names inside the program count when it reads them itself (getline, ARGV)."""
    files, ops, program, k = [], [], None, 0
    while k < len(rest):
        text = rest[k].text
        if text == "--":
            ops += rest[k + 1:]
            break
        if text in ("-f", "--file") and k + 1 < len(rest):
            files.append(rest[k + 1])
            program = ""
            k += 2
            continue
        if text in ("-e", "--source") and k + 1 < len(rest):
            program = rest[k + 1].text
            k += 2
            continue
        if text in ("-v", "-F", "--assign", "--field-separator"):
            k += 2
            continue
        if not (text.startswith("-") and len(text) > 1):
            ops.append(rest[k])
        k += 1
    if program is None and ops:
        program, ops = ops[0].text, ops[1:]
    if program and re.search(r"\bgetline\b|\bARGV\b", program):
        files += [Word(next(g for g in m.groups() if g is not None)) for m in STRING.finditer(program)]
    return files + [w for w in ops if not ASSIGN.match(w.text)]


def jq_files(base, rest):
    """jq/yq: the input files and the files bound by --rawfile and friends; the filter is not a file."""
    files, ops, has_filter, k = [], [], False, 0
    while k < len(rest):
        text = rest[k].text
        if text in ("--rawfile", "--slurpfile", "--argfile") and k + 2 < len(rest):
            files.append(rest[k + 2])
            k += 3
            continue
        if text in ("--arg", "--argjson"):
            k += 3
            continue
        if text in ("-f", "--from-file") and k + 1 < len(rest):
            files.append(rest[k + 1])
            has_filter = True
            k += 2
            continue
        if text in ("-L", "--indent"):
            k += 2
            continue
        if text in ("--args", "--jsonargs"):
            break
        if not (text.startswith("-") and len(text) > 1):
            ops.append(rest[k])
        k += 1
    if base == "yq" and ops and ops[0].text in ("e", "eval", "ea", "eval-all"):
        ops = ops[1:]
    return files + (ops if has_filter else ops[1:])


def copy_sources(rest):
    """cp reads its sources; the last operand is where it writes (with -t every operand is a source)."""
    into = any(w.text == "-t" or w.text.startswith("--target-directory") for w in rest)
    words = operands(rest, takes=("-t", "--target-directory", "-S", "--suffix"))
    return words if into else words[:-1]


def openssl_files(rest):
    """openssl subcommands that print what they were given; a certificate, a -noout check or a public key prints no secret."""
    texts = [w.text for w in rest]
    if not texts or texts[0] not in OPENSSL_PRINTS or "-pubout" in texts or ("-noout" in texts and "-text" not in texts):
        return []
    files = [rest[k + 1] for k, text in enumerate(texts[:-1]) if text in ("-in", "-kfile")]
    if texts[0] in ("enc", "base64"):
        files += operands(rest[1:], takes=("-in", "-out", "-k", "-K", "-iv", "-pass", "-kfile", "-md", "-S"))
    return files


def git_files(rest):
    """The git forms that print file contents: show/cat-file REV:PATH, diff, log -p, blame, grep."""
    k = 0
    while k < len(rest) and rest[k].text.startswith("-"):
        k += 2 if rest[k].text in ("-C", "-c", "--git-dir", "--work-tree", "--namespace") else 1
    if k >= len(rest):
        return []
    sub, args = rest[k].text, rest[k + 1:]
    texts = [w.text for w in args]
    paths = args[texts.index("--") + 1:] if "--" in texts else []
    if sub in ("show", "cat-file"):
        return [Word(w.text.split(":", 1)[1], w.dynamic) for w in args if ":" in w.text and not w.text.startswith("-")] + paths
    if sub == "diff" and not set(texts) & {"--stat", "--name-only", "--name-status", "--numstat", "--shortstat", "--quiet",
                                           "--check", "--summary"}:
        return operands(args)
    if sub == "log" and set(texts) & {"-p", "-u", "--patch"}:
        return paths
    if sub in ("blame", "annotate"):
        return operands(args)
    if sub == "grep" and not any(re.match(r"-[a-zA-Z]*[qlLc]|--(quiet|files|name|count)", text) for text in texts):
        return paths
    return []


def reads_of(base, rest):
    """The words of `base rest` that name files whose contents come out; None when `base` is not a command that does that."""
    if base == "cut":
        return cut_files(rest)
    if base in GREPS:
        return grep_files(base, rest)
    if base == "sed":
        return sed_files(rest)
    if base in AWKS:
        return awk_files(rest)
    if base in ("jq", "yq"):
        return jq_files(base, rest)
    if base in PLAIN:
        return operands(rest, long_values=True)
    if base in DIFFS:
        return operands(rest, takes=("-I", "-x", "-X", "-U", "-C", "--label", "--exclude", "--exclude-from"))
    if base in COPIES:
        return copy_sources(rest)
    if base == "dd":
        return [Word(w.text[3:], w.dynamic) for w in rest if w.text.startswith("if=")]
    if base == "openssl":
        return openssl_files(rest)
    if base == "git":
        return git_files(rest)
    if base in ("curl", "wget"):
        return [Word(re.sub(r"^file:(//(localhost)?)?", "", w.text), w.dynamic) for w in rest if w.text.startswith("file:")]
    return None


def find_names(rest):
    """find's start points and the patterns it selects with (not the ones it excludes or prunes)."""
    out, k = [], 0
    while k < len(rest) and not rest[k].text.startswith(("-", "!", "(")):
        out.append(rest[k])
        k += 1
    negated = False
    while k < len(rest):
        text = rest[k].text
        if text in ("!", "-not"):
            negated = True
        else:
            if text in ("-name", "-iname", "-path", "-ipath", "-wholename", "-iwholename") and k + 1 < len(rest):
                if not negated and [w.text for w in rest[k + 2:k + 3]] != ["-prune"]:
                    out += [Word(rest[k + 1].text), Word(rest[k + 1].text.strip("*"))]
                k += 1
            negated = False
        k += 1
    return out


def code_reads(code):
    """(the file names a one-liner reads, the shell commands it runs), or None when it reads nothing."""
    code = WRITING.sub(" ", NAMING.sub(" ", code))
    calls = [m.start() for m in READ_CALL.finditer(code)]
    if not calls:
        return None
    literals = [next(g for g in m.groups() if g is not None) for m in STRING.finditer(code)]
    sites = list(SITE.finditer(code))
    if all(any(site.start() <= at < site.end() for site in sites) for at in calls):
        paths = [site.group(2) or site.group(4) or "" for site in sites]  # every read names its file outright
    else:
        paths = [text for text in literals if len(text) < 1024]
    if DOTENV.search(code) and PRINTS_ENV.search(code):
        paths.append(".env")
    return paths, ([text for text in literals if re.search(r"\s", text)] if SPAWN.search(code) else [])


def redirected(cmd):
    """stdout goes into a file: `> out`, `>> out`, `&> out` (/dev/... is not a file)."""
    return any(w.op and w.text in (">", ">>", ">|", "&>", "&>>") and not cmd.words[k + 1].text.startswith("/dev/")
               for k, w in enumerate(cmd.words[:-1]))


def shouts(cmd):
    """`>&2` or `> /dev/tty` inside a substitution: that output reaches the terminal anyway."""
    return any(w.op and (w.text == ">&" and cmd.words[k + 1].text == "2"
                         or w.text.startswith(">") and cmd.words[k + 1].text in ("/dev/tty", "/dev/stderr"))
               for k, w in enumerate(cmd.words[:-1]))


def reaches_terminal(cmds, k):
    """Does what command k prints end up in the transcript? Not when it goes to a file or into a consumer of the pipe."""
    cmd = cmds[k]
    later = [c for c in cmds[k + 1:] if cmd in c.upstream]
    if redirected(cmd) or (later and redirected(later[-1])):
        return False
    return not later or base_of(later[-1]) in SHOWERS


def loop_shows(cmds, k):
    """Does the loop ending at command k put what it reads on the terminal? Its body echoes a value, or reads stdin itself."""
    inner = 0
    for cmd in reversed(cmds[:k]):
        words = plain(cmd.words)
        if not words:
            continue
        if words[0].text == "done":
            inner += 1
            continue
        peeled = peel(words)
        name = base_of(cmd)
        rest = peeled[1] if peeled else []
        if name in PRINTERS and any(w.dynamic for w in rest) and "-v" not in [w.text for w in rest]:
            return True
        if name in SHOWERS and name != "xargs" and not reads_of(name, rest):
            return True  # cat, head, tr.. with no file: they copy the loop's input out
        if INTERPRETER.match(name) or name in SHELLS:
            return True
        if any(w.text in ("while", "until", "for") for w in words[:2]):
            if not inner:
                return False
            inner -= 1
    return False


def any_of(globs):
    """One pattern for a space-separated list of shell `case` globs, in any letter case."""
    return re.compile("|".join(fnmatch.translate(g) for g in globs.split()) or r"(?!)", re.I)


class Rules(object):
    """The guard's deny list and private-key pattern, applied the way the guard applies them."""

    def __init__(self, safe, names, paths, ssh_safe, key):
        self.safe, self.names, self.paths, self.ssh_safe = [any_of(globs) for globs in (safe, names, paths, ssh_safe)]
        self.key = re.compile(key.encode())
        self.real = {}  # directory -> its real path

    def listed(self, path):
        base = path.rsplit("/", 1)[-1]
        if self.safe.match(base):
            return False
        if self.names.match(base) or self.paths.match(path):
            return True
        return "/.ssh/" in path.lower() and not self.ssh_safe.match(base)

    def refuses(self, path, cwd):
        """Would the guard refuse this file, by the name it resolves to or by a private key in its first 4 KB?"""
        full = os.path.join(cwd, os.path.expanduser(path))
        try:
            info = os.lstat(full)
            if stat.S_ISLNK(info.st_mode):
                full = os.path.realpath(full)
                info = os.stat(full)
            else:
                head, base = os.path.split(full)
                if head not in self.real:
                    self.real[head] = os.path.realpath(head)
                full = os.path.join(self.real[head], base)
            if self.listed(full):
                return True
            if not stat.S_ISREG(info.st_mode):
                return False
            with open(full, "rb") as handle:
                return bool(self.key.search(handle.read(4096)))
        except (OSError, ValueError):
            return self.listed(os.path.realpath(full))


class Scan(object):
    def __init__(self, cwd, rules=None):
        self.cwd, self.rules = cwd, rules
        self.budget = MAX_MATCHES
        self.found = []  # (kind, who, path), in order, each path once per kind
        self.seen = set()

    def emit(self, kind, who, path):
        if not path or (kind, path) in self.seen:
            return
        self.seen.add((kind, path))
        if kind == "read" and self.rules and "$" not in path and "`" not in path and not self.rules.refuses(path, self.cwd):
            return  # the guard would let it through: nothing to send back
        self.found.append((kind, who, re.sub(r"[\t\r\n]+", " ", path)))

    def words_named(self, text, who):
        """A command that cannot be read: hand over every word that might name a credential file, by name only."""
        for word in TOKEN.findall(re.sub(r"[\\'\"]", "", text)):
            if HINT.search(word):
                self.emit("name", who, word)

    # ---- words ------------------------------------------------------------
    def values(self, word, state):
        """The strings a word can be: $'..' decoded, variables with a known value filled in, braces expanded. One that still holds
        a $ or a backtick is a value nobody can know."""
        if not word.dynamic:
            return [word.text]
        text = ANSI_C.sub(ansi_c, word.text)
        outs, at = [""], 0
        for ref in VARREF.finditer(text):
            name, op = ref.group(1) or ref.group(3), (ref.group(2) or "").lstrip(":")
            known = state.vars.get(name) or None  # an empty array says nothing about what the word becomes
            if known is None and name == "HOME":
                known = [os.path.expanduser("~")]
            elif known is None and name == "PWD":
                known = [state.cwd or self.cwd]
            if op.startswith("+"):
                choices = [ref.group(0)]  # ${name:+text}: the value itself is not used
            elif known is not None:
                choices = known
            elif op[:1] in ("-", "="):
                choices = [op[1:].strip("'\"")]  # the default of an unset variable
            else:
                choices = [ref.group(0)]
            outs = [out + text[at:ref.start()] + choice for out in outs for choice in choices][:MAX_VALUES]
            at = ref.end()
        return [value for out in outs for value in braced(out + text[at:])][:MAX_VALUES]

    def name_of(self, word, state):
        """The command's name, lower-cased (a case-insensitive disk runs CAT as cat); None when it cannot be known."""
        value = self.values(word, state)[0]
        base = os.path.basename(value).lower().lstrip("=")  # zsh: =cat
        return None if value.startswith(("$(", "`")) or "$" in base or "`" in base else base

    def paths(self, value, word, state):
        """The value as the files it stands for: relative to an earlier `cd`, and what a glob in it matches."""
        if state.cwd and not value.startswith(("/", "~")):
            value = os.path.join(state.cwd, value)
        if not (word.dynamic and GLOB.search(value)):
            return [value]
        pattern = os.path.expanduser(value)
        if not os.path.isabs(pattern):
            pattern = os.path.join(glob.escape(self.cwd), pattern)
        matches = sorted(glob.glob(pattern))
        opened, rest = matches[:self.budget], matches[self.budget:]
        self.budget -= len(opened)
        for path in rest:  # past the cap nothing is opened, and a credential name among the rest is still refused
            if self.rules is None or self.rules.listed(path):
                self.emit("name", "a glob", path)
        return [value] + opened

    def listed(self, cmd, state):
        """The names a command prints for another to use: echo's words, ls operands, find's start points and patterns,
        and the program `which` or `command -v` locates."""
        words = plain(cmd.words)
        lead = [w.text for w in words[:2]]
        if lead[:1] == ["which"] or lead in (["command", "-v"], ["type", "-p"], ["type", "-P"]):
            return [w for w in words[1:] if not w.text.startswith("-")]
        peeled = peel(words)
        if not peeled or peeled[0] is None:
            return []
        name, rest = self.name_of(peeled[0], state), peeled[1]
        if name in ("echo", "printf"):
            return [Word(part, w.dynamic) for w in rest if not w.text.startswith("-") for part in w.text.split()]
        if name == "ls":
            return operands(rest)
        if name == "find":
            return find_names(rest)
        if name == "git" and [w.text for w in rest[:1]] == ["ls-files"]:
            return operands(rest[1:])
        return []

    def substituted(self, text, subs, state):
        """The names the substitutions inside `text` print, where their commands say them."""
        return [word for sub in subs if sub.text in text for cmd in sub.cmds for word in self.listed(cmd, state) if word.text]

    # ---- what comes out -----------------------------------------------------
    def put(self, kind, who, path, sink):
        """sink None: the contents reach the transcript. A list: the output is kept (assigned, exported), so note where from."""
        if sink is None:
            self.emit(kind, who, path)
        else:
            sink.append(path)

    def put_tail(self, value, who, sink, strict=False):
        """An unknown directory cannot change a literal file name, so the name is judged as written; for the readers the
        hint rule covers, the directory too ($SSH_DIR/deploy). False when the file name itself is unknown."""
        last = value.rsplit("/", 1)[-1]
        if not last or re.search(r"[$`*?\[)}]", last):  # an expansion or a glob decides the name
            return False
        self.put("under" if strict and "/" in value else "name", who, value, sink)
        return True

    def read(self, words, state, sink, who, subs=(), strict=False):
        """These words name files whose contents come out. `strict`: hand a name that cannot be known to the guard's hint rule."""
        for word in words:
            if word.text in ("", "-") or word.text.startswith(("<(", ">(")):
                continue
            named = self.substituted(word.text, subs, state)
            for value in self.values(word, state):
                if "$" not in value and "`" not in value:
                    for path in self.paths(value, word, state):
                        self.put("read", who, path, sink)
                elif named:
                    self.read(named, state, sink, who)
                    self.put_tail(value, who, sink)
                elif not self.put_tail(value, who, sink, strict) and strict:
                    self.put("read", who, value, sink)

    def show(self, files, sink, who):
        """Files whose loaded contents are being printed."""
        for path in files:
            last = path.rsplit("/", 1)[-1]
            if ("$" in path or "`" in path) and "$" not in last and "`" not in last:
                self.put("name", who, path, sink)
            else:
                self.put("read", who, path, sink)

    def fed(self, names, state, sink, who):
        """Files a reader is handed by name (find, xargs); a credential directory is refused whole."""
        for word in names:
            if sink is None and SENSITIVE_DIR.search(word.text):
                self.emit("deny", who, word.text)
        self.read(names, state, sink, who)

    # ---- the walk -----------------------------------------------------------
    def script(self, text, state, sink, depth, who):
        """Read a command text in the shell `state` describes."""
        if depth > MAX_DEPTH:
            self.words_named(text, who)
            return
        text = LOCALE_QUOTE.sub("", text)
        for name, items in ARRAY.findall(text):
            state.vars[name] = [item.strip("'\"") for item in items.split()]
            state.arrays.add(name)
        lexer = ReadLexer(text)
        lexer.commands(None)
        if lexer.unparsed:
            self.words_named(text, "a command the guard cannot parse")
        self.level(lexer.cmds, lexer.owned, lexer, state, sink, depth)
        for hidden in lexer.hidden:  # substitutions inside ${..} and unquoted heredocs: they run
            self.script('"%s"' % hidden.replace('"', "'"), state, sink, depth + 1, who)

    def level(self, cmds, owned, lexer, state, sink, depth):
        if depth > MAX_DEPTH:
            self.words_named(lexer.s, "substitutions nested too deep")
            return
        for k, cmd in enumerate(cmds):
            subs = owned.get(k, [])
            for sub in subs:
                inner = sink
                if inner is None and self.kept(cmds, k, sub, state):
                    inner = []
                self.level(sub.cmds, sub.owned, lexer, state, inner, depth + 1)
                if sink is None and inner:
                    self.taint(cmd, sub, inner, state)
            self.command(cmds, k, subs, lexer, state, sink, depth)
        for k in sorted(key for key in owned if key >= len(cmds)):
            for sub in owned[k]:
                self.level(sub.cmds, sub.owned, lexer, state, sink, depth + 1)

    def kept(self, cmds, k, sub, state):
        """Does the substitution's output stay in the shell (assigned, exported, sourced, tested) instead of being shown?"""
        cmd = cmds[k]
        if state.xtrace or any(shouts(c) for c in sub.cmds):
            return False
        holders = [w for w in plain(cmd.words) if sub.text in w.text]
        in_body = any(sub.text in body for body in cmd.bodies)
        peeled = peel(plain(cmd.words))
        if peeled is None or not (holders or in_body):
            return False
        name, rest = peeled[0], peeled[1]
        if name is None:
            return True  # assignments only
        base = self.name_of(name, state)
        if base in KEEPERS:
            return "-p" not in [w.text for w in rest]
        if base == "done":
            return not loop_shows(cmds, k)
        return not in_body and all(w is not name and w not in rest for w in holders)  # KEY=$(..) cmd

    def taint(self, cmd, sub, files, state):
        """A kept value was read from these files: printing it later shows them."""
        names = [w.text.split("=", 1)[0].rstrip("+") for w in cmd.words if sub.text in w.text and ASSIGN.match(w.text)]
        for name in names:
            state.tainted[name] = list(files)
        if not names and base_of(cmd) not in ("test", "[", "[["):
            state.loaded += files

    def assign(self, words, subs, state):
        for word in words:
            name, _, value = word.text.partition("=")
            name = name.rstrip("+")
            if not value and name in state.arrays:
                continue  # the `name=` left of an array's parentheses: its items are already known
            values = self.values(Word(value, word.dynamic), state)
            if not any("$" in v or "`" in v for v in values):
                state.vars[name] = values
                continue
            named = self.substituted(value, subs, state)
            if named:
                state.vars[name] = [v for found in named for v in self.values(found, state)]
            else:
                state.vars.pop(name, None)

    def command(self, cmds, k, subs, lexer, state, sink, depth):
        cmd = cmds[k]
        words = plain(cmd.words)
        stdin = [cmd.words[j + 1] for j, w in enumerate(cmd.words[:-1]) if w.op and w.text in ("<", "<>")]
        if len(words) > 1 and words[0].text in ("for", "select"):
            items = []
            for word in words[3:]:
                named = self.substituted(word.text, subs, state)
                items += [v for found in (named or [word]) for v in self.values(found, state)]
            state.vars[words[1].text] = items[:MAX_VALUES]
            self.words_named(" ".join(items[MAX_VALUES:]), "a loop list")  # not followed, so judged by name
            return
        peeled = peel(words)
        if peeled is None:
            return
        name, rest, xargs, assigns = peeled
        if name is None:
            self.assign(assigns, subs, state)
            if not assigns:  # `< file` alone, or $(< file)
                self.read(stdin, state, sink, "<", subs, strict=True)
            return
        base = self.name_of(name, state)
        if base is None:  # the command word is built at run time
            located = self.substituted(name.text, subs, state)
            base = self.name_of(located[0], state) if located else held_program(name.text)
        if base is None:
            # $SUDO cat .env: a variable in front of the command that runs. Alone, it is a program like any other unknown one.
            inner = peel(rest)
            base = self.name_of(inner[0], state) if inner and inner[0] is not None else None
            if base is None or (reads_of(base, []) is None and base not in SHELLS and not INTERPRETER.match(base)):
                return
            rest = inner[1]
        self.builtin(base, rest, subs, state, sink)
        if (state.loaded or state.tainted) and reaches_terminal(cmds, k):
            self.printed(base, rest, cmd, state, sink)
        files = reads_of(base, rest)
        if files is not None:
            probed = reads_of(base, rest + [PROBE]) if xargs else []
            if PROBE in probed or any("{}" in w.text for w in probed if w is not PROBE):
                for source in cmd.upstream:
                    self.fed(self.listed(source, state), state, sink, "xargs " + base)
            self.read(files, state, sink, base, subs, strict=base in CLASSIC)
        elif base == "find":
            self.find_exec(rest, state, sink)
        elif base in SHELLS:
            if xargs and READER_WORD.search(" ".join(w.text for w in rest)):
                for source in cmd.upstream:
                    self.fed(self.listed(source, state), state, sink, "xargs " + base)
            self.shell(cmd, rest, lexer, state, sink, depth)
        elif base == "eval":
            self.script(" ".join(self.values(w, state)[0] for w in rest), state, sink, depth + 1, "eval")
        elif INTERPRETER.match(base):
            self.interpreter(base, cmd, rest, lexer, state, sink, depth)
        elif base == "ssh":
            self.ssh(cmd, rest, lexer, sink, depth)
        elif base in CONTAINERS:
            self.container(cmd, rest, subs, lexer, sink, depth)
        if stdin:
            self.redirect_in(base, rest, cmds, k, stdin, subs, state, sink)

    def redirect_in(self, base, rest, cmds, k, stdin, subs, state, sink):
        """`cmd < file`: read out unless the command keeps what it takes to itself."""
        files = [v for w in stdin for v in self.values(w, state)]
        if base in ("read", "mapfile", "readarray"):
            for name in [w.text for w in rest if not w.text.startswith("-")] + ["REPLY", "MAPFILE"]:
                state.tainted[name] = files
            return
        if base == "done" and not loop_shows(cmds, k):
            state.loaded += files
            return
        probe = reads_of(base, rest + [PROBE])
        if base in CONSUMERS or (probe is not None and PROBE not in probe):
            return
        self.read(stdin, state, sink, base + " <", subs, strict=base in CLASSIC)

    def builtin(self, base, rest, subs, state, sink):
        """What the shell's own words change: variables, the directory, tracing, sourced files."""
        texts = [w.text for w in rest]
        if base in ("export", "declare", "typeset", "local", "readonly"):
            self.assign([w for w in rest if ASSIGN.match(w.text)], subs, state)
        elif base in ("cd", "pushd"):
            words = [w for w in rest if not w.text.startswith("-")]
            target = self.values(words[-1], state)[0] if words else "~"
            if "$" not in target and "`" not in target:
                state.cwd = os.path.normpath(os.path.join(state.cwd or self.cwd, os.path.expanduser(target)))
        elif base == "set":
            for j, text in enumerate(texts):
                if text in ("-o", "+o") and texts[j + 1:j + 2] in (["xtrace"], ["verbose"]):
                    state.xtrace = text == "-o"
                elif re.match(r"^[-+][a-zA-Z]*[xv]", text):
                    state.xtrace = text[0] == "-"
        elif base in ("source", "."):
            state.loaded += [v for w in rest[:1] for v in self.values(w, state) if not v.startswith("<(")]
            if state.xtrace:
                self.show(state.loaded, sink, "source with set -x")

    def printed(self, base, rest, cmd, state, sink):
        """Loaded values this command puts on the terminal are the files they came from, read out."""
        texts = [w.text for w in rest]
        everything = state.loaded + [f for files in state.tainted.values() for f in files]
        files = []
        if base == "printenv":
            files = everything if not texts or any(t not in SAFE_VARS for t in texts) else []
        elif base == "env" or (base == "set" and not texts):
            files = everything
        elif base in ("export", "declare", "typeset", "readonly") and all(t.startswith("-") for t in texts):
            files = everything
        elif base in PRINTERS and "-v" not in texts[:1]:
            # echo and printf show their words; cat, tee, head.. show a here-string or heredoc (their words are file names).
            shown = [w.text for w in rest if w.dynamic] if base in ("echo", "printf", "print") else cmd.bodies
            for text in shown:
                for ref in REFS.finditer(text):
                    if ref.group(1) and ref.group(2).lstrip(":").startswith("+"):
                        continue
                    name = ref.group(1) or ref.group(3)
                    if name in state.tainted:
                        files += state.tainted[name]
                    elif name not in SAFE_VARS and name not in state.vars:
                        files += state.loaded
        self.show(files, sink, base)

    def piped(self, cmd, state):
        """What echo or printf right before in the pipeline send a shell or an interpreter as its script."""
        out = []
        for source in cmd.upstream[-1:]:
            peeled = peel(plain(source.words))
            if peeled and base_of(source) in ("echo", "printf"):
                text = " ".join(self.values(w, state)[0] for w in peeled[1] if not w.text.startswith("-"))
                out.append(text.replace("\\n", "\n"))
        return out

    def shell(self, cmd, rest, lexer, state, sink, depth):
        """sh/bash/zsh: the -c string, a heredoc or here-string, or echo piped in is a command text like any other."""
        code, k, trace = None, 0, False
        while k < len(rest):
            text = rest[k].text
            if not text.startswith(("-", "+")) or text in ("-", "+", "--"):
                break
            if text in ("-o", "+o", "-O", "+O"):
                trace = trace or [w.text for w in rest[k + 1:k + 2]] in (["xtrace"], ["verbose"])
                k += 2
                continue
            if not text.startswith("--"):
                trace = trace or "x" in text or "v" in text
                if "c" in text:
                    code = rest[k + 1] if k + 1 < len(rest) else None
                    break
            k += 1
        if code is not None:
            texts = self.values(code, state)[:1]
        elif k < len(rest) and rest[k].text not in ("-", "--"):
            return  # a script file: what it reads is not in this command
        else:
            texts = [lexer.raw_bodies.get(b, b) for b in cmd.bodies] or self.piped(cmd, state)
        was, state.xtrace = state.xtrace, state.xtrace or trace
        for text in texts:
            self.script(text, state, sink, depth + 1, "a shell script string")
        state.xtrace = was

    def interpreter(self, base, cmd, rest, lexer, state, sink, depth):
        """python/node/ruby/perl..: a one-liner (or a heredoc) that opens a file, and -n/-p loops over file operands."""
        python = base.startswith(("python", "pypy"))
        flags = "c" if python else {"php": "r", "node": "ep", "nodejs": "ep", "bun": "ep", "deno": "ep", "perl": "eE"}.get(base, "e")
        codes, argv, loop, k = [], [], False, 0
        while k < len(rest):
            text = rest[k].text
            if python and text == "-m":
                if [w.text for w in rest[k + 1:k + 2]] == ["json.tool"]:
                    self.read(operands(rest[k + 2:])[:1], state, sink, "python -m json.tool")
                return
            if text.startswith(("--eval=", "--print=")):
                codes.append(Word(text.split("=", 1)[1], rest[k].dynamic))
            elif text in ("--eval", "--print") and k + 1 < len(rest):
                k += 1
                codes.append(rest[k])
            elif text in ("-", "--"):
                argv = rest[k + 1:]
                break
            elif text.startswith("--"):
                k += 1
                continue
            elif text.startswith("-") and len(text) > 1:
                cluster = text[1:]
                at = next((j for j, char in enumerate(cluster) if char in flags), None)
                if base in ("perl", "ruby"):
                    loop = loop or bool(set("np") & set(cluster[:at]))
                if at is not None:
                    if cluster[at + 1:]:
                        codes.append(Word(cluster[at + 1:], rest[k].dynamic))
                    elif k + 1 < len(rest):
                        k += 1
                        codes.append(rest[k])
                    if python:
                        argv = rest[k + 1:]
                        break
            elif not codes:
                return  # a script file: what it reads is not in this command
            else:
                argv = rest[k:]
                break
            k += 1
        who = base + " one-liner"
        if loop:
            self.read(argv, state, sink, who)
        texts = [self.values(w, state)[0] for w in codes] or [lexer.raw_bodies.get(b, b) for b in cmd.bodies]
        for code in texts or self.piped(cmd, state):
            if state.loaded and PRINTS_ENV.search(code):
                self.show(state.loaded, sink, who)
            found = code_reads(code)
            if found is None:
                continue
            paths, shells = found
            self.read([Word(path) for path in paths], state, sink, who)
            if re.search(r"argv|ARGV|ARGF|\bgets\b|<>", code):
                self.read(argv, state, sink, who)
            for text in shells:
                self.script(text, state, sink, depth + 1, who)

    def ssh(self, cmd, rest, lexer, sink, depth):
        """The remote command runs in a shell of its own, and what it prints comes back."""
        k = 0
        while k < len(rest) and rest[k].text.startswith("-"):
            k += 2 if len(rest[k].text) == 2 and rest[k].text[1] in "BbcDEeFIiJLlmOoPpQRSWw" else 1
        remote = rest[k + 1:]
        text = " ".join(w.text for w in remote) if remote else "\n".join(lexer.raw_bodies.get(b, b) for b in cmd.bodies)
        self.script(text, State(), sink, depth + 1, "ssh")

    def container(self, cmd, rest, subs, lexer, sink, depth):
        """docker/kubectl exec|run: from the first reader, shell or interpreter on, the words are a command in the container."""
        texts = [w.text for w in rest]
        start = next((k for k, t in enumerate(texts) if t in ("exec", "run")), None)
        if start is None:
            return
        for k in range(start + 1, len(rest)):
            inner = os.path.basename(texts[k]).lower()
            if inner in SHELLS or INTERPRETER.match(inner) or reads_of(inner, []) is not None:
                nested = Cmd(cmd.upstream)
                nested.words, nested.bodies = rest[k:], cmd.bodies
                self.command([nested], 0, subs, lexer, State(), sink, depth + 1)
                return

    def find_exec(self, rest, state, sink):
        """find -exec READER {}: the files are the ones find's start points and patterns name."""
        k, names = 0, find_names(rest)
        while k < len(rest):
            if rest[k].text not in ("-exec", "-execdir", "-ok", "-okdir"):
                k += 1
                continue
            end = next((j for j in range(k + 1, len(rest)) if rest[j].text in (";", "+")), len(rest))
            words, k = rest[k + 1:end], end + 1
            peeled = peel(words)
            if not peeled or peeled[0] is None:
                continue
            base = self.name_of(peeled[0], state)
            files = reads_of(base, peeled[1]) if base else None
            if files is not None:
                if any("{}" in w.text for w in files):
                    self.fed(names, state, sink, "find -exec " + base)
                self.read([w for w in files if "{}" not in w.text], state, sink, "find -exec " + base)
            elif base in SHELLS and READER_WORD.search(" ".join(w.text for w in peeled[1])):
                self.fed(names, state, sink, "find -exec " + base)


def main():
    arm(TIMEOUT_S)
    command = sys.stdin.buffer.read().decode("utf-8", "replace")
    scan = Scan(sys.argv[1] if len(sys.argv) > 1 else os.getcwd(), Rules(*sys.argv[2:7]) if len(sys.argv) > 6 else None)
    try:
        scan.script(command, State(), None, 0, "command")
    except Exception as exc:  # what could not be read is judged by the names in it
        scan.words_named(command, "a command the guard could not parse: %s" % type(exc).__name__)
    arm(0)
    sys.stdout.write("".join("%s\t%s\t%s\n" % row for row in scan.found))
    return 0


if __name__ == "__main__":
    sys.exit(main())
