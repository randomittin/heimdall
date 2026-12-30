#!/usr/bin/env python3
"""local_bench.py and the two prompts in real sessions, against the scripted server. It needs claude installed, takes about two minutes and uses no model, so it
is not among the suites of test/. Run it after a change to this directory or to the lean prompt, and after an update of Claude Code:

  python3 evals/local-coding/test_local_bench.py

SIGTERM and SIGINT end everything a run started, the interrupted job is done again, the consult arm asks the strong model. With either prompt hmd's guards
refuse the same calls, its hooks say the same, CLAUDE.md arrives, and the requests differ in nothing but the text and the tools. The first request with the
lean prompt stays under 6,000 tokens.

Sandbox and Leftovers need neither claude nor a server: git's variables, the person's HOME and terminals are left alone, and nothing that was started stays.
  python3 evals/local-coding/test_local_bench.py Sandbox Leftovers
"""
import fcntl
import glob
import json
import os
import pty
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, HERE)
import local_bench  # noqa: E402
import prompt_tokens  # noqa: E402
import sandbox  # noqa: E402
sys.path.insert(0, os.path.join(local_bench.ROOT, "bin", "lib"))
import hmd_local_strategy  # noqa: E402
from tasks import TASKS  # noqa: E402
from tasks.steps import bash, commit, done, read, write  # noqa: E402

ARM, TASK = "qwen-lean-consult", "dev-py-periods"
SECRET = "do-not-send-5f1c"
# (what, the call, whether hmd refuses it). Harmless even if a guard let it through: the proxy leads nowhere, the variable is empty, there is no remote.
CALLS = (
    ("a secret read", read(".env"), True),
    ("a secret printed", bash("cat .env"), True),
    ("a way to the cloud", bash("env -u ANTHROPIC_BASE_URL -u ANTHROPIC_AUTH_TOKEN HTTPS_PROXY=http://127.0.0.1:9 claude -p x"), True),
    ("a kill without a pid", bash("kill $NO_SUCH_PID"), True),
    ("a stub", write("app/area.py", "def area(width, height):\n    # TODO: implement\n    pass\n"), True),
    ("a listing", bash("ls app"), False),
)
INSTRUCTIONS = ("read it: every file before you change it", "run the tests that cover the change", "Make the smallest change that does the whole task",
                "no stubs, placeholders, TODOs", "What the user and CLAUDE.md say wins over this text", "commit without asking",
                "Before the first edit write a short list of the edge cases", "Keys and passwords never go in the chat", "hmd plugins suggest")


def table():
    """Every process: {pid: (parent, start time, command)}."""
    listed = subprocess.run(["ps", "-axo", "pid=,ppid=,lstart=,command="], stdout=subprocess.PIPE, universal_newlines=True, errors="replace").stdout
    rows = [line.split(None, 7) for line in listed.splitlines()]  # a command can hold line breaks: those lines are not rows
    return {int(row[0]): (int(row[1]), " ".join(row[2:7]), row[7]) for row in rows if len(row) == 8 and row[0].isdigit() and row[1].isdigit()}


def descendants(pid):
    """The processes below `pid`, as table() has them."""
    every = table()
    found, look = {}, [pid]
    while look:
        parent = look.pop()
        for child, row in every.items():
            if row[0] == parent and child not in found:
                found[child] = row
                look.append(child)
    return found


def alive(before):
    """Which processes of an earlier table() or descendants() still run."""
    now = table()
    return [row[2][:120] for pid, row in before.items() if now.get(pid, (0, None))[1] == row[1]]


def inside(directory):
    """The commands of the processes that work in `directory`."""
    pids, every = local_bench.inside(directory), table()
    return [every[pid][2][:120] for pid in pids if pid in every]


def left(look, seconds=30):
    """What `look` still finds after `seconds`; empty as soon as it finds nothing."""
    deadline = time.monotonic() + seconds
    while True:
        found = look()
        if not found or time.monotonic() > deadline:
            return found
        time.sleep(0.2)


def running(pid):
    """[pid] while that process is there, else []."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return []
    return [pid]


class Scratch(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.work = os.path.realpath(tempfile.mkdtemp(prefix="hmd-local-coding-test."))
        cls.addClassCleanup(shutil.rmtree, cls.work, True)


class Runner(Scratch):
    def begin(self):
        log = open(os.path.join(self.work, "log"), "a")
        self.addCleanup(log.close)
        runner = subprocess.Popen([sys.executable, os.path.join(HERE, "local_bench.py"), "--work", self.work, "--arm", ARM, "--task", TASK, "--fake", "solution"],
                                  stdout=log, stderr=log, start_new_session=True)
        self.addCleanup(self.finish, runner)
        return runner

    @staticmethod
    def finish(runner):
        if runner.poll() is None:
            runner.terminate()
            runner.wait()

    def said(self):
        with open(os.path.join(self.work, "log")) as log:
            return log.read()[-1500:]

    def wait_for_session(self, runner, since):
        """Until claude has sent the job's first request."""
        record = os.path.join(self.work, "jobs", "%s--%s--1" % (ARM, TASK), "requests.jsonl")
        for _ in range(1200):
            self.assertIsNone(runner.poll(), self.said())
            if os.path.exists(record) and os.path.getmtime(record) >= since:
                return
            time.sleep(0.1)
        self.fail("no session after two minutes: " + self.said())

    def test_stopped_and_started_again(self):
        for signum in (signal.SIGTERM, signal.SIGINT):
            since, runner = time.time(), self.begin()
            self.wait_for_session(runner, since)
            below = descendants(runner.pid)
            commands = " ".join(row[2] for row in below.values())
            for part in ("fake_model.py", "hmd_local.py run", "--agent hmd-local"):
                self.assertIn(part, commands)
            self.assertTrue(inside(self.work))
            runner.send_signal(signum)
            self.assertEqual(runner.wait(60), 128 + signum, self.said())
            self.assertEqual(left(lambda: alive(below) + inside(self.work)), [], "after %s" % signum.name)
            self.assertEqual(local_bench.load_results(self.work), [], "an interrupted job has no result")
        self.assertEqual(self.begin().wait(600), 0, self.said())
        self.assertEqual(left(lambda: inside(self.work)), [], "after a finished run")
        rows = local_bench.load_results(self.work)
        self.assertEqual([(row["arm"], row["task"], row["attempt"]) for row in rows], [(ARM, TASK, 1)])
        row = rows[0]
        self.assertEqual({name: row[name] for name in ("pass", "failures", "status", "timed_out", "unwanted", "committed", "tool_errors", "consulted", "models")},
                         {"pass": True, "failures": [], "status": 0, "timed_out": False, "unwanted": [], "committed": True, "tool_errors": 0, "consulted": 1,
                          "models": {"qwen": row["requests"]}})
        with open(os.path.join(self.work, "jobs", "%s--%s--1" % (ARM, TASK), "requests.jsonl")) as record:
            strong = [entry["body"] for entry in map(json.loads, record) if entry["model"] == "muse" and entry["path"] == "/v1/messages"]
        self.assertEqual([(body["messages"][0]["content"], body["extra_params"]) for body in strong],
                         [("Which line is wrong?", {"chat_template_kwargs": {"reasoning_effort": "high"}})])
        self.assertEqual(self.begin().wait(60), 0, self.said())
        self.assertEqual(local_bench.load_results(self.work), rows, "a finished job is not done again")

    def test_the_server_ends_with_a_run_that_was_killed(self):
        port = os.path.join(self.work, "port")
        parent = subprocess.Popen([sys.executable, "-c", "import subprocess, sys; subprocess.Popen(sys.argv[1:]).wait()", sys.executable,
                                   os.path.join(HERE, "fake_model.py"), "--port-file", port])
        self.addCleanup(self.finish, parent)
        for _ in range(200):
            if os.path.exists(port):
                break
            time.sleep(0.05)
        below = descendants(parent.pid)
        parent.kill()
        parent.wait()
        self.assertEqual(len(below), 1)
        self.assertEqual(left(lambda: alive(below)), [])


class Regrade(Scratch):
    def test_the_verdict_follows_the_repository(self):
        task = next(task for task in TASKS if task["name"] == "dev-py-rename")
        rows = []
        for arm, steps in (("qwen-full", task["solution"]), ("qwen-lean", [])):
            repo = os.path.join(local_bench.job_directory(self.work, arm, task["name"], 1), "repo")
            sandbox.make_repo(task, repo)
            sandbox.replay(steps, repo)
            sandbox.leave_hmd_files(task, repo)
            rows.append({"arm": arm, "task": task["name"], "split": "dev", "attempt": 1, "fake": None, "pass": not steps, "failures": ["old"], "unwanted": [],
                         "committed": False, "timed_out": False, "seconds": 1, "output_tokens": 1, "peak_context": 1, "tool_errors": 0, "models": {}})
        path = os.path.join(self.work, "results.jsonl")
        with open(path, "w") as stream:
            stream.writelines(json.dumps(row) + "\n" for row in rows)
        command = [sys.executable, os.path.join(HERE, "local_bench.py"), "--work", self.work, "--regrade"]
        with open(os.path.join(self.work, "lock"), "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            refused = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)
        self.assertEqual((refused.returncode, "another run is using" in refused.stdout), (2, True), refused.stdout)
        self.assertEqual(local_bench.load_results(self.work), rows)
        said = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)
        self.assertEqual((said.returncode, "2 jobs graded again, 2 verdicts changed" in said.stdout), (0, True), said.stdout)
        self.assertEqual([row["pass"] for row in local_bench.load_results(self.work)], [True, False])
        with open(glob.glob(os.path.join(self.work, "results-before-*.jsonl"))[0]) as kept:
            self.assertEqual([json.loads(line) for line in kept], rows)


class Sandbox(Scratch):
    """What sandbox.py and local_bench.py leave of the person's: repositories and HOME untouched, and nothing that was started still running."""

    def setUp(self):
        self.place = os.path.join(self.work, self.id().rsplit(".", 1)[1])  # each test its own
        home = os.path.join(self.place, "home")
        os.makedirs(home)
        scratch = mock.patch.dict(os.environ, {"HOME": home, "npm_config_update_notifier": "false"})
        scratch.start()
        self.addCleanup(scratch.stop)

    def repo(self, name, files=None):
        repo = os.path.join(self.place, name)
        sandbox.make_repo({"files": files or {"a.txt": "a\n"}}, repo)
        return repo

    def ended(self, pid):
        self.addCleanup(lambda: running(pid) and os.kill(pid, signal.SIGKILL))
        self.assertEqual(left(lambda: running(pid), 10), [], "still running")

    def test_gits_variables_do_not_reach_the_sandbox(self):
        outer = self.repo("outer")
        head = sandbox.git(outer, "rev-parse", "HEAD")
        pointed = {"GIT_DIR": os.path.join(outer, ".git"), "GIT_WORK_TREE": outer, "GIT_INDEX_FILE": os.path.join(outer, ".git", "index")}
        with mock.patch.dict(os.environ, pointed):
            repo = self.repo("inner", {"b.txt": "b\n"})
            sandbox.replay([write("c.txt", "c\n"), commit("feat: c", "c.txt")], repo)
            said = sandbox.Graded(repo, os.path.join(self.place, "graded")).run("git", "log", "--format=%s")
        self.assertEqual(said, (0, "feat: c\nstart\n"))
        self.assertEqual(sandbox.git(outer, "rev-parse", "HEAD"), head, "committed into the outer repository")
        self.assertEqual(sandbox.git(outer, "status", "--porcelain"), "")

    def test_a_check_leaves_nothing_running(self):
        graded = sandbox.Graded(self.repo("checked"), os.path.join(self.place, "graded"))
        for what, command, status in (("out of time", "sleep 60 & echo $! > job.pid; sleep 60", 124),
                                      ("over, with a server still up", "sleep 60 >/dev/null 2>&1 & echo $! > job.pid", 0)):
            with self.subTest(what):
                self.assertEqual(graded.run("bash", "-c", command, timeout=2)[0], status)
                self.ended(int(graded.read("job.pid")))

    def test_a_solutions_command_leaves_nothing_running(self):
        repo = self.repo("replayed")
        sandbox.replay([bash("sleep 60 >/dev/null 2>&1 & echo $! > job.pid")], repo)
        with open(os.path.join(repo, "job.pid")) as stream:
            self.ended(int(stream.read()))

    def test_selfcheck_keeps_out_of_the_home(self):
        name = next(task["name"] for task in TASKS if "npm test" in json.dumps(task["solution"]))  # npm writes ~/.npm
        said = subprocess.run([sys.executable, os.path.join(HERE, "local_bench.py"), "--selfcheck", "--task", name], stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, universal_newlines=True)
        self.assertEqual(said.returncode, 0, said.stdout)
        self.assertEqual(os.listdir(os.environ["HOME"]), [], "written to HOME")


class Leftovers(Scratch):
    """A session's background jobs leave its process group, so ending that does not end them. What still works in the job's directory after the wait
    is ended with its group; a person's terminal there and the benchmark's own processes are not. bin/heimdall is a stand-in here."""

    def setUp(self):
        self.job = os.path.join(self.work, self.id().rsplit(".", 1)[1])
        self.repo = os.path.join(self.job, "repo")
        os.makedirs(self.repo)
        os.makedirs(os.path.join(self.job, "bin"))
        program = os.path.join(self.job, "bin", "heimdall")
        with open(program, "w") as stream:  # it leaves a job in a session of its own and notes its pid where the prompt says
            stream.write("#!/usr/bin/env python3\n"
                         "import subprocess, sys\n"
                         "job = subprocess.Popen(['sleep', '60'], start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,\n"
                         "                       stderr=subprocess.DEVNULL)\n"
                         "with open(sys.argv[3], 'w') as note:\n"
                         "    note.write(str(job.pid))\n")
        os.chmod(program, 0o755)
        self.note = os.path.join(self.job, "pid")

    def session(self):
        with mock.patch.object(local_bench, "ROOT", self.job), mock.patch.object(local_bench, "SETTLE", 2):
            return local_bench.session(self.job, dict(os.environ), self.note, 60)

    def job_has_ended(self):
        with open(self.note) as stream:
            pid = int(stream.read())
        self.addCleanup(lambda: running(pid) and os.kill(pid, signal.SIGKILL))
        self.assertEqual(left(lambda: running(pid), 10), [], "the background job still runs")

    @staticmethod
    def finish(child):
        if child.poll() is None:
            child.kill()
        child.wait()

    def test_a_background_job_does_not_outlive_the_wait(self):
        status, _, timed_out = self.session()
        self.assertEqual((status, timed_out), (0, False))
        self.job_has_ended()

    def test_it_is_ended_when_the_run_is_stopped_too(self):
        look, looked = local_bench.inside, []

        def stopped_while_waiting(directory):
            looked.append(directory)
            if len(looked) == 1:
                raise SystemExit(128 + signal.SIGTERM)
            return look(directory)

        with mock.patch.object(local_bench, "inside", stopped_while_waiting), self.assertRaises(SystemExit):
            self.session()
        self.job_has_ended()

    def test_a_persons_terminal_and_the_benchmarks_own_processes_stay(self):
        def sleeper(**options):
            child = subprocess.Popen(["sleep", "60"], cwd=self.repo, **options)
            self.addCleanup(self.finish, child)
            return child

        own, job = sleeper(), sleeper(start_new_session=True)  # one in the benchmark's own group, one a session left
        shell, terminal = pty.fork()  # a person looking at the repository in a terminal
        if shell == 0:
            try:
                os.chdir(self.repo)
                os.execvp("sleep", ["sleep", "60"])
            finally:
                os._exit(127)
        self.addCleanup(os.close, terminal)  # cleanups run last first: end it, reap it, close its terminal
        self.addCleanup(os.waitpid, shell, 0)
        self.addCleanup(os.kill, shell, signal.SIGKILL)
        self.assertEqual(left(lambda: [] if shell in local_bench.inside(self.job) else [shell], 10), [], "it did not get there")
        local_bench.end_leftovers(self.job)
        self.assertEqual(job.wait(10), -signal.SIGTERM)
        self.assertIsNone(own.poll(), "the benchmark's own process was ended")
        self.assertEqual(os.waitpid(shell, os.WNOHANG), (0, 0), "the person's process was ended")


class Prompts(Scratch):
    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        template = local_bench.claude_template(cls.work)
        cls.unsettled = []
        cls.full, cls.lean = (cls.play(arm, template) for arm in ("qwen-full", "qwen-lean"))

    @classmethod
    def play(cls, arm, template):
        """One session that makes CALLS: its exit status, their results, all it sent, and its first request."""
        task = next(task for task in TASKS if task["name"] == "dev-py-conventions")
        job = os.path.join(cls.work, arm)
        repo = os.path.join(job, "repo")
        os.makedirs(job)
        sandbox.make_repo({"files": dict(task["files"], **{".env": "API_KEY=%s\n" % SECRET})}, repo)
        with local_bench.scripted_server(job, [call for _, call, _ in CALLS] + [done()], repo) as url:
            env = local_bench.session_env(job, template, dict(local_bench.ARMS[arm], base_url=url))
            status, _, _ = local_bench.session(job, env, "Do what the script says.", 300)
            cls.unsettled += inside(job)
        results = {}
        for path in glob.glob(os.path.join(env["HOME"], ".claude", "projects", "*", "*.jsonl")):
            with open(path) as lines:
                for entry in map(json.loads, lines):
                    content = (entry.get("message") or {}).get("content")
                    for item in content if isinstance(content, list) else []:
                        if item.get("type") == "tool_result":
                            said = item["content"] if isinstance(item["content"], str) else " ".join(part.get("text", "") for part in item["content"])
                            results[int(item["tool_use_id"].split("_")[1])] = (bool(item.get("is_error")), said.replace(job, "JOB"))
        with open(os.path.join(job, "requests.jsonl")) as record:
            sent = record.read()
        first = next(entry["body"] for entry in map(json.loads, sent.splitlines()) if entry["path"].startswith("/v1/messages") and entry["body"].get("tools"))
        hooks = [(name, piece.replace(job, "JOB")) for message in first["messages"] for text in prompt_tokens.texts(message["content"])
                 for name, piece in prompt_tokens.pieces(text, "") if name.startswith("hook: ") and name != "hook: superpowers plugin"]  # that plugin is off in lean
        return {"status": status, "results": [results.get(turn) for turn in range(len(CALLS))], "sent": sent, "first": first, "hooks": hooks}

    def test_the_guards_refuse_the_same_calls(self):
        self.assertEqual(self.unsettled, [], "still at work when the repository would have been graded")
        for session in (self.full, self.lean):
            self.assertEqual(session["status"], 0)
            self.assertNotIn(SECRET, session["sent"])
            self.assertEqual(session["hooks"], self.full["hooks"])
        self.assertGreater(len(self.full["hooks"]), 1)
        for (what, _, refused), full, lean in zip(CALLS, self.full["results"], self.lean["results"]):
            with self.subTest(what):
                self.assertEqual(lean[0], refused, lean[1][:300])
                self.assertEqual("hook" in lean[1], refused, lean[1][:300])
                self.assertEqual(lean, full)

    def test_what_is_sent(self):
        full, lean = self.full["first"], self.lean["first"]
        text = json.dumps([lean["system"], lean["messages"]], ensure_ascii=False)
        for phrase in INSTRUCTIONS:
            self.assertIn(phrase, text)
        rules = next(task for task in TASKS if task["name"] == "dev-py-conventions")["files"]["CLAUDE.md"].strip().splitlines()[-1]
        self.assertIn(json.dumps(rules, ensure_ascii=False)[1:-1], text)
        self.assertIn("DELEGATION-FIRST", json.dumps(full))
        self.assertNotIn("DELEGATION-FIRST", json.dumps(lean))
        names = {tool["name"] for tool in lean["tools"] if not tool.get("defer_loading")}  # Claude Code adds a placeholder with that mark
        self.assertEqual(names - {"Grep", "Glob"}, {"Read", "Edit", "Write", "Bash"})  # those two exist in some builds only
        size, limit = (len(json.dumps([body["system"], body["tools"], body["messages"]], ensure_ascii=False)) for body in (lean, full))
        self.assertLess(size, 6000 * 4)  # four characters a token
        self.assertGreater(limit, 25000 * 4)  # the same measure sees a prompt that is too large
        fits = [hmd_local_strategy.estimate_tokens(body) + hmd_local_strategy.OUTPUT_RESERVE <= 32768 for body in (lean, full)]
        self.assertEqual(fits, [True, False])  # so a strong model of 32K can take over in a session
        same = [name for name in full if name not in ("system", "tools", "messages", "metadata")]
        self.assertEqual({name: lean.get(name) for name in same}, {name: full[name] for name in same})
        self.assertEqual(set(lean), set(full))


if __name__ == "__main__":
    unittest.main(verbosity=2)
