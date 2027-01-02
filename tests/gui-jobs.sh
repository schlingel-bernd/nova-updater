#!/usr/bin/env bash
# tests/gui-jobs.sh — Nova Apps' job logic without a display or a subprocess:
# "Register and Install" starts the install only after root took every source
# (fixplan N06), and a refresh that failed keeps the last listing (N11). The
# window's methods run on a stand-in that records calls.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=src python3 - <<'PY'
import sys
import types
from nova_apps.ui import main

Win = next(c for c in vars(main).values()
           if isinstance(c, type) and "_register_then" in vars(c))


class Fake:
    def __init__(self):
        self.jobs, self.actions, self.toasts, self.expects = [], [], [], []

    def _enqueue(self, job, what):
        self.jobs.append(job)

    def _after_cli(self, rc):
        pass

    def run_action(self, verb, names, confirmed=False, expect=()):
        self.actions.append((verb, tuple(names), confirmed))
        self.expects.append(list(expect))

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

# ---- search: the names people type (fixed plan, Nova Apps) ----
def app(name, tags="", desc="", cat="", url="https://github.com/someone/x.git", status="not-installed"):
    return main.App({"name": name, "tags": tags, "desc": desc, "category": cat, "url": url,
                     "status": status, "comp": "cli", "scopes": "user", "installed_scopes": ""})


manifest = dict(l.split("=", 1) for l in open("nova.manifest") if "=" in l and l[0] != "#")
apps = {"Nova Apps": app("nova-updater", manifest["TAGS"].strip())}
for title, name in (("Nova Fox", "nova-fox"), ("Nova Proxy", "nova-proxy"), ("Nova Custodia", "nova-custodia"),
                    ("GNOME Monitor", "gnome-monitor"), ("Nova Server", "nova-server"),
                    ("Nova Agent", "nova-agent"), ("Nova Kill Switch", "nova-killswitch"),
                    ("Nova Hotspot", "nova-hotspot"), ("Fullscreen Avoider", "fullscreen-avoider-ng"),
                    ("Syncman", "syncman"), ("Ensconce", "ensconce")):
    apps[title] = app(name)
check("search: every app is found by its title, its command name and without word breaks",
      all(a.matches(t) and a.matches(a["name"]) and a.matches(t.replace(" ", "").upper())
          for t, a in apps.items()))
check("search: a title finds one app, not its relatives",
      [t for t, a in apps.items() if a.matches("Nova Fox")] == ["Nova Fox"])
check("search: three letters are the start of a word, more may be inside one",
      not app("gnome-monitor", desc="a directory").matches("tor") and app("nova-plugin-tor").matches("tor")
      and app("gnome-monitor").matches("onitor") and app("x", desc="Use Tor").matches("to"))
a = app("tool", "vpn dns", "Bloqué les fuites réseau", "Security ", "git@github.com:Some-One/tool.git")
check("search: words in any order, accents, category and publisher",
      all(a.matches(t) for t in ("dns bloque", "réseau", "security", "some-one", "", "  "))
      and not a.matches("dns printer") and not a.matches("--"))
check("publisher: from https and ssh addresses, none from a local path of one part",
      [main.publisher(u) for u in ("https://github.com/a/b.git", "git@github.com:a/b.git", "/b.git")] == ["a", "a", ""])
check("category: case and spaces do not make another one",
      {app("x", cat=c).category for c in ("Security", "security ", " SECURITY")} == {"security"})


# ---- "Update All" is what is ticked ----
class Btn:
    def set_label(self, t): self.label = t
    def set_sensitive(self, v): self.on = v
    def set_visible(self, v): self.seen = v


class Upd:
    _on_update_all, _updates, _update_buttons = (vars(Win)[n] for n in ("_on_update_all", "_updates", "_update_buttons"))

    def __init__(self, *skipped):
        self._skipped, self.btn_updateall, self.busy, self.done = set(skipped), Btn(), False, None
        self.btn_update_here, self.view, self.search = Btn(), "all:", types.SimpleNamespace(get_text=lambda: "")

    def _all(self):
        return [app("alpha", status="update-available"), app("alphorn", status="installed"),
                app("beta", status="update-available")]

    def run_action(self, verb, names): self.done = (verb, names)


u = Upd(); u._on_update_all(); u._update_buttons()
check("update all: every update", u.done == ("update", ["alpha", "beta"]) and u.btn_updateall.label == "Update All")
u = Upd("beta"); u._on_update_all(); u._update_buttons()
check("update all: one unticked, only the others, and the button says so",
      u.done == ("update", ["alpha"]) and u.btn_updateall.label == "Update 1 Selected")
u = Upd("alpha", "beta"); u._update_buttons()
check("update all: none ticked, nothing to press", not u.btn_updateall.on)

# ---- the size of a picture, from its header ----
import base64, tempfile, os
pics = {(3, 2): "/9j/4AAQSkZJRgABAQAAAQABAAD/wAARCAACAAMDASIAAhEBAxEB/9k=",                    # JPEG
        (5, 7): "UklGRgAAAABXRUJQVlA4WAoAAAAAAAAABAAABgAA"}                                    # WebP
got = {}
for want, data in pics.items():
    with tempfile.NamedTemporaryFile(delete=False) as t:
        t.write(base64.b64decode(data))
    got[want] = main.image_size(t.name); os.unlink(t.name)
with tempfile.NamedTemporaryFile(delete=False) as t:
    t.write(b"\xff\xd8\xff\xe0\x00")
torn = main.image_size(t.name); os.unlink(t.name)
check("pictures: JPEG and WebP sizes, and a torn file has none", all(k == v for k, v in got.items()) and torn is None, )

# ---- titles, activity ----
check("titles from names", [main.title_from(n) for n in ("nova-updater", "nova-killswitch", "gnome-monitor", "nova-plugin-vpn", "syncman")]
      == ["Nova Apps", "Nova Kill Switch", "GNOME Monitor", "VPN", "Syncman"])
import os, tempfile, time
f = tempfile.NamedTemporaryFile("w", delete=False, suffix=".act")
f.write("100\tinstall\ta\tok\t1.0\tyou\t\nrubbish\n200\tupdate\ta\tfailed\t1.0\ttimer\tno space\n300\tfuture\ta\tok\n400\tupdate\ta\tok\t1.1"); f.close()
es = main.read_activity(f.name); os.unlink(f.name)
check("activity: newest first, what is not a line is left out", [(e["time"], e["ok"], e["timer"]) for e in es]
      == [(400, True, False), (200, False, True), (100, True, False)] and main.read_activity("/nope") == [])
check("activity: in words", [main.activity_line(e, "A") for e in es] == ["Updated A to 1.1", "Could not update A", "Installed A 1.0"])
now = time.mktime((2026, 3, 1, 12, 0, 0, 0, 0, -1))
check("activity: when", [main.when_text(now - d, now) for d in (60, 86400, 86400 * 3)]
      == ["Today, 11:59", "Yesterday, 12:00", "26 Feb, 12:00"], )

# ---- a refresh that failed is not an empty listing (fixplan N11) ----
import subprocess


class P:
    def __init__(self, rc, out="", err=""):
        self.returncode, self.stdout, self.stderr = rc, out, err


def boom(*a, **k):
    raise subprocess.TimeoutExpired("nova", 600)


# ---- a setting is what nova confirmed ----
KEYS = ["ask", "yes", "no"]


class Nova:
    """`nova config auto-deps [value]`: rc of a write, and whether it sticks."""
    def __init__(self, value="ask", rc=0, sticks=True):
        self.value, self.rc, self.sticks = value, rc, sticks

    def __call__(self, cmd, **k):
        if len(cmd) == 4:
            if self.sticks:
                self.value = cmd[3]
            return P(self.rc)
        return P(0, self.value + "\n")


check("setting: read", main.read_auto_deps("nova", KEYS, Nova("yes")) == ("yes", None))
check("setting: a failed read is unknown, not the default",
      [main.read_auto_deps("nova", KEYS, r)[0] for r in (lambda *a, **k: P(1), lambda *a, **k: P(0, "?"), boom)] == [None] * 3)
check("setting: a write counts when it reads back", main.write_auto_deps("nova", "no", KEYS, Nova()) == ("no", None))
v, e = main.write_auto_deps("nova", "no", KEYS, Nova("ask", 1, False))
check("setting: a write that failed without a word is still an error", v == "ask" and bool(e))
v, e = main.write_auto_deps("nova", "no", KEYS, Nova("ask", 0, False))
check("setting: a write that did not stick is an error", v == "ask" and bool(e))
check("catalogs: rows", main.read_catalogs("nova", lambda *a, **k: P(0, "N\tU\t3\tD\nbad\nN2\tU2\n"))
      == ([("N", "U", "3", "D", "user"), ("N2", "U2", "?", "", "user")], None))
check("catalogs: who registered it, and which one Remove removes",
      main.read_catalogs("nova", lambda *a, **k: P(0, "N\tU\t3\tD\tuser system\n"))[0][0][4] == "user system"
      and [main.catalog_removal("U", w) for w in ("user", "user system", "system")]
      == [["catalog", "remove", "--", "U"]] * 2 + [["catalog", "remove", "--system", "--", "U"]])
check("pin: every installed part, each in its own list",
      main.pin_commands("a", "v1", "user") == main.pin_commands("a", "v1", "") == [["pin", "--", "a", "v1"]]
      and main.pin_commands("a", "v1", "system") == [["pin", "--system", "--", "a", "v1"]]
      and main.pin_commands("a", "v1", "user system") == [["pin", "--", "a", "v1"], ["pin", "--system", "--", "a", "v1"]])
check("unpin: what is pinned",
      main.pin_commands("a", "", "user system", "v1", "v1") == [["unpin", "--", "a"], ["unpin", "--system", "--", "a"]]
      and main.pin_commands("a", "", "user system", "", "v1") == [["unpin", "--system", "--", "a"]]
      and main.pin_commands("a", "", "user", "v1") == [["unpin", "--", "a"]])
check("pinned: said per part when they differ",
      [main.pinned_text(*x) for x in (("", "", "user system"), ("v1", "v1", "user system"), ("", "v1", "system"),
                                      ("", "v1", "user system"), ("v1", "", "user"))]
      == ["", "held at v1", "held at v1", "your part follows its releases, root's part held at v1", "held at v1"])
check("catalogs: a failure is not an empty list", main.read_catalogs("nova", lambda *a, **k: P(1, "", "x\nboom"))
      == ([], "boom") and main.read_catalogs("nova", boom)[1])

check("listing: exit 0 gives its output and no error",
      main.run_listing("nova", "--check", run=lambda *a, **k: P(0, "row\n")) == ("row\n", None))
out, err = main.run_listing("nova", "--check", run=lambda *a, **k: P(1, "half a row", "warning: x\nerror: no lists"))
check("listing: a non-zero exit is an error, and its output is not used", out == "" and err == "error: no lists")
# what the root dialog shows is what the install carries (scan finding 1)
A, B = "a" * 40, "b" * 40
also, shown = main.root_plan(
    "name=app\ndepends_installs_system=dep1 dep2\ntarget_user=%s\ntarget_ref_user=v1.0.0\n"
    "target_system=%s\ntarget_ref_system=v2.0.0\n" % (A, B))
check("root dialog: each part's commit and release are read",
      also == ["dep1", "dep2"] and shown == {"user": (A, "v1.0.0"), "system": (B, "v2.0.0")})
check("root dialog: no target, or one that is no commit, is not passed on",
      main.root_plan("target_system=\ntarget_user=--all\n") == ([], {}))
check("root dialog: the commits become --expect values",
      main.expect_args({"app": shown}) == ["app:system=" + B, "app:user=" + A])
also, shown = main.root_plan("target_system=%s\ndepends_installs_system=dep\ndepends_target_system=dep=%s bad=x\n" % (A, B))
check("root dialog: an app that comes along as root is bound to its commit too",
      main.expect_args({**main.also_expected({"app": shown}), "app": shown}) == ["app:system=" + A, "dep:system=" + B])
check("root dialog: nobody is asked about a release nobody looked up, also of an app that comes along",
      [main.not_looked_up(["app"], {"app": ["dep"]}, s) for s in ({"app": shown}, {"app": {"system": (A, "")}}, {})]
      == [[], ["dep"], ["app", "dep"]])
check("pin: an app that is not installed and has only a root part goes to root's list",
      main.pin_commands("a", "v1", "", scopes="system") == [["pin", "--system", "--", "a", "v1"]]
      and main.pin_commands("a", "v1", "", scopes="user system") == [["pin", "--", "a", "v1"]])


def markup_ok(t):
    try:
        main.Pango.parse_markup(main._md_inline(t), -1, "\0"); return True
    except Exception:  # noqa: BLE001
        return False


check("README: markers that cross do not empty the paragraph",
      all(markup_ok(t) for t in ("`**foo` bar**", "**a *b** c*", "*a `b* c`", "[x **y](z) w**", "a & b < c")))
check("README: code stays code", main._md_inline("`**x**` **y**") == "<tt>**x**</tt> <b>y</b>")
w = Fake()
Win._register_then(w, ["https://a.test/x.git"], "install", ["app"], ["app:system=" + B])
w.jobs[0]["after"](0)
check("registered: the install carries the commit that was shown", w.expects == [["app:system=" + B]])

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
check("failed refresh: the title says it was not checked", "Not checked" in (w.title.text or ""))
w = FakeWin()
Win._check_listed(w, [], {}, None)
check("a listing that worked and is empty still empties the window", w.populated == [[]])

day, noon = 86400, 1798801200
check("background updates: days without a run are said", "5 days ago" in main.not_looked_text(noon - 5 * day, True, noon))
check("background updates: not within three days, not when switched off, not when unknown",
      not any((main.not_looked_text(noon - 2 * day, True, noon), main.not_looked_text(noon - 5 * day, False, noon), main.not_looked_text(0, True, noon))))
check("background updates: a timer with no next run says what to do", "no next run" in main.timer_text("enabled", noon, 0, True, True)
      and "no next run" not in main.timer_text("enabled", noon, 0, True) and "no next run" not in main.timer_text("disabled", noon, 0, True))
looked = os.path.join(tempfile.mkdtemp(), "looked")
check("last look: no file", main.last_looked(looked) == 0)
for text, want in (("%d\n" % noon, noon), ("rubbish", 0), ("", 0), ("%d" % (noon + day), 0), ("-5", 0)):
    with open(looked, "w") as f:
        f.write(text)
    check("last look: %r" % text, main.last_looked(looked, noon + 5) == want)
check("banner: nothing unreachable -> up to date", main.hero_idle_text(0) == "Everything is up to date")
check("banner: unreachable apps are not 'up to date'", "could not be checked" in main.hero_idle_text(2))
check("banner: not 'up to date' while the remotes are being asked", "Checking" in main.hero_idle_text(0, True))
check("an installed app that cannot be reached offers Check Again, not Install",
      main.action_label("unreachable", True) == "Check Again" and main.action_label("unreachable", False) == "Install")
check("the other labels are as before",
      [main.action_label(s, True) for s in ("update-available", "partial", "installed")]
      == ["Update", "Finish Install", "Reinstall"] and main.action_label("not-installed", False) == "Install")
sys.exit(1 if bad else 0)
PY
