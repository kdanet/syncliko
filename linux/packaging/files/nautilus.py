"""“Send with Syncliko” in the menu of GNOME Files. Needs nautilus-python, which most distributions offer."""

import locale
import subprocess

from gi.repository import GObject, Nautilus


class Syncliko(GObject.GObject, Nautilus.MenuProvider):
    def get_file_items(self, *args):
        files = [f.get_location().get_path() for f in args[-1] if f.get_uri_scheme() == "file" and not f.is_directory()]
        if not files or len(files) != len(args[-1]):
            return []
        russian = (locale.getlocale(locale.LC_MESSAGES)[0] or "").startswith("ru")
        item = Nautilus.MenuItem(name="Syncliko::Send", label="Отправить через Syncliko" if russian else "Send with Syncliko")
        item.connect("activate", lambda _: subprocess.Popen(["syncliko-window", *files]))
        return [item]
