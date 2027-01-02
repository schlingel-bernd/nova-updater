"""Nova Apps — browse, install and update apps from your nova catalogs.

An explorer, not a checklist. The list is expected to grow into hundreds of
small tools, so everything here is built around finding one: live search,
category and status filters, sorting, and a detail view per app showing its
screenshots, dependencies, and exactly what it installs.

All data comes from the CLI (`nova list --porcelain`, `nova info --porcelain`),
which stays the single source of truth. Images are read from the app's own
cloned repo, so nothing here fetches from the network.
"""
import json
import os
import re
import shlex
import shutil
import struct
import subprocess
import sys
import threading
import time
import unicodedata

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

from .. import APP_ID, INFO, ORG, migrate  # noqa: E402
from ..kit import geometry, icon  # noqa: E402
from ..kit import header as kit_header  # noqa: E402
from ..kit.prefs import Preferences  # noqa: E402
from ..kit.progress import JobArea  # noqa: E402
from ..kit.settings import Store  # noqa: E402

# Nova Apps' own settings, with their defaults; the kit adds its "kit.*" keys
# (icon, output pane). They are in ~/.config/nova-updater/settings.json.
# nova's settings (auto-deps) stay with nova, read and written through
# `nova config`.
DEFAULTS = {"refresh_minutes": 0, "sort": "auto"}

# Adw.ActionRow titles and subtitles, and Adw.PreferencesGroup descriptions,
# are Pango markup by default. Every one of these strings comes out of an app's
# nova.manifest, so a description containing a bare & rendered the row empty
# and a crafted manifest could inject markup into the row that explains why an
# app wants root.
esc = GLib.markup_escape_text


# How often an open Nova Apps checks for updates by itself, in minutes; 0 is
# never. A check asks every app's repository (`nova list --check`), which takes
# seconds and costs each host a request, so the shortest interval is a minute.
REFRESH_CHOICES = [(0, "When opened, and on Refresh"), (1, "Every minute"),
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

/* the list of apps */
.nova-side { background: @sidebar_bg_color; color: @sidebar_fg_color; }
.nova-side list { background: none; }
.nova-side row { border-radius: 9px; margin: 1px 0; padding: 7px 9px; }
.nova-side row:selected { background: alpha(@sidebar_fg_color, .13); }
.nova-name { font-weight: 700; }
.nova-sub { font-size: .9em; opacity: .72; }
.nova-label { font-size: .86em; font-weight: 700; opacity: .72; margin: 14px 10px 5px 10px; }
.nova-section { font-weight: 700; opacity: .72; margin: 10px 2px 2px 2px; }
.nova-count { border-radius: 999px; padding: 0 8px; font-size: .82em; font-weight: 700;
              background: alpha(@accent_bg_color, .30); color: @accent_color; }
.nova-new { color: @accent_color; opacity: 1; font-weight: 700; }
.nova-arrow { min-width: 40px; min-height: 40px; }

/* an app's page */
.nova-title { font-size: 1.62em; font-weight: 800; }
.nova-head { font-size: 1.14em; font-weight: 700; }
.nova-installed { border-radius: 7px; padding: 4px 10px; font-size: .86em; font-weight: 700;
                  background: alpha(@success_color, .18); color: @success_color; }
.nova-tint { background: alpha(@accent_bg_color, .28); color: @accent_color; font-weight: 700; }
.nova-hit { background: alpha(@accent_bg_color, .16); box-shadow: inset 3px 0 @accent_color; }
.nova-line { padding: 8px 14px; }
.nova-heading { padding: 6px 8px; margin-top: 8px; }
flowboxchild.nova-card { border-radius: 14px; padding: 0; }
.nova-review { margin: 0 14px 14px 14px; padding: 14px; border-radius: 10px;
               background: @window_bg_color; border: 1px solid alpha(@window_fg_color, .16); }
.nova-review.top { margin: 0; background: alpha(@window_fg_color, .05); }
.nova-tile.nova-bigtile { border-radius: 18px; min-width: 68px; min-height: 68px; }
.nova-tile.nova-smalltile { border-radius: 10px; min-width: 34px; min-height: 34px; }
.nova-shot { border-radius: 10px; }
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
    plain = esc(_MD_IMG.sub("", s))
    out = []
    # code spans are what they are: a ** inside one is two stars
    for i, part in enumerate(_MD_CODE.split(plain)):
        if i % 2:
            out.append("<tt>%s</tt>" % part)
            continue
        part = _MD_BOLD.sub(r"<b>\1</b>", part)
        part = _MD_ITAL.sub(r"<i>\1</i>", part)
        out.append(_MD_LINK.sub(r"<u>\1</u>", part))
    s = "".join(out)
    try:                        # markers that cross give tags that cross
        Pango.parse_markup(s, -1, "\0")
    except GLib.Error:
        return plain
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


def image_size(path):
    """(width, height) of a PNG, JPEG or WebP from its first bytes, or None.
    Read here, before any decoder sees the file: gdk-pixbuf starts a sandboxed
    loader even to ask, and says nothing where that cannot run."""
    with open(path, "rb") as f:
        head = f.read(30)
        if head[:8] == b"\x89PNG\r\n\x1a\n" and head[12:16] == b"IHDR":
            return struct.unpack(">II", head[16:24])
        if head[:4] == b"RIFF" and head[8:12] == b"WEBP":
            kind = head[12:16]
            if kind == b"VP8X":
                return (1 + int.from_bytes(head[24:27], "little"), 1 + int.from_bytes(head[27:30], "little"))
            if kind == b"VP8 ":
                w, h = struct.unpack("<HH", head[26:30])
                return w & 0x3FFF, h & 0x3FFF
            if kind == b"VP8L":
                bits = int.from_bytes(head[21:25], "little")
                return 1 + (bits & 0x3FFF), 1 + (bits >> 14 & 0x3FFF)
            return None
        if head[:2] != b"\xff\xd8":
            return None
        f.seek(2)
        while True:                             # JPEG: segment by segment to the frame header
            mark = f.read(4)
            if len(mark) < 4 or mark[0] != 0xFF:
                return None
            if 0xC0 <= mark[1] <= 0xCF and mark[1] not in (0xC4, 0xC8, 0xCC):
                h, w = struct.unpack(">xHH", f.read(5))
                return w, h
            f.seek(max(0, struct.unpack(">H", mark[2:])[0] - 2), 1)


def shot_file(repo_dir, rel):
    p = repo_path(repo_dir, rel)
    if not p or not p.lower().endswith(SHOT_TYPES) or not os.path.isfile(p):
        return None
    try:
        if os.path.getsize(p) > SHOT_MAX_BYTES:
            return None
        size = image_size(p)
    except (OSError, struct.error):
        return None
    if size is None:
        return None
    w, h = size
    if not (0 < w <= SHOT_MAX_PX and 0 < h <= SHOT_MAX_PX):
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
    if t is None and key not in _tex_cache:
        try:
            pb = GdkPixbuf.Pixbuf.new_from_file_at_scale(path, px * scale, px * scale, True)
            fmt = (Gdk.MemoryFormat.R8G8B8A8 if pb.get_has_alpha()
                   else Gdk.MemoryFormat.R8G8B8)
            t = Gdk.MemoryTexture.new(pb.get_width(), pb.get_height(), fmt,
                                      pb.read_pixel_bytes(), pb.get_rowstride())
        except (GLib.Error, TypeError, ValueError):
            t = None            # no loader for SVG, say: remembered too, trying takes as long as loading
        _tex_cache[key] = t
    return t


def tile(app, big=False, scale=1, small=False):
    """The app's own icon when it ships one; otherwise a tinted rounded tile
    with a themed glyph centred inside it. Both in the same tile, so every
    app's icon has the same shape and sits in the same place (U2).

    Each app owns its icon (ICON= in its manifest, the file in its repo); nova
    only shows it, rendered at the device scale so an SVG stays crisp."""
    px = 68 if big else 34 if small else 46
    size = "nova-bigtile" if big else "nova-smalltile" if small else None
    tex = None
    if tex is None:
        own = app_icon_file(app)
        if own:
            # GTK draws an SVG itself where gdk-pixbuf has no loader for it
            tex = icon_texture(own, px, scale) or Gtk.IconPaintable.new_for_file(
                Gio.File.new_for_path(own), px, scale)
    if tex is not None:
        img = Gtk.Image.new_from_paintable(tex)
        img.set_pixel_size(px)
        img.set_halign(Gtk.Align.CENTER)
        img.set_valign(Gtk.Align.CENTER)
        box = Gtk.Box()
        box.append(img)
        box.add_css_class("nova-tile")
        if size:
            box.add_css_class(size)
        box.set_overflow(Gtk.Overflow.HIDDEN)      # the tile's rounded corners
        box.set_halign(Gtk.Align.START)
        box.set_valign(Gtk.Align.CENTER)
        box.set_hexpand(False)
        return box

    # The image needs to expand and centre itself: a plain Gtk.Box lays its
    # child out at the start, so the icon sits in the corner of the tile and
    # reads as a broken glyph rather than an icon.
    img = Gtk.Image(icon_name=icon_for(app), pixel_size=36 if big else 20 if small else 26)
    img.set_halign(Gtk.Align.CENTER)
    img.set_valign(Gtk.Align.CENTER)
    img.set_hexpand(True)
    img.set_vexpand(True)
    box = Gtk.Box()
    box.append(img)
    box.add_css_class("nova-tile")
    if size:
        box.add_css_class(size)
    box.add_css_class(tint_for(app))
    box.set_halign(Gtk.Align.START)
    box.set_valign(Gtk.Align.CENTER)
    box.set_hexpand(False)
    return box


class CardLayout(Gtk.LayoutManager):
    """Lays out the one child of a card, and reports its minimum width as its
    natural width. The grid decides from the natural width how many cards fit
    beside each other, and that of a card is its longest text: one long
    description, and there was one card per line at any window size.

    A layout, not a widget of its own: an older PyGObject (Ubuntu 24.04) does
    not let a widget written in Python release its child, and crashes."""
    __gtype_name__ = "NovaCardLayout"

    def do_get_request_mode(self, _widget):
        return Gtk.SizeRequestMode.HEIGHT_FOR_WIDTH      # the description wraps

    def do_measure(self, widget, orientation, for_size):
        mn, nat, mb, nb = widget.get_first_child().measure(orientation, for_size)
        return mn, mn if orientation == Gtk.Orientation.HORIZONTAL else nat, mb, nb

    def do_allocate(self, widget, width, height, baseline):
        widget.get_first_child().allocate(width, height, baseline, None)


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


def words(text):
    """Text as search compares it: lower case, accents and punctuation gone."""
    t = unicodedata.normalize("NFKD", text or "").casefold()
    return " ".join(re.findall(r"[^\W_]+", "".join(c for c in t if not unicodedata.combining(c))))


def search_match(term, names, text):
    """Does an app match what was typed? `names` are its name and tags, `text`
    everything else. People type "Nova Fox", "novafox" and "nova-fox" for the
    same app, so a name also matches with its word breaks ignored; otherwise
    every typed word has to occur somewhere. Up to three letters only at the
    start of a word: "tor" is Tor, and not every monitor and directory."""
    want = words(term)
    if not want:
        return not (term or "").strip()
    joined = want.replace(" ", "")
    hay = " " + " ".join([words(n) for n in names] + [words(text)])
    if len(joined) > 3 and any(joined in words(n).replace(" ", "") for n in names):
        return True
    return all((w if len(w) > 3 else " " + w) in hay for w in want.split())


def publisher(url):
    """The account an app's repository belongs to, from its address."""
    parts = [x for x in re.split(r"[/:]", re.sub(r"^[a-z+]+://", "", url or "")) if x]
    return parts[-2] if len(parts) >= 3 else ""


def read_auto_deps(nova, keys, run=subprocess.run):
    """nova's auto-deps setting -> (value, error). A value only when nova
    exited 0 and answered with one of the known ones."""
    try:
        p = run([nova, "config", "auto-deps"], capture_output=True, text=True,
                stdin=subprocess.DEVNULL, timeout=30)
    except Exception as e:  # noqa: BLE001
        return None, str(e) or e.__class__.__name__
    v = (p.stdout or "").strip()
    if p.returncode != 0 or v not in keys:
        last = (p.stderr or "").strip().splitlines()
        return None, last[-1] if last else "nova gave no usable answer"
    return v, None


def write_auto_deps(nova, key, keys, run=subprocess.run):
    """Set auto-deps, then read it back -> (value now in force or None, error)."""
    try:
        p = run([nova, "config", "auto-deps", key], capture_output=True, text=True,
                stdin=subprocess.DEVNULL, timeout=30)
        last = (p.stderr or p.stdout or "").strip().splitlines()
        err = None if p.returncode == 0 else (last[-1] if last else "nova exited with %d" % p.returncode)
    except Exception as e:  # noqa: BLE001
        err = str(e) or e.__class__.__name__
    now, rerr = read_auto_deps(nova, keys, run)
    if err is None and now != key:
        err = rerr or "nova still says %s" % now
    return now, err


def read_catalogs(nova, run=subprocess.run):
    """`nova catalog list` -> ([(name, url, count, description, who
    registered it: "user", "system" or both)], error)."""
    try:
        p = run([nova, "catalog", "list", "--porcelain"], capture_output=True, text=True,
                stdin=subprocess.DEVNULL, timeout=60)
    except Exception as e:  # noqa: BLE001
        return [], str(e) or e.__class__.__name__
    if p.returncode != 0:
        last = (p.stderr or "").strip().splitlines()
        return [], last[-1] if last else "nova exited with %d" % p.returncode
    rows = []
    for line in (p.stdout or "").splitlines():
        f = line.split("\t")
        if len(f) >= 2:
            rows.append((f[0], f[1], f[2] if len(f) > 2 else "?", f[3] if len(f) > 3 else "",
                         f[4] if len(f) > 4 else "user"))
    return rows, None


def catalog_removal(url, who):
    """The command that removes a catalog: your entry, or root's when that is
    the only one. nova then says what is left."""
    return ["catalog", "remove"] + ([] if "user" in who.split() else ["--system"]) + ["--", url]


def pin_commands(name, ref, installed, pinned="", pinned_system="", scopes=""):
    """The commands that pin an app to ref (unpin: ""). Each part follows its
    own list: a pin of yours does not hold the root part. Not installed yet:
    your list, unless the app has only a root part (scopes)."""
    parts = installed.split() or (["system"] if scopes.split() == ["system"] else ["user"])
    if not ref:
        return ([["unpin", "--", name]] if pinned or not pinned_system else []) + (
            [["unpin", "--system", "--", name]] if pinned_system else [])
    return ([["pin", "--", name, ref]] if "user" in parts else []) + (
        [["pin", "--system", "--", name, ref]] if "system" in parts else [])


def pinned_text(pinned, pinned_system, installed):
    """What the app's page says about its pins; "" when it has none."""
    both = len(installed.split()) > 1
    if "system" not in installed.split():
        pinned_system = ""
    if not (pinned or pinned_system):
        return ""
    if not both or pinned == pinned_system:
        return "held at %s" % (pinned_system or pinned)
    return "your part %s, root's part %s" % tuple(
        "held at %s" % p if p else "follows its releases" for p in (pinned, pinned_system))


# How a name reads as a title when the app's manifest has none (TITLE=)
TITLE_WORDS = {"gnome": "GNOME", "vpn": "VPN", "cli": "CLI", "ssh": "SSH", "ng": "NG", "dns": "DNS",
               "killswitch": "Kill Switch", "myst": "Mysterium", "9proxy": "9Proxy"}


def title_from(name):
    if name == "nova-updater":
        return "Nova Apps"
    words_ = re.sub(r"^nova-plugin-", "", name).replace("_", "-").split("-")
    return " ".join(TITLE_WORDS.get(w, w[:1].upper() + w[1:]) for w in words_ if w) or name


def scope_text(scopes):
    """Where an app goes, in words: scopes as `nova list` names them."""
    return {("user",): "My account", ("system",): "System",
            ("system", "user"): "My account + system"}.get(tuple(sorted(scopes)), "")


def addons_title(addons):
    """Add-ons that all give their app a way out are its providers."""
    return "Providers" if addons and all("provider" in a["tags"].split() for a in addons) else "Add-ons"


ACTIVITY_FILE = os.path.join(GLib.get_user_data_dir(), "nova-updater", "activity")
VERBS = {"install": ("Installed", "install"), "update": ("Updated", "update"), "uninstall": ("Uninstalled", "uninstall")}


def read_activity(path, limit=100):
    """nova's record of what was done, newest first: [dict]. Lines that are
    not one (a newer nova's, a torn one) are left out."""
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            lines = f.read().splitlines()
    except OSError:
        return []
    out = []
    for line in reversed(lines):
        p = (line.split("\t") + [""] * 7)[:7]
        if not p[0].isdigit() or p[1] not in VERBS or p[3] not in ("ok", "failed"):
            continue
        out.append(dict(time=int(p[0]), verb=p[1], name=p[2], ok=p[3] == "ok", ver=p[4],
                        timer=p[5] == "timer", reason=p[6]))
        if len(out) == limit:
            break
    return out


def last_change(app):
    """When this app was last installed or updated: the time of the note nova
    keeps in its clone. For what was done before nova wrote Activity (3.4.0)."""
    try:
        return os.stat(os.path.join(app["repo_dir"], ".nova-installed")).st_mtime if app["repo_dir"] else 0
    except OSError:
        return 0


def activity_line(e, title):
    done, verb = VERBS[e["verb"]]
    if not e["ok"]:
        return "Could not %s %s" % (verb, title)
    return "%s %s%s" % (done, title, " to %s" % e["ver"] if e["verb"] == "update" and e["ver"] else
                        " %s" % e["ver"] if e["verb"] == "install" and e["ver"] else "")


def when_text(then, now=None):
    now = time.time() if now is None else now
    t, n = time.localtime(then), time.localtime(now)
    clock = time.strftime("%H:%M", t)
    if t[:3] == n[:3]:
        return "Today, " + clock
    if t[:3] == time.localtime(now - 86400)[:3]:
        return "Yesterday, " + clock
    if t[:3] == time.localtime(now + 86400)[:3]:
        return "Tomorrow, " + clock
    return time.strftime("%-d %b" if t.tm_year == n.tm_year else "%-d %b %Y", t) + ", " + clock


TIMER = "nova-updater.timer"
LOOKED_FILE = os.path.join(GLib.get_user_data_dir(), "nova-updater", "looked")
TIMER_ON = os.path.join(GLib.get_user_config_dir(), "systemd", "user", "timers.target.wants", TIMER)
LOOKED_DAYS = 3         # nova's OUTAGE_DAYS


def last_looked(path=None, now=None):
    """When an update last looked at everything, by nova's own record; 0 when
    that is not known. systemd forgets a timer's last run with the session."""
    try:
        with open(path or LOOKED_FILE, encoding="ascii") as f:
            t = int(f.read(32))
    except (OSError, ValueError):
        return 0
    return t if 0 < t <= (time.time() if now is None else now) else 0


def not_looked_text(looked, timer_on, now=None):
    """What the Updates page says when the background updates are switched on
    and have not run for days. A timer that stands still cannot say it."""
    days = int(((time.time() if now is None else now) - looked) // 86400)
    if not (looked and timer_on and days >= LOOKED_DAYS):
        return ""
    return "The last update in the background was %d days ago" % days


def read_timer(run=subprocess.run):
    """The background updates of this account: (state, last run, next run,
    did the last one work, does the timer stand still). state is "enabled", "disabled", or "" where there
    is no such timer or systemd does not answer; times are 0 when unknown."""
    def ask(*args):
        try:
            p = run(["systemctl", "--user", *args], capture_output=True, text=True,
                    stdin=subprocess.DEVNULL, timeout=20)
            return p.stdout if p.returncode == 0 else ""
        except Exception:  # noqa: BLE001
            return ""
    state = ask("show", TIMER, "-p", "UnitFileState", "--value").strip()
    if state not in ("enabled", "disabled"):
        return "", 0, 0, True, False
    try:
        t = json.loads(ask("list-timers", "--all", "--output=json", TIMER))[0]
        last, nxt = (int(t.get(k) or 0) / 1000000 for k in ("last", "next"))
    except (ValueError, LookupError, TypeError, AttributeError):    # systemd before 249 has no JSON here
        last, nxt = 0, 0
    result = ask("show", "nova-updater.service", "-p", "Result", "--value").strip()
    # no next run is also what systemd says while one is running
    still = state == "enabled" and ask("show", TIMER, "-p", "SubState", "--value").strip() in ("elapsed", "dead", "failed")
    return state, last or last_looked(), nxt if state == "enabled" else 0, result in ("", "success"), still


def timer_text(state, last, nxt, worked, still=False):
    if not state:
        return "Not available: nova's timer is not installed for this account, or systemd did not answer"
    said = []
    if last:
        said.append("last run: %s%s" % (when_text(last), "" if worked else ", failed (see Activity)"))
    if state == "enabled" and nxt:
        said.append("next: about %s" % when_text(nxt))
    elif still:
        said.append("no next run is planned: switch this off and on again")
    text = " · ".join(said)
    return text[:1].upper() + text[1:] or ("Every 6 hours" if state == "enabled" else "Off")


def category_label(raw):
    """A category as it is shown: its first letter upper case, spaces tidied."""
    t = " ".join((raw or "").split())
    return t[:1].upper() + t[1:] or "Other"


def update_label(ticked, total):
    """What the update button says: "All" only when it means all."""
    return "Update All" if ticked == total else "Update %d Selected" % ticked


def root_plan(info_porcelain):
    """From `nova info --porcelain`: (apps that also install as root,
    {scope: (commit, release)} of what each part would be installed at)."""
    also, target, ref, come = [], {}, {}, {}
    for line in info_porcelain.splitlines():
        k, _, v = line.partition("=")
        if k == "depends_installs_system":
            also = v.split()
        elif k in ("target_user", "target_system") and re.fullmatch(r"[0-9a-f]{40,64}", v):
            target[k[7:]] = v
        elif k in ("target_ref_user", "target_ref_system"):
            ref[k[11:]] = v
        elif k == "depends_target_system":
            come = dict(x.split("=", 1) for x in v.split() if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*=[0-9a-f]{40,64}", x))
    plan = {sc: (sha, ref.get(sc, "")) for sc, sha in target.items()}
    if come:
        plan["also"] = come
    return also, plan


def not_looked_up(names, also, shown):
    """The apps root would install without anybody having seen which release:
    the ones asked for, and the ones that come along."""
    return sorted({n for n in names if "system" not in shown.get(n, {})}
                  | {d for n in names for d in also.get(n, ()) if d not in shown.get(n, {}).get("also", {})})


def also_expected(shown):
    """The apps that come along as root, as entries of their own for --expect."""
    return {n: {"system": (sha, "")} for plan in shown.values() for n, sha in plan.get("also", {}).items()}


def expect_args(shown):
    """{app: {scope: (commit, release)}} -> the values of nova's --expect."""
    return ["%s:%s=%s" % (name, sc, rel[0])
            for name, scopes in sorted(shown.items()) for sc, rel in sorted(scopes.items())
            if sc in ("user", "system") and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name)]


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
        return "Finish Install"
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
            pinned=f(13), icon=f(14), origin=f(15), root_known=f(16),
            title=f(17), host=f(18), desktop_id=f(19))))
    return rows


# Where a launcher may come from: the places nova apps install desktop entries
# to, in the user scope and the system scope. A desktop entry named in a
# catalog's manifest and lying anywhere else is not opened.
LAUNCHER_DIRS = (os.path.join(GLib.get_user_data_dir(), "applications"),
                 "/usr/local/share/applications")
DESKTOP_ID_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_-]*(\.[A-Za-z_][A-Za-z0-9_-]*)+$")


def app_launcher(app, desktop_id="", entries=None):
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
        cands = [i for i in (Gio.AppInfo.get_all() if entries is None else entries)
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

    @property
    def title(self):
        return self["title"] or title_from(self["name"])

    def matches(self, term):
        return search_match(term, [self.title, self["name"]] + self["tags"].split(),
                            " ".join((self["desc"], self["category"], self["comp"],
                                      publisher(self["url"]))))

    @property
    def category(self):
        """The category as an ID: "Security", "security " and "SECURITY" are one."""
        return " ".join(self["category"].split()).casefold()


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
        body.append(with_arrows(self.car, len(paths)))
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


def with_arrows(car, count):
    """A carousel with a button for the previous and the next picture on it."""
    over = Gtk.Overlay(child=car)
    if count < 2:
        return over
    at = [0]

    def show():
        prev.set_visible(at[0] > 0)
        nxt.set_visible(at[0] < count - 1)

    def go(by):
        at[0] = max(0, min(count - 1, at[0] + by))
        car.scroll_to(car.get_nth_page(at[0]), True)
        show()

    def arrow(icons, tip, side, by):
        b = Gtk.Button(icon_name=ui_icon(*icons), tooltip_text=tip, halign=side, valign=Gtk.Align.CENTER,
                       margin_start=10, margin_end=10)
        for c in ("osd", "circular", "nova-arrow"):
            b.add_css_class(c)
        b.connect("clicked", lambda *_: go(by))
        over.add_overlay(b)
        return b
    prev = arrow(("go-previous-symbolic", "go-previous"), "Previous Picture", Gtk.Align.START, -1)
    nxt = arrow(("go-next-symbolic", "go-next"), "Next Picture", Gtk.Align.END, 1)

    def paged(_car, index):
        at[0] = int(index)
        show()
    car.connect("page-changed", paged)
    show()
    return over


def label(text, *css, wrap=False, markup=False, **kw):
    lbl = Gtk.Label(xalign=0, wrap=wrap, **kw)
    (lbl.set_markup if markup else lbl.set_label)(text or "")
    if wrap:
        lbl.set_wrap_mode(Pango.WrapMode.WORD_CHAR)
    for c in css:
        lbl.add_css_class(c)
    return lbl


def review_box(question, facts, note, buttons, top=False):
    """The question before something is installed or removed, in place: what,
    from whom, which version, for whom. buttons: [(label, css, callback)]."""
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
    box.add_css_class("nova-review")
    if top:
        box.add_css_class("top")
    box.append(label(question, "nova-name", wrap=True))
    box.append(label(facts, "nova-sub", wrap=True))
    if note:
        n = label(note, "nova-sub", wrap=True)
        n.set_margin_top(6)
        box.append(n)
    row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8, halign=Gtk.Align.END, margin_top=8)
    for text, css, call in buttons:
        b = Gtk.Button(label=text)
        if css:
            b.add_css_class(css)
        b.connect("clicked", lambda _b, c=call: c())
        row.append(b)
    box.append(row)
    return box


class AppPage(Gtk.Box):
    """Everything about one app: what it is, its state, its add-ons and
    pictures; then the parts that should make you think twice: what it
    installs, what it needs, its installer, and why it wants root."""

    def __init__(self, win, app, hit=""):
        super().__init__(orientation=Gtk.Orientation.VERTICAL)
        self.win = win
        self.app = app
        self.hit = hit              # the add-on a search led to
        self.asking = ""            # the app whose question is open: this one, or an add-on
        self._shown = None

        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=22, valign=Gtk.Align.START,
                      margin_top=24, margin_bottom=28, margin_start=20, margin_end=20)
        self.top = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=17)
        self.shots = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8, visible=False)
        self.more = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=22)
        box.append(self.top)
        box.append(self.shots)
        box.append(self.more)
        self.append(Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER, vexpand=True,
                                       child=Adw.Clamp(child=box, maximum_size=800, tightening_threshold=700)))
        self._build_top()
        self._fetch()

    def _fetch(self):
        self._shown = self.app.line
        if self.more.get_first_child() is None:
            self.more.append(Gtk.Spinner(spinning=True, height_request=48))
        threading.Thread(target=self._load, daemon=True).start()

    def sync(self):
        """After a listing: the same app as it is now."""
        app = self.win.app_named(self.app["name"])
        if app is None:
            return
        self.app = app
        self._build_top()
        if app.line != self._shown:
            self._fetch()

    # ---- the top: what it is, and the one thing to do --------------------
    def _build_top(self):
        while (c := self.top.get_first_child()) is not None:
            self.top.remove(c)
        a = self.app
        row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=15)
        row.append(tile(a, big=True, scale=self.win.get_scale_factor()))
        col = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2, hexpand=True, valign=Gtk.Align.CENTER)
        col.append(label(a.title, "nova-title", wrap=True))
        ver = a["ver"] if a["ver"] != "-" else ""
        if a["status"] == "update-available" and a["tref"]:
            ver = "%s → %s" % (ver, a["tref"].removeprefix("v"))
        col.append(label(" · ".join(x for x in (publisher(a["url"]), ver) if x), "nova-sub", wrap=True))
        row.append(col)

        buttons = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8, valign=Gtk.Align.CENTER)
        if a["status"] == "installed":
            chip = Gtk.Label(label="✓ Installed", valign=Gtk.Align.CENTER)
            chip.add_css_class("nova-installed")
            buttons.append(chip)
        for b in (self.win.open_button(a), self._button(a, "suggested-action"), self.win.more_button(a)):
            if b is not None:
                buttons.append(b)
        self.top.append(row)
        if self.win.narrow:
            self.top.append(buttons)
        else:
            row.append(buttons)

        self.top.append(label(a["desc"], wrap=True))
        note = {"partial": "Not completely installed. Finish Install adds what is missing.",
                "unreachable": "Its source did not answer, so it is not known whether there is an update."
                }.get(a["status"])
        if a["pinned"]:
            note = "Stays at %s until you unpin it (Updates, below)." % a["pinned"]
        if note:
            self.top.append(label(note, "warning" if a["status"] == "partial" else "dim-label", wrap=True))
        if self.asking == a["name"]:
            self.top.append(self._question(a, top=True))

        host = self.win.host_of(a)
        if host is not None and not self.win.came_from(host["name"]):
            link = Gtk.Button(label="Add-on of %s" % host.title, halign=Gtk.Align.START)
            link.connect("clicked", lambda *_: self.win.open_app(host["name"], hit=a["name"]))
            self.top.append(link)
        self._build_addons()

    def _build_addons(self):
        addons = self.win.addons_of(self.app)
        if not addons:
            return
        head = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8, margin_top=8)
        t = label(addons_title(addons), "nova-head")
        t.set_hexpand(True)
        head.append(t)
        head.append(label("%d installed" % sum(a.is_installed for a in addons), "nova-sub"))
        rows = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
        rows.add_css_class("boxed-list")
        for a in addons:
            line = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
            line.add_css_class("nova-line")
            line.append(tile(a, small=True, scale=self.win.get_scale_factor()))
            text = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=1, hexpand=True, valign=Gtk.Align.CENTER)
            text.append(label(a.title, "nova-name", ellipsize=Pango.EllipsizeMode.END))
            text.append(label(a["desc"], "nova-sub", ellipsize=Pango.EllipsizeMode.END))
            line.append(text)
            btn = self._button(a, "nova-tint")
            if btn is None:
                btn = Gtk.Button(label="Installed", valign=Gtk.Align.CENTER)
                btn.connect("clicked", lambda _b, n=a["name"]: self._ask(n))
            line.append(btn)
            col = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
            col.append(line)
            if self.asking == a["name"]:
                col.append(self._question(a))
            row = Gtk.ListBoxRow(child=col, activatable=False)
            if a["name"] == self.hit:
                row.add_css_class("nova-hit")
            rows.append(row)
        group = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        group.append(head)
        group.append(rows)
        self.top.append(group)

    # ---- asking in place -------------------------------------------------
    def _button(self, a, css):
        """What to do with this app now; None when it is installed and current."""
        btn = self.win.action_button(a, css, on_install=lambda: self._ask(a["name"]))
        return btn

    def _ask(self, name):
        self.asking = "" if self.asking == name else name
        self._build_top()

    def _question(self, a, top=False):
        return self.win.question(a, lambda: self._ask(self.asking), top)

    def _show_shots(self, paths):
        """The app's own pictures, below its add-ons; each opens full size."""
        while (c := self.shots.get_first_child()) is not None:
            self.shots.remove(c)
        self.shots.set_visible(bool(paths))
        if not paths:
            return
        car = Adw.Carousel(allow_scroll_wheel=False, spacing=14)
        car.set_size_request(-1, 200 if self.win.narrow else 340)
        for i, p in enumerate(paths):
            pic = picture_async(p)
            pic.set_content_fit(Gtk.ContentFit.CONTAIN)
            pic.set_can_shrink(True)
            pic.add_css_class("nova-shot")
            btn = Gtk.Button(child=pic, tooltip_text="Open full size")
            btn.add_css_class("flat")
            btn.add_css_class("nova-shot-btn")
            btn.connect("clicked", lambda _b, idx=i: ShotDialog(paths, idx).present(self.win))
            car.append(btn)
        self.shots.append(with_arrows(car, len(paths)))
        if len(paths) > 1:
            self.shots.append(Adw.CarouselIndicatorDots(carousel=car))

    # ---- how this app tracks versions ------------------------------------
    def _version_group(self, info):
        """ref= on a list entry has always existed; `nova pin` made it a
        command. It belongs here too: "stay on this version" is a decision you
        make while looking at an app, not while editing a list file."""
        g = Adw.PreferencesGroup(
            title="Updates",
            description="Pinned apps are left alone by updates until you unpin them.")
        self._pins = (info.get("pinned", ""), info.get("pinned_system", ""))
        pinned = pinned_text(*self._pins, self.app["installed_scopes"])
        if pinned:
            r = Adw.ActionRow(title="Pinned", subtitle=esc(pinned))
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
        for c in pin_commands(self.app["name"], ref, self.app["installed_scopes"], *self._pins, self.app["scopes"]):
            self.win.run_cli(c)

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
        view.set_wrap_mode(Gtk.WrapMode.NONE)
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
        while (c := self.more.get_first_child()) is not None:
            self.more.remove(c)
        rd = info.get("repo_dir", "")

        shots = [shot_file(rd, p) for p in info.get("screenshots", "").split()]
        self._show_shots([p for p in shots if p])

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
            self.more.append(facts)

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
        if chips or scopes:
            self.more.append(inst)

        self.more.append(self._version_group(info))
        self.more.append(self._inspect_group(info))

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
            self.more.append(g)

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
                e = Adw.ExpanderRow(title=esc(os.path.basename(about)),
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
                          ReadmeDialog(t, n).present(self.win))
                e.add_suffix(b)
                g.add(e)
                self.more.append(g)

        src = Adw.PreferencesGroup(title="Source")
        r = Adw.ActionRow(title="Repository", subtitle=esc(info.get("url", "")))
        r.set_subtitle_lines(2)
        src.add(r)
        self.more.append(src)
        return False


class Sources(Adw.PreferencesPage):
    """Preferences → Sources: add, inspect and remove catalogs.

    Catalogs are opt-in: nothing appears until one is added. That is a security
    property, not an oversight, so adding one says plainly what it means rather
    than treating it as a bookmark."""

    def __init__(self, win, parent):
        super().__init__(title="Sources", name="sources",
                         icon_name=ui_icon("folder-remote-symbolic", "folder-remote", "application-rss+xml"))
        self.win = win
        self.parent = parent
        self._asked = 0
        self.group = Adw.PreferencesGroup(title="Catalogs")
        self.add(self.group)
        self._rows = []
        add = Adw.PreferencesGroup(
            title="Add a Catalog",
            description="A catalog is a git repository that lists apps. Adding one lets "
                        "those apps run their own installers on this computer, "
                        "and an app with a system part runs its installer as root. "
                        "Add catalogs you trust.")
        self.entry = Adw.EntryRow(title="Catalog git URL")
        self.entry.set_show_apply_button(True)
        self.entry.connect("apply", lambda w: self._add(w.get_text().strip()))
        add.add(self.entry)
        self.add(add)
        self.reload()

    def reload(self):
        """Ask nova for the list off the main thread: it can take up to a
        minute, and the whole window stood still for it. The rows on screen
        stay until an answer replaces them, and only the newest question's
        answer counts."""
        self._asked += 1
        mine = self._asked
        self.group.set_description("Reading the list…")

        def worker():
            rows, err = read_catalogs(self.win.nova)
            GLib.idle_add(self._show, mine, rows, err)
        threading.Thread(target=worker, daemon=True).start()

    def _show(self, asked, rows, err):
        if asked != self._asked:
            return False
        if err is not None:
            self.win.append_log("catalog list failed: %s\n" % err)
            self.group.set_description("")
            for r in [r for r in self._rows if getattr(r, "nova_error", False)]:
                self.group.remove(r)
                self._rows.remove(r)
            row = Adw.ActionRow(title="The list could not be read",
                                subtitle=esc(err), subtitle_lines=2)
            row.nova_error = True
            again = Gtk.Button(label="Retry", valign=Gtk.Align.CENTER)
            again.connect("clicked", lambda *_: self.reload())
            row.add_suffix(again)
            self._put([row], keep=True)
            return False
        self.group.set_description("")
        self._put([self._row(*r) for r in rows] or [Adw.ActionRow(
            title="No catalogs yet", subtitle="Nothing is listed until you add one")])
        return False

    def _put(self, rows, keep=False):
        if not keep:
            for r in self._rows:
                self.group.remove(r)
            self._rows = []
        for r in rows:
            self.group.add(r)
            self._rows.append(r)

    def _row(self, name, url, count, desc, who="user"):
        row = Adw.ActionRow(title=esc(name))
        row.set_subtitle(esc("%s app(s)  ·  %s" % (count, desc or url)))
        row.set_subtitle_lines(2)
        rm = Gtk.Button(icon_name=ui_icon("user-trash-symbolic", "user-trash"),
                        valign=Gtk.Align.CENTER, tooltip_text="Remove this catalog")
        rm.add_css_class("flat")
        rm.add_css_class("error")
        rm.connect("clicked", lambda *_: self._remove(url, name, who))
        row.add_suffix(rm)
        return row

    def _add(self, url):
        if not url:
            return
        self.entry.set_text("")
        self.win.run_catalog(["catalog", "add", "--", url], self)

    def _remove(self, url, name, who="user"):
        more = {"system": "It is registered for root, so you will be asked to authenticate.",
                "user system": "It is registered for root too, which goes on updating root parts from it. "
                               "If it stays in this list, remove it once more to remove it there."}.get(who, "")
        dlg = Adw.AlertDialog(
            heading="Remove %s?" % name,
            body="Its apps disappear from the list. Anything already installed "
                 "stays until you uninstall it, and gets no more updates from it."
                 + ("\n\n" + more if more else ""))
        dlg.add_response("cancel", "Cancel")
        dlg.add_response("remove", "Remove")
        dlg.set_response_appearance("remove", Adw.ResponseAppearance.DESTRUCTIVE)
        dlg.connect("response", lambda _d, r: r == "remove"
                    and self.win.run_catalog(catalog_removal(url, who), self))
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
        view.set_wrap_mode(Gtk.WrapMode.WORD_CHAR)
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
            title="Updates")
        packages = Adw.PreferencesGroup(
            title="Packages",
            description="When an app needs a package this system does not have")
        super().__init__(INFO, win.settings, win, own_groups=[updates, packages], jobs=True)
        self.win = win
        self.nova = win.nova
        self._build_updates(updates)
        self._build_packages(packages)
        self.sources = Sources(win, self)
        self.add(self.sources)

    # ── updates ───────────────────────────────────────────────────────────
    def _build_updates(self, grp):
        self.timer_row = Adw.SwitchRow(title="Update in the background", subtitle="…", sensitive=False)
        self._timer_setting = False                 # the switch is moved by us
        self.timer_row.connect("notify::active", self._timer_changed)
        grp.add(self.timer_row)
        self._timer_ask()
        row = Adw.ComboRow(
            title="Check while open",
            subtitle="new releases and catalog changes; you choose when to update",
            model=Gtk.StringList.new([label for _m, label in REFRESH_CHOICES]))
        mins = [m for m, _label in REFRESH_CHOICES]
        row.set_selected(mins.index(refresh_minutes(self.win.settings)))
        row.connect("notify::selected",
                    lambda r, _p: self._refresh_changed(mins[r.get_selected()]))
        grp.add(row)

    def _timer_ask(self, first=None):
        """Read the timer off the main thread, after running `first`."""
        self.timer_row.set_sensitive(False)

        def work():
            err = ""
            if first:
                try:
                    p = subprocess.run(first, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=30)
                    err = "" if p.returncode == 0 else (p.stderr.strip().splitlines() or ["systemctl failed"])[-1]
                except Exception as e:  # noqa: BLE001
                    err = str(e)
            GLib.idle_add(self._timer_answer, read_timer(), err)
        threading.Thread(target=work, daemon=True).start()

    def _timer_answer(self, timer, err):
        self._timer_setting = True
        self.timer_row.set_active(timer[0] == "enabled")
        self._timer_setting = False
        self.timer_row.set_subtitle(esc(timer_text(*timer)))
        self.timer_row.set_sensitive(bool(timer[0]))
        if err:
            self._toast("Not changed: %s" % err)
        return False

    def _timer_changed(self, row, _p):
        if not self._timer_setting:
            self._timer_ask(["systemctl", "--user", "enable" if row.get_active() else "disable", "--now", TIMER])

    def _refresh_changed(self, minutes):
        self.win.settings.set("refresh_minutes", minutes)
        self.win.set_auto_refresh(minutes)
        self.add_toast(Adw.Toast(
            title="Nova Apps checks when you open it and when you press Refresh" if not minutes
            else "Nova Apps checks for updates %s while it is open"
            % dict(REFRESH_CHOICES)[minutes].lower()))

    # ── packages ──────────────────────────────────────────────────────────
    def _build_packages(self, grp):
        self.deps_row = Adw.ComboRow(
            title="Missing packages", model=Gtk.StringList.new(["…"]))
        self.deps_retry = Gtk.Button(label="Retry", valign=Gtk.Align.CENTER, visible=False)
        self.deps_retry.connect("clicked", lambda *_: self._deps_load())
        self.deps_row.add_suffix(self.deps_retry)
        self._deps_value = None                     # what nova last confirmed
        self._deps_setting = False                  # the row is moved by us
        self.deps_row.connect("notify::selected", self._deps_changed)
        grp.add(self.deps_row)
        self._deps_load()

    def _deps_ask(self, ask):
        """Run ask() -> (value, error) off the main thread. The row cannot be
        used meanwhile, so there is one question at a time and no answer can
        be older than the choice on screen."""
        self.deps_row.set_sensitive(False)
        self.deps_retry.set_visible(False)

        def work():
            GLib.idle_add(self._deps_answer, *ask())
        threading.Thread(target=work, daemon=True).start()

    def _deps_load(self):
        keys = [k for k, _l, _s in self.AUTO_DEPS]
        self._deps_ask(lambda: read_auto_deps(self.nova, keys) + (False,))

    def _deps_changed(self, *_):
        keys = [k for k, _l, _s in self.AUTO_DEPS]
        if self._deps_setting or self._deps_value is None:
            return
        key = keys[self.deps_row.get_selected()]
        if key != self._deps_value:
            self._deps_ask(lambda: write_auto_deps(self.nova, key, keys) + (True,))

    def _deps_answer(self, value, err, wrote):
        """Show what nova confirmed, never a guess: a read that failed used to
        show "Ask first", and a write that failed silently said "Saved"."""
        self._deps_value = value
        # the choices are there only once the value is known: the row always
        # shows one of its entries as chosen
        self._deps_setting = True
        if value is None:
            self.deps_row.set_model(Gtk.StringList.new(["Unknown"]))
            self.deps_row.set_subtitle(esc("Could not be read: %s" % err))
        else:
            i = [k for k, _l, _s in self.AUTO_DEPS].index(value)
            self.deps_row.set_model(Gtk.StringList.new([label for _k, label, _s in self.AUTO_DEPS]))
            self.deps_row.set_selected(i)
            self.deps_row.set_subtitle(self.AUTO_DEPS[i][2])
        self._deps_setting = False
        self.deps_retry.set_visible(value is None)
        self.deps_row.set_sensitive(True)
        if wrote:
            self._toast("Not saved: %s" % err if err else "Saved")
        return False

    def _toast(self, text):
        self.toast(text)
        return False


def _buttons_with(widget, tooltip):
    """The buttons below a widget with this tooltip: the kit's header does not
    hand out its gear."""
    out, c = [], widget.get_first_child()
    while c is not None:
        if isinstance(c, Gtk.Button) and c.get_tooltip_text() == tooltip:
            out.append(c)
        out += _buttons_with(c, tooltip)
        c = c.get_next_sibling()
    return out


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
        self._btns = {}          # app name -> its buttons on screen
        self._pulse = None
        # the settings file; self.store below is the list of apps
        self.settings = Store(INFO, DEFAULTS)
        if migrate.gui_conf(self.settings):      # choices made before 2.9.0
            icon.apply(INFO, self.settings)
        geometry.restore(self, INFO)
        self.narrow = False

        self.store = Gio.ListStore(item_type=App)
        self._names = {}         # app name -> App, of the last listing
        self._addons = {}        # app name -> its add-ons
        self._asking = set()     # apps whose root dialog is being prepared
        self._skipped = set()    # updates the user unticked
        self.view = "all:"       # what is chosen on the left: all:, installed:, updates:, activity: or cat:<name>
        self._launchers = {}     # app name -> the desktop entry that opens it
        self._last_check = 0     # when every source was last asked
        self.page = None         # the app's page that is open over the list
        self._before = []        # the pages it was reached through, for Back
        self._job_steps = {}     # app name -> [steps done, steps in all]

        for name, call in (("doctor", self._open_doctor), ("sources", self.open_sources),
                           ("search", self._focus_search), ("back", self.back)):
            action = Gio.SimpleAction.new(name, None)
            action.connect("activate", lambda _a, _p, c=call: c())
            self.add_action(action)
        app.set_accels_for_action("win.search", ["<Control>f"])
        app.set_accels_for_action("win.back", ["<Alt>Left"])

        # One header bar over both sides, the kit's (ui-rules 2 and 3), with
        # the app's icon and name at the start.
        self.jobs = JobArea(self.settings)
        header = kit_header.build(
            self, INFO,
            on_refresh=lambda: self.refresh(check_only=True),
            on_preferences=lambda: PreferencesDialog(self).present(self),
            menu_actions=[("Sources", "win.sources"), ("Check This Install", "win.doctor")],
            extra_end=[self.jobs.output_button])
        self.title = header.kit_title
        self.title.set_title("")
        self.btn_refresh = header.kit_refresh
        self.btn_refresh.set_tooltip_text("Refresh and check for updates")
        self._spare = [self.jobs.output_button, *_buttons_with(header, "Preferences")]
        self.btn_back = Gtk.Button(icon_name=ui_icon("go-previous-symbolic", "go-previous"),
                                   tooltip_text="Back  (Alt+←)", visible=False)
        self.btn_back.connect("clicked", lambda *_: self.back())
        header.pack_start(self.btn_back)
        self.brand = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        self.brand.append(Gtk.Image(icon_name=APP_ID, pixel_size=28))
        self.brand.append(label("Nova Apps", "nova-name"))
        header.pack_start(self.brand)

        self.content = Adw.Bin(hexpand=True, vexpand=True)
        self._build_apps()
        self._build_updates()
        self._build_activity()
        self.content.set_child(self.apps_view)
        mouse = Gtk.GestureClick(button=8)          # the back button many mice have
        mouse.connect("pressed", lambda *_: self.back())
        self.content.add_controller(mouse)
        self.split = Adw.NavigationSplitView(
            sidebar=Adw.NavigationPage(child=self._build_side(), title="Apps", tag="list"),
            content=Adw.NavigationPage(child=self.content, title="App", tag="page"),
            min_sidebar_width=190, max_sidebar_width=220, sidebar_width_fraction=0.2, vexpand=True)
        self.split.connect("notify::show-content", lambda *_: self._show_back())
        self.split.connect("notify::collapsed", lambda *_: self._show_back())

        # The thin bar is for a refresh; an install or update gets the kit's
        # job strip (the filling nova) above nova's output.
        self.progress = Gtk.ProgressBar(visible=False)
        column = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        column.append(self.progress)
        column.append(self.split)
        column.append(self.jobs)
        self.toasts = Adw.ToastOverlay(child=column)
        view = Adw.ToolbarView(content=self.toasts, top_bar_style=Adw.ToolbarStyle.RAISED_BORDER)
        view.add_top_bar(header)
        self.set_content(view)

        # Too narrow for both sides: the list, and the page after a choice.
        bp = Adw.Breakpoint.new(Adw.BreakpointCondition.parse("max-width: 660px"))
        bp.connect("apply", lambda *_: self._set_narrow(True))
        bp.connect("unapply", lambda *_: self._set_narrow(False))
        self.add_breakpoint(bp)
        # 4. a different icon theme can have different icons (U2)
        settings = Gtk.Settings.get_default()
        if settings is not None:
            settings.connect("notify::gtk-icon-theme-name", lambda *_: _icon_cache.clear())

        self.refresh()
        self.set_auto_refresh(refresh_minutes(self.settings))

    # ── left: what to look at ────────────────────────────────────────────
    NAV_ICONS = {"all:": ("view-app-grid-symbolic", "view-app-grid"),
                 "installed:": ("object-select-symbolic", "object-select", "emblem-ok"),
                 "updates:": ("software-update-available-symbolic", "software-update-available",
                              "system-software-update"),
                 "activity:": ("document-open-recent-symbolic", "document-open-recent")}

    def _build_side(self):
        self.side = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE, margin_start=10, margin_end=10,
                                margin_top=12, margin_bottom=12)
        self.side.connect("row-activated", lambda _l, r: self.show_view(r.key))
        self.side.set_header_func(self._side_header)
        self._side_key = None
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        box.add_css_class("nova-side")
        box.append(Gtk.ScrolledWindow(child=self.side, hscrollbar_policy=Gtk.PolicyType.NEVER, vexpand=True))
        return box

    @staticmethod
    def _side_header(row, before):
        want = row.section if before is None or before.section != row.section else ""
        have = row.get_header()
        if (have.get_label() if have is not None else "") != want:
            row.set_header(label(want, "nova-label") if want else None)

    def _views(self):
        """The left side: [(section, key, title, number)]. An add-on counts
        with the app it belongs to, not by itself."""
        apps = [a for a in self._all() if self.host_of(a) is None]
        count, name = {}, {}
        for a in apps:
            count[a.category] = count.get(a.category, 0) + 1
            name.setdefault(a.category, category_label(a["category"]))
        return [("", "all:", "All Apps", len(apps)),
                ("", "installed:", "Installed", sum(a.is_installed for a in apps)),
                ("", "updates:", "Updates", len(self._updates())),
                ("", "activity:", "Activity", 0)] + sorted(
            (("Categories", "cat:" + c, name[c], n) for c, n in count.items()), key=lambda v: v[2].casefold())

    def _fill_side(self):
        views = self._views()
        if views != self._side_key:
            self._side_key = views
            self.side.remove_all()
            for section, key, title, n in views:
                box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=11)
                icons = self.NAV_ICONS.get(key) or CATEGORY_ICON.get(key[4:], FALLBACK_ICON)
                box.append(Gtk.Image(icon_name=ui_icon(*icons), pixel_size=18))
                t = label(title, "nova-name", ellipsize=Pango.EllipsizeMode.END)
                t.set_hexpand(True)
                box.append(t)
                if n:
                    box.append(label(str(n), "nova-count" if key == "updates:" else "nova-sub",
                                     valign=Gtk.Align.CENTER))
                row = Gtk.ListBoxRow(child=box)
                row.key, row.section = key, section
                self.side.append(row)
        if self.view not in [v[1] for v in views]:      # the last app of a category is gone
            self.view = "all:"
        self._select()

    def _select(self):
        i = 0
        while (r := self.side.get_row_at_index(i)) is not None:
            if r.key == self.view:
                self.side.select_row(r)
                return
            i += 1

    # ── right: the apps ──────────────────────────────────────────────────
    SORTS = (("category", "By Category"), ("state", "Updates First"), ("name", "By Name"))
    MANY = 24           # from so many apps on, the order is by category unless one was chosen
    FIRST = 6           # so many apps of a category are on the start page; its heading leads to the rest

    CARD_WIDTH, GRID_WIDTH = 240, 1240      # three beside each other in a new window, four in a large one

    def _build_apps(self):
        self.search = Gtk.SearchEntry(placeholder_text="Find apps or add-ons", hexpand=True)
        self.search.connect("search-changed", lambda *_: self._on_search())
        self.search.connect("activate", lambda *_: self._open_first())
        self.sort = self.settings["sort"] if self.settings["sort"] in dict(self.SORTS) else "state"
        self.sort_drop = Gtk.DropDown.new_from_strings([t for _v, t in self.SORTS])
        self.sort_drop.set_tooltip_text("Order")
        self.sort_drop.set_selected([v for v, _t in self.SORTS].index(self.sort))
        self.sort_drop.connect("notify::selected", self._on_sort)
        tools = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        tools.append(self.search)
        tools.append(self.sort_drop)

        self.apps_title = label("All Apps", "nova-title", ellipsize=Pango.EllipsizeMode.END)
        self.apps_title.set_hexpand(True)
        self.btn_update_here = Gtk.Button(valign=Gtk.Align.CENTER, visible=False)
        self.btn_update_here.add_css_class("suggested-action")
        self.btn_update_here.connect("clicked", self._on_update_all)
        head = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        head.append(self.apps_title)
        # as high without the button as with it, so the cards below stay where they are
        strut = Gtk.Button(label=" ", opacity=0, sensitive=False, can_focus=False, can_target=False,
                           accessible_role=Gtk.AccessibleRole.PRESENTATION)
        place = Gtk.Grid()
        place.attach(strut, 0, 0, 1, 1)
        place.attach(self.btn_update_here, 0, 0, 1, 1)
        head.append(place)

        self.none = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10, visible=False, margin_top=12)
        self.none_text = label("", "nova-sub", wrap=True)
        self.none.append(self.none_text)
        self.none_btn = Gtk.Button(halign=Gtk.Align.START)
        self.none_btn.connect("clicked", lambda *_: self.search.set_text("") if self.search.get_text()
                              else self.open_sources())
        self.none.append(self.none_btn)
        self.groups = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        self._apps_key = None
        self.cards = {}             # what is shown: name -> its card

        fixed = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12,
                        margin_top=18, margin_bottom=10, margin_start=20, margin_end=20)
        fixed.append(tools)
        fixed.append(head)
        scrolled = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, margin_bottom=28, margin_start=20, margin_end=20)
        scrolled.append(self.groups)
        scrolled.append(self.none)
        self.apps_view = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.apps_view.append(Adw.Clamp(child=fixed, maximum_size=self.GRID_WIDTH, tightening_threshold=self.GRID_WIDTH))
        self.apps_scroll = Gtk.ScrolledWindow(
            hscrollbar_policy=Gtk.PolicyType.NEVER, vexpand=True,
            child=Adw.Clamp(child=scrolled, maximum_size=self.GRID_WIDTH, tightening_threshold=self.GRID_WIDTH))
        self.apps_view.append(self.apps_scroll)

    def _on_sort(self, *_):
        chosen = self.SORTS[self.sort_drop.get_selected()][0]
        if chosen == self.sort:         # _auto_sort moved it
            return
        self.sort = chosen
        self.settings.set("sort", self.sort)
        self._to_top()
        self._fill_apps()

    def _auto_sort(self):
        """Nobody chose an order: a few apps are one grid, many are grouped."""
        if self.settings["sort"] not in dict(self.SORTS):
            many = sum(self.host_of(a) is None for a in self._all()) > self.MANY
            self.sort = "category" if many else "state"
            self.sort_drop.set_selected([v for v, _t in self.SORTS].index(self.sort))

    def _on_search(self):
        """A search looks through all apps, whatever was chosen on the left."""
        if words(self.search.get_text()):
            self.view = "all:"
            self._select()
        self._to_top()
        self._fill_apps()

    def _to_top(self):
        """Something else than before: from its start."""
        self.apps_scroll.get_vadjustment().set_value(0)

    def _listing(self):
        """What is shown: [(heading, app, the app an add-on is for)]."""
        term = self.search.get_text()
        cat = self.view[4:] if self.view.startswith("cat:") else None
        apps = [a for a in self._all() if self.host_of(a) is None and a.matches(term)
                and (cat is None or a.category == cat) and (self.view != "installed:" or a.is_installed)]
        host = {}
        if not words(term) and cat is None:     # an add-on is on its app's page, but its update is news here
            host = {a["name"]: self.host_of(a) for a in self._updates() if self.host_of(a) is not None}
            apps = sorted(apps + [self._names[n] for n in host], key=self._order)
        if self.sort != "name":
            apps.sort(key=lambda a: (category_label(a["category"]).casefold() if self.sort == "category" else "",
                                     a["status"] != "update-available", not a.is_installed))

        def section(a):
            return category_label(a["category"]) if self.sort == "category" and cat is None else ""
        found = [(section(a), a, host.get(a["name"])) for a in apps]
        if not words(term):
            return found
        adds = [("Add-ons", a, self.host_of(a)) for a in self._all() if self.host_of(a) is not None and a.matches(term)]
        if adds:
            found = [(s or "Apps", a, h) for s, a, h in found]
        # the add-on somebody typed the name of comes first
        exact = any(words(a.title) == words(term) for _s, a, _h in adds)
        return adds + found if exact else found + adds

    def _fill_apps(self):
        self._auto_sort()
        items = self._listing()
        # built again only when it would look different
        key = (self.narrow, self.sort,
               [(s, a.line, len(self.addons_of(a)), a["name"] in self._launchers) for s, a, _h in items])
        if key != self._apps_key:
            self._apps_key = key
            while (c := self.groups.get_first_child()) is not None:
                self.groups.remove(c)
            self.cards, grid, last = {}, None, None
            start = self.view == "all:" and not words(self.search.get_text())      # the start page: a few of each
            count = {}
            for section, _a, _h in items:
                count[section] = count.get(section, 0) + 1
            for section, a, host in items:
                if section != last:
                    last, shown = section, 0
                    if section:
                        self.groups.append(self._heading(section, a.category, count[section]) if start else
                                           label(section, "nova-section"))
                    grid = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, homogeneous=True,
                                       min_children_per_line=1, max_children_per_line=4,
                                       row_spacing=12, column_spacing=12,
                                       valign=Gtk.Align.START)      # few cards do not grow into the free space
                    grid.connect("child-activated", lambda _g, c: self._open_card(c))
                    self.groups.append(grid)
                shown += 1
                if start and section and shown > self.FIRST:
                    continue
                card = self.cards[a["name"]] = self._card(a, host)
                grid.append(card)
        term = words(self.search.get_text())
        self.apps_title.set_label("Results" if term else
                                  next((t for _s, k, t, _n in self._side_key or () if k == self.view), "All Apps"))
        self._update_buttons()
        self.none.set_visible(not items)
        self.none_text.set_label("No results" if term else
                                 "Reading the list…" if self.refreshing and not self._last_check else
                                 "Nothing is installed yet." if self.view == "installed:" and self._names else
                                 "No apps yet. Apps come from catalogs, and nothing shows up until you add one.")
        self.none_btn.set_label("Clear Search" if term else "Add a Source")
        self.none_btn.set_visible(bool(term) or bool(self._last_check and not self._names))

    def _heading(self, title, category, n):
        """A category on the start page: a click shows all of it."""
        line = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        line.append(Gtk.Image(icon_name=ui_icon(*CATEGORY_ICON.get(category, FALLBACK_ICON)), pixel_size=18))
        line.append(label(title, "nova-head"))
        line.append(Gtk.Box(hexpand=True))
        if n > self.FIRST:
            line.append(label("Show All %d" % n, "nova-sub"))
        line.append(Gtk.Image(icon_name=ui_icon("go-next-symbolic", "go-next")))
        btn = Gtk.Button(child=line, tooltip_text="Show %s" % title)
        btn.add_css_class("flat")
        btn.add_css_class("nova-heading")
        btn.connect("clicked", lambda *_: self.show_view("cat:" + category))
        return btn

    def _card(self, a, host):
        """One app: what it is, its version, and everything to do with it."""
        name, new = a["name"], a["status"] == "update-available" and a["tref"].removeprefix("v")
        head = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        head.append(tile(a, scale=self.get_scale_factor()))
        text = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=1, hexpand=True, valign=Gtk.Align.CENTER)
        title = label(a.title, "nova-name", ellipsize=Pango.EllipsizeMode.END)
        title.set_tooltip_text(a.title)
        text.append(title)
        ver = a["ver"] if a["ver"] != "-" else ""
        more = len(self.addons_of(a))
        under = " · ".join(x for x in ("%s → %s" % (ver, new) if new else ver,
                                       "%d add-on%s" % (more, "" if more == 1 else "s") if more else "") if x)
        text.append(label(under, "nova-new" if new else "nova-sub", ellipsize=Pango.EllipsizeMode.END))
        head.append(text)

        desc = label("For %s" % host.title if host is not None else a["desc"], "nova-sub", wrap=True,
                     ellipsize=Pango.EllipsizeMode.END, lines=2, hexpand=True, valign=Gtk.Align.START)
        text = Gtk.Grid()
        text.attach(label("\n", "nova-sub"), 0, 0, 1, 1)       # always two lines high, so all cards are the same
        text.attach(desc, 0, 0, 1, 1)
        foot = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        if a["pinned"]:
            foot.append(pill("Pinned", "warn", "Stays at %s" % a["pinned"]))
        elif a["status"] == "installed":
            foot.append(pill("Installed", "ok"))
        foot.append(Gtk.Box(hexpand=True))
        act = self.action_button(a, "suggested-action" if new else "nova-tint", on_install=lambda: self._ask(name))
        # "Check Again" and "Finish Install" need the room; Open is in the menu too
        for b in (self.open_button(a) if a["status"] in ("installed", "update-available") else None, act,
                  self.more_button(a, True)):
            if b is not None:
                if isinstance(b, Gtk.Button):
                    b.set_can_shrink(True)      # a wide font shortens the text, and does not widen the card
                foot.append(b)

        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10, width_request=self.CARD_WIDTH - 28,
                      margin_top=14, margin_bottom=14, margin_start=14, margin_end=14)
        for part in (head, text, foot):
            box.append(part)
        cell = Adw.Bin(child=box)
        cell.set_layout_manager(CardLayout())
        card = Gtk.FlowBoxChild(child=cell)
        for css in ("card", "activatable", "nova-card"):
            card.add_css_class(css)
        card.key, card.host = name, host
        return card

    def _question_text(self, a):
        """Before an app is installed or removed: (removing, the question,
        from whom and which version and for whom, what else to know)."""
        host = self.host_of(a)
        removing = a["status"] in ("installed", "unreachable", "update-available")
        q = "%s %s%s?" % ("Remove" if removing else "Install", a.title,
                          "" if host is None else " %s %s" % ("from" if removing else "for", host.title))
        facts = " · ".join(x for x in (publisher(a["url"]), a["ver"] if a["ver"] != "-" else "",
                                       scope_text(a.scope_list)) if x)
        return removing, q, facts, ("Its own settings stay." if removing else "Installs %s first." % host.title
                                    if host is not None and not host.is_installed else "")

    def _ask(self, name):
        """Install, asked from a card."""
        a = self._names[name]
        _removing, q, facts, note = self._question_text(a)
        dlg = Adw.AlertDialog(heading=q, body="\n\n".join(x for x in (facts, note or a["desc"]) if x))
        for key, text in (("cancel", "Cancel"), ("details", "Details"), ("install", "Install")):
            dlg.add_response(key, text)
        dlg.set_response_appearance("install", Adw.ResponseAppearance.SUGGESTED)
        dlg.set_default_response("install")
        dlg.set_close_response("cancel")
        dlg.connect("response", lambda _d, r: self.open_app(name) if r == "details" else
                    self.run_action("install", [name], confirmed=True) if r == "install" else None)
        dlg.present(self)

    def question(self, a, close, top=False):
        """Install or remove, asked where the button was. What installs as root
        is asked by the window's root dialog, once, so not here as well."""
        removing, q, facts, note = self._question_text(a)
        verb = "Remove" if removing else "Install"
        if not note and not top:
            note = a["desc"]

        def go():
            close()
            self.run_action("uninstall" if removing else "install", [a["name"]], confirmed=True)
        buttons = [("Cancel", None, close)]
        if not top:
            buttons.append(("Details", None, lambda: self.open_app(a["name"])))
        buttons.append((verb, "destructive-action" if removing else "suggested-action", go))
        return review_box(q, facts, note, buttons, top)

    def open_button(self, app):
        """Starts the app itself; None for one without a window of its own."""
        info = self._launchers.get(app["name"])
        if info is None:
            return None
        btn = Gtk.Button(label="Open", valign=Gtk.Align.CENTER, tooltip_text="Open %s" % info.get_name())
        btn.connect("clicked", lambda *_: self.launch(info))
        return btn

    def more_button(self, app, in_list=False):
        """The rest of what can be done with an app, behind three dots."""
        name = app["name"]
        does = []
        if in_list:
            if name in self._launchers:
                does.append(("open", "Open", lambda: self.launch(self._launchers.get(name))))
            does.append(("details", "Details", lambda: self.open_app(name)))
        if app["status"] in ("installed", "update-available"):
            does.append(("reinstall", "Reinstall", lambda: self.run_action("install", [name])))
        if app.is_installed:
            does.append(("uninstall", "Uninstall…", lambda: self.run_action("uninstall", [name])))
        if not does:
            return None
        menu, group = Gio.Menu(), Gio.SimpleActionGroup()
        for key, text, call in does:
            act = Gio.SimpleAction.new(key, None)
            act.connect("activate", lambda _a, _p, c=call: c())
            group.add_action(act)
            menu.append(text, "row." + key)
        btn = Gtk.MenuButton(icon_name="view-more-symbolic", menu_model=menu, tooltip_text="More",
                             valign=Gtk.Align.CENTER)
        btn.add_css_class("flat")
        btn.insert_action_group("row", group)
        return btn

    def _open_card(self, card):
        if card.host is not None:
            self.open_app(card.host["name"], hit=card.key)
        else:
            self.open_app(card.key)

    def _open_first(self):
        """Enter in the search opens the first result."""
        if words(self.search.get_text()) and self.cards:
            self._open_card(next(iter(self.cards.values())))

    def _focus_search(self):
        if self.page is not None or self.view in ("updates:", "activity:"):
            self.show_view("all:")
        self.split.set_show_content(True)
        self.search.grab_focus()

    # ── what is on the right ─────────────────────────────────────────────
    def _show(self, widget, page=None):
        self.page = page
        if self.content.get_child() is not widget:
            self.content.set_child(widget)
        self.split.set_show_content(True)
        self._select()
        self._show_back()

    def show_view(self, key):
        """Something chosen on the left."""
        self._before = []
        if key != self.view and self.search.get_text():
            self.view = key         # first, so that clearing the search does not go to All Apps
            self.search.set_text("")
        self.view = key
        self._to_top()
        if key == "updates:":
            self._fill_updates()
            self._show(self.updates_stack)
        elif key == "activity:":
            self._fill_activity()
            self._show(self.activity_stack)
        else:
            self._fill_apps()
            self._show(self.apps_view)

    def open_app(self, name, hit=""):
        app = self._names.get(name)
        if app is None:
            return
        if self.page is not None and self.page.app["name"] == name:      # there already: only the mark moves
            if self.page.hit != hit:
                self.page.hit = hit
                self.page._build_top()
            return
        if self.page is not None:
            self._before.append(self.page)
        if self.came_from(name):                # one step back, not a circle
            while self._before.pop().app["name"] != name:
                pass
        page = AppPage(self, app, hit)
        self._show(page, page)

    def came_from(self, name):
        return any(p.app["name"] == name for p in self._before)

    def show_updates(self):
        self.show_view("updates:")

    def show_activity(self):
        self.show_view("activity:")

    def back(self):
        """To where you were before: from an add-on to its app, from an app to
        the list it was opened from (a category, a search, Updates), as you
        left it; in a narrow window, from there to the left side."""
        if self._before:
            page = self._before.pop()
            page.hit = self.page.app["name"]
            self._show(page, page)
            page.sync()             # it may have been installed or updated meanwhile
        elif self.page is not None:
            name = self.page.app["name"]
            widget = {"updates:": self.updates_stack, "activity:": self.activity_stack}.get(self.view, self.apps_view)
            self._show(widget)
            if widget is self.apps_view and name in self.cards:
                view = self.apps_scroll.get_child()
                view.set_scroll_to_focus(False)         # what was in sight stays
                self.cards[name].grab_focus()           # the arrow keys go on from here
                view.set_scroll_to_focus(True)
        elif self.split.get_collapsed():
            self.split.set_show_content(False)

    def _show_back(self):
        narrow = self.split.get_collapsed()
        there = self.split.get_show_content() if narrow else self.page is not None
        self.btn_back.set_visible(there)
        self.brand.set_visible(not (narrow and there))

    def _set_narrow(self, narrow):
        self.narrow = narrow
        # no room for them beside three window buttons. Sources in the menu
        # leads to Preferences, and the output opens by itself when needed
        for b in self._spare:
            b.set_visible(not narrow)
        self.title.set_visible(not narrow)          # only ever says what is being checked
        self.sort_drop.set_visible(not narrow)
        self.split.set_collapsed(narrow)
        self.split.set_show_content(True)
        self._fill_apps()
        if self.page is not None:
            self.page._build_top()
        self._show_back()

    @staticmethod
    def _column(width, spacing=18):
        """A scrolled column: (what is shown, the box inside)."""
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=spacing,
                      margin_top=24, margin_bottom=28, margin_start=20, margin_end=20)
        return Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER, vexpand=True,
                                  child=Adw.Clamp(child=box, maximum_size=width, tightening_threshold=700)), box

    def action_button(self, app, css="suggested-action", on_install=None):
        """The one thing to do to this app right now; None: nothing. on_install:
        asks in place first, where nothing runs as root (that has its dialog)."""
        st = app["status"]
        if st == "unreachable":
            btn = Gtk.Button(label="Check Again", valign=Gtk.Align.CENTER)
            btn.connect("clicked", lambda *_: self.refresh(check_only=True))
            return btn
        if st == "installed":
            return None
        verb = "update" if st == "update-available" else "install"
        btn = Gtk.Button(label={"update-available": "Update", "partial": "Finish Install"}.get(st, "Install"),
                         valign=Gtk.Align.CENTER)
        btn.add_css_class(css)
        if st == "not-installed" and on_install is not None and not app.needs_root:
            btn.connect("clicked", lambda *_: on_install())
        else:
            btn.connect("clicked", lambda *_: self.run_action(verb, [app["name"]]))
        self._btns.setdefault(app["name"], []).append(btn)
        # what to go back to when a kept button's job is over (U1 + U2)
        btn.nova_label = btn.get_label()
        btn.nova_css = css
        if app["name"] in self._pending_names():
            self._mark_btn(btn, "Running…" if app["name"] in self._active_names else "Queued")
        return btn

    def app_row(self, app):
        """One app as a row, on the Updates page."""
        row = Adw.ActionRow(title=esc(app.title), activatable=True, subtitle=esc(app["desc"] or app["comp"]))
        row.set_subtitle_lines(1)
        row.set_title_lines(1)
        row.add_prefix(tile(app, small=True, scale=self.get_scale_factor()))
        if app["pinned"]:
            row.add_suffix(pill("AT %s" % app["pinned"], "warn"))
        btn = self.action_button(app, "nova-tint")
        if btn is not None:
            row.add_suffix(btn)
        row.connect("activated", lambda *_: self.open_app(app["name"]))
        return row

    def launch(self, info):
        if info is None:
            return
        try:
            info.launch([], Gdk.Display.get_default().get_app_launch_context())
        except GLib.Error as e:
            self.toast("Could not open %s: %s" % (info.get_name(), e.message))
            return
        self.toast("Opening %s…" % info.get_name())

    # ── Updates ──────────────────────────────────────────────────────────
    def _build_updates(self):
        scroller, self.updates_box = self._column(760, 22)
        self.updates_stack = Gtk.Stack()
        self.updates_stack.add_named(scroller, "list")
        self.updates_empty = Adw.StatusPage(
            icon_name=ui_icon("object-select-symbolic", "object-select", "emblem-ok"), title="")
        self.updates_stack.add_named(self.updates_empty, "empty")
        self.btn_updateall = Gtk.Button(valign=Gtk.Align.CENTER)
        self.btn_updateall.add_css_class("suggested-action")
        self.btn_updateall.connect("clicked", self._on_update_all)

    def _fill_updates(self, checking=False):
        while (c := self.updates_box.get_first_child()) is not None:
            self.updates_box.remove(c)
        ups = self._updates()
        behind = not_looked_text(last_looked(), os.path.lexists(TIMER_ON))
        self._skipped &= {a["name"] for a in ups}
        if ups:
            if self.btn_updateall.get_parent() is not None:
                self.btn_updateall.unparent()
            g = Adw.PreferencesGroup(title="%d update%s ready" % (len(ups), "" if len(ups) == 1 else "s"))
            unasked = sum(a["status"] == "unreachable" for a in self._all())
            g.set_description(" · ".join(x for x in (
                "Checking for updates…" if checking else "Last checked: %s" % when_text(self._last_check) if self._last_check else "",
                hero_idle_text(unasked) if unasked else "", behind) if x))
            g.add_css_class("nova-group")
            g.set_header_suffix(self.btn_updateall)
            for a in ups:
                g.add(self._update_row(a))
            self.updates_box.append(g)
        self._update_buttons()
        for title, what, note in (
                ("Not completely installed", [a for a in self._all() if a["status"] == "partial"],
                 "An install or an update stopped halfway"),
                ("Could not be checked", [a for a in self._all() if a["status"] == "unreachable"],
                 "Their sources did not answer. They may have updates"),
                ("Pinned", [a for a in self._all() if a["pinned"] and a.is_installed],
                 "They stay at the version you chose")):
            if what:
                g = Adw.PreferencesGroup(title=title, description=note)
                for a in what:
                    g.add(self.app_row(a))
                self.updates_box.append(g)
        unasked = sum(a["status"] == "unreachable" for a in self._all())
        self.updates_empty.set_title(hero_idle_text(unasked, checking))
        self.updates_empty.set_description(" · ".join(x for x in (
            "Last checked: %s" % when_text(self._last_check) if self._last_check else "", behind) if x))
        self.updates_stack.set_visible_child_name("list" if self.updates_box.get_first_child() else "empty")

    def _update_row(self, app):
        row = Adw.ActionRow(title=esc(app.title), activatable=True, subtitle=esc("%s → %s · %s" % (
            app["ver"], app["tref"].removeprefix("v") or "newer", scope_text(app.scope_list))))
        row.add_prefix(tile(app, small=True, scale=self.get_scale_factor()))
        tick = Gtk.CheckButton(active=app["name"] not in self._skipped, valign=Gtk.Align.CENTER,
                               tooltip_text="Include in Update")
        tick.connect("toggled", self._on_tick, app["name"])
        row.add_prefix(tick)
        row.add_suffix(Gtk.Image(icon_name=ui_icon("go-next-symbolic", "go-next")))
        row.connect("activated", lambda *_: self.open_app(app["name"]))
        return row

    def _on_tick(self, button, name):
        (self._skipped.discard if button.get_active() else self._skipped.add)(name)
        self._update_buttons()

    def _updates(self, ticked=False):
        """The apps with an update; with `ticked`, those chosen for it."""
        return [a for a in self._all() if a["status"] == "update-available"
                and not (ticked and a["name"] in self._skipped)]

    def _update_buttons(self):
        total, ticked = len(self._updates()), len(self._updates(ticked=True))
        self.btn_updateall.set_label(update_label(ticked, total))
        self.btn_updateall.set_sensitive(ticked > 0 and not self.busy)
        self.btn_update_here.set_label(update_label(ticked, total))
        self.btn_update_here.set_sensitive(ticked > 0 and not self.busy)
        # it updates everything, so it is only where everything is listed
        self.btn_update_here.set_visible(total > 0 and self.view in ("all:", "installed:")
                                         and not words(self.search.get_text()))

    def _on_update_all(self, *_):
        self.run_action("update", [a["name"] for a in self._updates(ticked=True)])

    # ── Activity ─────────────────────────────────────────────────────────
    def _build_activity(self):
        scroller, self.activity_box = self._column(760)
        self.activity_stack = Gtk.Stack()
        self.activity_stack.add_named(scroller, "list")
        self.activity_stack.add_named(Adw.StatusPage(
            icon_name=ui_icon("document-open-recent-symbolic", "document-open-recent"), title="Nothing yet",
            description="What is installed, updated and removed shows up here, also by the background updates"), "empty")

    def _fill_activity(self):
        while (c := self.activity_box.get_first_child()) is not None:
            self.activity_box.remove(c)
        entries = read_activity(ACTIVITY_FILE)
        g = Adw.PreferencesGroup()
        latest, known = set(), set()
        for e in entries:
            app = self._names.get(e["name"])
            title = app.title if app is not None else title_from(e["name"])
            row = Adw.ActionRow(title=esc(activity_line(e, title)), subtitle=esc(" · ".join(filter(None, (
                when_text(e["time"]), "in the background" if e["timer"] else "", e["reason"])))))
            img = Gtk.Image(icon_name=ui_icon("object-select-symbolic", "object-select", "emblem-ok") if e["ok"]
                            else ui_icon("dialog-warning-symbolic", "dialog-warning"))
            img.add_css_class("nova-dep-ok" if e["ok"] else "nova-dep-bad")
            row.add_prefix(img)
            # only the last word on an app can be tried again
            if not e["ok"] and e["name"] not in latest and app is not None and e["verb"] != "uninstall":
                again = Gtk.Button(label="Retry", valign=Gtk.Align.CENTER)
                again.connect("clicked", lambda *_, v=e["verb"], n=e["name"]: self.run_action(v, [n]))
                row.add_suffix(again)
            latest.add(e["name"])
            if e["ok"]:
                known.add(e["name"])
            if app is not None:
                row.set_activatable(True)
                row.connect("activated", lambda *_, n=e["name"]: self.open_app(n))
            g.add(row)
        if entries:
            self.activity_box.append(g)
        # what changed before nova kept a record: all that is known is when
        older = sorted(((last_change(a), a) for a in self._all() if a.is_installed and a["name"] not in known),
                       key=lambda x: -x[0])
        older = [(t, a) for t, a in older if t]
        if older:
            g = Adw.PreferencesGroup(title="Earlier", description="The last time each of these was installed or "
                                     "updated, from before nova kept a record")
            for t, a in older:
                row = Adw.ActionRow(title=esc(" ".join((a.title, a["ver"]))), subtitle=when_text(t), activatable=True)
                row.add_prefix(tile(a, small=True, scale=self.get_scale_factor()))
                row.connect("activated", lambda *_, n=a["name"]: self.open_app(n))
                g.add(row)
            self.activity_box.append(g)
        self.activity_stack.set_visible_child_name("list" if entries or older else "empty")

    # ── apps and their add-ons ───────────────────────────────────────────
    def _all(self):
        return [self.store.get_item(i) for i in range(self.store.get_n_items())]

    def app_named(self, name):
        return self._names.get(name)

    def host_of(self, app):
        """The app this one belongs to, if that one is listed."""
        return self._names.get(app["host"]) if app["host"] != app["name"] else None

    def addons_of(self, app):
        return self._addons.get(app["name"], [])

    def open_sources(self):
        dlg = PreferencesDialog(self)
        dlg.set_visible_page(dlg.sources)
        dlg.present(self)

    @staticmethod
    def _order(app):
        return (app.title.casefold(), app["name"])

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
            for _line, d in rows:           # decoded here, off the main thread
                own = app_icon_file(d)
                if own:
                    for px in (34, 46):     # as tile() asks for them, in a row and on a card
                        icon_texture(own, px, scale)
            return rows, {}, err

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
        self.title.set_subtitle("Not checked for updates")
        if self.queue:
            self._next_job()
        return False

    def populate(self, rows, texs=None, partial=False):
        """Bring the store in line with a fresh listing, touching only what
        changed (U2). Rows whose porcelain line is the same keep their App
        object, so their cards and rows — icon, scroll position, a "Queued"
        label — survive; only the changed run in the middle is spliced."""
        texs = texs or {}
        rows = sorted(rows, key=lambda x: self._order(App(x[1])))
        # One small edit per difference: a row whose line is unchanged stays
        # put (its widget too), a row that moved is moved, a changed one is
        # replaced in place. A single wide splice would rebuild every card it
        # covered, and a sort by status moves rows on most refreshes.
        new_set = {line for line, _ in rows}
        # only a line that is in the store can be further down in it: looking
        # for the others walked the whole list once per new app
        old_set = {a.line for a in self._all()}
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
                      if self.store.get_item(k).line == line), None) if line in old_set else None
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
                    b.add_css_class(b.nova_css)
        self._names = {a["name"]: a for a in self._all()}
        self._addons = {}
        for a in self._all():
            if a["host"] and a["host"] != a["name"]:
                self._addons.setdefault(a["host"], []).append(a)
        entries = Gio.AppInfo.get_all()         # once, not once per app
        found = ((a["name"], app_launcher(a, a["desktop_id"], entries)) for a in self._all())
        self._launchers = {n: info for n, info in found if info is not None}
        if not partial:
            self._last_check = time.time()
        self._fill_side()
        self._fill_apps()
        self._fill_updates(partial)
        if self.view == "activity:":
            self._fill_activity()
        if self.page is not None:
            self.page.sync()
        if partial:              # the local half: the remotes are still being asked
            self.title.set_subtitle("Checking for updates…")
            return False
        self.refreshing = False
        self.set_busy(False, "")
        self.title.set_subtitle("")
        if self.queue:           # clicked while the listing was being checked
            self._next_job()
        return False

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
            also, shown = {}, {}
            for name, *_ in apps:
                try:
                    out = subprocess.run([self.nova, "info", "--porcelain", "--", name],
                                         capture_output=True, text=True,
                                         stdin=subprocess.DEVNULL, timeout=120).stdout
                except Exception:  # noqa: BLE001
                    out = ""
                also[name], shown[name] = root_plan(out)
                if not also[name]:
                    del also[name]
            GLib.idle_add(self._show_confirm_root, verb, names, apps, also, shown)

        threading.Thread(target=worker, daemon=True).start()

    def _show_confirm_root(self, verb, names, apps, also, shown=None):
        # shown: what this dialog names as the release root will run, per app.
        # The same commits go to nova with --expect, and root refuses to run
        # anything else (scan finding 1): the question "install this with
        # root access?" is then about one release, not about a name.
        self._asking -= set(names)
        shown = shown or {}
        # Without the release there is nothing to ask about, and the install
        # would run whichever there is by then.
        blind = not_looked_up([name for name, *_ in apps], also, shown)
        if blind:
            if not self.busy:
                self.title.set_subtitle("")
            dlg = Adw.AlertDialog(
                heading="Could not look up the release",
                body="nova could not find out which release of %s root would install, so nothing was "
                     "installed. Is the source reachable?" % ", ".join(blind))
            dlg.add_response("cancel", "Close")
            dlg.add_response("again", "Try Again")
            dlg.set_response_appearance("again", Adw.ResponseAppearance.SUGGESTED)
            dlg.set_close_response("cancel")
            dlg.connect("response", lambda _d, r: r == "again" and self.run_action(verb, names))
            dlg.present(self)
            return False
        expect = expect_args({**also_expected(shown), **shown})
        parts, unknown = [], []
        for name, url, origin, known, reason in apps:
            t = "<b>%s</b>\n%s\n<small>from %s%s</small>" % (
                esc(name),
                esc(reason or "installs files and services outside your home directory"),
                esc(url), (" (%s)" % esc(origin)) if origin else "")
            rel = shown.get(name, {}).get("system")
            if rel:
                t += "\n<small>as root: release %s (%s)</small>" % (esc(rel[1] or "?"), esc(rel[0][:12]))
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
                self._register_then(unknown, verb, names, expect)
            elif r == "install":
                self.run_action(verb, names, confirmed=True, expect=expect)
        dlg.connect("response", on_response)
        if not self.busy:
            self.title.set_subtitle("")
        dlg.present(self)
        return False

    def _register_then(self, urls, verb, names, expect=()):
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
                self.run_action(verb, names, confirmed=True, expect=expect)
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

    def run_action(self, verb, names, confirmed=False, purge=False, expect=()):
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
                # its answer takes a moment: a second click must not ask twice
                if set(names) & self._asking:
                    return
                self._asking |= set(names)
                self._confirm_root(verb, names, root_apps)
                return
        self._mark_queued(names)     # _next_job relabels them "Running…" if they start now
        self._enqueue(dict(kind="action", verb=verb, names=list(names), purge=purge,
                           expect=list(expect)),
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
            expect = list(job.get("expect", ()))
            # Fold the queued jobs of the same kind into one call: one lock,
            # one root confirmation already given, and one password prompt —
            # dispatch hands every system half to a single as_root.
            while (self.queue and self.queue[0]["kind"] == "action"
                   and self.queue[0]["verb"] == verb and self.queue[0]["purge"] == purge):
                nxt = self.queue.pop(0)
                names += [n for n in nxt["names"] if n not in names]
                expect += [e for e in nxt.get("expect", ()) if e not in expect]
            self._active_names = names
            self._mark_queued(names, "Running…")
            # "--": a name is data from a catalog and must never read as an option.
            # A repo called --all.git used to make Install run `nova install --all`.
            argv = ([self.nova, verb] + (["--purge"] if purge else [])
                    + [x for e in expect for x in ("--expect", e)] + ["--"] + names)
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
        btn.remove_css_class(getattr(btn, "nova_css", "suggested-action"))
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
        self.btn_refresh.set_sensitive(not busy)
        self._update_buttons()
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
        # a toast's title is markup: a bare & in an error left it empty
        self.toasts.add_toast(Adw.Toast(title=esc(text)))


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
                    body="Install it first:\ncurl -fsSL https://raw.githubusercontent.com/%s"
                         "/nova-updater/main/get-nova.sh | bash" % ORG)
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

