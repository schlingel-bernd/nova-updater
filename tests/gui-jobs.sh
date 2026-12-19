#!/usr/bin/env bash
# tests/gui-jobs.sh — Nova Apps' job logic without a display or a subprocess:
# "Register and Install" starts the install only after root took every source
# (fixplan N06), and a refresh that failed keeps the last listing (N11). The
# window's methods run on a stand-in that records calls.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=src python3 - <<'PY'
import sys
from nova_apps.ui import main

Win = next(c for c in vars(main).values()
           if isinstance(c, type) and "_register_then" in vars(c))


class Fake:
    def __init__(self):
        self.jobs, self.actions, self.toasts = [], [], []

    def _enqueue(self, job, what):
        self.jobs.append(job)

    def _after_cli(self, rc):
        pass

    def run_action(self, verb, names, confirmed=False):
        self.actions.append((verb, tuple(names), confirmed))

    def toast(self, text):
        self.toasts.append(text)


def run(results):
    w = Fake()
    Win._register_then(w, ["https://a.test/x.git", "https://a.test/y.git"][:len(results)],
                       "install", ["app"])
    queued_before = list(w.actions)          # nothing may be queued up front
    for job, rc in zip(list(w.jobs), results):
        job["after"](rc)
    return w, queued_before


bad = 0
def check(name, cond):
    global bad
    print(("ok   " if cond else "BUG  ") + name)
    bad += not cond

w, early = run([0])
check("the install is not queued with the registration", early == [])
check("registered: the install starts, confirmed", w.actions == [("install", ("app",), True)])
w, _ = run([126])
check("registration cancelled: no install", w.actions == [] and len(w.toasts) == 1)
w, _ = run([0, 1])
check("one of two sources refused: no install", w.actions == [])
w, _ = run([0, 0])
check("two sources registered: one install", w.actions == [("install", ("app",), True)])
check("each source is its own `nova add --system -- URL`",
      [j["args"] for j in w.jobs] == [["add", "--system", "--", "https://a.test/x.git"],
                                      ["add", "--system", "--", "https://a.test/y.git"]])

# ---- a refresh that failed is not an empty listing (fixplan N11) ----
import subprocess


class P:
    def __init__(self, rc, out="", err=""):
        self.returncode, self.stdout, self.stderr = rc, out, err


def boom(*a, **k):
    raise subprocess.TimeoutExpired("nova", 600)


check("listing: exit 0 gives its output and no error",
      main.run_listing("nova", "--check", run=lambda *a, **k: P(0, "row\n")) == ("row\n", None))
out, err = main.run_listing("nova", "--check", run=lambda *a, **k: P(1, "half a row", "warning: x\nerror: no lists"))
check("listing: a non-zero exit is an error, and its output is not used", out == "" and err == "error: no lists")
out, err = main.run_listing("nova", "--check", run=boom)
check("listing: a timeout is an error", out == "" and bool(err))


class Sub:
    def __init__(self): self.text = None
    def set_subtitle(self, t): self.text = t


class Store:
    def get_n_items(self): return 3


class FakeWin:
    def __init__(self, queue=()):
        self.refreshing, self.queue, self.store, self.title = True, list(queue), Store(), Sub()
        self.populated, self.toasts, self.log, self.busy, self.next = [], [], [], None, 0

    def populate(self, rows, texs=None, partial=False): self.populated.append(list(rows)); return False
    def set_busy(self, on, label): self.busy = on
    def append_log(self, t): self.log.append(t)
    def toast(self, t): self.toasts.append(t)
    def _next_job(self): self.next += 1


w = FakeWin(queue=["job"])
Win._check_listed(w, [], {}, "nova list exited with 1")
check("failed refresh: the rows stay, the error is shown",
      w.populated == [] and len(w.toasts) == 1 and "exited with 1" in "".join(w.log))
check("failed refresh: not busy any more, and the queued job runs",
      w.refreshing is False and w.busy is False and w.next == 1)
check("failed refresh: the title says it was not checked", "not checked" in (w.title.text or ""))
w = FakeWin()
Win._check_listed(w, [], {}, None)
check("a listing that worked and is empty still empties the window", w.populated == [[]])

check("banner: nothing unreachable -> up to date", main.hero_idle_text(0) == "Everything is up to date")
check("banner: unreachable apps are not 'up to date'", "could not be checked" in main.hero_idle_text(2))
check("banner: not 'up to date' while the remotes are being asked", "Checking" in main.hero_idle_text(0, True))
check("an installed app that cannot be reached offers Check Again, not Install",
      main.action_label("unreachable", True) == "Check Again" and main.action_label("unreachable", False) == "Install")
check("the other labels are as before",
      [main.action_label(s, True) for s in ("update-available", "partial", "installed")]
      == ["Update", "Complete install", "Reinstall"] and main.action_label("not-installed", False) == "Install")
sys.exit(1 if bad else 0)
PY
