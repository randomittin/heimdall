#!/usr/bin/env python3
"""Coding tasks through the real one-shot session, `hmd via local "task"`, one at a time. Python 3.7+, stdlib only.

  run.py --selfcheck                      every task: its solution passes the hidden check, doing nothing and each wrong answer fail (no session)
  run.py --work DIR --arm A [--arm B] --split dev|held|all [--task NAME] [--repeat N]
  run.py --work DIR --report              the table so far
  run.py --work DIR --fake solution|nothing ...   the same sessions against a scripted server instead of a model
  run.py --list

--work holds everything: results.jsonl, the repositories, a scratch HOME per job. Start the same command again to go on: a finished job is skipped, an
interrupted one starts over. DIR must not be in a session's scratchpad or below a CLAUDE.md: Claude Code ignores the task's CLAUDE.md in the
first and reads the other one too in the second.
The model server must be up; it is never started, loaded or changed. Hidden checks are plain programs that run on a copy. No model grades anything.
"""
import argparse
import collections
import fcntl
import glob
import json
import os
import re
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

# What local.json says in each arm. "fast" and "strong" send every request to that one model.
ARMS = collections.OrderedDict((
    ("qwen-full", {"strategy": "fast", "prompt": "full"}),
    ("qwen-lean", {"strategy": "fast", "prompt": "lean"}),
    ("muse-lean", {"strategy": "strong", "prompt": "lean"}),
    ("qwen-lean-consult", {"strategy": "fast", "prompt": "lean", "consult": True}),
))
KILL_AFTER = 20


def fail(message):
    sys.stderr.write("run.py: %s\n" % message)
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
    os.makedirs(os.path.join(job, "tmp"))
    os.makedirs(hmd)
    open(os.path.join(hmd, "setup-done"), "w").close()  # else the first launch would install plugins from the network
    with open(os.path.join(hmd, "local.json"), "w") as stream:
        json.dump(local, stream)
    kept = {name: os.environ[name] for name in ("PATH", "LANG", "USER", "LOGNAME", "SHELL") if name in os.environ}
    return dict(kept, TERM="dumb", HOME=home, HEIMDALL_HOME=hmd, TMPDIR=os.path.join(job, "tmp"), HEIMDALL_NO_TEAM_AUTOSHARE="1",
                HEIMDALL_NO_INTRO="1", HEIMDALL_NO_UPDATE_CHECK="1", HEIMDALL_NO_REUSE_METRIC="1", HMD_AUTO_RESTART="off",
                HEIMDALL_DEFAULT_CP_URL="http://127.0.0.1:9", HEIMDALL_USAGE_OUT=os.path.join(job, "usage.json"))


def end_group(child):
    """End the session this harness started, and what it left running in its own process group."""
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


def start_fake(job, steps, repo):
    """(process, url) of the scripted server for one job."""
    script, port = os.path.join(job, "script.json"), os.path.join(job, "port")
    with open(script, "w") as stream:
        json.dump(sandbox.script_for(steps, repo), stream)
    child = subprocess.Popen([sys.executable, "-I", os.path.join(HERE, "fake_model.py"), "--port-file", port, "--script", script,
                              "--record", os.path.join(job, "requests.jsonl")])
    for _ in range(200):
        if os.path.exists(port):
            with open(port) as stream:
                return child, "http://127.0.0.1:%s" % stream.read()
        time.sleep(0.05)
    child.kill()
    fail("the scripted server did not start")


def run_job(args, template, arm, task, attempt):
    job = os.path.join(args.work, "jobs", "%s--%s--%d" % (arm, task["name"], attempt))
    shutil.rmtree(job, ignore_errors=True)
    os.makedirs(job)
    repo, fake, url = os.path.join(job, "repo"), None, args.url
    sandbox.make_repo(task, repo)
    if args.fake:
        fake, url = start_fake(job, task["solution"] if args.fake == "solution" else [], repo)
    try:
        env = session_env(job, template, dict(ARMS[arm], base_url=url))
        swap, started, timed_out = swap_used_mb(), time.time(), False
        with open(os.path.join(job, "stdout"), "w") as out, open(os.path.join(job, "stderr"), "w") as err:
            child = subprocess.Popen([os.path.join(ROOT, "bin", "heimdall"), "via", "local", task["prompt"]], cwd=repo, env=env,
                                     stdin=subprocess.DEVNULL, stdout=out, stderr=err, start_new_session=True)
            try:
                child.wait(args.timeout)
            except subprocess.TimeoutExpired:
                timed_out = True
            finally:
                end_group(child)
        seconds = time.time() - started
    finally:
        if fake:
            fake.kill()
            fake.wait()
    failures = sandbox.grade(task, repo, os.path.join(job, "graded"))
    result = {"arm": arm, "task": task["name"], "split": task["split"], "kind": task["kind"], "lang": task["lang"], "attempt": attempt,
              "pass": not failures, "failures": failures, "seconds": round(seconds, 1), "status": child.returncode, "timed_out": timed_out,
              "unwanted": sandbox.unwanted(task, repo), "committed": sandbox.committed(repo), "swap_mb_before": swap, "swap_mb_after": swap_used_mb(),
              "fake": args.fake}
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


def report(results):
    if not results:
        print("no results yet")
        return
    arms = [arm for arm in ARMS if any(row["arm"] == arm for row in results)]
    for split in ("dev", "held"):
        rows = [row for row in results if row["split"] == split]
        if not rows:
            continue
        print("\n%s%s" % ("HELD-OUT" if split == "held" else "DEV (the prompt may be tuned on these; do not report them)",
                          "  (scripted server, not a model)" if any(row["fake"] for row in rows) else ""))
        print("%-18s %9s %9s %8s %9s %9s %8s %7s %9s" % ("arm", "pass", "clean", "seconds", "tokens", "peak ctx", "tool err", "extra", "committed"))
        for arm in arms:
            mine = [row for row in rows if row["arm"] == arm]
            if mine:
                clean = [row for row in mine if row["pass"] and row["committed"] and not row["unwanted"]]
                print("%-18s %9s %9s %8.0f %9.0f %9.0f %8d %7d %9s" % (
                    arm, "%d/%d" % (sum(row["pass"] for row in mine), len(mine)), "%d/%d" % (len(clean), len(mine)),
                    statistics.median(row["seconds"] for row in mine), statistics.median(row["output_tokens"] for row in mine),
                    statistics.median(row["peak_context"] for row in mine), sum(row["tool_errors"] for row in mine),
                    sum(len(row["unwanted"]) for row in mine), "%d/%d" % (sum(row["committed"] for row in mine), len(mine))))
        print()
        for name in sorted({row["task"] for row in rows}):
            cells = []
            for arm in arms:
                mine = [row for row in rows if row["arm"] == arm and row["task"] == name]
                cells.append("%-18s" % (" ".join("T" if row["timed_out"] else "+" if row["pass"] else "-" for row in mine) or "."))
            print("  %-22s %s" % (name, " ".join(cells)))
        print("  %-22s %s" % ("(+ pass, - fail, T out of time)", " ".join("%-18s" % arm for arm in arms)))
    odd = sorted({(row["arm"], model) for row in results for model in row["models"] if not row["fake"] and model.split("-")[0] not in row["arm"]})
    for arm, model in odd:
        print("note: in arm %s some requests were answered by %s (the conversation outgrew the arm's model)" % (arm, model))


def selfcheck(tasks):
    """Does every hidden check accept the solution and refuse everything else? Runs the scripts directly, no session."""
    bad = 0
    with tempfile.TemporaryDirectory(prefix="hmd-local-coding.") as scratch:
        for task in tasks:
            cases = [("solution", task["solution"], True), ("nothing", [], False)] + [
                ("wrong: " + name, steps, False) for name, steps in task.get("wrong", {}).items()]
            for number, (name, steps, should_pass) in enumerate(cases):
                place = os.path.join(scratch, "%s-%d" % (task["name"], number))
                sandbox.make_repo(task, place)
                sandbox.replay(steps, place)
                failures = sandbox.grade(task, place, place + "-graded")
                extra = sandbox.unwanted(task, place) if should_pass else []
                good = (not failures and not extra) if should_pass else bool(failures)
                bad += not good
                print("%s %-22s %-28s %s" % ("ok  " if good else "FAIL", task["name"], name,
                                             "" if good and should_pass else "; ".join(failures + ["unwanted " + path for path in extra])[:200]))
    print("%d tasks (%d held out), %d wrong" % (len(tasks), sum(task["split"] == "held" for task in tasks), bad))
    return 1 if bad else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--work")
    parser.add_argument("--arm", action="append", choices=list(ARMS))
    parser.add_argument("--split", choices=("dev", "held", "all"), default="all")
    parser.add_argument("--task", action="append")
    parser.add_argument("--repeat", type=int, default=1)
    parser.add_argument("--timeout", type=int, default=1800, help="seconds for one session")
    parser.add_argument("--url", default="http://127.0.0.1:8080")
    parser.add_argument("--fake", choices=("solution", "nothing"))
    for flag in ("--selfcheck", "--report", "--list"):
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
    check_work(args.work)
    os.makedirs(args.work, exist_ok=True)
    lock = open(os.path.join(args.work, "lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        fail("another run is using %s: one job at a time" % args.work)
    template = claude_template(args.work)
    done = {(row["arm"], row["task"], row["attempt"], row["fake"]) for row in load_results(args.work)}
    plan = [(arm, task, attempt) for attempt in range(1, args.repeat + 1) for task in tasks for arm in args.arm or list(ARMS)]
    plan = [item for item in plan if (item[0], item[1]["name"], item[2], args.fake) not in done]
    for number, (arm, task, attempt) in enumerate(plan, 1):
        result = run_job(args, template, arm, task, attempt)
        with open(os.path.join(args.work, "results.jsonl"), "a") as stream:
            stream.write(json.dumps(result) + "\n")
        print("[%d/%d] %-18s %-22s %s %6.0fs %s" % (number, len(plan), arm, task["name"], "pass" if result["pass"] else "FAIL", result["seconds"],
                                                    "; ".join(result["failures"])[:160]))
        sys.stdout.flush()
    report(load_results(args.work))
    return 0


if __name__ == "__main__":
    sys.exit(main())
