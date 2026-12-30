#!/usr/bin/env python3
"""secret_commands: a password given to a program on its command line, by an option that is the program's own (`mysql -p`,
`redis-cli -a`, `unzip -P`) or piped into it. Flags that name themselves (`--password`, `--token`, `--pass`) are bin/lib/secret_values.py.

`command_findings(view)` yields (start, end, program kind, value) for every literal one; the caller decides what is a stand-in. Option
letters are case-sensitive: `-P` is a port to one program and a password to another. Stdlib only; every pattern is bounded.
"""
import re

_QUOTED = r"'(?P<sq>[^'\n]{1,256})'|\"(?P<dq>[^\"\n]{1,256})\""
_VALUE = r"(?:" + _QUOTED + r"|(?P<bare>[^\s\"']{2,256}))"
_GAP = r"[^\n|;&]{0,300}?"                                     # the rest of this one command


def _option(programs, option, between=_GAP):
    return r"(?<![\w\-])(?:" + programs + r")(?![\w\-])" + between + option + _VALUE


def _flag(option):
    return r"(?<![\w\-])" + option + _VALUE


_COMMANDS = [
    ("database", _option(r"mysql|mariadb|mysqldump|mysqladmin|mysqlimport|mysqlpump|mysqlcheck|mysqlsh", r"[ \t]-p(?!-)")),  # attached only
    ("", _option("sshpass", r"[ \t]-p[ \t]{0,8}")),
    ("", _option(r"redis-cli|valkey-cli", r"[ \t](?:-a|--pass)[ \t]{1,8}")),
    ("", _option(r"docker|podman|nerdctl|helm|oras|crane|buildah|skopeo|az|oc|cf",
                 r"[ \t]{1,8}login(?![\w\-])" + _GAP + r"[ \t]-p(?:=|[ \t]{0,8})",
                 between=r"(?:[ \t]{1,8}[^\s|;&]{1,100}){0,4}?")),                    # at most four words before "login"
    ("", _option(r"mongo|mongosh|mongodump|mongorestore|mongoexport|mongoimport", r"[ \t]-p[ \t]{0,8}")),
    ("", _option(r"ldapsearch|ldapmodify|ldapadd|ldapdelete|ldappasswd|ldapwhoami|ldapcompare|ldapmodrdn", r"[ \t]-w[ \t]{0,8}")),
    ("", _option(r"sqlcmd|bcp|osql|isql", r"[ \t]-P[ \t]{0,8}")),
    ("", _option(r"unzip|zip|zipcloak|ipmitool", r"[ \t]-P[ \t]{0,8}")),
    ("", _option(r"7z|7za|7zr", r"[ \t]-p(?!-)")),
    ("", _option(r"plink|pscp|psftp|putty", r"[ \t]-pw[ \t]{1,8}")),
    ("", _option(r"smbclient|smbget|rpcclient|smbcacls", r"[ \t]-U[ \t]{0,8}[\"']?[^\s%\"']{1,128}%")),
    ("", _option(r"xfreerdp|wfreerdp|xfreerdp3", r"[ \t]/p:")),
    ("", _option(r"rdesktop|useradd|usermod|adduser", r"[ \t]-p[ \t]{1,8}")),
    ("", _option("cmdkey", r"[ \t]/pass(?:word)?:")),
    ("", _option(r"net[ \t]{1,4}use", r"[ \t]\\\\[^\s]{1,128}[ \t]{1,8}(?!/)")),
    ("", r"(?<![\w\-])htpasswd(?:[ \t]{1,8}-[A-Za-z0-9]{1,8}){0,4}[ \t]{1,8}-[A-Za-z0-9]{0,8}b[A-Za-z0-9]{0,8}"
         r"(?:[ \t]{1,8}-[A-Za-z0-9]{1,8}){0,4}[ \t]{1,8}[^\s|;&]{1,200}[ \t]{1,8}[^\s|;&]{1,64}[ \t]{1,8}" + _VALUE),
    # Distinctive enough to need no program name.
    ("", _flag(r"-(?:pass|passin|passout)[ \t]{1,8}[\"']?pass:")),
    ("", _flag(r"-(?:store|key|srcstore|deststore|srckey|destkey)pass[ \t]{1,8}")),
    # Piped into a program that reads it: the value comes first.
    ("", r"(?<![\w\-])(?:echo|printf)(?:[ \t]{1,8}-[ne]{1,2}){0,2}[ \t]{1,8}" + _VALUE +
         r"[ \t]{0,8}\|[^\n|;&]{0,120}?(?:--password-stdin|(?<![\w\-])sudo[ \t]{1,8}-S(?![\w\-]))"),
    ("", r"(?<![\w\-])(?:echo|printf)(?:[ \t]{1,8}-[ne]{1,2}){0,2}[ \t]{1,8}[\"']?[\w.\-]{1,64}:(?P<bare>[^\s\"'|]{2,256})[\"']?"
         r"[ \t]{0,8}\|[^\n|;&]{0,80}?(?<![\w\-])chpasswd(?![\w\-])"),
]
_COMMAND_RX = [(client, re.compile(rx)) for client, rx in _COMMANDS]
_NEXT_FLAG_RX = re.compile(r"--?[A-Za-z][\w\-]{0,60}")


def command_findings(view):
    for client, rx in _COMMAND_RX:
        for m in rx.finditer(view):
            group = next(g for g in ("sq", "dq", "bare") if m.groupdict().get(g) is not None)
            value = m.group(group)
            if group == "bare":
                value = value.rstrip(";,")
                if not value or _NEXT_FLAG_RX.fullmatch(value):
                    continue
            yield m.start(group), m.start(group) + len(value), client, value
