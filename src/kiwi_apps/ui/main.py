"""Nova Apps — browse, install and update apps from your nova catalogs.

An explorer, not a checklist. The list is expected to grow into hundreds of
small tools, so everything here is built around finding one: live search,
category and status filters, sorting, and a detail view per app showing its
screenshots, dependencies, and exactly what it installs.

All data comes from the CLI (`nova list --porcelain`, `nova info --porcelain`),
which stays the single source of truth. Images are read from the app's own
cloned repo, so nothing here fetches from the network.
"""
import functools
import os
import re
import shlex
import shutil
import struct
import subprocess
import sys
import threading

import gi


def _no_gui(why):
    """Without GTK 4 and libadwaita >= 1.5 there is no window to explain it in:
    say it on the terminal, with this distro's packages (PORTPLAN K1)."""
    try:
        hint = subprocess.run(["nova", "pkg-hint", "gui"], capture_output=True,
                              text=True, timeout=10).stdout.strip()
    except Exception:  # noqa: BLE001
        hint = ""
    sys.exit("nova-gui: %s.\nIt needs GTK 4 and libadwaita 1.5 or newer%s\n"
             "Everything works from the terminal as well: nova help"
             % (why, (" — " + hint) if hint else "."))


try:
    gi.require_version("Gtk", "4.0")
    gi.require_version("Adw", "1")
    gi.require_version("GdkPixbuf", "2.0")
except ValueError as e:
    _no_gui(str(e))
from gi.repository import Gtk, Adw, Gio, GLib, GObject, Gdk, GdkPixbuf, Pango  # noqa: E402

if (Adw.get_major_version(), Adw.get_minor_version()) < (1, 5):
    _no_gui("this system has libadwaita %d.%d" % (Adw.get_major_version(), Adw.get_minor_version()))

from .. import APP_ID, INFO, migrate  # noqa: E402
from ..kit import geometry, icon  # noqa: E402
from ..kit import header as kit_header  # noqa: E402
from ..kit.prefs import Preferences  # noqa: E402
from ..kit.progress import JobArea  # noqa: E402
from ..kit.settings import Store  # noqa: E402

# Nova Apps' own settings, with their defaults; the kit adds its "kit.*" keys
# (icon, output pane). They are in ~/.config/nova-updater/settings.json.
# nova's settings (auto-deps) stay with nova, read and written through
# `nova config`.
DEFAULTS = {"refresh_minutes": 0}

# Adw.ActionRow titles and subtitles, and Adw.PreferencesGroup descriptions,
# are Pango markup by default. Every one of these strings comes out of an app's
# nova.manifest, so a description containing a bare & rendered the row empty
# and a crafted manifest could inject markup into the row that explains why an
# app wants root.
esc = GLib.markup_escape_text


# How often an open Nova Apps checks for updates by itself, in minutes; 0 is
# never. A check asks every app's repository (`nova list --check`), which takes
# seconds and costs each host a request, so the shortest interval is a minute.
REFRESH_CHOICES = [(0, "Only when you press Refresh"), (1, "Every minute"),
                   (5, "Every 5 minutes"), (15, "Every 15 minutes"),
                   (30, "Every 30 minutes"), (60, "Every hour")]


def refresh_minutes(store):
    m = store["refresh_minutes"]
    return m if m in dict(REFRESH_CHOICES) else 0


def repo_path(repo_dir, rel):
    """Resolve a manifest-supplied path inside the app's own clone.

    ICON, SCREENSHOTS and ABOUT are repo-relative by convention but were joined
    to the repo directory unchecked, so an absolute path or one with ../ read
    any file the user can read into the dialog. Returns None unless the result
    stays inside the clone and exists."""
    if not repo_dir or not rel:
        return None
    base = os.path.realpath(repo_dir)
    p = os.path.realpath(os.path.join(base, rel))
    if p != base and not p.startswith(base + os.sep):
        return None
    return p if os.path.exists(p) else None

STATUS = {
    "installed":        ("Installed",       "ok"),
    "update-available": ("Update",          "upd"),
    "partial":          ("Partly installed", "warn"),
    "not-installed":    ("",                "dim"),
    "unreachable":      ("Unreachable",     "warn"),
}

# Icon themes disagree about what exists. Papirus, for one, ships almost none of
# the "*-symbolic" names that Adwaita does, so hard-coding them leaves every row
# showing the generic fallback glyph — which reads as "broken app", not "no
# icon". Each entry is a candidate list, best first, resolved against whatever
# theme is actually in use.
CATEGORY_ICON = {
    "security":    ["security-high-symbolic", "security-high",
                    "preferences-system-privacy", "changes-prevent"],
    "network":     ["network-wireless-symbolic", "network-wireless",
                    "network-workgroup", "network-transmit-receive"],
    "media":       ["applications-multimedia-symbolic", "applications-multimedia",
                    "multimedia-player"],
    "development": ["applications-engineering-symbolic", "applications-development",
                    "applications-engineering", "text-x-script"],
    "office":      ["text-editor-symbolic", "accessories-text-editor",
                    "text-editor", "applications-office"],
    "files":       ["folder-symbolic", "folder", "system-file-manager"],
    "desktop":     ["preferences-other-symbolic", "preferences-desktop",
                    "preferences-system", "applications-graphics"],
    "system":      ["system-software-install-symbolic", "system-software-install",
                    "applications-system", "system-run"],
}
COMPONENT_ICON = (
    ("gnome-extension", ["extension-symbolic", "application-x-addon",
                         "extension", "preferences-desktop-theme"]),
    # a plugin for another app (nova-proxy's provider modules)
    ("module",          ["application-x-addon-symbolic", "application-x-addon",
                         "extension-symbolic", "extension"]),
    ("daemon",          ["emblem-system-symbolic", "applications-system", "system-run"]),
    ("service",         ["emblem-system-symbolic", "applications-system", "system-run"]),
    ("gui",             ["application-x-executable-symbolic", "application-x-executable"]),
    ("cli",             ["utilities-terminal-symbolic", "utilities-terminal", "terminal"]),
)
FALLBACK_ICON = ["application-x-executable-symbolic", "application-x-executable",
                 "package-x-generic", "applications-other"]
TINTS = 6

_icon_cache = {}


def best_icon(candidates):
    """First candidate the running theme actually has."""
    key = tuple(candidates)
    if key in _icon_cache:
        return _icon_cache[key]
    display = Gdk.Display.get_default()
    theme = Gtk.IconTheme.get_for_display(display) if display else None
    chosen = candidates[-1]
    for name in candidates:
        if theme is None or theme.has_icon(name):
            chosen = name
            break
    _icon_cache[key] = chosen
    return chosen


def ui_icon(*candidates):
    """For chrome icons, where a missing glyph is merely ugly rather than wrong."""
    return best_icon(list(candidates) + ["image-missing"])

CSS = b"""
.nova-pill { border-radius: 999px; padding: 1px 9px; font-size: 0.76em; font-weight: 700; }
.nova-pill.ok   { background: alpha(@success_color, .20); color: @success_color; }
.nova-pill.upd  { background: alpha(@accent_bg_color, .26); color: @accent_color; }
.nova-pill.warn { background: alpha(@warning_color, .22); color: @warning_color; }
.nova-pill.root { background: alpha(@warning_color, .18); color: @warning_color; }
.nova-pill.dim  { background: alpha(@window_fg_color, .10); opacity: .75; }

/* a coloured tile per category, so a long list is scannable by shape and hue
   rather than by reading every line */
.nova-tile { border-radius: 13px; min-width: 46px; min-height: 46px; }
.nova-tile.c0 { background: alpha(@accent_bg_color,.20); color: @accent_color; }
.nova-tile.c1 { background: alpha(@success_color,.20);   color: @success_color; }
.nova-tile.c2 { background: alpha(@warning_color,.20);   color: @warning_color; }
.nova-tile.c3 { background: alpha(@purple_3,.24);        color: @purple_2; }
.nova-tile.c4 { background: alpha(@red_3,.20);           color: @red_2; }
.nova-tile.c5 { background: alpha(@blue_3,.22);          color: @blue_2; }

.nova-hero { border-radius: 16px; padding: 18px 20px;
             background: alpha(@accent_bg_color,.13);
             border: 1px solid alpha(@accent_bg_color,.22); }
.nova-hero.plain { background: alpha(@window_fg_color,.05);
                   border-color: alpha(@window_fg_color,.08); }
.nova-hero-num   { font-size: 1.7em; font-weight: 800; }
.nova-hero-lbl   { font-size: .82em; opacity: .7; }
.nova-hero-icon  { color: @accent_color; }

.nova-chip { border-radius: 999px; padding: 4px 14px; font-weight: 600; }
.nova-section { font-size: .8em; font-weight: 800; opacity: .55;
                margin: 16px 4px 6px 4px; letter-spacing: .06em; }
.nova-bigtile { border-radius: 20px; min-width: 96px; min-height: 96px; }
.nova-shot { border-radius: 10px; }
.nova-card { border-radius: 14px; padding: 14px 14px 12px 14px;
             background: alpha(@window_fg_color, .05);
             border: 1px solid alpha(@window_fg_color, .07); }
.nova-card:hover { background: alpha(@window_fg_color, .09); }
.nova-card-title { font-weight: 700; }
.nova-card-desc  { opacity: .7; font-size: .9em; }
.nova-dep-ok  { color: @success_color; }
.nova-dep-bad { color: @error_color; }

/* "daemon cli gui gnome-extension" as a line of words says nothing at a
   glance; one labelled chip per component is scannable and gives each thing an
   icon. */
.nova-comp { border-radius: 999px; padding: 4px 11px 4px 8px;
             background: alpha(@accent_bg_color, .14);
             font-size: .86em; font-weight: 600; }

/* A README is a document, so it gets document shapes rather than one long dim
   paragraph. Colours come from the theme's accent, so this follows light/dark. */
.nova-md-h1 { font-size: 1.3em;  font-weight: 800; color: @accent_color; }
.nova-md-h2 { font-size: 1.12em; font-weight: 700; color: @accent_color; }
.nova-md-h3 { font-weight: 700; }
.nova-md-code { background: alpha(@window_fg_color, .07); border-radius: 8px;
                padding: 9px 11px; }
.nova-md-quote { border-left: 3px solid alpha(@accent_bg_color, .5);
                 padding-left: 10px; opacity: .85; }
.nova-shot-btn { padding: 0; }
.nova-thumb-on { box-shadow: inset 0 0 0 2px @accent_color; }
"""


_MD_CODE = re.compile(r"`([^`\n]+)`")
_MD_BOLD = re.compile(r"\*\*([^*\n]+)\*\*")
_MD_ITAL = re.compile(r"(?<![*\w])\*([^*\n]+)\*(?!\*)")
_MD_LINK = re.compile(r"\[([^\]\n]+)\]\(([^)\n]+)\)")
_MD_IMG = re.compile(r"!\[[^\]]*\]\([^)]*\)")


def _md_inline(s):
    """Inline markdown to Pango markup. Escaped FIRST, so nothing in the
    document can inject markup — only then are the markers turned into tags."""
    s = _MD_IMG.sub("", s)
    s = esc(s)
    s = _MD_CODE.sub(r"<tt>\1</tt>", s)
    s = _MD_BOLD.sub(r"<b>\1</b>", s)
    s = _MD_ITAL.sub(r"<i>\1</i>", s)
    s = _MD_LINK.sub(r"<u>\1</u>", s)
    return s


def markdown_widget(text, limit=40000):
    """A README rendered as a document rather than one long dim paragraph.

    Deliberately small: headings, emphasis, inline and fenced code, lists,
    block quotes, rules and tables-as-monospace. Colours come from CSS classes
    so they follow the theme instead of being baked into the markup."""
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=7)
    para, code, quote, in_code = [], [], [], False

    def label(markup, css=None, mono=False):
        lbl = Gtk.Label(xalign=0, wrap=True, selectable=True, use_markup=True,
                        label=markup)
        lbl.set_wrap_mode(Pango.WrapMode.WORD_CHAR)
        if mono:
            lbl.add_css_class("monospace")
        if css:
            lbl.add_css_class(css)
        return lbl

    def flush_para():
        if para:
            box.append(label(" ".join(para)))
            para.clear()

    def flush_quote():
        if quote:
            box.append(label(" ".join(quote), "nova-md-quote"))
            quote.clear()

    def flush_code():
        if code:
            lbl = label("<tt>%s</tt>" % esc("\n".join(code)), "nova-md-code", mono=True)
            lbl.set_wrap(False)
            sc = Gtk.ScrolledWindow(child=lbl, vscrollbar_policy=Gtk.PolicyType.NEVER)
            sc.add_css_class("nova-md-code")
            box.append(sc)
            code.clear()

    for raw in text[:limit].splitlines():
        if raw.lstrip().startswith("```"):
            flush_para()
            flush_quote()
            in_code = not in_code
            if not in_code:
                flush_code()
            continue
        if in_code:
            code.append(raw)
            continue
        s = raw.strip()
        if not s.startswith(">"):
            flush_quote()
        if not s:
            flush_para()
            continue
        if len(s) >= 3 and set(s) <= set("-=_* "):          # horizontal rule
            flush_para()
            box.append(Gtk.Separator(margin_top=6, margin_bottom=6))
            continue
        m = re.match(r"(#{1,6})\s+(.*)", s)
        if m:
            flush_para()
            lvl = min(3, len(m.group(1)))
            lbl = label(_md_inline(m.group(2)), "nova-md-h%d" % lvl)
            lbl.set_margin_top(8 if lvl > 1 else 12)
            box.append(lbl)
            continue
        if s.startswith(">"):       # its lines are one text; GitHub's note box ("[!NOTE]") is a quote here
            flush_para()
            said = s.lstrip("> ")
            if said and not re.fullmatch(r"\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]", said):
                quote.append(_md_inline(said))
            elif not said:
                flush_quote()
            continue
        m = re.match(r"[-*+]\s+(.*)", s) or re.match(r"(\d+)[.)]\s+(.*)", s)
        if m:
            flush_para()
            body = m.group(m.lastindex)
            lbl = label("• " + _md_inline(body))
            lbl.set_margin_start(10)
            box.append(lbl)
            continue
        if s.startswith("|"):                               # table: keep aligned
            flush_para()
            code.append(raw)
            continue
        flush_code()
        para.append(_md_inline(s))

    flush_para()
    flush_quote()
    flush_code()
    return box


def component_chips(components):
    """One chip per component, with the icon that component already maps to."""
    parts = [c for c in (components or "").split() if c]
    if not parts:
        return None
    box = Adw.WrapBox(child_spacing=7, line_spacing=7) if hasattr(Adw, "WrapBox") else \
        Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=7)
    for c in parts:
        names = None
        for key, cands in COMPONENT_ICON:
            if key == c.lower():
                names = cands
                break
        chip = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6,
                       valign=Gtk.Align.CENTER)
        chip.add_css_class("nova-comp")
        chip.append(Gtk.Image(icon_name=best_icon(names or FALLBACK_ICON),
                              pixel_size=14))
        chip.append(Gtk.Label(label=c.replace("-", " ")))
        box.append(chip)
    return box

def find_nova():
    for c in (shutil.which("nova"),
              os.path.expanduser("~/.local/bin/nova"),
              "/usr/local/bin/nova",
              os.path.join(os.path.dirname(os.path.realpath(__file__)), "..", "bin", "nova")):
        if c and os.path.exists(c):
            return os.path.realpath(c)
    return None


def pill(text, kind, tip=None):
    lbl = Gtk.Label(label=text, valign=Gtk.Align.CENTER)
    lbl.add_css_class("nova-pill")
    lbl.add_css_class(kind)
    if tip:
        lbl.set_tooltip_text(tip)
    return lbl


# Where an app lives: one pill per scope it uses — filled when it is installed
# there (green USER, yellow ROOT), dimmed when it is not. Every app, the same
# rule. It used to be shown only for apps with a root half, on the theory that
# a USER pill on every row was noise; the effect was that installed user apps
# (nova-fox, the CLI tools) said nothing at all about where they were installed.
SCOPE_PILL = (
    ("user",   "USER", "ok",   "in your home directory (~/.local)"),
    ("system", "ROOT", "root", "outside your home directory, installed as root"),
)


def scope_pills(app):
    inst = set(app.installed_list)
    out = []
    for scope, label, kind, where in SCOPE_PILL:
        if scope not in app.scope_list:
            continue
        if scope in inst:
            out.append(pill(label, kind, "installed %s" % where))
        else:
            out.append(pill(label, "dim", "NOT installed — %s" % where))
    return out


def icon_for(app):
    """Category first — it says what the thing is *for*, which is what someone
    scanning a long list is actually looking for. Components are the fallback."""
    cat = app["category"].strip().lower()
    if cat in CATEGORY_ICON:
        return best_icon(CATEGORY_ICON[cat])
    for key, names in COMPONENT_ICON:
        if key in app["comp"]:
            return best_icon(names)
    return best_icon(FALLBACK_ICON)


def tint_for(app):
    cat = app["category"].strip().lower()
    return "c%d" % (sum(ord(c) for c in cat) % TINTS if cat else 0)


# An app's own icon is a file from its clone, named by its manifest (ICON=).
# These come from every registered catalog and are drawn for apps nobody has
# installed yet, so on top of repo_path's containment: a regular file of a type
# apps actually ship, small on disk — and a PNG small once decoded too, since a
# few KB of PNG can declare 30000x30000 pixels, which GTK would allocate in full.
ICON_TYPES = (".svg", ".png")
ICON_MAX_BYTES = 1024 * 1024
ICON_MAX_PX = 1024


def app_icon_file(app):
    p = repo_path(app["repo_dir"], app["icon"])
    if not p or not p.lower().endswith(ICON_TYPES) or not os.path.isfile(p):
        return None
    try:
        if os.path.getsize(p) > ICON_MAX_BYTES:
            return None
        if p.lower().endswith(".png"):
            with open(p, "rb") as f:
                head = f.read(24)
            if head[:8] != b"\x89PNG\r\n\x1a\n" or head[12:16] != b"IHDR":
                return None
            w, h = struct.unpack(">II", head[16:24])
            if not (0 < w <= ICON_MAX_PX and 0 < h <= ICON_MAX_PX):
                return None
        return p
    except OSError:
        return None


# Screenshots are files from the app's repo, i.e. from someone else
# (FIXPLAN-2.4 M8): same rules as the icon — known image types, a size cap on
# disk, and the dimensions read from the header before anything is decoded,
# because a 1 KB image that claims to be 60000 x 60000 px decodes to gigabytes.
SHOT_TYPES = (".png", ".jpg", ".jpeg", ".webp")
SHOT_MAX_BYTES = 4 * 1024 * 1024
SHOT_MAX_PX = 4096


def shot_file(repo_dir, rel):
    p = repo_path(repo_dir, rel)
    if not p or not p.lower().endswith(SHOT_TYPES) or not os.path.isfile(p):
        return None
    try:
        if os.path.getsize(p) > SHOT_MAX_BYTES:
            return None
        fmt, w, h = GdkPixbuf.Pixbuf.get_file_info(p)
    except (OSError, GLib.Error, TypeError, ValueError):
        return None
    if fmt is None or not (0 < w <= SHOT_MAX_PX and 0 < h <= SHOT_MAX_PX):
        return None
    return p


_shot_cache = {}            # (path, mtime) -> Gdk.Texture; a few, they are big
_SHOT_CACHE_MAX = 6


def picture_async(path):
    """A Gtk.Picture whose image is decoded off the main thread, so opening
    an app with large screenshots does not freeze the window."""
    pic = Gtk.Picture()
    try:
        key = (path, os.stat(path).st_mtime_ns)
    except OSError:
        return pic
    tex = _shot_cache.get(key)
    if tex is not None:
        pic.set_paintable(tex)
        return pic

    def worker():
        try:
            t = Gdk.Texture.new_from_filename(path)
        except GLib.Error:
            return

        def done():
            while len(_shot_cache) >= _SHOT_CACHE_MAX:
                _shot_cache.pop(next(iter(_shot_cache)))
            _shot_cache[key] = t
            pic.set_paintable(t)
            return False
        GLib.idle_add(done)

    threading.Thread(target=worker, daemon=True).start()
    return pic


# An app's own icon, decoded once per (file, mtime, size) and kept (U2). The
# list is rebuilt after every install, pin and catalog change; each rebuild
# used to stat, open and rasterise every icon again on the main thread, and
# they visibly blinked. Called from the refresh worker thread for the list
# (GdkPixbuf and Gdk.MemoryTexture are safe there), on demand for the rest.
_tex_cache = {}


def icon_texture(path, px, scale=1):
    try:
        key = (path, os.stat(path).st_mtime_ns, px * scale)
    except OSError:
        return None
    t = _tex_cache.get(key)
    if t is None:
        try:
            pb = GdkPixbuf.Pixbuf.new_from_file_at_scale(path, px * scale, px * scale, True)
            fmt = (Gdk.MemoryFormat.R8G8B8A8 if pb.get_has_alpha()
                   else Gdk.MemoryFormat.R8G8B8)
            t = Gdk.MemoryTexture.new(pb.get_width(), pb.get_height(), fmt,
                                      pb.read_pixel_bytes(), pb.get_rowstride())
        except (GLib.Error, TypeError, ValueError):
            return None
        _tex_cache[key] = t
    return t


def tile(app, big=False, scale=1):
    """The app's own icon when it ships one; otherwise a tinted rounded tile
    with a themed glyph centred inside it. Both in the same tile, so every
    app's icon has the same shape and sits in the same place (U2).

    Each app owns its icon (ICON= in its manifest, the file in its repo); nova
    only shows it, rendered at the device scale so an SVG stays crisp."""
    px = 96 if big else 46
    tex = getattr(app, "tex", None) if not big else None
    if tex is None:
        own = app_icon_file(app)
        if own:
            tex = icon_texture(own, px, scale)
    if tex is not None:
        img = Gtk.Image.new_from_paintable(tex)
        img.set_pixel_size(px)
        img.set_halign(Gtk.Align.CENTER)
        img.set_valign(Gtk.Align.CENTER)
        box = Gtk.Box()
        box.append(img)
        box.add_css_class("nova-bigtile" if big else "nova-tile")
        box.set_overflow(Gtk.Overflow.HIDDEN)      # the tile's rounded corners
        box.set_halign(Gtk.Align.START)
        box.set_valign(Gtk.Align.CENTER)
        box.set_hexpand(False)
        return box

    # The image needs to expand and centre itself: a plain Gtk.Box lays its
    # child out at the start, so the icon sits in the corner of the tile and
    # reads as a broken glyph rather than an icon.
    img = Gtk.Image(icon_name=icon_for(app), pixel_size=48 if big else 26)
    img.set_halign(Gtk.Align.CENTER)
    img.set_valign(Gtk.Align.CENTER)
    img.set_hexpand(True)
    img.set_vexpand(True)
    box = Gtk.Box()
    box.append(img)
    box.add_css_class("nova-bigtile" if big else "nova-tile")
    box.add_css_class(tint_for(app))
    box.set_halign(Gtk.Align.START)
    box.set_valign(Gtk.Align.CENTER)
    box.set_hexpand(False)
    return box


class Card(Gtk.Widget):
    """Holds one grid card and reports its minimum width as its natural width.

    A homogeneous FlowBox decides how many children fit on a line from their
    NATURAL width, and a card's natural width is whatever its widest line of
    text or pills wants — so a long description, or USER ROOT INSTALLED in the
    footer, made the grid one card per line at any window size. With the
    minimum reported as natural the grid puts as many cards across as the
    window has room for (2, 3, 4 …) and the cells stretch to share the width.

    A wrapper rather than a Gtk.Box subclass: a Box measures through its layout
    manager, so an overridden do_measure on it is never called."""
    __gtype_name__ = "NovaCard"

    def __init__(self, inner):
        super().__init__()
        inner.set_parent(self)

    def do_get_request_mode(self):
        # Height depends on width (the description wraps). Without saying so,
        # GTK measured the card's height for the description at its NATURAL
        # width — a 22-character column — and some rows of cards came out with
        # half-width text and their footers out of line with the next row.
        return Gtk.SizeRequestMode.HEIGHT_FOR_WIDTH

    def do_measure(self, orientation, for_size):
        mn, nat, mb, nb = self.get_first_child().measure(orientation, for_size)
        if orientation == Gtk.Orientation.HORIZONTAL:
            nat = mn
        return mn, nat, mb, nb

    def do_size_allocate(self, width, height, baseline):
        self.get_first_child().allocate(width, height, baseline, None)

    def do_dispose(self):
        child = self.get_first_child()
        if child is not None:
            child.unparent()
        Gtk.Widget.do_dispose(self)


def run_listing(nova, flag, run=subprocess.run):
    """`nova list --porcelain <flag>` -> (stdout, error). error is None only
    when nova ran and exited 0: a timeout, a crash and a non-zero exit are
    all "this listing says nothing"."""
    try:
        p = run([nova, "list", "--porcelain", flag], capture_output=True, text=True,
                stdin=subprocess.DEVNULL, timeout=600)
    except Exception as e:  # noqa: BLE001
        return "", str(e) or e.__class__.__name__
    if p.returncode != 0:
        last = (p.stderr or "").strip().splitlines()
        return "", last[-1] if last else "nova list exited with %d" % p.returncode
    return p.stdout or "", None


def hero_idle_text(unreachable, checking=False):
    """What the banner says when no update is known. "Up to date" is a claim
    about every app, so not while the remotes are still being asked, and not
    when some did not answer."""
    if checking:
        return "Checking for updates…"
    if unreachable:
        return "%d app%s could not be checked" % (unreachable, "" if unreachable == 1 else "s")
    return "Everything is up to date"


def action_label(status, installed):
    if status == "update-available":
        return "Update"
    if status == "partial":
        return "Complete install"
    if status == "unreachable" and installed:
        return "Check Again"
    return "Reinstall" if status == "installed" else "Install"


def parse_porcelain(text):
    """`nova list --porcelain` -> [(line, fields dict)]. Field positions are
    the CLI's contract: append-only, never reordered."""
    rows = []
    for line in text.splitlines():
        p = line.split("\t")
        if len(p) < 7:
            continue
        f = lambda i: p[i] if len(p) > i else ""  # noqa: E731
        rows.append((line, dict(
            name=p[0], scopes=p[1], comp=p[2], status=p[3], ver=p[4],
            url=p[5], desc=p[6], tref=f(7), category=f(8), tags=f(9),
            repo_dir=f(10), root_reason=f(11), installed_scopes=f(12),
            pinned=f(13), icon=f(14), origin=f(15), root_known=f(16))))
    return rows


# Where a launcher may come from: the places nova apps install desktop entries
# to, in the user scope and the system scope. A desktop entry named in a
# catalog's manifest and lying anywhere else is not opened.
LAUNCHER_DIRS = (os.path.join(GLib.get_user_data_dir(), "applications"),
                 "/usr/local/share/applications")
DESKTOP_ID_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_-]*(\.[A-Za-z_][A-Za-z0-9_-]*)+$")


def app_launcher(app, desktop_id=""):
    """The desktop entry that opens an installed app, or None.

    Only apps whose manifest lists the `gui` component have one: a command,
    a daemon or a plugin is not something to open. The entry is the
    manifest's DESKTOP_ID; without one, the Nova Network entry whose last
    name part is the app's name without dashes (nova-fox ->
    eu.novanetwork.NovaFox). Nova Apps never offers to open itself."""
    if not app.is_installed or "gui" not in app["comp"].split():
        return None
    if desktop_id:
        if not DESKTOP_ID_RE.match(desktop_id):
            return None
        cands = [Gio.DesktopAppInfo.new(desktop_id + ".desktop")]
    else:
        want = app["name"].replace("-", "").lower()
        cands = [i for i in Gio.AppInfo.get_all()
                 if isinstance(i, Gio.DesktopAppInfo)
                 and (i.get_id() or "").startswith("eu.novanetwork.")
                 and (i.get_id() or "")[len("eu.novanetwork."):].lower()
                 == want + ".desktop"]
    for info in cands:
        if info is None or info.get_id() == APP_ID + ".desktop":
            continue
        fn = os.path.realpath(info.get_filename() or "")
        if any(fn.startswith(os.path.realpath(d) + os.sep) for d in LAUNCHER_DIRS):
            return info
    return None


class App(GObject.Object):
    """One app, as the CLI described it."""
    __gtype_name__ = "NovaApp"

    def __init__(self, d, line="", tex=None):
        super().__init__()
        self.d = d
        self.line = line        # the porcelain line it was built from (U2 diff)
        self.tex = tex          # its own icon, decoded off the main thread

    def __getitem__(self, k):
        return self.d.get(k, "")

    @property
    def scope_list(self):
        return self["scopes"].split()

    @property
    def installed_list(self):
        """The scopes this app is ACTUALLY installed in, which is not the same
        as the scopes it uses — a dual-scope app is routinely half installed."""
        return self["installed_scopes"].split()

    @property
    def needs_root(self):
        return "system" in self.scope_list

    @property
    def is_installed(self):
        # From the installed scopes, not the status: "unreachable" is only ever
        # set for an installed app, and reading it as "not installed" offered
        # Install (which cannot reach the repo either) and hid Uninstall.
        return bool(self.installed_list) or \
            self["status"] in ("installed", "partial", "update-available", "unreachable")

    def haystack(self):
        return " ".join((self["name"], self["desc"], self["tags"],
                         self["category"], self["comp"])).lower()


class ReadmeDialog(Adw.Dialog):
    """The README with the whole window to itself, for the long ones."""

    def __init__(self, text, name):
        super().__init__(title=name)
        self.set_content_width(900)
        self.set_content_height(820)
        body = markdown_widget(text)
        body.set_margin_top(18)
        body.set_margin_bottom(28)
        body.set_margin_start(18)
        body.set_margin_end(18)
        sc = Gtk.ScrolledWindow(child=Adw.Clamp(child=body, maximum_size=760),
                                hscrollbar_policy=Gtk.PolicyType.NEVER, vexpand=True)
        tb = Adw.ToolbarView(content=sc)
        tb.add_top_bar(Adw.HeaderBar())
        self.set_child(tb)


class ShotDialog(Adw.Dialog):
    """The screenshots, big, with the whole set to hand.

    No zoom control. These are screenshots of desktop apps, so at this size
    they are already at or near 1:1 and a zoom widget only put chrome in front
    of the picture. What was actually missing was a way to move around the set:
    swipe, arrow keys, the scroll wheel, dots, and a strip showing what else
    there is rather than leaving you to discover it."""

    def __init__(self, paths, index=0):
        super().__init__(title="Screenshots")
        self.set_content_width(1180)
        self.set_content_height(820)
        self.paths = list(paths)
        self.thumbs = []
        if not self.paths:
            # The detail view only offers the button when there are shots, so
            # this is unreachable from the GUI — but a viewer with nothing to
            # view should say so rather than raise on paths[0].
            self.set_child(Adw.StatusPage(
                icon_name=ui_icon("image-missing-symbolic", "image-missing"),
                title="No screenshots"))
            return
        paths = self.paths
        self._index = max(0, min(len(paths) - 1, index))

        # the wheel moves between shots now that it is not spent on zooming
        self.car = Adw.Carousel(allow_scroll_wheel=True, spacing=24,
                                hexpand=True, vexpand=True)
        for path in paths:
            pic = picture_async(path)
            pic.set_content_fit(Gtk.ContentFit.CONTAIN)
            pic.set_can_shrink(True)
            pic.add_css_class("nova-shot")
            self.car.append(pic)
        self.car.connect("page-changed", self._on_page)

        self.title_w = Adw.WindowTitle(title="", subtitle="")
        header = Adw.HeaderBar()
        header.set_title_widget(self.title_w)
        if len(paths) > 1:
            nav = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=0)
            nav.add_css_class("linked")
            prev = Gtk.Button(icon_name=ui_icon("go-previous-symbolic", "go-previous"),
                              tooltip_text="Previous  (\u2190)")
            nxt = Gtk.Button(icon_name=ui_icon("go-next-symbolic", "go-next"),
                             tooltip_text="Next  (\u2192)")
            prev.connect("clicked", lambda *_: self._step(-1))
            nxt.connect("clicked", lambda *_: self._step(1))
            nav.append(prev)
            nav.append(nxt)
            header.pack_start(nav)

        body = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        body.append(self.car)
        if len(paths) > 1:
            body.append(Adw.CarouselIndicatorDots(carousel=self.car))
            body.append(self._strip())

        tb = Adw.ToolbarView(content=body)
        tb.add_top_bar(header)
        self.set_child(tb)

        keys = Gtk.EventControllerKey()
        keys.connect("key-pressed", self._on_key)
        self.add_controller(keys)

        self._on_page(self.car, self._index)
        if self._index:
            # the carousel has to be allocated before it can scroll anywhere
            GLib.idle_add(self._goto, self._index)

    def _strip(self):
        """A thumbnail per shot, so the set is visible instead of being
        something you find out about by swiping."""
        box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8,
                      halign=Gtk.Align.CENTER)
        for i, path in enumerate(self.paths):
            pic = picture_async(path)
            pic.set_content_fit(Gtk.ContentFit.COVER)
            pic.set_size_request(104, 62)
            pic.add_css_class("nova-shot")
            btn = Gtk.Button(child=pic, tooltip_text=os.path.basename(path))
            btn.add_css_class("flat")
            btn.add_css_class("nova-shot-btn")
            btn.connect("clicked", lambda _b, idx=i: self._goto(idx))
            self.thumbs.append(btn)
            box.append(btn)
        sc = Gtk.ScrolledWindow(child=box, vscrollbar_policy=Gtk.PolicyType.NEVER)
        sc.set_size_request(-1, 76)
        sc.set_margin_bottom(10)
        return sc

    def _goto(self, i):
        i = max(0, min(len(self.paths) - 1, i))
        page = self.car.get_nth_page(i)
        try:
            self.car.scroll_to(page, True)
        except TypeError:            # libadwaita < 1.2 took no animate argument
            self.car.scroll_to(page)
        return False

    def _step(self, by):
        self._goto(self._index + by)

    def _on_page(self, _car, index):
        self._index = int(index)
        self.title_w.set_title(os.path.basename(self.paths[self._index]))
        self.title_w.set_subtitle("%d of %d" % (self._index + 1, len(self.paths))
                                  if len(self.paths) > 1 else "")
        for i, btn in enumerate(self.thumbs):
            if i == self._index:
                btn.add_css_class("nova-thumb-on")
            else:
                btn.remove_css_class("nova-thumb-on")

    def _on_key(self, _c, keyval, _code, _state):
        if keyval in (Gdk.KEY_Left, Gdk.KEY_Up, Gdk.KEY_Page_Up):
            self._step(-1)
            return True
        if keyval in (Gdk.KEY_Right, Gdk.KEY_Down, Gdk.KEY_Page_Down, Gdk.KEY_space):
            self._step(1)
            return True
        if keyval == Gdk.KEY_Home:
            self._goto(0)
            return True
        if keyval == Gdk.KEY_End:
            self._goto(len(self.paths) - 1)
            return True
        return False


class DetailDialog(Adw.Dialog):
    """Everything about one app — including the parts that should make you
    think twice: what it installs, what it needs, and why it wants root."""

    def __init__(self, win, app):
        super().__init__(title=app["name"])
        self.set_content_width(720)
        self.set_content_height(780)
        self.win = win
        self.app = app

        self.box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=18,
                           margin_top=18, margin_bottom=24,
                           margin_start=18, margin_end=18)
        scroller = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER,
                                      vexpand=True)
        scroller.set_child(Adw.Clamp(child=self.box, maximum_size=680))

        tb = Adw.ToolbarView(content=scroller)
        header = Adw.HeaderBar()
        # shown once the app's details say what opens it (_populate)
        self.open_btn = Gtk.Button(label="Open", visible=False)
        self.open_btn.connect("clicked", self._on_open)
        header.pack_start(self.open_btn)
        self._launcher = None
        self.action_btn = Gtk.Button()
        self.action_btn.add_css_class("suggested-action")
        self.action_btn.connect("clicked", self._on_action)
        header.pack_end(self.action_btn)
        self.remove_btn = Gtk.Button(label="Uninstall")
        self.remove_btn.add_css_class("destructive-action")
        self.remove_btn.connect("clicked", lambda *_: self._run("uninstall"))
        header.pack_end(self.remove_btn)
        tb.add_top_bar(header)
        self.set_child(tb)

        self._build_header()
        self._placeholder = Gtk.Spinner(spinning=True, height_request=48)
        self.box.append(self._placeholder)
        threading.Thread(target=self._load, daemon=True).start()

    def _build_header(self):
        a = self.app
        row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=18)
        self.big_icon = tile(a, big=True, scale=self.win.get_scale_factor())
        self.big_icon.set_valign(Gtk.Align.START)
        row.append(self.big_icon)

        col = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6, hexpand=True)
        title = Gtk.Label(label=a["name"], xalign=0)
        title.add_css_class("title-1")
        col.append(title)
        sub = Gtk.Label(label=a["desc"], xalign=0, wrap=True)
        sub.add_css_class("dim-label")
        col.append(sub)

        chips = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        label, kind = STATUS.get(a["status"], ("", "dim"))
        if label:
            chips.append(pill(label.upper(), kind))
        for p in scope_pills(a):
            chips.append(p)
        if a["pinned"]:
            chips.append(pill("PINNED %s" % a["pinned"], "warn"))
        if a["category"]:
            chips.append(pill(a["category"].upper(), "dim"))
        col.append(chips)
        row.append(col)
        self.box.append(row)
        self._sync_buttons()

    def _sync_buttons(self):
        st = self.app["status"]
        self.action_btn.set_label(action_label(st, self.app.is_installed))
        self.remove_btn.set_visible(self.app.is_installed)

    def _on_action(self, *_):
        if action_label(self.app["status"], self.app.is_installed) == "Check Again":
            # its source did not answer: asking again is the thing to do, not
            # an install from a source that cannot be reached
            self.close()
            self.win.refresh(check_only=True)
            return
        self._run("update" if self.app["status"] == "update-available" else "install")

    def _run(self, verb):
        self.close()
        self.win.run_action(verb, [self.app["name"]])

    def _on_open(self, *_):
        info = self._launcher
        if info is None:
            return
        try:
            info.launch([], Gdk.Display.get_default().get_app_launch_context())
        except GLib.Error as e:
            self.win.toast("Could not open %s: %s" % (info.get_name(), e.message))
            return
        self.win.toast("Opening %s…" % info.get_name())
        self.close()

    # ---- how this app tracks versions ------------------------------------
    def _version_group(self, info):
        """ref= on a list entry has always existed; `nova pin` made it a
        command. It belongs here too: "stay on this version" is a decision you
        make while looking at an app, not while editing a list file."""
        g = Adw.PreferencesGroup(
            title="Updates",
            description="Pinned apps are left alone by updates until you unpin them.")
        pinned = info.get("pinned", "")
        if pinned:
            r = Adw.ActionRow(title="Pinned",
                              subtitle=esc("held at %s" % pinned))
            b = Gtk.Button(label="Unpin", valign=Gtk.Align.CENTER)
            b.add_css_class("flat")
            b.connect("clicked", lambda *_: self._pin(""))
            r.add_suffix(b)
            g.add(r)
        else:
            r = Adw.EntryRow(title="Pin to a tag or branch")
            r.set_show_apply_button(True)
            r.connect("apply", lambda w: self._pin(w.get_text().strip()))
            g.add(r)
        return g

    def _pin(self, ref):
        name = self.app["name"]
        self.close()
        self.win.run_cli(["pin", "--", name, ref] if ref else ["unpin", "--", name])

    # ---- what is about to run -------------------------------------------
    def _inspect_group(self, info):
        """The two things worth reading before letting code run: the installer
        itself, and — when an update is waiting — what that update changes.
        Both are the CLI's own output, loaded only if you ask for it."""
        g = Adw.PreferencesGroup(
            title="Before you run it",
            description="An app's installer is the whole of what installing it does.")
        name = self.app["name"]

        e = Adw.ExpanderRow(title="Installer",
                            subtitle=esc(info.get("installer") or "install.sh"))
        self._lazy_text(e, [self.win.nova, "info", "--installer", "--", name])
        g.add(e)

        if self.app["status"] == "update-available":
            e2 = Adw.ExpanderRow(title="What this update changes",
                                 subtitle="commits, files, and the installer's own diff")
            self._lazy_text(e2, [self.win.nova, "diff", "--", name])
            g.add(e2)
        return g

    @staticmethod
    def _lazy_text(expander, argv, empty="(nothing to show)"):
        """Fill an expander the first time it is opened, off the UI thread.

        Lazily, because running every app's installer through a subprocess just
        to build a dialog nobody expanded would make opening one slow."""
        buf = Gtk.TextBuffer()
        view = Gtk.TextView(buffer=buf, editable=False, monospace=True,
                            top_margin=8, bottom_margin=8,
                            left_margin=8, right_margin=8)
        view.set_wrap_mode(Pango.WrapMode.NONE)
        scroll = Gtk.ScrolledWindow(child=view)
        scroll.set_size_request(-1, 280)
        expander.add_row(scroll)
        loaded = []

        def fill(text):
            buf.set_text(text)
            return False

        def on_expanded(*_):
            if loaded or not expander.get_expanded():
                return
            loaded.append(1)
            buf.set_text("loading…")

            def worker():
                try:
                    p = subprocess.run(argv, capture_output=True, text=True,
                                       stdin=subprocess.DEVNULL, timeout=180)
                    out = (p.stdout or "") + (p.stderr or "")
                except Exception as e:  # noqa: BLE001
                    out = str(e)
                GLib.idle_add(fill, out.strip() or empty)

            threading.Thread(target=worker, daemon=True).start()

        expander.connect("notify::expanded", on_expanded)

    def _load(self):
        try:
            out = subprocess.run([self.win.nova, "info", "--porcelain", "--", self.app["name"]],
                                 capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=120).stdout
        except Exception as e:  # noqa: BLE001
            out = ""
            GLib.idle_add(self.win.append_log, "info failed: %s\n" % e)
        info = {}
        for line in out.splitlines():
            k, _, v = line.partition("=")
            info[k] = v
        GLib.idle_add(self._populate, info)

    def _populate(self, info):
        self.box.remove(self._placeholder)
        self._launcher = app_launcher(self.app, info.get("desktop_id", ""))
        if self._launcher is not None:
            self.open_btn.set_tooltip_text("Open %s" % self._launcher.get_name())
            self.open_btn.set_visible(True)
        rd = info.get("repo_dir", "")

        shots = [shot_file(rd, p) for p in info.get("screenshots", "").split()]
        shots = [p for p in shots if p]
        if shots:
            # spacing, so two screenshots stop touching; and each one opens a
            # viewer, because a 320px-tall thumbnail of a screenshot is not
            # something you can read
            car = Adw.Carousel(allow_scroll_wheel=False, spacing=14)
            car.set_size_request(-1, 320)
            for i, p in enumerate(shots):
                pic = picture_async(p)
                pic.set_content_fit(Gtk.ContentFit.CONTAIN)
                pic.add_css_class("nova-shot")
                btn = Gtk.Button(child=pic, tooltip_text="Open full size")
                btn.add_css_class("flat")
                btn.add_css_class("nova-shot-btn")
                btn.connect("clicked",
                            lambda _b, idx=i: ShotDialog(shots, idx).present(self))
                car.append(btn)
            self.box.append(car)
            if len(shots) > 1:
                self.box.append(Adw.CarouselIndicatorDots(carousel=car))

        facts = Adw.PreferencesGroup(title="About")
        got = False
        for key, label in (("version", "Version"), ("author", "Author"),
                           ("license", "License"), ("category", "Category")):
            if info.get(key):
                facts.add(Adw.ActionRow(title=label, subtitle=esc(info[key])))
                got = True
        hp = info.get("homepage", "")
        if hp:
            # Only a web page is opened. HOMEPAGE=file:///… or another scheme
            # would hand the app author's choice of URI to whatever handler the
            # desktop has for it; anything else is shown as text (M8).
            web = bool(re.match(r"^https://[^\s]+$", hp))
            r = Adw.ActionRow(title="Homepage", subtitle=esc(hp), activatable=web)
            if web:
                r.add_suffix(Gtk.Image(icon_name=ui_icon("adw-external-link-symbolic", "external-link", "go-jump")))
                r.connect("activated", lambda *_, u=hp: Gtk.UriLauncher(
                    uri=u).launch(self.win, None, None, None))
            facts.add(r)
            got = True
        # Who signed the release an install would use (nova info: signer,
        # signer_pinned, since 2.10). Absent with an older nova: no row.
        if "signer" in info:
            sig, pin = info.get("signer", ""), info.get("signer_pinned", "")
            if not sig:
                text = "Not signed — nova cannot verify its releases"
            elif not pin:
                text = f"{sig} — pinned when you install or next update it"
            elif sig == pin:
                text = f"{sig} — the key nova trusts for it"
            else:
                text = f"{sig} — not the key nova trusts for it ({pin})"
            facts.add(Adw.ActionRow(title="Signed Releases", subtitle=esc(text), subtitle_selectable=True))
            got = True
        if got:
            self.box.append(facts)

        inst = Adw.PreferencesGroup(title="What it installs")
        chips = component_chips(info.get("components"))
        if chips:
            holder = Adw.PreferencesRow(activatable=False, selectable=False)
            chips.set_margin_top(12)
            chips.set_margin_bottom(12)
            chips.set_margin_start(12)
            chips.set_margin_end(12)
            holder.set_child(chips)
            inst.add(holder)
        scopes = info.get("scopes", "").split()
        # `nova info --porcelain` has reported installed_<scope> all along; the
        # dialog never showed it, so there was nowhere in the GUI that said
        # which half of a dual-scope app was actually on the machine.
        def state(sc):
            there = info.get("installed_%s" % sc) == "1"
            return pill("INSTALLED" if there else "NOT INSTALLED",
                        ("ok" if sc == "user" else "root") if there else "dim")
        if "user" in scopes:
            r = Adw.ActionRow(
                title="Into your home directory",
                subtitle="~/.local — no password needed, survives a system rebase")
            r.add_suffix(state("user"))
            inst.add(r)
        if "system" in scopes:
            r = Adw.ActionRow(
                title="Outside your home directory",
                subtitle=esc(info.get("root_reason")
                             or "installs files and services system-wide"))
            r.add_prefix(Gtk.Image(icon_name=ui_icon("dialog-warning-symbolic", "dialog-warning")))
            r.add_suffix(state("system"))
            inst.add(r)
        self.box.append(inst)

        self.box.append(self._version_group(info))
        self.box.append(self._inspect_group(info))

        deps = info.get("depends", "").split()
        if deps:
            missing = set(info.get("depends_missing", "").split())
            # nova apps an install brings in first (nova-proxy for the plugins)
            # are not missing: saying so warned that a plugin's installer
            # "may fail" over the very app nova was about to install for it
            installs = set(info.get("depends_installs", "").split())
            if missing:
                desc = "Something is missing — the installer may fail"
            elif installs:
                desc = "Installing this also installs %s" % ", ".join(sorted(installs))
            else:
                desc = "All present on this machine"
            g = Adw.PreferencesGroup(title="Needs", description=esc(desc))
            for d in deps:
                r = Adw.ActionRow(title=esc(d))
                if d in installs:
                    r.set_subtitle("a nova app — installed first, with this one")
                    r.add_suffix(pill("INSTALLED WITH IT", "upd"))
                else:
                    ok = d not in missing
                    img = Gtk.Image(icon_name=ui_icon("object-select-symbolic", "object-select", "emblem-ok") if ok
                                    else ui_icon("dialog-warning-symbolic", "dialog-warning"))
                    img.add_css_class("nova-dep-ok" if ok else "nova-dep-bad")
                    r.add_suffix(img)
                g.add(r)
            self.box.append(g)

        about = repo_path(rd, info.get("about", ""))
        if about:
            try:
                # capped: the README is the app author's file, and a huge one
                # would sit in memory and in the layout (M8)
                with open(about, encoding="utf-8", errors="replace") as f:
                    text = f.read(65536)
                    if f.read(1):
                        text += "\n\n*(truncated — the full README is in the repository)*\n"
            except OSError:
                text = ""
            if text.strip():
                # Rendered, and behind an expander like the installer: a README
                # is often the longest thing in the dialog, and it used to be
                # stripped of its code blocks and tables and flattened into one
                # dim paragraph.
                g = Adw.PreferencesGroup(title="Read me")
                e = Adw.ExpanderRow(title=os.path.basename(about),
                                    subtitle="the project's own README")
                body = markdown_widget(text)
                body.set_margin_top(12)
                body.set_margin_bottom(14)
                body.set_margin_start(14)
                body.set_margin_end(14)
                sc = Gtk.ScrolledWindow(child=body,
                                        hscrollbar_policy=Gtk.PolicyType.NEVER)
                sc.set_size_request(-1, 420)
                e.add_row(sc)
                b = Gtk.Button(label="Open", valign=Gtk.Align.CENTER)
                b.add_css_class("flat")
                b.connect("clicked", lambda *_, t=text, n=os.path.basename(about):
                          ReadmeDialog(t, n).present(self))
                e.add_suffix(b)
                g.add(e)
                self.box.append(g)

        src = Adw.PreferencesGroup(title="Source")
        r = Adw.ActionRow(title="Repository", subtitle=esc(info.get("url", "")))
        r.set_subtitle_lines(2)
        src.add(r)
        self.box.append(src)
        return False


class CatalogDialog(Adw.Dialog):
    """Add, inspect and remove catalogs.

    Catalogs are opt-in: nothing appears in the explorer until one is added.
    That is a security property, not an oversight, so adding one says plainly
    what it means rather than treating it as a bookmark."""

    def __init__(self, win):
        super().__init__(title="Catalogs")
        self.set_content_width(620)
        self.set_content_height(560)
        self.win = win

        self.box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=18,
                           margin_top=18, margin_bottom=18,
                           margin_start=18, margin_end=18)
        scroller = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER,
                                      vexpand=True)
        scroller.set_child(Adw.Clamp(child=self.box, maximum_size=580))
        tb = Adw.ToolbarView(content=scroller)
        tb.add_top_bar(Adw.HeaderBar())
        self.set_child(tb)
        self.reload()

    def reload(self):
        child = self.box.get_first_child()
        while child:
            nxt = child.get_next_sibling()
            self.box.remove(child)
            child = nxt

        add = Adw.PreferencesGroup(
            title="Add a catalog",
            description="A catalog is a git repo listing apps. Adding one lets "
                        "those apps run their own installers on this machine, "
                        "and an app that declares the system scope runs its "
                        "installer as root. Add catalogs you trust.")
        self.entry = Adw.EntryRow(title="Catalog git URL")
        self.entry.set_show_apply_button(True)
        self.entry.connect("apply", lambda w: self._add(w.get_text().strip()))
        add.add(self.entry)
        self.box.append(add)

        g = Adw.PreferencesGroup(title="Registered")
        rows = 0
        try:
            out = subprocess.run([self.win.nova, "catalog", "list", "--porcelain"],
                                 capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=60).stdout
        except Exception as e:  # noqa: BLE001
            out = ""
            self.win.append_log("catalog list failed: %s\n" % e)
        for line in out.splitlines():
            p = line.split("\t")
            if len(p) < 2:
                continue
            name, url = p[0], p[1]
            count = p[2] if len(p) > 2 else "?"
            desc = p[3] if len(p) > 3 else ""
            row = Adw.ActionRow(title=GLib.markup_escape_text(name))
            row.set_subtitle(GLib.markup_escape_text(
                "%s app(s)  ·  %s" % (count, desc or url)))
            row.set_subtitle_lines(2)
            rm = Gtk.Button(icon_name=ui_icon("user-trash-symbolic", "user-trash"),
                            valign=Gtk.Align.CENTER,
                            tooltip_text="Remove this catalog")
            rm.add_css_class("flat")
            rm.add_css_class("error")
            rm.connect("clicked", lambda _b, u=url, n=name: self._remove(u, n))
            row.add_suffix(rm)
            g.add(row)
            rows += 1
        if not rows:
            g.add(Adw.ActionRow(
                title="No catalogs yet",
                subtitle="Nothing is listed until you add one"))
        self.box.append(g)

    def _add(self, url):
        if not url:
            return
        self.entry.set_text("")
        self.win.run_catalog(["catalog", "add", "--", url], self)

    def _remove(self, url, name):
        dlg = Adw.AlertDialog(
            heading="Remove %s?" % name,
            body="Its apps disappear from the list. Anything already installed "
                 "stays until you uninstall it.")
        dlg.add_response("cancel", "Cancel")
        dlg.add_response("remove", "Remove")
        dlg.set_response_appearance("remove", Adw.ResponseAppearance.DESTRUCTIVE)
        dlg.connect("response", lambda _d, r: r == "remove"
                    and self.win.run_catalog(["catalog", "remove", "--", url], self))
        dlg.present(self)


class DoctorDialog(Adw.Dialog):
    """`nova doctor`, shown rather than buried in the log pane.

    Every condition it checks is one that used to be invisible until it bit
    someone — a stale lock, a root copy frozen releases back, a list root
    silently ignores, a timer that never got enabled. That is worth a window
    you can read, not a toast."""

    def __init__(self, win):
        super().__init__(title="Check this install")
        self.nova = win.nova
        self.set_content_width(680)
        self.set_content_height(620)

        self.buf = Gtk.TextBuffer()
        view = Gtk.TextView(buffer=self.buf, editable=False, monospace=True,
                            top_margin=10, bottom_margin=10,
                            left_margin=10, right_margin=10)
        view.set_wrap_mode(Pango.WrapMode.WORD_CHAR)
        scroll = Gtk.ScrolledWindow(child=view, vexpand=True)

        self.banner = Adw.StatusPage(
            icon_name=ui_icon("content-loading-symbolic", "content-loading"),
            title="Checking…")
        self.stack = Gtk.Stack()
        self.stack.add_named(self.banner, "busy")
        self.stack.add_named(scroll, "out")

        tb = Adw.ToolbarView(content=self.stack)
        header = Adw.HeaderBar()
        self.again = Gtk.Button(label="Check again")
        self.again.connect("clicked", lambda *_: self.run())
        header.pack_end(self.again)
        tb.add_top_bar(header)
        self.set_child(tb)
        self.run()

    def run(self):
        self.stack.set_visible_child_name("busy")
        self.again.set_sensitive(False)

        def worker():
            try:
                p = subprocess.run([self.nova, "doctor"],
                                   capture_output=True, text=True,
                                   stdin=subprocess.DEVNULL, timeout=300)
                out, rc = (p.stdout or "") + (p.stderr or ""), p.returncode
            except Exception as e:  # noqa: BLE001
                out, rc = str(e), 1
            GLib.idle_add(self._done, out, rc)

        threading.Thread(target=worker, daemon=True).start()

    def _done(self, out, rc):
        self.buf.set_text(out.strip() or "(no output)")
        self.stack.set_visible_child_name("out")
        self.again.set_sensitive(True)
        self.set_title("Check this install — %s" %
                       ("all clear" if rc == 0 else "needs attention"))
        return False


class PreferencesDialog(Preferences):
    """Behind the gear. The dialog, Appearance and Window are the kit's;
    Updates and Packages are Nova Apps' own."""

    # `nova config auto-deps`. Nova Apps has no terminal to ask in, so "ask"
    # shows the command in the output, like "no"; "yes" installs, with the
    # system's password dialog.
    AUTO_DEPS = [("ask", "Ask first", "in a terminal; here, the command is shown"),
                 ("yes", "Install them", "you are asked for your password"),
                 ("no", "Only show the command", "nova installs nothing itself")]

    def __init__(self, win):
        updates = Adw.PreferencesGroup(
            title="Updates",
            description="The background timer checks every 6 hours either way")
        packages = Adw.PreferencesGroup(
            title="Packages",
            description="When an app needs a package this system does not have")
        super().__init__(INFO, win.settings, win, own_groups=[updates, packages], jobs=True)
        self.win = win
        self.nova = win.nova
        self._build_updates(updates)
        self._build_packages(packages)

    # ── updates ───────────────────────────────────────────────────────────
    def _build_updates(self, grp):
        row = Adw.ComboRow(
            title="Check while open",
            subtitle="new releases and catalog changes; you choose when to update",
            model=Gtk.StringList.new([label for _m, label in REFRESH_CHOICES]))
        mins = [m for m, _label in REFRESH_CHOICES]
        row.set_selected(mins.index(refresh_minutes(self.win.settings)))
        row.connect("notify::selected",
                    lambda r, _p: self._refresh_changed(mins[r.get_selected()]))
        grp.add(row)

    def _refresh_changed(self, minutes):
        self.win.settings.set("refresh_minutes", minutes)
        self.win.set_auto_refresh(minutes)
        self.add_toast(Adw.Toast(
            title="Nova Apps checks only when you press Refresh" if not minutes
            else "Nova Apps checks for updates %s while it is open"
            % dict(REFRESH_CHOICES)[minutes].lower()))

    # ── packages ──────────────────────────────────────────────────────────
    def _build_packages(self, grp):
        self.deps_row = Adw.ComboRow(
            title="Missing packages",
            model=Gtk.StringList.new([label for _k, label, _s in self.AUTO_DEPS]))
        self.deps_row.set_sensitive(False)          # until nova has answered
        self._deps_loading = True
        self.deps_row.connect("notify::selected", self._deps_changed)
        grp.add(self.deps_row)
        threading.Thread(target=self._deps_load, daemon=True).start()

    def _deps_load(self):
        try:
            v = subprocess.run([self.nova, "config", "auto-deps"], capture_output=True,
                               text=True, stdin=subprocess.DEVNULL, timeout=30).stdout.strip()
        except Exception:  # noqa: BLE001
            v = ""

        def set_it():
            keys = [k for k, _l, _s in self.AUTO_DEPS]
            i = keys.index(v) if v in keys else 0
            self.deps_row.set_selected(i)
            self.deps_row.set_subtitle(self.AUTO_DEPS[i][2])
            self.deps_row.set_sensitive(True)
            self._deps_loading = False
            return False
        GLib.idle_add(set_it)

    def _deps_changed(self, *_):
        if self._deps_loading:
            return
        key, _label, sub = self.AUTO_DEPS[self.deps_row.get_selected()]
        self.deps_row.set_subtitle(sub)

        def work():
            try:
                p = subprocess.run([self.nova, "config", "auto-deps", key], capture_output=True,
                                   text=True, stdin=subprocess.DEVNULL, timeout=30)
                err = None if p.returncode == 0 else (p.stderr or p.stdout).strip()
            except Exception as e:  # noqa: BLE001
                err = str(e)
            GLib.idle_add(self._toast, f"Not saved: {err}" if err else "Saved")
        threading.Thread(target=work, daemon=True).start()

    def _toast(self, text):
        self.toast(text)
        return False


class Window(Adw.ApplicationWindow):
    def __init__(self, app, nova):
        super().__init__(application=app, title="Nova Apps")
        self.set_icon_name(APP_ID)
        self.nova = nova
        self.busy = False        # something runs: an action or a refresh (UI state)
        # U1: clicks made while something runs are queued, never dropped. nova
        # takes the scope lock, so two at once would make the second wait and
        # fail; and nothing may start during `list --check`, which runs git in
        # the same clones.
        self.queue = []          # pending jobs, see _enqueue
        self.acting = False      # a queued job is running
        self.refreshing = False  # list --check is running
        self._refresh_wanted = False
        self._auto_refresh = None        # GLib source of the periodic check
        self._active_names = []  # the names the running action is about
        self._btns = {}          # app name -> its action buttons (both views)
        self._bound = None       # which view is bound to the model (U2)
        # every card's / row's action button the same width, so they line up
        self._card_buttons = Gtk.SizeGroup(mode=Gtk.SizeGroupMode.HORIZONTAL)
        self._row_buttons = Gtk.SizeGroup(mode=Gtk.SizeGroupMode.HORIZONTAL)
        self._unbound = Gio.ListStore(item_type=App)   # what the hidden view shows
        self._pulse = None
        # the settings file; self.store below is the list of apps
        self.settings = Store(INFO, DEFAULTS)
        if migrate.gui_conf(self.settings):      # choices made before 2.9.0
            icon.apply(INFO, self.settings)
        geometry.restore(self, INFO)
        self.narrow = False

        self.store = Gio.ListStore(item_type=App)
        self.filtered = Gtk.FilterListModel(
            model=self.store, filter=Gtk.CustomFilter.new(self._match))
        # The store itself is kept in display order (populate, _resort). A
        # Gtk.SortListModel on top reported a one-row change as a change to
        # every row before it, and the views rebuilt all of those (U2).
        self.sorted = self.filtered

        # The header bar is the kit's (ui-rules 2 and 3): Catalogs at the
        # start; at the end the menu, Preferences, Refresh, then the output
        # toggle and Update All.
        self.jobs = JobArea(self.settings)
        self.btn_updateall = Gtk.Button(label="Update All")
        self.btn_updateall.add_css_class("suggested-action")
        self.btn_updateall.set_visible(False)
        self.btn_updateall.connect("clicked", self._on_update_all)
        doctor = Gio.SimpleAction.new("doctor", None)
        doctor.connect("activate", lambda *_: self._open_doctor())
        self.add_action(doctor)
        header = kit_header.build(
            self, INFO,
            main=("Catalogs — where apps come from",
                  ui_icon("folder-remote-symbolic", "folder-remote", "application-rss+xml"),
                  lambda: CatalogDialog(self).present(self)),
            on_refresh=lambda: self.refresh(check_only=True),
            on_preferences=lambda: PreferencesDialog(self).present(self),
            menu_actions=[("Check This Install", "win.doctor")],
            extra_end=[self.jobs.output_button, self.btn_updateall])
        self.title = header.kit_title
        self.btn_refresh = header.kit_refresh
        self.btn_refresh.set_tooltip_text("Refresh and check for updates")

        self.search = Gtk.SearchEntry(placeholder_text="Search apps…", hexpand=True)
        self.search.connect("search-changed", lambda *_: self._refilter())
        sbar = Gtk.SearchBar(search_mode_enabled=True, show_close_button=False)
        self.clamp_search = Adw.Clamp(child=self.search, maximum_size=780)
        sbar.set_child(self.clamp_search)
        sbar.connect_entry(self.search)

        self.f_status = Gtk.DropDown.new_from_strings(
            ["All apps", "Installed", "Updates", "Not installed"])
        self.f_status.connect("notify::selected", lambda *_: self._refilter())
        self.f_sort = Gtk.DropDown.new_from_strings(["Name", "Status", "Category"])
        self.f_sort.set_selected(1)
        self.f_sort.connect("notify::selected", lambda *_: self._resort())

        filters = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8,
                          margin_start=12, margin_end=12, margin_bottom=8)
        filters.append(self.f_status)
        filters.append(Gtk.Box(hexpand=True))
        self.sort_label = Gtk.Label(label="Sort")
        self.sort_label.add_css_class("dim-label")
        filters.append(self.sort_label)
        filters.append(self.f_sort)

        # Category chips rather than a dropdown: with dozens of tools the
        # categories ARE the navigation, and a chip row shows what exists
        # instead of hiding it behind a click.
        if hasattr(Adw, "WrapBox"):
            # packs chips at their natural width and wraps; FlowBox would force
            # equal-width columns and waste half the row
            self.chipbox = Adw.WrapBox(child_spacing=6, line_spacing=6,
                                       margin_start=12, margin_end=12,
                                       margin_bottom=10)
        else:
            self.chipbox = Gtk.FlowBox(
                selection_mode=Gtk.SelectionMode.NONE, homogeneous=False,
                row_spacing=6, column_spacing=6, min_children_per_line=1,
                max_children_per_line=12, margin_start=12, margin_end=12,
                margin_bottom=10)
        self.category = ""
        self._chips = []

        # ---- hero ----
        self.hero_icon = Gtk.Image(icon_name=ui_icon("view-grid-symbolic", "view-grid", "applications-other"), pixel_size=32)
        self.hero_icon.add_css_class("nova-hero-icon")
        self.hero_text = Gtk.Label(xalign=0, label="")
        self.hero_text.add_css_class("title-2")
        self.hero_sub = Gtk.Label(xalign=0, label="")
        self.hero_sub.add_css_class("nova-hero-lbl")
        col = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2, hexpand=True,
                      valign=Gtk.Align.CENTER)
        col.append(self.hero_text)
        col.append(self.hero_sub)
        self.hero_btn = Gtk.Button(label="Update All", valign=Gtk.Align.CENTER)
        self.hero_btn.add_css_class("suggested-action")
        self.hero_btn.add_css_class("pill")
        self.hero_btn.set_visible(False)
        self.hero_btn.connect("clicked", self._on_update_all)
        self.hero = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=16)
        self.hero.add_css_class("nova-hero")
        self.hero.append(self.hero_icon)
        self.hero.append(col)
        self.hero.append(self.hero_btn)

        self.gridbox = Gtk.FlowBox(
            selection_mode=Gtk.SelectionMode.NONE, homogeneous=True,
            min_children_per_line=1, max_children_per_line=8,
            row_spacing=12, column_spacing=12, valign=Gtk.Align.START)
        # bound in _bind_views: only the visible one (U2)
        self.gridbox.connect("child-activated",
                             lambda _fb, ch: self._open(ch.get_child().app))

        self.listbox = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
        self.listbox.add_css_class("boxed-list")
        self.listbox.connect("row-activated", self._on_row_activated)
        self.listbox.set_header_func(self._header)

        inner = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14,
                        margin_top=14, margin_bottom=18,
                        margin_start=12, margin_end=12)
        inner.append(self.hero)
        self.viewstack = Gtk.Stack()
        self.viewstack.add_named(self.listbox, "rows")
        self.viewstack.add_named(self.gridbox, "grid")
        inner.append(self.viewstack)
        scroller = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER,
                                      vexpand=True)
        # The grid wants room to add columns; the list wants a readable column.
        self.clamp = Adw.Clamp(child=inner, maximum_size=1800)
        scroller.set_child(self.clamp)

        self.stack = Gtk.Stack()
        self.stack.add_named(scroller, "list")
        self.stack.add_named(Adw.StatusPage(
            icon_name=ui_icon("system-search-symbolic", "system-search", "edit-find"), title="Nothing matches",
            description="Try a different search, or clear the filters"), "empty")
        empty = Adw.StatusPage(
            icon_name=ui_icon("folder-download-symbolic", "folder-download"),
            title="No apps yet",
            description="Catalogs are opt-in — nothing shows up until you add one.")
        empty_btn = Gtk.Button(label="Add a Catalog", halign=Gtk.Align.CENTER)
        empty_btn.add_css_class("suggested-action")
        empty_btn.add_css_class("pill")
        empty_btn.connect("clicked", lambda *_: CatalogDialog(self).present(self))
        empty.set_child(empty_btn)
        self.stack.add_named(empty, "none")

        # The thin bar is for a refresh; an install or update gets the kit's
        # job strip (the filling nova) above nova's output, as it is, in a
        # terminal-style pane. A refresh can come round every minute, and a
        # strip sliding in and out that often would be a nuisance.
        self.progress = Gtk.ProgressBar(visible=False)
        self._job_steps = {}     # app name -> [steps done, steps in all]
        self.toasts = Adw.ToastOverlay()
        body = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        body.append(self.progress)
        body.append(self.stack)
        body.append(self.jobs)
        self.toasts.set_child(body)

        tb = Adw.ToolbarView(content=self.toasts)
        tb.add_top_bar(header)
        tb.add_top_bar(sbar)
        self.clamp_filters = Adw.Clamp(child=filters, maximum_size=780)
        self.clamp_chips = Adw.Clamp(child=self.chipbox, maximum_size=780)
        tb.add_top_bar(self.clamp_filters)
        tb.add_top_bar(self.clamp_chips)
        self.set_content(tb)

        # Below this width the row decorations stop helping and start hiding the
        # name, so they go away and the row keeps only what it needs.
        bp = Adw.Breakpoint.new(Adw.BreakpointCondition.parse("max-width: 720px"))
        bp.connect("apply", lambda *_: self._set_narrow(True))
        bp.connect("unapply", lambda *_: self._set_narrow(False))
        self.add_breakpoint(bp)
        self._bind_views()
        # 4. a different icon theme can have different icons (U2)
        settings = Gtk.Settings.get_default()
        if settings is not None:
            settings.connect("notify::gtk-icon-theme-name", lambda *_: _icon_cache.clear())

        self.refresh()
        self.set_auto_refresh(refresh_minutes(self.settings))

    def _bind_views(self):
        """Only the visible view holds widgets (U2). Both used to be bound to
        the same model, so every card AND every row was built, and every icon
        drawn twice, for a view nobody could see."""
        want = "rows" if self.narrow else "grid"
        if self._bound == want:
            return
        # an empty model, not None: PyGObject will not pass a NULL widget func
        if want == "grid":
            self.listbox.bind_model(self._unbound, self._make_row)
            self.gridbox.bind_model(self.sorted, self._make_card)
        else:
            self.gridbox.bind_model(self._unbound, self._make_card)
            self.listbox.bind_model(self.sorted, self._make_row)
        self._bound = want

    def _set_narrow(self, narrow):
        self.narrow = narrow
        self._bind_views()
        self.sort_label.set_visible(not narrow)
        self.viewstack.set_visible_child_name("rows" if narrow else "grid")
        # the toolbar has to sit in the same column as the content, or the
        # search box floats in the middle of a three-column grid
        width = 780 if narrow else 1800
        for c in (self.clamp, self.clamp_search, self.clamp_filters,
                  self.clamp_chips):
            c.set_maximum_size(width)
        child = self.listbox.get_first_child()
        while child:
            for w in getattr(child, "optional", ()):
                w.set_visible(not narrow)
            child = child.get_next_sibling()

    def _all(self):
        return [self.store.get_item(i) for i in range(self.store.get_n_items())]

    def _on_update_all(self, *_):
        self.run_action("update", [a["name"] for a in self._all()
                                   if a["status"] == "update-available"])

    def _match(self, app, *_):
        term = self.search.get_text().strip().lower()
        if term and term not in app.haystack():
            return False
        sel = self.f_status.get_selected()
        if sel == 1 and not app.is_installed:
            return False
        if sel == 2 and app["status"] != "update-available":
            return False
        if sel == 3 and app.is_installed:
            return False
        if self.category and app["category"] != self.category:
            return False
        return True

    def _compare(self, a, b, *_):
        mode = self.f_sort.get_selected()
        if mode == 1:
            order = {"update-available": 0, "partial": 1, "installed": 2,
                     "not-installed": 3, "unreachable": 4}
            ka = (order.get(a["status"], 9), a["name"].lower())
            kb = (order.get(b["status"], 9), b["name"].lower())
        elif mode == 2:
            ka = (a["category"].lower() or "zzz", a["name"].lower())
            kb = (b["category"].lower() or "zzz", b["name"].lower())
        else:
            ka, kb = (a["name"].lower(),), (b["name"].lower(),)
        return -1 if ka < kb else (1 if ka > kb else 0)

    def _refilter(self):
        self.filtered.get_filter().changed(Gtk.FilterChange.DIFFERENT)
        self._update_empty()
        GLib.idle_add(self._set_narrow, self.narrow)

    def _resort(self):
        items = sorted(self._all(), key=functools.cmp_to_key(self._compare))
        self.store.splice(0, self.store.get_n_items(), items)
        self.listbox.invalidate_headers()

    def _update_empty(self):
        if self.store.get_n_items() == 0:
            self.stack.set_visible_child_name("none")
        else:
            self.stack.set_visible_child_name(
                "list" if self.sorted.get_n_items() else "empty")

    # ------------------------------------------------------------------
    # The app drawer.
    #
    # One presentation, not two. An earlier version grew a bespoke card grid
    # for wide windows and hand-built rows for narrow ones; both had to
    # re-implement spacing, ellipsizing and alignment that Adw.ActionRow
    # already gets right, and they drifted apart at every size. A single
    # boxed list inside a clamp is what GNOME itself does: it fills a narrow
    # window and centres in a wide one, so there is nothing to tune per size.
    # ------------------------------------------------------------------
    def _action_button(self, app, compact=False):
        """The one thing you can do to this app right now."""
        st = app["status"]
        btn = Gtk.Button(valign=Gtk.Align.CENTER, halign=Gtk.Align.END)
        if (st in ("update-available", "partial") or not app.is_installed):
            self._btns.setdefault(app["name"], []).append(btn)
        if st == "update-available":
            btn.set_label("Update")
            btn.add_css_class("suggested-action")
            btn.connect("clicked", lambda *_: self.run_action("update", [app["name"]]))
        elif st == "partial":
            btn.set_label("Complete")
            btn.add_css_class("suggested-action")
            btn.connect("clicked", lambda *_: self.run_action("install", [app["name"]]))
        elif not app.is_installed:
            btn.set_label("Install")
            btn.connect("clicked", lambda *_: self.run_action("install", [app["name"]]))
        else:
            if compact:
                btn.set_label("Details")
            else:
                btn.set_icon_name(ui_icon("go-next-symbolic", "go-next"))
            btn.add_css_class("flat")
            btn.connect("clicked", lambda *_: self._open(app))
        # what to go back to when a kept card's job is over (U1 + U2)
        btn.nova_label = btn.get_label()
        btn.nova_suggested = btn.has_css_class("suggested-action")
        if app["name"] in self._pending_names():
            self._mark_btn(btn, "Running…" if app["name"] in self._active_names else "Queued")
        return btn

    # A card is a fixed-width tile; the grid decides how many fit. Height comes
    # from the content, but every card has the same structure — icon line, two
    # lines of description, footer — so they line up without a hard-coded height
    # and without leaving dead space in the short ones.
    CARD_WIDTH = 280

    def _make_card(self, app):
        card = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10,
                       width_request=self.CARD_WIDTH)
        card.add_css_class("nova-card")

        head = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        head.append(tile(app, scale=self.get_scale_factor()))
        text = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=1,
                       hexpand=True, halign=Gtk.Align.FILL,
                       valign=Gtk.Align.CENTER)
        text.append(self._text(app["name"], css="nova-card-title"))
        text.append(self._text(app["category"] or app["comp"], css="nova-card-desc"))
        head.append(text)
        card.append(head)

        desc = self._text(app["desc"], css="nova-card-desc", wrap=True, lines=2)
        desc.set_vexpand(True)
        desc.set_valign(Gtk.Align.START)
        desc.set_halign(Gtk.Align.FILL)       # the card's width, not 22 characters
        card.append(desc)

        foot = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        badges = self._badges(app)
        badges.set_hexpand(True)
        badges.set_valign(Gtk.Align.END)
        foot.append(badges)
        # Pinned to the bottom edge, one width and one shape for every card:
        # centred, a card whose pills wrapped to a second line had its button
        # half a line lower than its neighbours, and a flat "Details" next to a
        # framed "Install" did not line up either.
        btn = self._action_button(app, compact=True)
        btn.set_valign(Gtk.Align.END)
        btn.remove_css_class("flat")
        self._card_buttons.add_widget(btn)
        foot.append(btn)
        card.append(foot)
        outer = Card(card)
        outer.app = app
        return outer

    @staticmethod
    def _text(text, css=None, wrap=False, lines=-1):
        # Ellipsizing only lowers a label's MINIMUM width; its natural width is
        # still the whole text, and a homogeneous FlowBox sizes every cell to
        # the widest natural child — so one long description made the grid one
        # card per line, however wide the window. Capping the natural width
        # keeps a card near CARD_WIDTH and lets the grid fit as many across as
        # the window allows.
        lbl = Gtk.Label(label=text or "", xalign=0.0,
                        halign=Gtk.Align.START, hexpand=True,
                        ellipsize=Pango.EllipsizeMode.END, max_width_chars=22)
        if wrap:
            lbl.set_wrap(True)
            lbl.set_wrap_mode(Pango.WrapMode.WORD_CHAR)
            lbl.set_lines(lines)
        if css:
            lbl.add_css_class(css)
        return lbl

    @staticmethod
    def _badges(app):
        # wraps, so three pills do not dictate the card's minimum width
        box = Adw.WrapBox(child_spacing=6, line_spacing=4, halign=Gtk.Align.START,
                          valign=Gtk.Align.CENTER) if hasattr(Adw, "WrapBox") else \
            Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6,
                    halign=Gtk.Align.START, valign=Gtk.Align.CENTER)
        for p in scope_pills(app):
            box.append(p)
        label, kind = STATUS.get(app["status"], ("", "dim"))
        if label:
            box.append(pill(label.upper(), kind))
        if app["pinned"]:
            box.append(pill("PINNED", "warn", "held at %s" % app["pinned"]))
        return box

    def _make_row(self, app):
        row = Adw.ActionRow(title=GLib.markup_escape_text(app["name"]),
                            activatable=True)
        row.set_subtitle(GLib.markup_escape_text(app["desc"] or app["comp"]))
        row.set_subtitle_lines(1)
        row.app = app
        row.add_prefix(tile(app, scale=self.get_scale_factor()))

        row.optional = []
        for p in scope_pills(app):
            row.add_suffix(p)
            row.optional.append(p)
        if app["pinned"]:
            p = pill("PINNED", "warn", "held at %s" % app["pinned"])
            row.add_suffix(p)
            row.optional.append(p)
        label, kind = STATUS.get(app["status"], ("", "dim"))
        if label:
            p = pill(label.upper(), kind)
            row.add_suffix(p)
            row.optional.append(p)
        ver = Gtk.Label(label=app["ver"], valign=Gtk.Align.CENTER)
        ver.add_css_class("numeric")
        ver.add_css_class("dim-label")
        row.add_suffix(ver)
        row.optional.append(ver)

        rbtn = self._action_button(app)
        self._row_buttons.add_widget(rbtn)        # one width, so the column lines up
        row.add_suffix(rbtn)
        for w in row.optional:
            w.set_visible(not self.narrow)
        return row

    SECTION = {"update-available": "Updates", "partial": "Finish installing",
               "installed": "Installed", "not-installed": "Discover",
               "unreachable": "Unreachable"}

    def _header(self, row, before):
        """Group the list so it reads as sections rather than one long scroll."""
        mode = self.f_sort.get_selected()
        if mode == 1:
            key = self.SECTION.get(row.app["status"], "Other")
            prev = self.SECTION.get(before.app["status"], "Other") if before else None
        elif mode == 2:
            key = row.app["category"] or "Uncategorised"
            prev = (before.app["category"] or "Uncategorised") if before else None
        else:
            row.set_header(None)
            return
        if key != prev:
            lbl = Gtk.Label(label=key.upper(), xalign=0)
            lbl.add_css_class("nova-section")
            row.set_header(lbl)
        else:
            row.set_header(None)

    def _resort_headers(self):
        self.listbox.invalidate_headers()

    def _on_row_activated(self, _lb, row):
        self._open(row.app)

    def _open(self, app):
        DetailDialog(self, app).present(self)

    def _open_doctor(self):
        DoctorDialog(self).present(self)

    def set_auto_refresh(self, minutes):
        """Check for updates every `minutes` while the window is open (0: never).

        The timer starts over from now, so a change never fires at once."""
        if self._auto_refresh is not None:
            GLib.source_remove(self._auto_refresh)
            self._auto_refresh = None
        if minutes > 0:
            self._auto_refresh = GLib.timeout_add_seconds(minutes * 60, self._auto_tick)

    def _auto_tick(self):
        # Never in the middle of something: an install, a queue, a refresh
        # already running. The next tick comes round soon enough.
        if not (self.busy or self.acting or self.queue or self.refreshing):
            self.refresh(check_only=True)
        return True

    def refresh(self, check_only=False):
        """Re-read the listing — once, after whatever is queued has run.

        Two steps (FIXPLAN-2.4 Q2): `list --no-sync` first, which only reads
        local files and takes well under a second, so the window shows what
        is installed at once; then `list --check`, which asks every remote,
        and whose answer is applied as a diff (U2) — only the cards whose
        status changed move. The Refresh button skips the first step."""
        if self.acting or self.queue:
            self._refresh_wanted = True
            return
        if self.refreshing:
            return
        self._refresh_wanted = False
        self.refreshing = True
        self.set_busy(True, "Checking for updates…")
        scale = self.get_scale_factor()

        def listing(flag):
            out, err = run_listing(self.nova, flag)
            rows = parse_porcelain(out)
            texs = {}
            for line, d in rows:
                own = app_icon_file(d)
                if own:
                    texs[line] = icon_texture(own, 46, scale)
            return rows, texs, err

        def worker():
            if not check_only:
                rows, texs, err = listing("--no-sync")
                if rows and not err:
                    GLib.idle_add(self.populate, rows, texs, True)
            rows, texs, err = listing("--check")
            GLib.idle_add(self._check_listed, rows, texs, err)

        threading.Thread(target=worker, daemon=True).start()

    def _check_listed(self, rows, texs, err):
        """The answer of `list --check`. A listing that FAILED is not an empty
        one: it used to reach populate() as zero rows, which emptied the
        window and said "Everything is up to date" over an error nobody saw.
        The last good rows stay, the error is shown, and what was queued
        behind the refresh runs. A listing that worked and is empty still
        empties the window."""
        if not err:
            return self.populate(rows, texs)
        self.refreshing = False
        self.set_busy(False, "")
        self.append_log("refresh failed: %s\n" % err)
        self.toast("Could not check for updates — showing the last result")
        n = self.store.get_n_items()
        self.title.set_subtitle("%d app%s · not checked" % (n, "" if n == 1 else "s"))
        if self.queue:
            self._next_job()
        return False

    def populate(self, rows, texs=None, partial=False):
        """Bring the store in line with a fresh listing, touching only what
        changed (U2). Rows whose porcelain line is the same keep their App
        object, so their cards and rows — icon, scroll position, a "Queued"
        label — survive; only the changed run in the middle is spliced."""
        texs = texs or {}
        rows = sorted(rows, key=functools.cmp_to_key(lambda x, y: self._compare(x[1], y[1])))
        # One small edit per difference: a row whose line is unchanged stays
        # put (its widget too), a row that moved is moved, a changed one is
        # replaced in place. A single wide splice would rebuild every card it
        # covered, and a sort by status moves rows on most refreshes.
        new_set = {line for line, _ in rows}
        for k in range(self.store.get_n_items() - 1, -1, -1):   # gone or changed: out first
            if self.store.get_item(k).line not in new_set:
                self.store.remove(k)
        i = 0
        for line, d in rows:
            n = self.store.get_n_items()
            cur = self.store.get_item(i) if i < n else None
            if cur is not None and cur.line == line:
                i += 1
                continue
            j = next((k for k in range(i + 1, n)
                      if self.store.get_item(k).line == line), None)
            if j is not None:
                obj = self.store.get_item(j)
                self.store.remove(j)
                self.store.insert(i, obj)
            else:
                self.store.insert(i, App(d, line, texs.get(line)))
            i += 1
        n = self.store.get_n_items()
        if n > i:
            self.store.splice(i, n - i, [])
        # drop buttons whose card or row is gone; a kept one whose job is over
        # (failed, so its row did not change) gets its own label back
        self._btns = {n: [b for b in bs if b.get_root() is not None]
                      for n, bs in self._btns.items()}
        pending = self._pending_names()
        for n, bs in self._btns.items():
            if n in pending:
                continue
            for b in bs:
                if not b.get_sensitive() and getattr(b, "nova_label", None):
                    b.set_label(b.nova_label)
                    b.set_sensitive(True)
                    if b.nova_suggested:
                        b.add_css_class("suggested-action")
        cats = {a["category"] for a in self._all() if a["category"]}
        updates = sum(1 for a in self._all() if a["status"] == "update-available")

        self._build_chips(sorted(cats))

        n = self.store.get_n_items()
        inst = sum(1 for a in self._all() if a.is_installed)
        self.btn_updateall.set_visible(updates > 0)
        self.hero_btn.set_visible(updates > 0)
        if updates:
            self.hero.remove_css_class("plain")
            self.hero_icon.set_from_icon_name(ui_icon("software-update-available-symbolic", "software-update-available", "system-software-update"))
            self.hero_text.set_label(
                "%d update%s ready" % (updates, "" if updates == 1 else "s"))
        else:
            self.hero.add_css_class("plain")
            self.hero_icon.set_from_icon_name(ui_icon("view-grid-symbolic", "view-grid", "applications-other"))
            self.hero_text.set_label(hero_idle_text(
                sum(1 for a in self._all() if a["status"] == "unreachable"), partial))
        self.hero_sub.set_label(
            "%d app%s available · %d installed" % (n, "" if n == 1 else "s", inst))
        self._refilter()
        self._set_narrow(self.narrow)
        if partial:              # the local half: the remotes are still being asked
            self.title.set_subtitle("Checking for updates…")
            return False
        self.refreshing = False
        self.set_busy(False, "")
        self.title.set_subtitle("%d app%s" % (n, "" if n == 1 else "s"))
        if self.queue:           # clicked while the listing was being checked
            self._next_job()
        return False

    def _build_chips(self, cats):
        for c in self._chips:
            parent = c.get_parent()          # FlowBox wraps each child; WrapBox does not
            self.chipbox.remove(parent if isinstance(parent, Gtk.FlowBoxChild) else c)
        self._chips = []
        counts = {}
        for a in self._all():
            counts[a["category"]] = counts.get(a["category"], 0) + 1
        first = None
        for label, value in [("All", "")] + [(c, c) for c in cats]:
            n = len(self._all()) if value == "" else counts.get(value, 0)
            btn = Gtk.ToggleButton(label="%s  %d" % (label, n))
            btn.add_css_class("nova-chip")
            if first is None:
                first = btn
            else:
                btn.set_group(first)
            btn.set_active(value == self.category)
            btn.connect("toggled", self._on_chip, value)
            self.chipbox.append(btn)
            self._chips.append(btn)

    def _on_chip(self, btn, value):
        if btn.get_active() and self.category != value:
            self.category = value
            self._refilter()

    def _confirm_root(self, verb, names, root_apps):
        """Installing an app that declares the system scope runs its installer
        as root. Say that, why, WHERE FROM, and what else comes along as root
        (FIXPLAN-2.4 M4) — while it is still a decision, not at the password
        prompt, which shows none of it. The extra apps come from
        `nova info --porcelain`, so they are looked up off the main thread."""
        self.title.set_subtitle("Checking what runs as root…")
        apps = [(a["name"], a["url"], a["origin"], a["root_known"], a["root_reason"])
                for a in root_apps]

        def worker():
            also = {}
            for name, *_ in apps:
                try:
                    out = subprocess.run([self.nova, "info", "--porcelain", "--", name],
                                         capture_output=True, text=True,
                                         stdin=subprocess.DEVNULL, timeout=120).stdout
                except Exception:  # noqa: BLE001
                    out = ""
                for line in out.splitlines():
                    if line.startswith("depends_installs_system="):
                        also[name] = line.split("=", 1)[1].split()
            GLib.idle_add(self._show_confirm_root, verb, names, apps, also)

        threading.Thread(target=worker, daemon=True).start()

    def _show_confirm_root(self, verb, names, apps, also):
        parts, unknown = [], []
        for name, url, origin, known, reason in apps:
            t = "<b>%s</b>\n%s\n<small>from %s%s</small>" % (
                esc(name),
                esc(reason or "installs files and services outside your home directory"),
                esc(url), (" (%s)" % esc(origin)) if origin else "")
            if also.get(name):
                t += "\n<small>also installs as root: %s</small>" % esc(", ".join(also[name]))
            if known == "0":
                t += "\n<small>root does not list this source yet</small>"
                unknown.append(url)
            parts.append(t)
        if unknown:
            # D4: root installs only sources it lists. Registering one is its
            # own step, and it names the URL — so is this button.
            tail = ("\n\nRoot installs only sources it has been told about. "
                    "Registering lets root install and update %s; you will be asked "
                    "to authenticate for that, and again for the install."
                    % ("it" if len(unknown) == 1 else "them"))
            go = ("register", "Register and Install")
        else:
            tail = "\n\nYou will be asked to authenticate."
            go = ("install", "Install")
        dlg = Adw.AlertDialog(heading="Install with root access?",
                              body="\n\n".join(parts) + tail)
        dlg.set_body_use_markup(True)
        dlg.add_response("cancel", "Cancel")
        dlg.add_response(*go)
        dlg.set_response_appearance(go[0], Adw.ResponseAppearance.SUGGESTED)
        dlg.set_default_response("cancel")
        dlg.set_close_response("cancel")

        def on_response(_d, r):
            if r == "register":
                self._register_then(unknown, verb, names)
            elif r == "install":
                self.run_action(verb, names, confirmed=True)
        dlg.connect("response", on_response)
        if not self.busy:
            n = self.store.get_n_items()
            self.title.set_subtitle("%d app%s" % (n, "" if n == 1 else "s"))
        dlg.present(self)
        return False

    def _register_then(self, urls, verb, names):
        """Register each source for root, then run the action — only when
        every registration went through. Both used to be queued at once, so
        a cancelled password prompt still left the install in the queue, and
        it ran for the part that needed no root."""
        state = {"left": len(urls), "ok": True}

        def after(rc):
            self._after_cli(rc)
            state["left"] -= 1
            if rc != 0:
                state["ok"] = False
            if state["left"]:
                return
            if state["ok"]:
                self.run_action(verb, names, confirmed=True)
            else:
                self.toast("Not registered for root, so %s was not %sed"
                           % (", ".join(names), verb.rstrip("e")))

        for u in urls:
            self._enqueue(dict(kind="cli", args=["add", "--system", "--", u], after=after),
                          "add")

    def _confirm_uninstall(self, names):
        """Removing a catalog asks first; removing an actual app did not —
        one click on a button next to the one you meant and the uninstaller
        had already run."""
        dlg = Adw.AlertDialog(
            heading="Uninstall %s?" % (esc(names[0]) if len(names) == 1
                                       else "%d apps" % len(names)),
            body="Its own uninstaller removes its files.")
        # Like Flatpak's uninstall: the data stays unless you say otherwise,
        # and the choice is made here, where you can see what you are removing.
        purge = Gtk.CheckButton(label="Also delete its data and settings",
                                halign=Gtk.Align.CENTER)
        purge.set_tooltip_text("What the app keeps in your home directory. "
                               "Left alone, reinstalling later picks up where you left off.")
        dlg.set_extra_child(purge)
        dlg.add_response("cancel", "Cancel")
        dlg.add_response("remove", "Uninstall")
        dlg.set_response_appearance("remove", Adw.ResponseAppearance.DESTRUCTIVE)
        dlg.set_default_response("cancel")
        dlg.set_close_response("cancel")
        dlg.connect("response", lambda _d, r: r == "remove"
                    and self.run_action("uninstall", names, confirmed=True,
                                        purge=purge.get_active()))
        dlg.present(self)

    def run_action(self, verb, names, confirmed=False, purge=False):
        if not names:
            return
        if verb == "uninstall" and not confirmed:
            self._confirm_uninstall(names)
            return
        if verb == "install" and not confirmed:
            wanted = set(names)
            root_apps = [a for a in self._all()
                         if a["name"] in wanted and a.needs_root]
            if root_apps:
                self._confirm_root(verb, names, root_apps)
                return
        self._mark_queued(names)     # _next_job relabels them "Running…" if they start now
        self._enqueue(dict(kind="action", verb=verb, names=list(names), purge=purge),
                      "%s %s" % (verb, ", ".join(names)))

    def run_catalog(self, args, dialog):
        """Catalog changes alter where every app comes from, so the whole
        listing is rebuilt afterwards."""
        self._enqueue(dict(kind="cli", args=list(args),
                           after=lambda rc: self._after_catalog(rc, dialog)),
                      " ".join(args[:2]))

    def run_cli(self, args):
        """Any other state-changing CLI call — pin, unpin — same treatment."""
        self._enqueue(dict(kind="cli", args=list(args), after=self._after_cli),
                      args[0])

    # ---- the job queue (U1) -------------------------------------------
    def _enqueue(self, job, what):
        self.queue.append(job)
        if self.acting or self.refreshing:
            self.toast("Queued: %s" % what)
            return
        self._next_job()

    def _next_job(self):
        if self.acting or self.refreshing:
            return False
        if not self.queue:
            self._active_names = []
            self.set_busy(False, "")
            if self._refresh_wanted:
                self.refresh()   # once, after the whole batch
            return False
        job = self.queue.pop(0)
        if job["kind"] == "action":
            verb, purge, names = job["verb"], job["purge"], list(job["names"])
            # Fold the queued jobs of the same kind into one call: one lock,
            # one root confirmation already given, and one password prompt —
            # dispatch hands every system half to a single as_root.
            while (self.queue and self.queue[0]["kind"] == "action"
                   and self.queue[0]["verb"] == verb and self.queue[0]["purge"] == purge):
                names += [n for n in self.queue.pop(0)["names"] if n not in names]
            self._active_names = names
            self._mark_queued(names, "Running…")
            # "--": a name is data from a catalog and must never read as an option.
            # A repo called --all.git used to make Install run `nova install --all`.
            argv = [self.nova, verb] + (["--purge"] if purge else []) + ["--"] + names
            label = "%s %s…" % (verb.capitalize(), ", ".join(names))
            after = (lambda rc, v=verb: self.toast(
                "%s finished" % v.capitalize() if rc == 0
                else "%s failed — see the output" % v.capitalize()))
        else:
            self._active_names = []
            argv = [self.nova] + job["args"]
            label = "Working…"
            after = job["after"]
        self.acting = True
        self.set_busy(True, label)
        self._job_start(label, self._active_names)
        self._spawn(argv, lambda rc: self._job_done(rc, after))
        return False

    # ---- the nova that fills while a job runs ---------------------------
    # One line of nova's output per finished half of an app: "<name>
    # installed (user, 1.2.0)", "<name> updated to …", "<name> is up to
    # date", "skipping <name> …", "<name>: the update step failed …".
    JOB_DONE = re.compile(
        r"(?:^|\s)(?:skipping (?P<skip>\S+)"
        r"|(?P<name>\S+?)(?: (?:installed|updated|uninstalled|is up to date)\b"
        r"|: the \w+ step failed))")

    def _job_start(self, label, names):
        by_name = {a["name"]: a for a in self._all()}
        self._job_steps = {
            n: [0, max(1, len(by_name[n].scope_list)) if n in by_name else 1]
            for n in names}
        # a step per scope of each app; a nova command has nothing to count
        self.jobs.start(label, sum(t for _d, t in self._job_steps.values()))
        self._job_show()

    def _job_show(self):
        steps = self._job_steps
        if not steps:
            self.jobs.sub.set_label("see the output below")
            return
        apps = sum(1 for d, t in steps.values() if d >= t)
        self.jobs.sub.set_label(
            "%d of %d app%s done" % (apps, len(steps), "" if len(steps) == 1 else "s"))

    def _job_line(self, line):
        m = self.JOB_DONE.search(line)
        name = m and (m.group("skip") or m.group("name"))
        step = self._job_steps.get(name)
        if step and step[0] < step[1]:
            step[0] += 1
            self.jobs.step()
            self._job_show()

    def _job_end(self, rc):
        self._job_steps = {}
        self.jobs.finish(rc == 0)

    def _job_done(self, rc, after):
        self.acting = False
        self._job_end(rc)
        after(rc)
        self._refresh_wanted = True
        return self._next_job()

    def _pending_names(self):
        names = set(self._active_names)
        for j in self.queue:
            if j["kind"] == "action":
                names.update(j["names"])
        return names

    @staticmethod
    def _mark_btn(btn, label):
        btn.set_label(label)
        btn.remove_css_class("suggested-action")
        btn.set_sensitive(False)

    def _mark_queued(self, names, label="Queued"):
        """A click has to visibly do something, even when it only queues."""
        for n in names:
            for btn in self._btns.get(n, ()):
                self._mark_btn(btn, label)

    def _spawn(self, cmd, done):
        """Run a nova command, streaming its output into the log pane.

        One copy of this. There used to be three, and they had already drifted:
        only one closed stdin, so depending on which button you pressed, nova's
        as_root saw a tty, chose sudo, and prompted for a password in whatever
        terminal nova-gui was launched from while the window sat there looking
        hung. With no stdin it uses pkexec, which has a dialog."""

        def worker():
            GLib.idle_add(self.append_log,
                          "\n$ %s\n" % " ".join(shlex.quote(c) for c in cmd))
            rc = 1
            try:
                proc = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT, text=True,
                                        stdin=subprocess.DEVNULL)
                for line in proc.stdout:
                    GLib.idle_add(self.append_log, line)
                rc = proc.wait()
            except Exception as e:  # noqa: BLE001
                GLib.idle_add(self.append_log, "%s\n" % e)
            GLib.idle_add(done, rc)

        threading.Thread(target=worker, daemon=True).start()

    # the refresh after these runs once the queue is empty (_job_done)
    def _after_cli(self, rc):
        self.toast("Done" if rc == 0 else "Failed — see the output")

    def _after_catalog(self, rc, dialog):
        self.toast("Catalogs updated" if rc == 0 else "Catalog change failed")
        if dialog is not None:
            dialog.reload()

    def set_busy(self, busy, msg):
        self.busy = busy
        self.progress.set_visible(busy and not self.acting)   # a job has the nova
        if busy and self._pulse is None:
            self._pulse = GLib.timeout_add(120, self._do_pulse)
        elif not busy and self._pulse is not None:
            GLib.source_remove(self._pulse)
            self._pulse = None
        for w in (self.btn_refresh, self.btn_updateall):
            w.set_sensitive(not busy)
        if msg:
            self.title.set_subtitle(msg)

    def _do_pulse(self):
        self.progress.pulse()
        if not self.busy:
            self._pulse = None
            return False
        return True

    def append_log(self, text):
        if self._job_steps:
            for line in text.splitlines():
                self._job_line(line)
        self.jobs.log(text)
        return False

    def toast(self, text):
        self.toasts.add_toast(Adw.Toast.new(text))


class Application(Adw.Application):
    def __init__(self):
        super().__init__(application_id=APP_ID)

    def do_startup(self):
        Adw.Application.do_startup(self)
        provider = Gtk.CssProvider()
        provider.load_from_data(CSS)
        Gtk.StyleContext.add_provider_for_display(
            Gdk.Display.get_default(), provider,
            Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

    def do_activate(self):
        win = self.get_active_window()
        if not win:
            nova = find_nova()
            if not nova:
                dlg = Adw.AlertDialog(
                    heading="nova not found",
                    body="Install it first:\ncurl -fsSL https://raw.githubusercontent.com/"
                         "schlingel-bernd/nova-updater/main/get-nova.sh | bash")
                dlg.add_response("close", "Close")
                tmp = Adw.ApplicationWindow(application=self)
                dlg.connect("response", lambda *_: self.quit())
                dlg.present(tmp)
                return
            win = Window(self, nova)
        win.present()


def main():
    import signal
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    return Application().run(None)

