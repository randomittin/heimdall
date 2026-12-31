#!/usr/bin/env python3
"""Coding tasks through the real one-shot session, `hmd via local "task"`, one at a time. Python 3.7+, stdlib only.

  local_bench.py --selfcheck                      every task: its solution passes the hidden check, doing nothing and each wrong answer fail (no session)
  local_bench.py --work DIR --arm A [--arm B] --split dev|held|fresh|all [--task NAME] [--repeat N]
  local_bench.py --work DIR --report              the table so far
  local_bench.py --work DIR --regrade             run the hidden checks again on the repositories the jobs left, after a check was corrected
  local_bench.py --work DIR --fake solution|nothing ...   the same sessions against a scripted server instead of a model
  local_bench.py --list

--work holds everything: results.jsonl, the repositories, a scratch HOME per job. Start the same command again to go on: a finished job is skipped, an
interrupted one starts over. After a change of the prompt take a new DIR. SIGINT and SIGTERM end the session under way and what it left running. DIR must
not be in a session's scratchpad or below a CLAUDE.md: Claude Code ignores the task's CLAUDE.md in the first and reads the other one too in the second.
The model server must be up; it is never started, loaded or changed. Hidden checks are plain programs that run on a copy. No model grades anything.
test_local_bench.py tests this program in real sessions.
"""
import argparse
import collections
import contextlib
import fcntl
import glob
import json
import os
import re
import shlex
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.realpath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
import sandbox  # noqa: E402
from tasks import TASKS  # noqa: E402
from tasks.steps import bash  # noqa: E402

# What local.json says in each arm. "fast" and "strong" send every request to that one model.
# Results of 2026-12-30 have other names: their qwen-lean is the lean prompt before it had its edge-case part, their qwen-lean-check is that prompt with
# it, qwen-lean here. qwen-lean-check-stop also asked for a second look when the session stopped; it did no better and is gone.
ARMS = collections.OrderedDict((
    ("qwen-full", {"strategy": "fast", "prompt": "full"}),
    ("qwen-lean", {"strategy": "fast", "prompt": "lean"}),
    ("muse-lean", {"strategy": "strong", "prompt": "lean"}),
    ("qwen-lean-consult", {"strategy": "fast", "prompt": "lean", "consult": True}),
))
KILL_AFTER = 20
SETTLE = 60  # seconds a session's background jobs get to finish; what still works in the job then is ended and its repository graded
STOPPING = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


def fail(message):
    sys.stderr.write("local_bench.py: %s\n" % message)
    raise SystemExit(2)


def check_work(path):
    """The two places where Claude Code would not treat the task's CLAUDE.md as it does in a person's project."""
    if re.search(r"/scratchpad(/|$)", path) or "/.artifact-work" in path:
        fail("%s is in a session's scratchpad, where Claude Code does not load CLAUDE.md: choose another --work" % path)
    above = path
    while True:
        for name in ("CLAUDE.md", ".claude/CLAUDE.md", "CLAUDE.local.md"):
            if os.path.exists(os.path.join(above, name)):
                fail("%s is below %s, which every session would read: choose another --work" % (path, os.path.join(above, name)))
        if above == os.path.dirname(above):
            return
        above = os.path.dirname(above)


def claude_template(work):
    """A .claude like the person's: the same plugins switched on, from copies. Nothing else of theirs is read or copied."""
    target = os.path.join(work, "claude-template")
    if os.path.isdir(target):
        return target
    source, building = os.path.expanduser("~/.claude"), target + ".partial"
    shutil.rmtree(building, ignore_errors=True)
    os.makedirs(os.path.join(building, "plugins"))

    def load(name):
        try:
            with open(os.path.join(source, name)) as stream:
                return json.load(stream)
        except (OSError, ValueError):
            return {}

    enabled = {name: on for name, on in load("settings.json").get("enabledPlugins", {}).items()}
    wanted = {name for name, on in enabled.items() if on}
    installed = load("plugins/installed_plugins.json")
    installed["plugins"] = {name: where for name, where in installed.get("plugins", {}).items() if name in wanted}
    markets = {name: about for name, about in load("plugins/known_marketplaces.json").items() if any(p.endswith("@" + name) for p in wanted)}
    folders = [item.get("installPath", "") for where in installed["plugins"].values() for item in where] + [
        about.get("installLocation", "") for about in markets.values()]
    for folder in folders:
        inside = os.path.relpath(folder, source) if folder else ".."
        if not inside.startswith("..") and os.path.isdir(folder):
            shutil.copytree(folder, os.path.join(building, inside), symlinks=True, dirs_exist_ok=True)
    for name, data in (("plugins/installed_plugins.json", installed), ("plugins/known_marketplaces.json", markets),
                       ("settings.json", {"enabledPlugins": enabled, "skipDangerousModePermissionPrompt": True})):
        with open(os.path.join(building, name), "w") as stream:
            stream.write(json.dumps(data, indent=2))
    os.rename(building, target)
    return target


def session_env(job, template, local):
    """A scratch HOME and HEIMDALL_HOME for one session, and the only environment it gets."""
    home, hmd = os.path.join(job, "home"), os.path.join(job, "hmd")
    shutil.copytree(template, os.path.join(home, ".claude"), symlinks=True)
    for name in ("plugins/installed_plugins.json", "plugins/known_marketplaces.json"):
        path = os.path.join(home, ".claude", name)
        with open(path) as stream:
            text = stream.read().replace(os.path.expanduser("~/.claude"), os.path.join(home, ".claude"))
        with open(path, "w") as stream:
            stream.write(text)
    with open(os.path.join(home, ".claude.json"), "w") as stream:
        json.dump({"hasCompletedOnboarding": True, "projects": {os.path.join(job, "repo"): {"hasTrustDialogAccepted": True}}}, stream)
    # Without this each session would leave a process behind that tries to reach hmd's presence server for half an hour.
    os.makedirs(os.path.join(home, ".heimdall"))
    with open(os.path.join(home, ".heimdall", "cp-consent.json"), "w") as stream:
        json.dump({"decision": "severed"}, stream)
    os.makedirs(os.path.join(job, "tmp"))
    os.makedirs(hmd)
    open(os.path.join(hmd, "setup-done"), "w").close()  # else the first launch would install plugins from the network
    with open(os.path.join(hmd, "local.json"), "w") as stream:
        json.dump(local, stream)
    kept = {name: os.environ[name] for name in ("PATH", "LANG", "USER", "LOGNAME", "SHELL") if name in os.environ}
    return dict(kept, TERM="dumb", HOME=home, HEIMDALL_HOME=hmd, TMPDIR=os.path.join(job, "tmp"), HEIMDALL_NO_TEAM_AUTOSHARE="1",
                HEIMDALL_NO_INTRO="1", HEIMDALL_NO_UPDATE_CHECK="1", HEIMDALL_NO_REUSE_METRIC="1", HMD_AUTO_RESTART="off",
                HEIMDALL_DEFAULT_CP_URL="http://127.0.0.1:9", HEIMDALL_USAGE_OUT=os.path.join(job, "usage.json"))


def stopped(signum, frame):
    """Leave through the blocks of `started`, which end what this run started. A second signal must not cut that short."""
    for each in STOPPING:
        signal.signal(each, signal.SIG_IGN)
    raise SystemExit(128 + signum)


@contextlib.contextmanager
def started(command, **options):
    """A process in a session of its own, ended together with what it left running when the block is left, however that happens."""
    child = subprocess.Popen(command, stdin=subprocess.DEVNULL, start_new_session=True, **options)
    try:
        yield child
    finally:
        end_group(child)


def end_group(child):
    """End a process of `started` and its process group, which is this harness's own: the child leads it."""
    for signum, patience in ((signal.SIGTERM, KILL_AFTER), (signal.SIGKILL, KILL_AFTER)):
        try:
            os.killpg(child.pid, signum)
        except (ProcessLookupError, PermissionError):
            return
        try:
            child.wait(patience)
        except subprocess.TimeoutExpired:
            continue


def measure(home):
    """What the session's own transcript says: requests, tokens, tool calls and errors, the models that answered."""
    usage, calls, errors, models, consulted = {}, 0, 0, collections.Counter(), 0
    for path in glob.glob(os.path.join(home, ".claude", "projects", "*", "*.jsonl")):
        with open(path, encoding="utf-8", errors="replace") as lines:
            for line in lines:
                try:
                    entry = json.loads(line)
                except ValueError:
                    continue
                message = entry.get("message") if isinstance(entry, dict) else None
                content = message.get("content") if isinstance(message, dict) else None
                for item in content if isinstance(content, list) else []:
                    if item.get("type") == "tool_use":
                        calls += 1
                        consulted += "heimdall-local ask" in json.dumps(item.get("input"))
                    elif item.get("type") == "tool_result" and item.get("is_error"):
                        errors += 1
                if entry.get("type") == "assistant" and isinstance(message, dict) and message.get("usage"):
                    usage[message.get("id")] = (message.get("model"), message["usage"])
    total = collections.Counter()
    peak = 0
    for model, seen in usage.values():
        models[model] += 1
        cached, fresh = seen.get("cache_read_input_tokens") or 0, (seen.get("input_tokens") or 0) + (seen.get("cache_creation_input_tokens") or 0)
        total.update(cached=cached, fresh=fresh, written=seen.get("output_tokens") or 0)
        peak = max(peak, cached + fresh)
    return {"requests": len(usage), "input_tokens": total["fresh"], "cached_tokens": total["cached"], "output_tokens": total["written"],
            "peak_context": peak, "tool_calls": calls, "tool_errors": errors, "models": dict(models), "consulted": consulted}


def swap_used_mb():
    """Swap in use on this Mac, None elsewhere."""
    try:
        text = subprocess.run(["sysctl", "-n", "vm.swapusage"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout
    except OSError:
        return None
    found = re.search(r"used = ([\d.]+)M", text)
    return float(found.group(1)) if found else None


@contextlib.contextmanager
def scripted_server(job, steps, repo):
    """The url of a scripted server that lives as long as the block."""
    script, port = os.path.join(job, "script.json"), os.path.join(job, "port")
    with open(script, "w") as stream:
        json.dump(sandbox.script_for(steps, repo), stream)
    command = [sys.executable, "-I", os.path.join(HERE, "fake_model.py"), "--port-file", port, "--script", script,
               "--record", os.path.join(job, "requests.jsonl")]
    with open(os.path.join(job, "server.log"), "w") as log, started(command, stdout=log, stderr=log):
        for _ in range(200):
            if os.path.exists(port):
                break
            time.sleep(0.05)
        else:
            fail("the scripted server did not start: see %s" % log.name)
        with open(port) as stream:
            url = "http://127.0.0.1:%s" % stream.read()
        yield url


def fake_steps(arm, task, kind):
    """What the scripted server makes the session do. In a consult arm it asks the strong model too, as the prompt allows."""
    steps = task["solution"] if kind == "solution" else []
    if steps and ARMS[arm].get("consult"):
        steps = [bash("%s ask --strong 'Which line is wrong?'" % shlex.quote(os.path.join(ROOT, "bin", "heimdall-local")))] + steps
    return steps


def inside(directory):
    """The processes that work in `directory`. A session's background jobs leave its process group, but not its repository."""
    try:
        listed = subprocess.run(["lsof", "-a", "-u", str(os.getuid()), "-d", "cwd", "-Fpn"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
                                errors="replace").stdout
    except OSError:  # no lsof on this machine
        return []
    found, pid = [], None
    for line in listed.splitlines():
        if line.startswith("p"):
            pid = int(line[1:])
        elif line.startswith("n" + directory + "/"):
            found.append(pid)
    return found


def left_behind(job):
    """The process groups of what a session of this job left working in it, found by where they work, never by name. A background job leaves the
    session's group, so end_group does not reach it. A process with a terminal is a person's, who opened a shell there; this program's own group and
    group 1 (to end that is to signal every process) are never among them."""
    pids = inside(job)
    if not pids:
        return set()
    listed = subprocess.run(["ps", "-o", "pid=,tty=", "-p", ",".join(map(str, pids))], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout
    groups = set()
    for row in (line.split() for line in listed.splitlines()):
        if len(row) == 2 and row[1].startswith("?"):  # no terminal, as for everything under `started`
            with contextlib.suppress(ProcessLookupError):
                groups.add(os.getpgid(int(row[0])))
    return groups - {0, 1, os.getpgrp()}


def end_leftovers(job):
    """End what left_behind finds, politely first."""
    for signum in (signal.SIGTERM, signal.SIGKILL):
        groups = left_behind(job)
        if not groups:
            return
        for group in groups:
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(group, signum)
        deadline = time.monotonic() + KILL_AFTER
        while left_behind(job) and time.monotonic() < deadline:
            time.sleep(0.5)


def session(job, env, prompt, timeout):
    """Run `hmd via local PROMPT` in the job's repository: (exit status, seconds, whether it ran out of time). Nothing it started is left running."""
    begun, timed_out = time.time(), False
    try:
        with open(os.path.join(job, "stdout"), "w") as out, open(os.path.join(job, "stderr"), "w") as err, started(
                [os.path.join(ROOT, "bin", "heimdall"), "via", "local", prompt], cwd=os.path.join(job, "repo"), env=env, stdout=out, stderr=err) as child:
            try:
                child.wait(timeout)
            except subprocess.TimeoutExpired:
                timed_out = True
        seconds = time.time() - begun
        for _ in range(SETTLE):  # at its end hmd starts a checkpoint, which may still commit
            if not inside(job):
                break
            time.sleep(1)
    finally:
        end_leftovers(job)  # what still works in the repository would change it while it is graded, and after
    return child.returncode, seconds, timed_out


def job_directory(work, arm, name, attempt):
    return os.path.join(work, "jobs", "%s--%s--%d" % (arm, name, attempt))


def verdict(task, repo, scratch):
    """What the hidden check and the repository itself say about a finished job."""
    failures = sandbox.grade(task, repo, scratch)
    return {"pass": not failures, "failures": failures, "unwanted": sandbox.unwanted(task, repo), "committed": sandbox.committed(repo)}


def run_job(args, template, arm, task, attempt):
    job = job_directory(args.work, arm, task["name"], attempt)
    shutil.rmtree(job, ignore_errors=True)
    os.makedirs(job)
    repo = os.path.join(job, "repo")
    sandbox.make_repo(task, repo)
    server = scripted_server(job, fake_steps(arm, task, args.fake), repo) if args.fake else contextlib.nullcontext(args.url)
    with server as url:
        env = session_env(job, template, dict(ARMS[arm], base_url=url))
        swap = swap_used_mb()
        status, seconds, timed_out = session(job, env, task["prompt"], args.timeout)
    result = {"arm": arm, "task": task["name"], "split": task["split"], "kind": task["kind"], "lang": task["lang"], "attempt": attempt,
              "seconds": round(seconds, 1), "status": status, "timed_out": timed_out, "swap_mb_before": swap, "swap_mb_after": swap_used_mb(),
              "fake": args.fake}
    result.update(verdict(task, repo, os.path.join(job, "graded")))
    result.update(measure(env["HOME"]))
    for name in ("home", "tmp", "graded"):  # the repository, the transcript below and the output stay for reading
        if name == "home":
            for path in glob.glob(os.path.join(job, "home", ".claude", "projects", "*", "*.jsonl")):
                shutil.copy(path, os.path.join(job, "transcript-%s" % os.path.basename(path)))
        shutil.rmtree(os.path.join(job, name), ignore_errors=True)
    return result


def load_results(work):
    try:
        with open(os.path.join(work, "results.jsonl")) as lines:
            return [json.loads(line) for line in lines if line.endswith("\n")]
    except FileNotFoundError:
        return []


def regrade(work):
    """Run the hidden checks again on what the finished jobs left. The verdicts in results.jsonl are replaced; the file as it was is kept beside it."""
    rows, known, changed = load_results(work), {task["name"]: task for task in TASKS}, 0
    last = {(row["arm"], row["task"], row["attempt"]): number for number, row in enumerate(rows)}  # a job's directory holds its last run
    with tempfile.TemporaryDirectory(prefix="hmd-local-coding.") as scratch:
        for number, row in enumerate(rows):
            job = row["arm"], row["task"], row["attempt"]
            repo = os.path.join(job_directory(work, *job), "repo")
            if row["task"] not in known or last[job] != number or not os.path.isdir(repo):
                print("%s %s %d: left as it was, its repository is not there" % job)
                continue
            before = row["pass"]
            row.update(verdict(known[row["task"]], repo, os.path.join(scratch, str(number))))
            if row["pass"] != before:
                changed += 1
                print("%s %s %d: %s" % (job + ("FAIL -> pass" if row["pass"] else "pass -> FAIL",)))
    if rows:
        path = os.path.join(work, "results.jsonl")
        shutil.copy(path, os.path.join(work, "results-before-%s.jsonl" % time.strftime("%Y%m%d-%H%M%S")))
        with open(path + ".partial", "w") as stream:
            stream.writelines(json.dumps(row) + "\n" for row in rows)
        os.replace(path + ".partial", path)
    print("%d jobs graded again, %d verdicts changed" % (len(rows), changed))
    report(rows)
    return 0


def report(results):
    if not results:
        print("no results yet")
        return
    had = {row["arm"] for row in results}
    arms = [arm for arm in ARMS if arm in had] + sorted(had - set(ARMS))  # an arm that is gone keeps its rows
    for split, title in (("dev", "DEV (the prompt may be tuned on these; do not report them)"), ("held", "HELD-OUT"), ("fresh", "FRESH")):
        rows = [row for row in results if row["split"] == split]
        if not rows:
            continue
        print("\n%s%s" % (title, "  (scripted server, not a model)" if any(row["fake"] for row in rows) else ""))
        print("%-21s %9s %9s %8s %9s %9s %8s %7s %9s" % ("arm", "pass", "clean", "seconds", "tokens", "peak ctx", "tool err", "extra", "committed"))
        for arm in arms:
            mine = [row for row in rows if row["arm"] == arm]
            if mine:
                clean = [row for row in mine if row["pass"] and row["committed"] and not row["unwanted"]]
                print("%-21s %9s %9s %8.0f %9.0f %9.0f %8d %7d %9s" % (
                    arm, "%d/%d" % (sum(row["pass"] for row in mine), len(mine)), "%d/%d" % (len(clean), len(mine)),
                    statistics.median(row["seconds"] for row in mine), statistics.median(row["output_tokens"] for row in mine),
                    statistics.median(row["peak_context"] for row in mine), sum(row["tool_errors"] for row in mine),
                    sum(len(row["unwanted"]) for row in mine), "%d/%d" % (sum(row["committed"] for row in mine), len(mine))))
        print()
        for name in sorted({row["task"] for row in rows}):
            cells = []
            for arm in arms:
                mine = [row for row in rows if row["arm"] == arm and row["task"] == name]
                cells.append("%-21s" % (" ".join("T" if row["timed_out"] else "+" if row["pass"] else "-" for row in mine) or "."))
            print("  %-22s %s" % (name, " ".join(cells)))
        print("  %-22s %s" % ("(+ pass, - fail, T out of time)", " ".join("%-21s" % arm for arm in arms)))
    odd = sorted({(row["arm"], model) for row in results for model in row["models"] if not row["fake"] and model.split("-")[0] not in row["arm"]})
    for arm, model in odd:
        print("note: in arm %s some requests were answered by %s (the conversation outgrew the arm's model)" % (arm, model))


def selfcheck(tasks):
    """Does every hidden check accept the solution and refuse everything else? Runs the scripts directly, no session, in a HOME of its own."""
    bad = 0
    with tempfile.TemporaryDirectory(prefix="hmd-local-coding.") as scratch:
        os.makedirs(os.path.join(scratch, "home"))  # npm writes ~/.npm, and would ask its registry for a newer npm from every new HOME
        os.environ.update(HOME=os.path.join(scratch, "home"), npm_config_update_notifier="false")
        for task in tasks:
            cases = [("solution", task["solution"], True, False), ("solution, hmd's own files", task["solution"], True, True), ("nothing", [], False, False)] + [
                ("wrong: " + name, steps, False, False) for name, steps in task.get("wrong", {}).items()]
            for number, (name, steps, should_pass, own_files) in enumerate(cases):
                place = os.path.join(scratch, "%s-%d" % (task["name"], number))
                sandbox.make_repo(task, place)
                sandbox.replay(steps, place)
                if own_files:
                    sandbox.leave_hmd_files(task, place)
                failures = sandbox.grade(task, place, place + "-graded")
                extra = sandbox.unwanted(task, place) if should_pass else []
                good = (not failures and not extra) if should_pass else bool(failures)
                bad += not good
                print("%s %-22s %-28s %s" % ("ok  " if good else "FAIL", task["name"], name,
                                             "" if good and should_pass else "; ".join(failures + ["unwanted " + path for path in extra])[:200]))
    print("%d tasks (%d held out, %d fresh), %d wrong" % (len(tasks), sum(task["split"] == "held" for task in tasks),
                                                    sum(task["split"] == "fresh" for task in tasks), bad))
    return 1 if bad else 0


@contextlib.contextmanager
def hold(work):
    """Keep other runs and --regrade away from `work`: one job at a time."""
    with open(os.path.join(work, "lock"), "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            fail("another run is using %s: one job at a time" % work)
        yield


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--work")
    parser.add_argument("--arm", action="append", choices=list(ARMS))
    parser.add_argument("--split", choices=("dev", "held", "fresh", "all"), default="all")
    parser.add_argument("--task", action="append")
    parser.add_argument("--repeat", type=int, default=1)
    parser.add_argument("--timeout", type=int, default=1800, help="seconds for one session")
    parser.add_argument("--url", default="http://127.0.0.1:8080")
    parser.add_argument("--fake", choices=("solution", "nothing"))
    for flag in ("--selfcheck", "--report", "--regrade", "--list"):
        parser.add_argument(flag, action="store_true")
    args = parser.parse_args()
    unknown = set(args.task or ()) - {task["name"] for task in TASKS}
    if unknown:
        fail("no such task: %s" % ", ".join(sorted(unknown)))
    tasks = [task for task in TASKS if args.split in ("all", task["split"]) and (not args.task or task["name"] in args.task)]
    if args.list:
        for task in tasks:
            print("%-5s %-22s %-10s %s" % (task["split"], task["name"], task["lang"], task["kind"]))
        return 0
    if args.selfcheck:
        return selfcheck(tasks)
    if not args.work:
        fail("--work DIR is needed")
    args.work = os.path.realpath(args.work)
    if args.report:
        report(load_results(args.work))
        return 0
    if args.regrade:
        if not os.path.isdir(args.work):
            fail("there is no %s" % args.work)
        with hold(args.work):
            return regrade(args.work)
    check_work(args.work)
    os.makedirs(args.work, exist_ok=True)
    with hold(args.work):
        return run_jobs(args, tasks)


def run_jobs(args, tasks):
    """Every job that has no result yet, one after the other."""
    for signum in STOPPING:
        if signum != signal.SIGHUP or signal.getsignal(signum) != signal.SIG_IGN:  # nohup keeps its meaning
            signal.signal(signum, stopped)
    template = claude_template(args.work)
    done = {(row["arm"], row["task"], row["attempt"], row["fake"]) for row in load_results(args.work)}
    plan = [(arm, task, attempt) for attempt in range(1, args.repeat + 1) for task in tasks for arm in args.arm or list(ARMS)]
    plan = [item for item in plan if (item[0], item[1]["name"], item[2], args.fake) not in done]
    for number, (arm, task, attempt) in enumerate(plan, 1):
        result = run_job(args, template, arm, task, attempt)
        with open(os.path.join(args.work, "results.jsonl"), "a") as stream:
            stream.write(json.dumps(result) + "\n")
        print("[%d/%d] %-21s %-22s %s %6.0fs %s" % (number, len(plan), arm, task["name"], "pass" if result["pass"] else "FAIL", result["seconds"],
                                                    "; ".join(result["failures"])[:160]))
        sys.stdout.flush()
    report(load_results(args.work))
    return 0


if __name__ == "__main__":
    sys.exit(main())
