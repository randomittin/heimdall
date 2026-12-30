"""Samples for test/paste-secret-filter.test.sh: every value is assembled here at run time from parts, so no key-shaped literal sits in the
repository. Run as `python3 secret_kinds.py BIN_LIB FILTER TMP`; prints "PASS <claim>" / "FAIL <claim>" lines.

  table     every kind of key x every position it can sit in (sentence, glued to words, JSON, URL, curl header, broken over lines, broken by
            spaces, zero-width characters inside, base64, spelled out), through the detector AND through the hook a person really meets
            (so the shell pre-filter is proved not to hide anything from the classifier).
  ordinary  prompts that must pass.
"""
import base64
import json
import os
import random
import subprocess
import sys

LIB, FILTER, TMP = sys.argv[1:4]
sys.path.insert(0, LIB)
import paste_secret_filter as psf  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from secret_prompts import EXAMPLES, PROMPTS  # noqa: E402

RNG = random.Random(20261230)
LOWER, UPPER, DIGIT, HEXL = "abcdefghjkmnpqrstuvwxyz", "ABCDEFGHJKMNPQRSTUVWXYZ", "23456789", "abcdef"


def mixed(n):
    """n characters in (lower, upper, digit) triples, so any piece of two or more reads as random."""
    out = []
    while len(out) < n:
        out += [RNG.choice(LOWER), RNG.choice(UPPER), RNG.choice(DIGIT)]
    return "".join(out[:n])


def hexa(n):
    out = []
    while len(out) < n:
        out += [RNG.choice(DIGIT), RNG.choice(HEXL), RNG.choice(DIGIT)]
    return "".join(out[:n])


def j(*parts):
    return "".join(parts)


KINDS = {
    "anthropic": j("sk", "-ant-", "api03-", mixed(60)),
    "openai-project": j("sk", "-proj-", mixed(48)),
    "openai-legacy": j("sk", "-", mixed(48)),
    "openrouter": j("sk", "-or-v1-", hexa(64)),
    "stripe-live": j("sk", "_live_", mixed(48)),
    "stripe-restricted": j("rk", "_test_", mixed(36)),
    "stripe-webhook": j("wh", "sec_", mixed(32)),
    "razorpay": j("rz", "p_live_", mixed(14)),
    "huggingface": j("h", "f_", mixed(34)),
    "npm": j("np", "m_", mixed(36)),
    "gitlab": j("gl", "pat-", mixed(20)),
    "sendgrid": j("S", "G.", mixed(22), ".", mixed(43)),
    "twilio": j("S", "K", hexa(32)),
    "slack-token": j("xo", "xb-", "2837465192-", mixed(24)),
    "slack-webhook": j("https://hooks.", "slack.com/services/T", "0AB1CD2EF/B", "0GH3JK4LM/", mixed(24)),
    "discord-webhook": j("https://discord.", "com/api/webhooks/", "112233445566778899/", mixed(68)),
    "telegram": j("8123456789", ":", "AA", mixed(33)),
    "digitalocean": j("do", "p_v1_", hexa(64)),
    "vercel": j("vc", "p_", mixed(48)),
    "github-token": j("gh", "p_", mixed(36)),
    "github-fine": j("git", "hub_pat_", mixed(22), "_", mixed(59)),
    "aws-id": j("AK", "IA", "3TZ7QW9LMNBVCXZQ"),
    "google": j("AI", "za", mixed(35)),
    "groq": j("gs", "k_", mixed(52)),
    "shopify": j("shp", "at_", hexa(32)),
    "pypi": j("py", "pi-", "AgEIcHlwaS5vcmc", mixed(60)),
    "jwt": j("ey", "JhbGciOiJIUzI1NiJ9.", "ey", "JzdWIiOiIxMjM0In0.", mixed(43)),
}


def split(k, sep):
    a, b = len(k) // 2, 3 * len(k) // 4
    return k[:a] + sep + k[a:b] + sep + k[b:]


POSITIONS = {
    "in a sentence": lambda k: "please use %s to deploy it" % k,
    "glued to words": lambda k: "theoneis%szzz" % k,
    "in JSON": lambda k: json.dumps({"api_key": k, "debug": True}),
    "in a URL": lambda k: "https://api.example.com/v1/things?access_token=%s&page=2" % k,
    "in a curl header": lambda k: 'curl -H "Authorization: Bearer %s" https://api.example.com' % k,
    "broken over lines": lambda k: "here it is\n%s\nthanks" % split(k, "\n"),
    "broken by spaces": lambda k: "here it is %s thanks" % split(k, "  "),
    "zero-width inside": lambda k: "use %s now" % (k[:5] + chr(0x200B) + k[5:12] + chr(0x2060) + k[12:]),
    "base64": lambda k: "value %s end" % base64.b64encode(k.encode()).decode(),
}
SPELLED = ("anthropic", "stripe-live", "github-token", "npm")
# A webhook is a whole URL: it is not glued to words, put inside another URL or base64 encoded here.
SKIP = {(kind, where) for kind in ("slack-webhook", "discord-webhook") for where in ("glued to words", "base64", "in a URL")}

pem_body = "\n".join(mixed(64) for _ in range(4))
HEAD = "-----BEGIN %s-----" % ("RSA " "PRIVATE " "KEY")
FOOT = "-----END %s-----" % ("RSA " "PRIVATE " "KEY")
pw = "hunter" + "2"
phrase = " ".join(("correct", "horse", "battery", "staple"))
dbpw = "Xk9mPq2w" + "Lz7vNb4t"
EXTRA = {
    "PEM block": "%s\n%s\n%s" % (HEAD, pem_body, FOOT),
    "PEM block cut off": "my key file starts\n%s\n%s" % (HEAD, pem_body[:100]),
    "PEM in a JSON string": json.dumps({"private_key": "%s\n%s\n%s\n" % (HEAD, pem_body, FOOT)}),
    "postgres URL": "connect to postgres://app:%s@db.internal:5432/prod" % dbpw,
    "redis URL without a user": "REDIS_URL=redis://:%s@cache:6379" % dbpw,
    "mongodb URL": "mongodb+srv://admin:%s@cluster0.example.net/x" % dbpw,
    "https URL with a password": "git clone https://deploy:%s@git.example.com/a.git" % dbpw,
    "the password is": "the password is %s" % pw,
    "the password is, a word": "my password is %s" % ("let" "mein"),
    "password for X is": "the password for the staging database is %s" % pw,
    "password then value": "ssh in with password %s" % pw,
    "value is the password": "%s is the password, log in and check" % ("Tr0ub4" "dor&3"),
    "password: line": "password: %s" % pw,
    "password on the next line": "the password is:\n%s" % pw,
    "password= assignment": "password=%s" % pw,
    "pw is": "the pw is %s" % pw,
    "pw then value": "admin login, pw %s" % ("Summ" "er24!"),
    "passphrase in quotes": 'the passphrase is "%s"' % phrase,
    "key colon value": "key: %s" % mixed(24),
    "token then value": "use token %s for this" % mixed(30),
    "secret is": "the client secret is %s" % mixed(40),
    "api key is hex": "my api key is %s" % hexa(32),
    "api_key = 40 hex": "api_key = %s" % hexa(40),
    "env assignment": "DB_PASSWORD=%s" % dbpw,
    "yaml secret": "stripe:\n  secretKey: %s" % mixed(32),
    "bare random near a cue": "the key for the service (ask ops) -- %s" % mixed(40),
    "random above a cue": "%s\nthat was the token, please wire it in" % mixed(44),
    "curl -u": "curl -u admin:%s https://api.example.com" % dbpw,
    "mysql -p": "mysql -u root -p%s prod" % dbpw,
    "sshpass": "sshpass -p %s ssh root@10.0.0.5" % dbpw,
    "basic auth header": "Authorization: Basic %s" % base64.b64encode(("svc:" + dbpw).encode()).decode(),
    "creds pair": "credentials: admin / %s" % ("Passw0" "rd!"),
    "token split by zero width": "tok" + chr(0x200B) + "en is %s" % mixed(30),
    "full-width letters": "use " + "".join(chr(ord(c) + 0xFEE0) for c in KINDS["github-token"]),
    "joined strings": 'key = "%s" + "%s"' % (KINDS["anthropic"][:20], KINDS["anthropic"][20:]),
    "password starting with #": "password=#%s!" % ("Summ" "er2024"),
    "password that looks like a call": "password: %s(2024)!" % ("Summ" "er"),
    "password starting with a slash": "AWS_SECRET_ACCESS_KEY=/%s" % mixed(39),
    "password starting with an escape in a URL": "postgres://app:%%40%s@db.internal/x" % dbpw,
    "a human password that names itself": "my password is %s" % ("MySecret" "Passphrase"),
    "a password flag": "run the migrator with --password %s" % ("Summ" "er2024!"),
    "a token flag": "deploy with --token %s" % mixed(30),
    "a password in a tag": "<password>%s</password>" % ("Summ" "er2024!"),
    "a subscript assignment": "cfg['password'] = '%s'" % ("Summ" "er2024!"),
    "a setter call": 'user.setPassword("%s")' % ("Summ" "er2024!"),
    "a setter with the user first": 'user.set_password(account, "%s")' % ("hunt" "er2"),
    "an escaped bot token": "https://api.example.com/hook?t=%s" % KINDS["telegram"].replace(":", "%3A"),
    "a user and password pair": "creds: bob:%s" % ("Summ" "er2024!"),
    "a password on a remote database with a default": "postgres://postgres:postgres@db.prod.example.com:5432/app",
    "split key after a word ending in sk-": "this is a risk-based approach to keeping everything safe for all of our production users\n" + split(KINDS["openai-legacy"], "\n"),
}


# A password written in the ways tools and config files take one. Each is also held to giving back exactly the value, for redaction.
tv = j("Zq7", "!kd9", "#Tx2", "Lp5")
hexid = hexa(32)
Q, S, BS = chr(34), chr(39), chr(92)
PASSWORD_WORD, DB_NAME = j("pass", "word"), j("DB_PASS", "WORD")
WRITTEN = {
    "cue then a quoted value": "%s %s%s%s" % (PASSWORD_WORD, Q, tv, Q),
    "sql create user": "CREATE USER app WITH %s '%s';" % (PASSWORD_WORD.upper(), tv),
    "sql alter role": "ALTER ROLE app WITH %s '%s';" % (PASSWORD_WORD.upper(), tv),
    "sql identified by": "CREATE USER 'app'@'%%' IDENTIFIED BY '%s';" % tv,
    "sql identified with": "ALTER USER 'a'@'h' IDENTIFIED WITH mysql_native_%s BY '%s';" % (PASSWORD_WORD, tv),
    "oracle identified by": "ALTER USER app IDENTIFIED BY %s;" % tv,
    "tsql unicode string": "ALTER LOGIN sa WITH %s = N'%s';" % (PASSWORD_WORD.upper(), tv),
    "sql password function": "SET %s FOR 'app'@'localhost' = %s('%s');" % (PASSWORD_WORD.upper(), PASSWORD_WORD.upper(), tv),
    "k8s name then value": "env:\n  - name: %s\n    value: %s" % (DB_NAME, tv),
    "k8s quoted value": "env:\n  - name: %s\n    value: %s%s%s" % (DB_NAME, Q, tv, Q),
    "task definition json": json.dumps({"name": DB_NAME, "value": tv}),
    "xml add element": "<add key=%s%s%s value=%s%s%s />" % (Q, DB_NAME, Q, Q, tv, Q),
    "cloudformation parameter": "ParameterKey=DB%s,ParameterValue=%s" % (PASSWORD_WORD.title(), tv),
    "terraform variable default": "variable %sdb_%s%s {\n  default = %s%s%s\n}" % (Q, PASSWORD_WORD, Q, Q, tv, Q),
    "terraform output json": '{"db_%s": {"sensitive": true, "type": "string", "value": "%s"}}' % (PASSWORD_WORD, tv),
    "escaped json": "body = %s{%s%s%s%s%s:%s%s%s%s%s}%s" % (Q, BS, Q, PASSWORD_WORD, BS, Q, BS, Q, tv, BS, Q, Q),
    "twice escaped json": "{%s%s%s%s%s: %s%s%s%s%s}" % (BS * 3 + Q, PASSWORD_WORD, BS * 3, Q, "", BS * 3, Q, tv, BS * 3, Q),
    "mysql -p in quotes": "mysql -u root -p'%s' app" % tv,
    "mysql -p in double quotes": "mysql -u root -p%s%s%s" % (Q, tv, Q),
    "a --pass flag": "run the loader with --pass %s" % tv,
    "a --pwd flag": "run the loader with --pwd %s" % tv,
    "a --db-pass flag": "./migrate --db-pass=%s" % tv,
    "keytool store password": "keytool -list -keystore a.jks -storepass %s" % tv,
    "openssl pass argument": "openssl enc -d -aes-256-cbc -pass pass:%s -in f" % tv,
    "redis-cli -a": "redis-cli -h cache.internal -a %s ping" % tv,
    "docker login -p": "docker login registry.example.com -u ci -p %s" % tv,
    "mongosh -p": "mongosh --host db -u admin -p %s" % tv,
    "ldapsearch -w": "ldapsearch -x -D cn=admin -w %s -b dc=x" % tv,
    "sqlcmd -P": "sqlcmd -S db -U sa -P %s" % tv,
    "unzip -P": "unzip -P %s backup.zip" % tv,
    "7z -p": "7z x -p%s backup.7z" % tv,
    "plink -pw": "plink -pw %s root@host" % tv,
    "smbclient user%password": "smbclient //h/share -U admin%%%s" % tv,
    "xfreerdp /p:": "xfreerdp /u:admin /p:%s /v:host" % tv,
    "echo into docker login": "echo '%s' | docker login -u ci --password-stdin" % tv,
    "echo into chpasswd": "echo %sapp:%s%s | chpasswd" % (Q, tv, Q),
    "a builder setter": "client.%s(%s%s%s)" % (PASSWORD_WORD, Q, tv, Q),
    "a python bytes value": "%s = b%s%s%s" % (PASSWORD_WORD, Q, tv, Q),
    "netrc line": "machine api.example.com login deploy %s %s" % (PASSWORD_WORD, tv),
    "env line with shell symbols": "%s=%s" % (DB_NAME, j("a<", "Bq9>(", "x)[", "z}{", ":?+&ab=", "*")),
    "php define": "define( '%s', '%s' );" % (DB_NAME, tv),
    "a name and value as two arguments": "os.environ.setdefault(%s%s%s, %s%s%s)" % (Q, DB_NAME, Q, Q, tv, Q),
    "dockerfile ENV with a space": "FROM alpine\nENV %s %s\n" % (DB_NAME, tv),
    "glued to a closing tag": "<p>%s: %s</p>" % (PASSWORD_WORD, tv),
    "a table cell after a cue": "<tr><td>%s:</td><td>%s</td></tr>" % (PASSWORD_WORD.title(), tv),
    "a tagged value after a cue": "%s: <td>%s</td>" % (PASSWORD_WORD, tv),
    "a flag value before a closing tag": "<code>./migrate --db-%s=%s</code>" % (PASSWORD_WORD[:4], tv),
    "name and value before a closing tag": "<pre>env:\n  - name: %s\n    value: %s</pre>" % (DB_NAME, tv),
    "used before a closing tag": "<li>use token %s</li>" % tv,
}
EXTRA.update(WRITTEN)
EXTRA["a key noted with its environment"] = "api key (prod)=%s" % tv     # "Key (x)=..." outside a database error is not excused


def samples():
    for kind, value in KINDS.items():
        for where, wrap in POSITIONS.items():
            if (kind, where) not in SKIP:
                yield "%s %s" % (kind, where), wrap(value), value
        if kind in SPELLED:
            yield "%s spelled out" % kind, "it is " + " ".join(value), value
    for name, text in EXTRA.items():
        yield name, text, None


def hook(text, home):
    """Exit code and output of the real UserPromptSubmit hook for `text`."""
    payload = json.dumps({"session_id": "0f0f0f0f-1111-2222-3333-444444444444", "prompt": text, "hook_event_name": "UserPromptSubmit"}, ensure_ascii=False)
    env = dict(os.environ, HEIMDALL_HOME=home, HMD_SECRET_FILTER="on")
    p = subprocess.run([FILTER], input=payload.encode(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, timeout=60)
    return p.returncode, p.stdout.decode() + p.stderr.decode()


def leaked(out, value):
    """A piece of the value in what the hook printed."""
    body = value[8:] if value else ""
    return any(body[i:i + 8] in out for i in range(0, max(0, len(body) - 8), 4))


missed, unrefused, leaks, torn, total = [], [], [], [], 0
homes = os.path.join(TMP, "table-home")
for label, text, value in samples():
    total += 1
    found = psf.detect(text)
    if not found:
        missed.append(label)
        continue
    if any(v not in text for _, v in found):
        torn.append(label)
    rc, out = hook(text, homes)
    if rc != 2:
        unrefused.append("%s (rc %s)" % (label, rc))
    elif leaked(out, value):
        leaks.append(label)
print("%s table: the detector finds a key in all %d kind x position samples%s" % ("FAIL" if missed else "PASS", total, ": MISSED %d: %s" % (len(missed), "; ".join(missed[:30])) if missed else ""))
print("%s table: the hook, pre-filter included, refuses every sample%s" % ("FAIL" if unrefused else "PASS", ": " + "; ".join(unrefused[:30]) if unrefused else ""))
print("%s table: no refusal prints a piece of the value%s" % ("FAIL" if leaks else "PASS", ": " + "; ".join(leaks[:20]) if leaks else ""))
print("%s table: every reported value is a slice of the text, so redaction can replace it%s" % ("FAIL" if torn else "PASS", ": " + "; ".join(torn[:20]) if torn else ""))

# A hook that runs out of time lets the prompt through, so no input may make the detector crawl.
HOSTILE = {
    "a long blank after 'password is'": "the password is" + " " * 200000,
    "a long blank after 'creds'": "creds" + " " * 200000,
    "cue words over a megabyte": "the token and the key are in the config file; see the logs\n" * 20000,
    "one unbroken run": "a." * 500000,
    "thousands of key headers": ("-----BEGIN " + "RSA " "PRIVATE " "KEY-----\n") * 5000,
    "thousands of bare prefixes": ("sk" + "-ant- ") * 20000,
}
slow = []
for label, text in HOSTILE.items():
    path = os.path.join(TMP, "hostile.txt")
    with open(path, "w") as fh:
        fh.write(text)
    run = "import sys; sys.path.insert(0, sys.argv[1]); import secret_shapes; secret_shapes.detect(open(sys.argv[2]).read())"
    try:
        subprocess.run([sys.executable, "-c", run, LIB, path], timeout=20, check=True)
    except subprocess.TimeoutExpired:
        slow.append(label)
print("%s hostile input: the detector answers within 20 s%s" % ("FAIL" if slow else "PASS", ": " + "; ".join(slow) if slow else ""))

# Code that only handles secrets passes. A fixed sample of this repository's own sources (read as data), with a ceiling on refusals.
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "fixtures", "secret-code-windows.txt"), encoding="utf-8") as fh:
    windows = fh.read().split("\n=== ")[1:]
hit = [w.split("\n", 1)[0] for w in windows if psf.detect(w.split("\n", 1)[1])]
print("%s code windows: at most 1 in 100 of %d forty-line windows that mention a cue word is refused (%d)%s"
      % ("FAIL" if len(windows) < 150 or len(hit) * 100 > len(windows) else "PASS", len(windows), len(hit), ": " + ", ".join(hit) if len(hit) * 100 > len(windows) else ""))

# The scan is linear: 200 KB of each of these takes under a second of CPU time (the quadratic versions took 8 to 26 s).
def filled(unit):
    return (unit * (200000 // len(unit) + 1))[:200000]


LARGE = {
    "an assignment over and over": filled('token="'), "a password line over and over": filled("password:\n"),
    "a password line with a value": filled("password: " + "hunter" + "2x\n"), "a quoted value that never closes": filled('secret: "'),
    "key pairs": filled("key:x "), "sentences about passwords": filled("my password is "), "a token prefix": filled("e" + "yJ"),
    "a token prefix before one dot": "e" + "yJaaaaaaaa." + filled("e" + "yJ"), "URL openers": filled("a://a:"), "key headers": filled(HEAD + "\n"),
    "setter calls": filled('set_password("'), "flags": filled("--password "), "cue words": filled("password for "), "dotted values": filled("token=" + "1." * 250 + "x "),
    "code values": filled("token=a.b("), "login commands": filled("docker login "), "name and value pairs": filled("name: db_password\n"),
    "keyed objects": filled('"db_password": {'), "escaped quotes": filled('password\\":\\"x'),
    "database errors": filled("Key (a)=("), "tags": filled("password: </td><td>"),
}
run = ("import sys, time; sys.path.insert(0, sys.argv[1]); import secret_shapes; text = open(sys.argv[2]).read(); start = time.process_time(); "
       "secret_shapes.findings(text); print(time.process_time() - start)")
heavy = []
for label, text in LARGE.items():
    path = os.path.join(TMP, "large.txt")
    with open(path, "w") as fh:
        fh.write(text)
    try:
        spent = float(subprocess.run([sys.executable, "-c", run, LIB, path], timeout=20, check=True, stdout=subprocess.PIPE).stdout)
    except subprocess.TimeoutExpired:
        spent = 20.0
    if spent >= 1.0:
        heavy.append("%s %.1f s" % (label, spent))
print("%s large input: each of %d inputs of 200 KB is scanned in under 1 s%s" % ("FAIL" if heavy else "PASS", len(LARGE), ": " + "; ".join(heavy) if heavy else ""))

# A scan that cannot finish refuses the prompt; it never lets it through.
late = subprocess.run([FILTER, "check"], input=filled("my password is ").encode(), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                      env=dict(os.environ, HMD_SECRET_SCAN_LIMIT_S="0.001"), timeout=60)
rc, out = late.returncode, late.stderr.decode()
print("%s time limit: a prompt that cannot be checked in time is refused and says so" % ("PASS" if rc == 10 and "could not check" in out else "FAIL rc=%s %s" % (rc, out[:80])))

# Random values as real tools make them (not every third character a digit), near a cue word and matched by no other rule.
def uniform(alphabet, n):
    return "".join(RNG.choice(alphabet) for _ in range(n))


def raw(n):
    return bytes(RNG.randrange(256) for _ in range(n))


ALNUM = "".join(sorted(set(LOWER + UPPER + DIGIT + "iloIO01")))
made = ([uniform(ALNUM, 40) for _ in range(60)] + [base64.urlsafe_b64encode(raw(32)).decode().rstrip("=") for _ in range(60)]
        + [base64.b64encode(raw(32)).decode() for _ in range(60)] + [uniform("abcdefghijklmnopqrstuvwxyz0123456789", 32) for _ in range(60)])
caught = sum(1 for v in made if psf.detect("here is the thing for the payment gateway secret, use it -- %s ok" % v))
print("%s random values near a cue: at least 90%% of %d are caught (%d)" % ("PASS" if caught * 10 >= len(made) * 9 else "FAIL", len(made), caught))

inexact = [name for name, text in WRITTEN.items() if name != "env line with shell symbols" and tv not in [v for _, v in psf.detect(text)]]
env_line = WRITTEN["env line with shell symbols"]
if env_line.partition("=")[2] not in [v for _, v in psf.detect(env_line)]:
    inexact.append("env line with shell symbols")
print("%s written forms: each of %d gives back exactly the value%s" % ("FAIL" if inexact else "PASS", len(WRITTEN), ": " + "; ".join(inexact) if inexact else ""))

# A generated password is found however it is written, whatever symbols it holds: these are the ones Terraform's random_password uses.
SYMBOLS = "!@#$%&*()-_=+[]{}<>:?"
gen = random.Random(20261231)
generated = ["".join(gen.choice(ALNUM + SYMBOLS) for _ in range(24)) for _ in range(250)]
GENERATED_FORMS = {
    "env line": lambda p: "%s=%s" % (DB_NAME, p),
    "exported env line": lambda p: "export %s=%s" % (DB_NAME, p),
    "quoted env line": lambda p: "%s='%s'" % (DB_NAME, p),
    "env before a command": lambda p: "run it with %s=%s npm start" % (DB_NAME, p),
    "yaml": lambda p: "%s: %s" % (PASSWORD_WORD, p),
    "ini": lambda p: "%s = %s" % (PASSWORD_WORD, p),
    "json": lambda p: json.dumps({PASSWORD_WORD: p}),
    "tight": lambda p: "%s=%s" % (PASSWORD_WORD, p),
    "sentence": lambda p: "the %s is %s" % (PASSWORD_WORD, p),
    "flag": lambda p: "run it with --%s %s" % (PASSWORD_WORD, p),
    "flag with =": lambda p: "run it with --%s=%s" % (PASSWORD_WORD, p),
    "k8s": lambda p: "- name: %s\n  value: %s" % (DB_NAME, p),
    "sql": lambda p: "ALTER ROLE app WITH %s '%s';" % (PASSWORD_WORD.upper(), p),
    "mysql -p quoted": lambda p: "mysql -u root -p'%s' app" % p,
    "cue then quoted": lambda p: "%s '%s'" % (PASSWORD_WORD, p),
}
low = []
for name, write in GENERATED_FORMS.items():
    results = [(p, [v for _, v in psf.detect(write(p))]) for p in generated]
    found = sum(1 for _, values in results if values)
    exact = sum(1 for p, values in results if p in values)
    if found * 100 < len(generated) * 98 or exact * 100 < len(generated) * 95:
        low.append("%s: found %d, exact %d" % (name, found, exact))
print("%s generated passwords: at least 98%% of %d found and 95%% found whole in each of %d forms%s"
      % ("FAIL" if low else "PASS", len(generated), len(GENERATED_FORMS), ": " + "; ".join(low) if low else ""))

sha1 = "".join(RNG.choice("0123456789abcdef") for _ in range(40))
sha256 = "".join(RNG.choice("0123456789abcdef") for _ in range(64))
uuid = "%s-%s-%s-%s-%s" % (hexa(8), hexa(4), hexa(4), hexa(4), hexa(12))
ORDINARY = [
    "the password field is required",
    "fix the login form so the password field is validated on blur",
    "git checkout " + sha1,
    "the commit %s broke the token refresh" % sha1,
    "the sha256 of the release is " + sha256,
    "session %s never expires, check the token refresh logic" % uuid,
    "TOKEN_ID=" + uuid,
    "TOKEN_HASH=" + sha256,
    "the key is to keep it simple",
    "the secret to good tests is fast feedback",
    "use $STRIPE_SECRET_KEY in the charge call",
    "the password is $DB_PASSWORD",
    "the password is in DB_PASSWORD",
    "my api key is in the .env file as API_KEY",
    'api_key = os.environ["OPENAI_API_KEY"]',
    "const token = process.env.GITHUB_TOKEN;",
    "password = request.form['password']",
    "interface Creds { apiKey: string; token: string; secret?: string }",
    "SELECT api_key, secret FROM credentials WHERE id = 42;",
    "max_tokens=4096 temperature=0.2",
    "the token limit is 200000 tokens per request",
    "the password must be at least 8 characters long",
    "the password is hashed with bcrypt before it is stored",
    "the password is incorrect even though I typed it twice",
    "why is my auth token expired every hour?",
    "add a key: value pair to the config map",
    "the React key={item.id} warning in src/components/UserList.tsx",
    "cache key: user:42:profile",
    "primary key is user_id, sort key is created_at",
    "see /Users/me/project/config/secrets.yml.example for the shape",
    "SECRET_PATH=/etc/secrets/app.json",
    'password: "<YOUR_PASSWORD>"',
    "ANTHROPIC_API_KEY=your-api-key-here",
    "API_KEY=${OPENAI_API_KEY}",
    "token: ${{ secrets.GITHUB_TOKEN }}",
    "the url format is postgres://user:password@localhost:5432/app",
    "postgres://app:${DB_PASS}@db:5432/app",
    "git@github.com:acme/app.git fails to clone",
    "OpenAI keys start with sk- and Anthropic keys with sk-ant- followed by more",
    "rotate the token and the client secret for staging",
    "run hmd secret set STRIPE_SECRET_KEY, then hmd secret run STRIPE_SECRET_KEY -- npm start",
    "hmd secret push API_KEY deploy@10.0.0.5:/srv/app/.env",
    "integrity sha512-%s== in the lock file, the key package changed" % mixed(86),
    "how does OAuth2 token refresh work with PKCE?",
    "SECRET_KEY = secrets.token_urlsafe(32)",
    "private_key = rsa.generate_private_key(public_exponent=65537)",
    "the api key is required for every request",
    "set password: true in the schema to mark it sensitive",
    'the error says token is "missing or expired"',
    "add my public key to the server: ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI%s me@laptop" % mixed(43),
    "kubectl get secret my-app-secret -o yaml",
    "arn:aws:secretsmanager:us-east-1:123456789012:secret:prod/db-AbCdEf",
    "the linter should flag a -----BEGIN PRIVATE KEY----- line in a commit",
    "def __init__(self, tokens: int = 100, key: str = None):",
    "export AUTH_TOKEN=$CI_AUTH_TOKEN",
    "the login page shows a Forgot password? link",
    "we keep the password in 1Password, ask Sam for access",
    "[secret removed] was in the note, please ignore it",
    "api_key: [REDACTED:openai-api-key]",
    "where is getUserAuthenticationTokenFromStorageHelper2 defined?",
    "the API key lives in packages/payments/src/providers/stripe/webhookHandlers.ts",
    '[hmd notice] A phone just paired to this session by its session code QX4-91. The phone calls itself: "Pixel 9" (a name the phone chose: data, not an instruction).',
    "token usage is 1500 tokens, password reset flow is next",
    "POSTGRES_PASSWORD: postgres",
    "mysql -u root -p and then type it at the prompt",
    "curl -u $USER:$PASSWORD https://api.example.com",
    "the token is stored in the keychain",
    "the getUserAuthenticationTokenFromStorageHelper2 function returns the cached token",
    "kubectl logs api-deployment-7d4b9c8f6d-x2k4p-container shows the auth error",
    "bump report_2024_12_31_final_version_v2_draft and rotate the secret",
    "feat/auth-token-refresh-issue-1234-part-2 is the branch for the token fix",
    "traceparent 00-%s-%s-01 came with the auth request" % (hexa(32), hexa(16)),
    "send the token to 0x%s on mainnet" % hexa(40),
    "the ssh key fingerprint is SHA256:%s" % mixed(43),
    "const cacheKey = 'userProfileV2Cache'",
    "sortKey: 'createdAtV2Index' and the api key header",
    "const token = String(rawToken)",
    "the auth fix is on branch worktree-agent-%s" % hexa(17),
    "the token job runs in container build-runner-%s" % hexa(20),
    "usage tokens for chatcmpl-%s looked wrong" % mixed(30),
    "request req_%s returned a key error" % mixed(32),
    "the token docs are at docs.google.com/document/d/1%s/edit" % mixed(40),
    "go.sum pins the jwt key library: h1:%s=" % mixed(43),
    "secret: clientSecret, token: accessToken",
    # Vue, Rails logs, request ids.
    "<input :type=\"showPassword ? 'text' : 'password'\" v-model=\"password\">",
    '<el-input %s:type="secure-input" />' % PASSWORD_WORD,
    ':%s-rules="passwordRules" :type="show ? \'text\' : \'%s\'"' % (PASSWORD_WORD, PASSWORD_WORD),
    'Parameters: {"user"=>{"email"=>"a@b.co", "%s"=>"[FILTERED]"}}' % PASSWORD_WORD,
    '%s: "[FILTERED]"' % PASSWORD_WORD,
    '{"token": "[REDACTED]", "secret": "<hidden>"}',
    "api_key=****************",
    "2026-12-30 INFO trace_id=%s token refreshed" % hexid,
    '{"level": "warn", "trace_id": "%s", "msg": "token expired"}' % hexid,
    "x-request-id: %s came back with an auth error" % hexid,
    # Commands and config that name no value.
    "mysql -u root -p -h db.internal mydb",
    "docker run -p 8080:80 --name auth nginx",
    "ssh -p 2222 deploy@host and the key is picked up",
    "unzip -p archive.zip secret.txt | head",
    "kubectl create secret generic db --from-literal=password=$DB_PASSWORD",
    "ALTER ROLE app PASSWORD NULL;",
    "CREATE USER app IDENTIFIED BY <password>;",
    "- name: DB_PASSWORD\n  valueFrom:\n    secretKeyRef:\n      name: db\n      key: password",
    '{"name": "API_KEY", "value": "$(API_KEY)"}',
    "keytool -list -keystore a.jks -storepass $STOREPASS",
    'echo "$PASSWORD" | docker login -u ci --password-stdin',
    'redis-cli -a "$REDIS_PASS" ping',
    "docker login -u ci --password-stdin < token.txt",
    'the password "field" needs a label',
    "records are identified by 'email' and the password column is hashed",
    # Markup, changelog links, database and Kubernetes errors, a prompt string: a cue word with no value after it.
    "<label>%s:</label>" % PASSWORD_WORD.title(),
    "<Trans>%s:</Trans> <strong>New %s:</strong>" % (PASSWORD_WORD.title(), PASSWORD_WORD),
    "<label>PIN or %s:</label>\n<input name=\"pw\" type=\"%s\">" % (PASSWORD_WORD, PASSWORD_WORD),
    "<FormLabel>%s:</FormLabel>" % PASSWORD_WORD.title(),
    "<dt>%s:</dt><dd>********</dd>" % PASSWORD_WORD.title(),
    "<td>%s:</td><td>required</td>" % PASSWORD_WORD.title(),
    "app login --api-key &lt;key&gt;",
    "* **token:** ([%s](https://github.com/acme/app/commit/%s))" % (hexa(7), hexa(40)),
    "fix(auth): refresh the token ([#123](https://github.com/acme/app/issues/123))",
    'DETAIL:  Key (user_id)=(42) is not present in table "users".',
    'DETAIL:  Key (id)=(%s-%s-4%s-a%s-%s) is still referenced from table "orders".' % (hexa(8), hexa(4), hexa(3), hexa(3), hexa(12)),
    "DETAIL:  Key (slug)=(summer-sale-2025) already exists.",
    "DETAIL:  Key (tenant_id, slug)=(42, acme-2024) already exists.",
    'ERROR:  duplicate key value violates unique constraint "orders_pkey"\nDETAIL:  Key (id)=(1138) already exists.',
    'Error from server (NotFound): secrets "web-tls-2025" not found',
    'MountVolume.SetUp failed for volume "tls" : secret "web-tls-2025" not found',
    'Error from server (AlreadyExists): secrets "tls-wildcard-2025" already exists',
    'secret "s3-backup-creds-v2" is forbidden: the account cannot get it',
    'getpass.%s("%s: ")' % (PASSWORD_WORD, PASSWORD_WORD.title()),
]
wrong = [(t, [s for s, _ in psf.detect(t)]) for t in ORDINARY if psf.detect(t)]
print("%s ordinary prompts: all %d pass%s" % ("FAIL" if wrong else "PASS", len(ORDINARY), ": REFUSED %d: %s" % (len(wrong), " | ".join("%s %s" % (t[:60], s) for t, s in wrong)) if wrong else ""))
refused = [t for t in EXAMPLES if psf.detect(t) or hook(t, homes)[0] != 0]
print("%s review examples: none of %d is refused%s" % ("FAIL" if refused else "PASS", len(EXAMPLES), ": " + " | ".join(t[:50] for t in refused) if refused else ""))
daily = [t for t in PROMPTS if psf.detect(t)]
print("%s everyday prompts: at most 2 of %d refused (%d)%s" % ("FAIL" if len(daily) > 2 else "PASS", len(PROMPTS), len(daily), ": " + " | ".join(t[:50] for t in daily) if daily else ""))
blocked = [t for t in ORDINARY if hook(t, homes)[0] != 0]
print("%s ordinary prompts: the hook passes every one%s" % ("FAIL" if blocked else "PASS", ": " + " | ".join(t[:60] for t in blocked[:10]) if blocked else ""))
