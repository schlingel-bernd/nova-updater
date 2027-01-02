#!/usr/bin/env bash
# tests/gui-window.sh — Nova Apps' real window on a virtual display (Xvfb),
# with a stand-in for `nova`: the categories, the list with its buttons and the
# search, an app's page with its add-ons, pictures and questions, what Update All updates, Activity,
# Preferences with Sources while nova is slow or fails, the dialog before a
# root install, and a narrow window. SHOTS=<dir> also saves pictures;
# ADW_DEBUG_COLOR_SCHEME=prefer-dark makes it dark.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
t="$(mktemp -d)"; trap 'kill "${xpid:-}" 2>/dev/null || true; rm -rf "$t"' EXIT
export HOME="$t/home" XDG_RUNTIME_DIR="$t/run" KT="$t"
unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME WAYLAND_DISPLAY
mkdir -p "$HOME" "$XDG_RUNTIME_DIR" "$t/bin"; chmod 700 "$XDG_RUNTIME_DIR"

A=$(printf 'a%.0s' {1..40}); B=$(printf 'b%.0s' {1..40})
row() { # name scopes status version url desc newer category tags installed root_reason title host pinned
    printf '%s\t%s\tcli gui\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t\t%s\t%s\t%s\t\tcatalog\t1\t%s\t%s\n' \
        "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${11:-}" "${10}" "${14:-}" "${12:-}" "${13:-}"
}
{
    row nova-fox user update-available 1.0.0 https://k.test/a/nova-fox.git "Browser profiles" v1.1.0 Security "browser" user
    row nova-proxy user update-available 0.9.0 https://k.test/a/nova-proxy.git "Manage proxy exits" v1.0.0 Network "socks5" user "" "Nova Proxy"
    row nova-plugin-tor user installed 0.7.0 https://k.test/a/nova-plugin-tor.git "Use the Tor network" "" Network "provider tor" user "" Tor nova-proxy
    row nova-plugin-vpn user not-installed 0.9.0 https://k.test/a/nova-plugin-vpn.git "Use WireGuard or OpenVPN" "" Network "provider vpn" "" "" VPN nova-proxy
    row nova-killswitch "user system" not-installed 0.4.3 https://k.test/a/nova-killswitch.git "Blocks traffic without a VPN" "" "security " "vpn" "" "writes firewall rules"
    row gnome-monitor user installed 0.3.2 https://k.test/b/gnome-monitor.git "Display layouts" "" Desktop "screen" user
    row syncman user unreachable 0.7.0 https://k.test/b/syncman.git "Sync folders" "" Files "sync" user
} | awk -F'\t' -v OFS='\t' -v d="$t/clone" '$1 == "nova-fox" { $11 = d } 1' > "$t/list"
mkdir "$t/clone"; echo x > "$t/clone/.nova-installed"
mkdir -p "$HOME/.local/share/nova-updater" "$HOME/.local/share/applications"
printf '[Desktop Entry]\nType=Application\nName=Nova Fox\nExec=touch %s/opened\n' "$t" > "$HOME/.local/share/applications/eu.novanetwork.NovaFox.desktop"
now=$(date +%s)
printf '%s\t%s\n' "$((now-90000))" "install	gnome-monitor	ok	0.3.2	you	" "$((now-7200))" "update	nova-fox	failed	1.0.0	timer	nova-fox: the update step failed" \
    "$((now-3600))" "uninstall	old-tool	ok	1.0	you	" > "$HOME/.local/share/nova-updater/activity"
echo ask > "$t/deps"
mkdir "$t/shots"; echo "about it" > "$t/shots/A&B.md"
python3 - "$t" <<'PNG'
import struct, sys, zlib
def png(path, w, h, rgb):
    raw = b"".join(b"\0" + bytes(rgb) * w for _ in range(h))
    chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    open(path, "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
                           + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
png(sys.argv[1] + "/shots/one.png", 800, 500, (90, 150, 220)); png(sys.argv[1] + "/shots/two.png", 800, 500, (220, 150, 90))
png(sys.argv[1] + "/out.png", 80, 50, (0, 0, 0))
PNG
cat > "$t/bin/nova" <<SH
#!/usr/bin/env bash
echo "\$*" >> "$t/calls"
case "\$*" in
    "list --porcelain"*)      cat "$t/list" ;;
    "catalog list"*)          sleep "\$(cat "$t/slow" 2>/dev/null || echo 0)"
                              [[ ! -e "$t/catfail" ]] || { echo "error: no lists" >&2; exit 1; }
                              printf 'Nova catalog\thttps://k.test/a/nova-catalog.git\t4\tNova Network apps\n' ;;
    "config auto-deps")       [[ ! -e "$t/depsfail" ]] || exit 1; cat "$t/deps" ;;
    "config auto-deps "*)     exit 1 ;;
    "info --porcelain -- gnome-monitor") printf 'repo_dir=%s\nscreenshots=one.png two.png ../out.png\nabout=A&B.md\n' "$t/shots" ;;
    "info --porcelain"*)      [[ ! -e "$t/infofail" ]] || exit 1
                              printf 'depends_installs_system=\ntarget_user=%s\ntarget_ref_user=v0.4.3\ntarget_system=%s\ntarget_ref_system=v0.4.3\n' $A $B ;;
esac
SH
echo enabled > "$t/timer"
cat > "$t/bin/systemctl" <<SH
#!/usr/bin/env bash
echo "\$*" >> "$t/timercalls"
case "\$*" in
    *"show nova-updater.timer"*)   cat "$t/timer" ;;
    *"show nova-updater.service"*) echo exit-code ;;
    *list-timers*)                 echo '[{"next":$((now+3600))000000,"last":$((now-60))000000,"unit":"nova-updater.timer"}]' ;;
    *" enable "*)                  echo enabled > "$t/timer" ;;
    *" disable "*)                 [[ ! -e "$t/timerfail" ]] || { echo "no bus" >&2; exit 1; }; echo disabled > "$t/timer" ;;
esac
SH
chmod +x "$t/bin/nova" "$t/bin/systemctl"; export PATH="$t/bin:$PATH"

Xvfb :97 -screen 0 1300x820x24 -nolisten tcp >/dev/null 2>&1 & xpid=$!
export DISPLAY=:97 GDK_BACKEND=x11 GSK_RENDERER=cairo LIBGL_ALWAYS_SOFTWARE=1 NO_AT_BRIDGE=1 GTK_A11Y=none
for _ in {1..50}; do [[ -S /tmp/.X11-unix/X97 ]] && break; sleep 0.1; done
cat > "$t/drive.py" <<'PY'
import os
import subprocess
import sys
import time
from nova_apps.ui import main
from gi.repository import Adw, GLib, Gtk

T, SHOTS = os.environ["KT"], os.environ.get("SHOTS")
bad = 0


def check(name, cond, got=""):
    global bad
    print(("ok   " if cond else "BUG  ") + name + ("" if cond else "   [%s]" % (got,)))
    bad += not cond


def spin(until=lambda: False, most=8.0):
    """Let the window run; the longest time it stood still. In a real loop:
    stepping through the events by hand kept GTK 4.14 (Ubuntu 24.04) in an
    animation now and then, and what a thread had loaded was never shown."""
    loop, end, last, worst = GLib.MainLoop(), time.time() + most, time.time(), 0.0

    def tick():
        nonlocal last, worst
        now = time.time(); worst = max(worst, now - last); last = now
        if now >= end or until():
            loop.quit()
            return False
        return True
    GLib.timeout_add(5, tick)
    loop.run()
    return worst


def shot(name):
    if SHOTS:
        spin(most=0.8)
        subprocess.run(["import", "-window", "root", os.path.join(SHOTS, name + ".png")], check=False)


def texts(w, kind=Gtk.Label):
    out, c = [], w.get_first_child()
    while c:
        if isinstance(c, kind) and c.get_mapped():
            out.append(c.get_label() or "")
        out += texts(c, kind)
        c = c.get_next_sibling()
    return out


def labels(w):
    c = w.get_first_child()
    while c:
        if isinstance(c, Gtk.Label):
            yield c
        yield from labels(c)
        c = c.get_next_sibling()


def listed(win):
    """The apps in the list, in the order they are shown."""
    return list(win.cards)


def side(win):
    out, i = [], 0
    while (r := win.side.get_row_at_index(i)) is not None:
        out.append(r.key)
        i += 1
    return out


def click_side(win, key):
    win.side.get_row_at_index(side(win).index(key)).emit("activate")


def kids(w):
    c = w.get_first_child()
    while c is not None:
        yield c
        c = c.get_next_sibling()


def calls(prefix):
    return [c for c in open(T + "/calls").read().splitlines() if c.startswith(prefix)]


def page_text(win):
    return " | ".join(l.get_text() for l in labels(win.content) if l.get_mapped())


def press(win, text, nth=0):
    """Click a button of the page on the right by what it says."""
    found = []

    def look(w):
        c = w.get_first_child()
        while c is not None:
            if isinstance(c, Gtk.Button) and c.get_mapped() and c.get_label() == text:
                found.append(c)
            look(c)
            c = c.get_next_sibling()
    look(win.content)
    if len(found) > nth:
        found[nth].emit("clicked")
        return True
    return False


def widest(w):
    """What keeps the window from getting narrower: the chain of widgets that ask for the most."""
    best, c = None, w.get_first_child()
    while c is not None:
        m = c.measure(Gtk.Orientation.HORIZONTAL, -1)[0] if c.get_visible() else 0
        if best is None or m > best[0]:
            best = (m, c)
        c = c.get_next_sibling()
    if best is None or best[0] < 300:
        return ""
    return "%s %d > %s" % (type(best[1]).__name__, best[0], widest(best[1]))


def go(app):
    win = app.get_active_window()
    spin(lambda: win.store.get_n_items() == 7 and not win.refreshing)
    spin(most=0.6)
    everything = ["nova-fox", "nova-proxy", "gnome-monitor", "syncman", "nova-killswitch"]
    check("the start page: updates first, then installed, then the rest; add-ons are on their app's page", listed(win) == everything, listed(win))
    check("the left side: the views and every category", side(win) == ["all:", "installed:", "updates:", "activity:", "cat:desktop", "cat:files",
                                                                         "cat:network", "cat:security"], side(win))
    text = " | ".join(l.get_text() for l in labels(win.side))
    check("one 'Security', add-ons not counted", "Security | 2" in text and "Network | 1" in text and "Updates | 2" in text, text)
    text = page_text(win)
    check("titles for people, versions, what is installed", all(x in text for x in (
        "GNOME Monitor", "Nova Kill Switch", "Installed", "1.0.0 → 1.1.0", " · 2 add-ons")), text)
    shot("0-apps")
    check("Open is there for the app that has a window, and only for it", texts(win.content, Gtk.Button).count("Open") == 1)
    press(win, "Open"); spin(lambda: os.path.exists(T + "/opened"), 5)
    check("and starts it", os.path.exists(T + "/opened"))

    # a category: one click there, one click back
    click_side(win, "cat:security"); spin(most=0.4)
    check("a category shows its apps", listed(win) == ["nova-fox", "nova-killswitch"] and win.apps_title.get_label() == "Security"
          and not win.btn_update_here.get_visible(), listed(win))
    shot("0-category")
    click_side(win, "installed:"); spin(most=0.4)
    check("Installed shows what is installed", listed(win) == everything[:4] and not texts(win.groups, Gtk.Button).count("Security"), listed(win))
    click_side(win, "all:"); spin(most=0.4)
    check("and All Apps everything", listed(win) == everything and win.btn_update_here.get_visible())
    win.MANY = 4; win._apps_key = None; win._fill_apps()
    check("many apps: grouped by category by itself, and not saved as a choice", win.sort == "category"
          and listed(win) == ["gnome-monitor", "syncman", "nova-proxy", "nova-fox", "nova-killswitch"] and win.settings["sort"] == "auto", listed(win))
    del win.MANY; win._fill_apps()
    for i, names in ((2, ["gnome-monitor", "nova-fox", "nova-killswitch", "nova-proxy", "syncman"]),
                     (0, ["gnome-monitor", "syncman", "nova-proxy", "nova-fox", "nova-killswitch"]), (1, everything)):
        win.sort_drop.set_selected(i); spin(most=0.4)
        check("the order: " + win.SORTS[i][1], listed(win) == names and win.settings["sort"] == win.SORTS[i][0], listed(win))

    # a grid: three beside each other, four in a large window, one in a narrow one
    win.sort_drop.set_selected(2)

    def across():
        tops = [c.compute_bounds(win.groups)[1].get_y() for c in win.cards.values()]
        return tops.count(tops[0])
    for width, n in ((1040, 3), (1270, 4), (760, 2)):
        win.set_default_size(width, 740); spin(most=0.6)
        check("%d pixels: %d cards beside each other" % (width, n), across() == n, across())
    st = Gtk.Settings.get_default(); font = st.get_property("gtk-font-name")
    win.set_default_size(1040, 740); st.set_property("gtk-font-name", "Sans 14"); spin(most=0.8)
    check("a large font: still 3 beside each other", across() == 3, across())
    st.set_property("gtk-font-name", font); spin(most=0.4)
    # every card has the same size and the grid starts at the top, however few there are and however large the window
    def sizes():
        return {(c.get_width(), c.get_height()) for c in win.cards.values()}

    def same(a, b):         # a row's last pixel goes to one of its cards
        both = a | b
        return len({h for _w, h in both}) == 1 and max(w for w, _h in both) - min(w for w, _h in both) <= 1
    for width, height in ((1040, 740), (1270, 800), (760, 800)):
        win.set_default_size(width, height); win.show_view("all:"); spin(most=0.6)
        full, seen = sizes(), {}
        first = next(iter(win.cards.values())).compute_bounds(win.apps_view)[1]
        place = (first.get_x(), first.get_y())
        for view, n in (("cat:files", 1), ("cat:security", 2), ("installed:", 4)):
            win.show_view(view); spin(most=0.4)
            first = next(iter(win.cards.values())).compute_bounds(win.apps_view)[1]
            seen[view] = (len(win.cards) == n, same(sizes(), full), (first.get_x(), first.get_y()) == place, sizes())
        check("%dx%d: one, two or four cards are as large as many, and in the same place" % (width, height), all(x[:3] == (True, True, True) for x in seen.values()), (full, seen))
    win.show_view("all:")
    win.sort_drop.set_selected(0); win.FIRST = 1; win._apps_key = None; win._fill_apps(); spin(most=0.4)
    heads = [c for c in kids(win.groups) if isinstance(c, Gtk.Button)]
    check("a heading for each category", [c.get_tooltip_text() for c in heads] == ["Show Desktop", "Show Files", "Show Network", "Show Security"], len(heads))
    check("a category with more apps than fit says how many", listed(win)[-1] == "nova-fox" and "Show All 2" in page_text(win), listed(win))
    del win.FIRST
    heads[3].emit("clicked"); spin(most=0.4)
    check("a click on it shows the category", win.view == "cat:security" and win.apps_title.get_label() == "Security"
          and listed(win) == ["nova-fox", "nova-killswitch"])
    win.sort_drop.set_selected(1); spin(most=0.3)

    # the question before an install, and the place in the grid
    win.show_view("cat:security"); win._ask("nova-killswitch"); spin(most=0.6)
    dlg = win.get_visible_dialog()
    check("Install asks first, what and from whom", dlg is not None and dlg.get_heading() == "Install Nova Kill Switch?"
          and "a · " in dlg.get_body() and not calls("install"), dlg and dlg.get_body())
    shot("0-question")
    dlg.emit("response", "cancel"); dlg.force_close(); spin(most=0.5)
    check("Cancel installs nothing", not calls("install"))
    win.show_view("all:")
    win.set_default_size(700, 420); spin(most=0.6)
    adj = win.apps_scroll.get_vadjustment(); adj.set_value(150); spin(most=0.3)
    at = adj.get_value()
    lines = open(T + "/list").read()
    open(T + "/list", "w").write(lines.replace("Display layouts", "Display layouts and more"))
    win.refresh(check_only=True); spin(lambda: "layouts and more" in win._names["gnome-monitor"]["desc"], 5); spin(most=0.5)
    check("a refresh leaves the grid where it was", at > 50 and abs(adj.get_value() - at) < 2, (at, adj.get_value()))
    win.open_app("syncman"); spin(most=0.5); win.back(); spin(most=0.5)
    check("and so does the way to an app and back", win.page is None and abs(adj.get_value() - at) < 30, (at, adj.get_value()))
    win.set_default_size(1100, 820); spin(most=0.5)

    # pictures: the arrows
    win.open_app("gnome-monitor"); spin(lambda: win.page.shots.get_visible(), 4); spin(most=0.5)
    over = win.page.shots.get_first_child()
    car = over.get_child()
    check("its pictures are on the page, none from outside its folder", car.get_n_pages() == 2 and win.page.shots.get_mapped(), car.get_n_pages())
    check("its README is named as it is, with an & too", "A&B.md" in page_text(win))
    arrows = [c for c in kids(over) if isinstance(c, Gtk.Button)]
    prev, nxt = arrows
    check("the first picture: only Next", nxt.get_visible() and not prev.get_visible())
    shot("0-pictures")
    nxt.emit("clicked"); spin(lambda: car.get_position() > 0.99, 4)
    check("Next shows the second, then only Previous", car.get_position() > 0.99 and prev.get_visible() and not nxt.get_visible(), car.get_position())
    prev.emit("clicked"); spin(lambda: car.get_position() < 0.01, 4)
    check("Previous goes back", car.get_position() < 0.01 and nxt.get_visible())

    # an app with add-ons, as in the design
    win.show_view("all:"); win.open_app("nova-proxy"); spin(most=1.0)
    text = page_text(win)
    check("an app: publisher and versions, its providers", "a · 0.9.0 → 1.0.0" in text and "Providers" in text
          and "1 installed" in text and "Tor" in text and "VPN" in text, text)
    check("its details are there without a click: installer, updates, source",
          all(x in text for x in ("Before you run it", "Pin to a tag", "Repository")), text)
    shot("1-app")
    press(win, "Install"); spin(most=0.4)
    text = page_text(win)
    check("Install asks in place: what, from whom, for whom",
          "Install VPN for Nova Proxy?" in text and "a · 0.9.0 · My account" in text and not calls("install"), text)
    shot("2-question")
    press(win, "Cancel"); spin(most=0.3)
    check("Cancel closes it", "for Nova Proxy?" not in page_text(win))
    press(win, "Installed"); spin(most=0.3)
    check("Installed offers to remove", "Remove Tor from Nova Proxy?" in page_text(win), page_text(win))
    press(win, "Details"); spin(most=0.6)
    check("Details opens the add-on's own page, with the way back", win.page.app["name"] == "nova-plugin-tor" and win.btn_back.get_visible())
    win.btn_back.emit("clicked")
    spin(most=0.5)
    check("back at the app, the add-on marked", win.page.app["name"] == "nova-proxy" and win.page.hit == "nova-plugin-tor")
    win.btn_back.emit("clicked"); spin(most=0.4)
    check("Back leads to the list", win.page is None and win.apps_view.get_mapped() and not win.btn_back.get_visible())

    # Back goes to where you were, not to All Apps
    click_side(win, "cat:security"); win.open_app("nova-fox"); spin(most=0.4); win.back(); spin(most=0.4)
    check("and the arrow keys go on from that app", win.get_focus() is win.cards["nova-fox"], win.get_focus())
    check("back to the category", win.view == "cat:security" and win.page is None and listed(win) == ["nova-fox", "nova-killswitch"])
    win.show_updates(); win.open_app("nova-proxy"); win.open_app("nova-plugin-tor"); win.open_app("nova-proxy"); spin(most=0.4)
    win.back(); spin(most=0.4)
    check("back to Updates, and not in circles", win.view == "updates:" and win.page is None and win.updates_stack.get_mapped())
    win.show_view("all:"); win.search.set_text("tor"); spin(most=0.4); win.open_app("nova-plugin-tor"); spin(most=0.4)
    check("an add-on reached without its app links to it", "Add-on of Nova Proxy" in texts(win.content, Gtk.Button))
    win.back(); spin(most=0.4)
    check("back to the search", listed(win)[0] == "nova-plugin-tor" and win.search.get_text() == "tor")
    win.search.set_text("")

    # search
    win.show_view("cat:files"); win.search.set_text("Nova Fox"); spin(most=0.5)
    check("searching 'Nova Fox' finds nova-fox, from any category", listed(win) == ["nova-fox"] and win.view == "all:", listed(win))
    win.search.set_text("network"); spin(most=0.5)
    text = page_text(win)
    check("apps and add-ons found have a heading each", "| Apps |" in text and "| Add-ons |" in text, text)
    win.search.set_text("tor"); spin(most=0.5)
    text = page_text(win)
    check("searching 'tor' finds the add-on and says for which app", listed(win)[0] == "nova-plugin-tor" and "For Nova Proxy" in text, text)
    shot("4-search")
    win.search.emit("activate"); spin(most=0.6)
    check("Enter opens the app with the add-on marked", win.page is not None and win.page.app["name"] == "nova-proxy"
          and win.page.hit == "nova-plugin-tor")
    win.back(); win.search.set_text("zzz"); spin(most=0.4)
    check("no match says so and offers to clear", win.none.get_visible() and win.none_text.get_label() == "No results")
    win.none_btn.emit("clicked"); spin(most=0.4)
    check("and clears", listed(win) == everything, listed(win))
    win.search.set_text("tor"); spin(most=0.4); click_side(win, "cat:network"); spin(most=0.5)
    check("a category ends the search", listed(win) == ["nova-proxy"] and win.view == "cat:network" and not win.search.get_text(), listed(win))

    # updates: what is ticked is what is updated
    win.show_updates(); spin(most=0.6)
    text = page_text(win)
    check("Updates: when it was checked, versions, and what could not be checked", "Last checked: Today" in text and "1 app could not be checked" in text and "1.0.0 → 1.1.0 · My account" in text
          and "Could not be checked" in text and "Syncman" in text, text)
    done = []
    real, win.run_action = win.run_action, lambda verb, names, **k: done.append((verb, names))
    check("two updates, one button for all", win.btn_updateall.get_label() == "Update All", win.btn_updateall.get_label())
    win.btn_updateall.emit("clicked")
    win._skipped.add("nova-proxy"); win._fill_updates(); spin(most=0.4)
    check("one unticked: the button says how many", win.btn_updateall.get_label() == "Update 1 Selected", win.btn_updateall.get_label())
    shot("5-updates")
    win.btn_updateall.emit("clicked")
    win.run_action = real
    check("and updates exactly those", done == [("update", ["nova-fox", "nova-proxy"]), ("update", ["nova-fox"])], done)

    win.show_activity(); spin(most=0.6)
    text = page_text(win)
    text, _, earlier = text.partition("Earlier")
    check("Activity: newest first, the timer's failure with its reason",
          text.index("Uninstalled Old Tool") < text.index("Could not update Nova Fox") < text.index("Installed GNOME Monitor 0.3.2")
          and "in the background" in text and "the update step failed" in text, text)
    check("what nova has no record of, with the time of its last change", "Nova Fox 1.0.0" in earlier and "GNOME" not in earlier, earlier)
    check("and Retry for it", "Retry" in texts(win.content, Gtk.Button))
    shot("6-activity")

    # Sources, in Preferences, while nova takes three seconds
    open(T + "/slow", "w").write("3")
    t0 = time.time()
    win.open_sources()
    opened = time.time() - t0
    worst = spin(most=1.0)
    p = win.get_visible_dialog()
    d = p.sources
    check("a slow catalog list does not stop the window", opened < 1.0 and worst < 1.0, (opened, worst))
    spin(lambda: any(r.get_title() == "Nova catalog" for r in d._rows))
    check("then the catalog is there", [r.get_title() for r in d._rows] == ["Nova catalog"])
    shot("7-sources")
    open(T + "/slow", "w").write("0"); open(T + "/catfail", "w").close()
    d.reload(); spin(lambda: len(d._rows) == 2, 4)
    check("a failed reload keeps the list and offers Retry",
          [r.get_title() for r in d._rows] == ["Nova catalog", "The list could not be read"]
          and "Retry" in texts(d, Gtk.Button), [r.get_title() for r in d._rows])
    os.remove(T + "/catfail"); d.reload(); spin(lambda: len(d._rows) == 1, 4)
    check("and recovers", [r.get_title() for r in d._rows] == ["Nova catalog"])

    # General: a write that fails without a word, then a read that fails
    p.set_visible_page(p.general)
    spin(lambda: p.deps_row.get_sensitive())
    spin(lambda: p.timer_row.get_sensitive(), 4)
    said = p.timer_row.get_subtitle()
    check("background updates: on, the last run and that it failed, the next run", p.timer_row.get_active()
          and "Last run: " in said and "failed (see Activity)" in said and "next: about " in said, said)
    p.timer_row.set_active(False); spin(lambda: p.timer_row.get_sensitive(), 4)
    check("switched off", open(T + "/timer").read().strip() == "disabled" and not p.timer_row.get_active() and "next" not in p.timer_row.get_subtitle())
    p.timer_row.set_active(True); spin(lambda: p.timer_row.get_sensitive(), 4)
    open(T + "/timerfail", "w").close(); p.timer_row.set_active(False); spin(lambda: p.timer_row.get_sensitive(), 4)
    check("a switch that fails goes back", p.timer_row.get_active())
    check("the setting shows what nova answered", p.deps_row.get_selected() == 0 and p._deps_value == "ask")
    p.deps_row.set_selected(2)
    said = []
    toast, p.toast = p.toast, lambda t: said.append(t)
    spin(lambda: said, 4)
    check("a failed save says so and goes back", said and said[0].startswith("Not saved") and p.deps_row.get_selected() == 0, said)
    p.toast = toast
    shot("8-preferences")
    open(T + "/depsfail", "w").close(); p._deps_load(); spin(lambda: p.deps_retry.get_visible(), 4)
    check("an unreadable setting shows no value, and Retry",
          p.deps_retry.get_visible() and p.deps_row.get_selected_item().get_string() == "Unknown")
    os.remove(T + "/depsfail"); p.deps_retry.emit("clicked"); spin(lambda: p._deps_value == "ask", 4)
    check("Retry reads it again", p.deps_row.get_selected() == 0 and not p.deps_retry.get_visible())
    p.force_close(); spin(most=0.5)

    # an app with a system part: its page, and the dialog before root
    before = len(calls("info --porcelain"))
    win.open_app("nova-killswitch"); spin(most=1.2)
    check("its page says that it has a system part", "Outside your home directory" in page_text(win) or win.page.app.needs_root)
    shot("9-app-system")
    open(T + "/infofail", "w").close(); win.run_action("install", ["nova-killswitch"])
    spin(lambda: win.get_visible_dialog() is not None, 6); dlg = win.get_visible_dialog()
    check("no release to show: nothing to install", dlg is not None and not dlg.has_response("install")
          and dlg.has_response("again") and not calls("install "))
    os.remove(T + "/infofail")
    if dlg:
        dlg.force_close()
    spin(lambda: win.get_visible_dialog() is None, 4); before = len(calls("info --porcelain")) - 1
    win.run_action("install", ["nova-killswitch"])
    win.run_action("install", ["nova-killswitch"])          # a double click
    spin(lambda: win.get_visible_dialog() is not None, 6); spin(most=0.5)
    dlg = win.get_visible_dialog()
    said = " ".join(texts(dlg)) if dlg else ""
    asked = len(calls("info --porcelain")) - before
    check("a double click asks once", asked == 2, asked)    # the page, and the dialog
    win.toast("a & b"); spin(most=0.3)
    check("a message with an & is shown", "a & b" in [l.get_text() for l in labels(win)])
    check("the root dialog names the release and its commit", "v0.4.3" in said and "b" * 12 in said, said[:300])
    shot("10-root")
    if dlg:
        dlg.emit("response", "install"); dlg.force_close()
    spin(lambda: calls("install "), 6)
    got = calls("install ")
    check("and the install carries that commit",
          got and "--expect nova-killswitch:system=" + "b" * 40 in got[0] and got[0].endswith("-- nova-killswitch"), got)
    spin(lambda: not win.acting and not win.refreshing, 5)
    # it is installed now: the open page follows
    lines = open(T + "/list").read().replace("nova-killswitch\tuser system\tcli gui\tnot-installed", "nova-killswitch\tuser system\tcli gui\tinstalled")
    lines = "\n".join(l if not l.startswith("nova-killswitch\t") else
                      "\t".join(f if i != 12 else "user system" for i, f in enumerate(l.split("\t"))) for l in lines.splitlines())
    open(T + "/list", "w").write(lines + "\n")
    win.refresh(check_only=True); spin(lambda: win._names["nova-killswitch"].is_installed, 5); spin(most=0.5)
    page = win.page
    check("after the install the open page offers no Install", "Install" not in texts(page.top, Gtk.Button) and page.app.is_installed)

    # narrow: the list, then the page, and the way back
    win.set_default_size(360, 740); spin(most=1.5)
    check("narrow: the page stays, the left side is a step back", win.narrow and win.split.get_collapsed() and win.split.get_show_content())
    win.back(); spin(most=0.5)
    shot("11-narrow-list")
    need = {"list": widest(win.split)} if win.split.measure(Gtk.Orientation.HORIZONTAL, -1)[0] > 360 else {}
    for name, call in (("app", lambda: win.open_app("nova-proxy")), ("updates", win.show_updates), ("activity", win.show_activity)):
        call(); spin(most=0.7)
        if win.split.measure(Gtk.Orientation.HORIZONTAL, -1)[0] > 360:
            need[name] = widest(win.split)
        shot("12-narrow-" + name)
    check("narrow: everything fits 360 pixels", not need, need)
    check("narrow: a way back", win.btn_back.get_visible())
    win.btn_back.emit("clicked"); spin(most=0.5)
    shot("13-narrow-side")
    check("and it leads to the categories", not win.split.get_show_content() and not win.btn_back.get_visible())
    app.quit()


app = main.Application()
app.set_flags(app.get_flags() | main.Gio.ApplicationFlags.NON_UNIQUE)
failed = []


def start():
    try:
        go(app)
    except Exception as e:  # noqa: BLE001
        failed.append(e); import traceback; traceback.print_exc(); app.quit()
    return False


GLib.timeout_add(300, start)
GLib.timeout_add_seconds(75, lambda: (print("BUG  timed out"), os._exit(1)))
app.run(None)
sys.exit(1 if bad or failed else 0)
PY
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=src python3 -I -c "
import sys; sys.path.insert(0, 'src'); exec(compile(open('$t/drive.py').read(), 'drive.py', 'exec'))" 2> "$t/err" && rc=0 || rc=$?
grep -vE 'dconf|Vulkan|portal|settings daemon|^$|WARNING.*(Theme|theme|gsettings)' "$t/err" | head -20 >&2 || true
exit "$rc"
