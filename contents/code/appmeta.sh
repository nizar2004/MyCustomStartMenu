#!/bin/sh
# =============================================================================
#  appmeta.sh — read the few .desktop keys the native Kickoff model does not
#  expose as roles (XDG Categories, Exec, Keywords, GenericName).
#
#  The app LIST itself comes from Kickoff's org.kde.plasma.private.kicker
#  models (KSycoca: precedence, dedupe, collation, live install/uninstall).
#  This script only enriches the entries the model already handed us, so it
#  runs once per model change — never on every menu open — and reads just
#  the [Desktop Entry] group, untranslated keys.
#
#  Usage:   appmeta.sh <path1.desktop> [path2.desktop …]
#  Output:  one line per file:
#           id \x1f categories \x1f exec \x1f keywords \x1f genericName
# =============================================================================
python3 - "$@" <<'PY'
import sys

SEP = "\x1f"
for path in sys.argv[1:]:
    d = {}
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for ln in f:
                if ln.startswith("[") and not ln.startswith("[Desktop Entry]"):
                    break  # past the main group — stop reading this file
                if ln.startswith("Categories="):
                    d["cat"] = ln[len("Categories="):].strip()
                elif ln.startswith("Exec="):
                    d["exec"] = ln[len("Exec="):].strip()
                elif ln.startswith("Keywords="):
                    d["kw"] = ln[len("Keywords="):].strip()
                elif ln.startswith("GenericName="):
                    d["gen"] = ln[len("GenericName="):].strip()
    except OSError:
        pass
    ident = path.rsplit("/", 1)[-1]
    print(SEP.join((ident, d.get("cat", ""), d.get("exec", ""),
                    d.get("kw", ""), d.get("gen", ""))))
PY
