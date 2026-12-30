"""`hmd secret`: keep a key in the project's .env and use it by NAME, so its value never has to be pasted into a chat.

No command here prints a value. A value is read from a person at a terminal (`set`) or from .env (`run`, `push`), never from an argument.
`run` puts it in one command's environment and masks it in that command's output; `push` sends it over ssh stdin, never in argv.
"""
import base64
import json
import os
import re
import select
import subprocess
import sys
import tempfile
import termios
import threading
import urllib.parse

USAGE = """usage: hmd secret set NAME
       hmd secret list
       hmd secret run NAME[,NAME2] -- COMMAND [ARGS...]
       hmd secret push NAME [user@]host:/path/to/.env

Keep a key in the project's .env and use it by NAME, so its value never has to be pasted into a chat.
  set   type or paste the value at this terminal (hidden). Writes .env at the git root, mode 0600, and makes git ignore it.
  list  the names in .env, never the values.
  run   COMMAND gets the named values in its environment; they are masked in what it prints, not in a file it writes nor after it
        transforms them.
  push  copy one entry to a server over ssh stdin (never as an argument); the remote file is 0600, the line updated, not repeated.
Editing .env by hand works too.

Tools that take a secret on stdin (printf is a shell builtin, so the value is in no process's arguments):
  hmd secret run X -- sh -c 'printf %s "$X" | gh secret set X'
  hmd secret run X -- sh -c 'printf %s "$X" | wrangler secret put X'
  hmd secret run X -- sh -c 'printf %s "$X" | vercel env add X production'
  hmd secret run X -- sh -c 'printf %s "$X" | docker login -u USER --password-stdin'
  hmd secret run X -- sh -c 'printf %s "$X" | kubectl create secret generic app --from-file=X=/dev/stdin'"""

NAME_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]{0,127}\Z")
ENTRY_RE = re.compile(r"[ \t]*(?:export[ \t]+)?([A-Za-z_][A-Za-z0-9_]*)[ \t]*=[ \t]*")
BARE_RE = re.compile(r"[A-Za-z0-9_./:@%+=,-]+\Z")
# Values of this shape are settings, not secrets: masking them would only blur a command's output.
SETTING_RE = re.compile(r"[0-9.]+|true|false|yes|no|on|off|null|none|debug|info|warn|warning|error|production|development|staging|test|local|localhost|utf-?8", re.I)
DEST_RE = re.compile(r"(?:(?P<user>[A-Za-z0-9_][A-Za-z0-9_.-]{0,63})@)?(?P<host>[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?|\[[0-9A-Fa-f:]{2,45}\])"
                     r":(?P<path>[A-Za-z0-9_~./-]{1,512})\Z")
ESCAPES = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", '"': '"', "$": "$"}
# Runs on the server under `sh -c '...'`, so it holds no single quote. The NAME=value line comes on stdin; @PATH@ is already validated.
REMOTE_SCRIPT = r"""set -eu
umask 077
p="@PATH@"
case "$p" in "~/"*) p="$HOME/${p#??}" ;; esac
d=$(dirname "$p")
[ -d "$d" ] || { echo "no such directory on the server: $d" >&2; exit 3; }
[ ! -L "$p" ] || { echo "not writing through a symbolic link on the server: $p" >&2; exit 4; }
[ ! -e "$p" ] || [ -f "$p" ] || { echo "not a regular file on the server: $p" >&2; exit 5; }
IFS= read -r line
name=${line%%=*}
t=$(mktemp "$d/.hmd-secret.XXXXXX")
trap "rm -f \"$t\"" EXIT
found=0
if [ -f "$p" ]; then
  while IFS= read -r old || [ -n "$old" ]; do
    case "$old" in "$name="\"*|"export $name="\"*)
      case "${old#*=\"}" in *\"*) ;; *) echo "the server file holds $name over several lines; edit it by hand" >&2; exit 6 ;; esac ;;
    esac
    case "$old" in
      "$name="*) [ "$found" = 1 ] || printf "%s\n" "$line"; found=1 ;;
      "export $name="*) [ "$found" = 1 ] || printf "export %s\n" "$line"; found=1 ;;
      *) printf "%s\n" "$old" ;;
    esac
  done < "$p" > "$t"
fi
[ "$found" = 1 ] || printf "%s\n" "$line" >> "$t"
chmod 600 "$t"
mv -f "$t" "$p"
trap - EXIT"""


class Refuse(Exception):
    """Something this command will not do; the message is for the person and never holds a value."""


def check_name(name):
    if not NAME_RE.match(name):
        raise Refuse("NAME must be a plain variable name (letters, digits and _, not starting with a digit).")
    return name


# ── .env ──

def project_root():
    try:
        done = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return os.getcwd()
    top = done.stdout.strip()
    return top if done.returncode == 0 and top else os.getcwd()


def env_path():
    return os.path.join(project_root(), ".env")


def read_text(path):
    if os.path.islink(path):
        raise Refuse("%s is a symbolic link; it is not followed." % path)
    try:
        with open(path, encoding="utf-8", errors="surrogateescape", newline="") as fh:
            return fh.read()
    except FileNotFoundError:
        return ""


def unescape(written):
    return re.sub(r"\\(.)", lambda m: ESCAPES.get(m.group(1), m.group(0)), written, flags=re.S)


def parse_env(text):
    """[(name, value, written, start, end)] for every assignment: `written` is the value as it stands in the file (inside its quotes),
    start..end the slice of the whole entry, newline included."""
    entries, pos, size = [], 0, len(text)
    while pos < size:
        line_end = text.find("\n", pos)
        line_end = size if line_end < 0 else line_end
        match = ENTRY_RE.match(text, pos, line_end)
        if not match:
            pos = line_end + 1
            continue
        at = match.end()
        quote = text[at:at + 1]
        if quote in ("'", '"'):
            close = at + 1
            while close < size and text[close] != quote:
                close += 2 if quote == '"' and text[close] == "\\" else 1
            written = text[at + 1:min(close, size)]
            value = unescape(written) if quote == '"' else written
            newline = text.find("\n", min(close, size))
            end = size if newline < 0 else newline + 1
        else:
            written = re.split(r"[ \t]#", text[at:line_end], maxsplit=1)[0].rstrip()
            value, end = written, min(line_end + 1, size)
        entries.append((match.group(1), value, written, pos, end))
        pos = end
    return entries


def written_form(value):
    """The value as it is written after NAME=: bare when that is unambiguous, else quoted; always on one line."""
    if BARE_RE.match(value):
        return value
    if not any(c in value for c in "'\n\r"):
        return "'%s'" % value
    escaped = value.replace("\\", "\\\\").replace('"', '\\"').replace("$", "\\$").replace("\n", "\\n").replace("\r", "\\r")
    return '"%s"' % escaped


def upsert(text, name, value):
    """`text` with NAME set to `value`: the first definition rewritten in place (keeping `export`), later ones removed, else appended."""
    line = "%s=%s\n" % (name, written_form(value))
    found = [e for e in parse_env(text) if e[0] == name]
    if not found:
        return text + ("\n" if text and not text.endswith("\n") else "") + line
    out, cursor = [], 0
    for index, (_, _, _, start, end) in enumerate(found):
        out.append(text[cursor:start])
        if index == 0:
            export = "export " if re.match(r"[ \t]*export[ \t]", text[start:end]) else ""
            out.append(export + line)
        cursor = end
    out.append(text[cursor:])
    return "".join(out)


def write_private(path, text):
    """Replace `path` atomically with a 0600 file holding `text`."""
    handle, tmp = tempfile.mkstemp(prefix=".env.hmd-", dir=os.path.dirname(path))
    try:
        os.fchmod(handle, 0o600)
        with os.fdopen(handle, "w", encoding="utf-8", errors="surrogateescape", newline="") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def git_rc(root, *args):
    return subprocess.run(["git", "-C", root, *args], capture_output=True, timeout=10).returncode


def ensure_ignored(root):
    """A key must not reach a commit: refuse a tracked .env, else make sure git ignores it (before anything is written)."""
    try:
        if git_rc(root, "rev-parse", "--is-inside-work-tree") != 0:
            return
    except OSError:
        return
    if git_rc(root, "ls-files", "--error-unmatch", "--", ".env") == 0:
        raise Refuse(".env is tracked by git, so a key in it would be committed. Run `git rm --cached .env`, commit that, then try again.")
    if git_rc(root, "check-ignore", "-q", "--", ".env") == 0:
        return
    ignore = os.path.join(root, ".gitignore")
    existing = read_text(ignore)
    with open(ignore, "a", encoding="utf-8") as fh:
        fh.write(("\n" if existing and not existing.endswith("\n") else "") + ".env\n")
    if git_rc(root, "check-ignore", "-q", "--", ".env") != 0:
        raise Refuse("git still does not ignore .env (some rule un-ignores it). Fix .gitignore, then try again.")


# ── set ──

def drain(fd):
    data = bytearray()
    while select.select([fd], [], [], 0.15)[0]:
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        data += chunk
    return data


def cleaned(raw):
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise Refuse("that was not text; nothing was saved.")
    return text.replace("\x1b[200~", "").replace("\x1b[201~", "").strip()


def read_hidden(prompt):
    """One value typed or pasted at the controlling terminal, never echoed. Input is read unbuffered, so a long value is not cut at the
    terminal's line limit; a `-----BEGIN` block is read up to its END line."""
    fd = os.open("/dev/tty", os.O_RDWR | os.O_NOCTTY)
    saved = termios.tcgetattr(fd)
    quiet = termios.tcgetattr(fd)
    quiet[3] &= ~(termios.ECHO | termios.ICANON | termios.ISIG)
    quiet[6][termios.VMIN], quiet[6][termios.VTIME] = 1, 0
    buf = bytearray()
    try:
        termios.tcsetattr(fd, termios.TCSAFLUSH, quiet)
        os.write(fd, prompt.encode("utf-8"))
        while True:
            byte = os.read(fd, 1)
            if byte in (b"", b"\x03") or (byte == b"\x04" and not buf):
                raise Refuse("cancelled; nothing was saved.")
            if byte in (b"\x7f", b"\x08"):
                while buf and (buf[-1] & 0xC0) == 0x80:
                    buf.pop()
                del buf[-1:]
            elif byte == b"\x15":
                buf.clear()
            elif byte not in (b"\n", b"\r"):
                buf += byte
            else:
                text = cleaned(buf)
                if text.startswith("-----BEGIN") and not re.search(r"-----END [A-Z0-9 ]*-----\Z", text):
                    buf += b"\n"
                    continue
                if cleaned(drain(fd)):
                    raise Refuse("that value has several lines and is not a -----BEGIN key block; nothing was saved. Put it in .env by hand.")
                return text
    finally:
        os.write(fd, b"\n")
        termios.tcsetattr(fd, termios.TCSAFLUSH, saved)
        os.close(fd)


def cmd_set(name):
    check_name(name)
    if not sys.stdin.isatty():
        raise Refuse("`set` takes the value only from a person at a terminal. Run it yourself in a terminal; a value is never read from a pipe or an argument.")
    root = project_root()
    path = os.path.join(root, ".env")
    read_text(path)
    ensure_ignored(root)
    value = read_hidden("Value for %s (input hidden, Enter saves): " % name)
    if not value or "\0" in value:
        raise Refuse("nothing entered; nothing was saved.")
    write_private(path, upsert(read_text(path), name, value))
    print("saved %s to %s (mode 0600, ignored by git). Use it by name: hmd secret run %s -- <command>" % (name, path, name))
    return 0


def cmd_list():
    names = []
    for entry in parse_env(read_text(env_path())):
        if entry[0] not in names:
            names.append(entry[0])
    for name in names:
        print(name)
    return 0


def load_values(names):
    """(entries, {name: value}) for the .env of this project; refuses when one of `names` is not there."""
    path = env_path()
    entries = parse_env(read_text(path))
    values = {e[0]: e[1] for e in entries}
    missing = [n for n in names if n not in values]
    if missing:
        raise Refuse("%s is not in %s. Add it yourself in a terminal: hmd secret set %s" % (", ".join(missing), path, missing[0]))
    return entries, values


# ── masking ──

def printed_forms(value):
    """The ways a value is likely to show up in a command's output: itself, escaped, percent/hex encoded, or inside base64."""
    data = value.encode("utf-8", "surrogateescape")
    forms = {value, json.dumps(value)[1:-1], json.dumps(value, ensure_ascii=False)[1:-1], urllib.parse.quote(value, safe=""),
             urllib.parse.quote_plus(value), data.hex(), data.hex().upper()}
    for shift in (0, 1, 2):
        for encode in (base64.b64encode, base64.urlsafe_b64encode):
            # Only the characters the value alone decides, so it is found wherever it sits inside a longer string (user:value).
            stable = encode(b"\0" * shift + data).decode()[-(-shift * 8 // 6):(shift + len(data)) * 8 // 6]
            if len(stable) >= 8:
                forms.add(stable)
    forms.update(line for line in value.splitlines() if len(line) >= 8)
    return {f for f in forms if len(f) >= 3}


def mask_table(entries, names):
    """{bytes to hide: bytes shown instead} for the asked names and for every other .env value that is not a plain setting."""
    table = {}
    for name, value, written, _, _ in entries:
        wanted = name in names
        if len(value) < (3 if wanted else 6) or (not wanted and SETTING_RE.fullmatch(value)):
            continue
        label = ("[hmd secret: %s]" % name).encode("utf-8")
        for form in printed_forms(value) | ({written} if len(written) >= 6 else set()):
            table.setdefault(form.encode("utf-8", "surrogateescape"), label)
    return table


def held_back(buf, patterns):
    """Length of the longest tail of `buf` that could be the start of a pattern still being written."""
    best = 0
    for pattern in patterns:
        at = buf.find(pattern[:1], max(0, len(buf) - len(pattern) + 1))
        while at >= 0 and len(buf) - at > best:
            if pattern.startswith(buf[at:]):
                best = len(buf) - at
                break
            at = buf.find(pattern[:1], at + 1)
    return best


def emit(fd, data):
    while data:
        try:
            data = data[os.write(fd, data):]
        except OSError:
            return


def pump(source, sink_fd, table):
    """Copy a command's pipe to our output with every pattern replaced, even one split across writes; a prompt is not delayed."""
    patterns = sorted(table, key=len, reverse=True)
    regex = re.compile(b"|".join(re.escape(p) for p in patterns)) if patterns else None
    pending = b""
    while True:
        chunk = source.read1(65536)
        pending += chunk
        cut = len(pending)
        if regex and chunk:
            cut -= held_back(pending, patterns)
            for match in regex.finditer(pending):
                if match.start() < cut < match.end():
                    cut = match.start()
        out, pending = pending[:cut], pending[cut:]
        emit(sink_fd, regex.sub(lambda m: table[m.group(0)], out) if regex else out)
        if not chunk:
            return


def cmd_run(args):
    if "--" not in args:
        raise SystemExit(usage_error("run needs -- before the command"))
    split = args.index("--")
    names = [n for n in ",".join(args[:split]).split(",") if n]
    command = args[split + 1:]
    if not names or not command:
        raise SystemExit(usage_error("run needs at least one NAME and a command after --"))
    for name in names:
        check_name(name)
    entries, values = load_values(names)
    env = dict(os.environ)
    env.update({n: values[n] for n in names})
    table = mask_table(entries, names)
    sys.stdout.flush()
    try:
        child = subprocess.Popen(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except FileNotFoundError:
        print("heimdall secret: command not found: %s" % command[0], file=sys.stderr)
        return 127
    except PermissionError:
        print("heimdall secret: command is not executable: %s" % command[0], file=sys.stderr)
        return 126
    pumps = [threading.Thread(target=pump, args=(pipe, sink.fileno(), table), daemon=True)
             for pipe, sink in ((child.stdout, sys.stdout), (child.stderr, sys.stderr))]
    for thread in pumps:
        thread.start()
    while True:
        try:
            code = child.wait()
            break
        except KeyboardInterrupt:
            continue
    for thread in pumps:
        thread.join(timeout=5)
    return code if code >= 0 else 128 - code


# ── push ──

def parse_destination(destination):
    match = DEST_RE.match(destination)
    path = match.group("path") if match else ""
    if (not match or path.startswith("-") or path.endswith("/") or ".." in path.split("/")
            or ("~" in path and not (path.startswith("~/") and path.count("~") == 1))):
        raise Refuse("the destination must look like [user@]host:/path/to/.env, with no spaces, quotes, .. or shell characters.")
    host = match.group("host").strip("[]")
    return ("%s@%s" % (match.group("user"), host) if match.group("user") else host), path


def cmd_push(name, destination):
    check_name(name)
    target, path = parse_destination(destination)
    value = load_values([name])[1][name]
    if "\0" in value:
        raise Refuse("%s holds a NUL byte and cannot be sent." % name)
    line = ("%s=%s\n" % (name, written_form(value))).encode("utf-8", "surrogateescape")
    argv = ["ssh", "-T", "-o", "ConnectTimeout=15", "--", target, "sh -c '%s'" % REMOTE_SCRIPT.replace("@PATH@", path)]
    try:
        done = subprocess.run(argv, input=line, capture_output=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise Refuse("ssh could not run (%s); the value was not written." % type(exc).__name__)
    errors = done.stderr.decode("utf-8", "replace")
    for form in printed_forms(value):
        errors = errors.replace(form, "[hidden]")
    if done.returncode != 0:
        raise Refuse("ssh to %s failed (exit %d); the value was not written. %s" % (target, done.returncode, errors.strip()))
    print("pushed %s to %s:%s (mode 0600)" % (name, target, path))
    return 0


def usage_error(message):
    print("heimdall secret: %s\n%s" % (message, USAGE), file=sys.stderr)
    return 2


def main(argv):
    if argv and argv[0] in ("-h", "--help", "help"):
        print(USAGE)
        return 0
    verb, rest = (argv[0], argv[1:]) if argv else ("", [])
    try:
        if verb == "set" and len(rest) > 1:
            raise Refuse("a value is never taken as an argument (it would stay in your shell history). Run `hmd secret set NAME` and type it when asked.")
        if verb == "set" and len(rest) == 1:
            return cmd_set(rest[0])
        if verb == "list" and not rest:
            return cmd_list()
        if verb == "run":
            return cmd_run(rest)
        if verb == "push" and len(rest) == 2:
            return cmd_push(rest[0], rest[1])
        return usage_error("expected set NAME, list, run NAME -- COMMAND, or push NAME [user@]host:/path")
    except Refuse as refusal:
        print("heimdall secret: %s" % refusal, file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
