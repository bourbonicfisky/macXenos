#!/usr/bin/env python3
"""Fails if an app's resources hold any dashboard theme besides Blades.

    check_no_themes.py <Contents/Resources>

Themes are downloads. The page's own build refuses to include one
(vite.config.ts); this looks at what is really going into the DMG.
"""
import json
import pathlib
import re
import sys

UI = pathlib.Path(__file__).resolve().parents[2] / "src/xenia/app/blades_ui"
# The app itself offers this one for download, by name.
DEMO = "Comet Cat"


def classes(css):
    return set(re.findall(r"\.([a-zA-Z][\w-]{4,})", re.sub(r"/\*.*?\*/|url\([^)]*\)", "", css, flags=re.S)))


def unlisted(text):
    """The page without what its theme list says of each theme: the line that
    finds a description by the theme's name, and the descriptions themselves.
    A name anywhere else is not the list's."""
    text = re.sub(r'case\s*"[^"]+":\s*return\s+[\w$]+\("themes\.\w+"\)', "", text)
    return re.sub(r'"themes\.\w+":\s*"(?:[^"\\]|\\.)*"', "", text)


def main():
    resources = pathlib.Path(sys.argv[1])
    page = resources / "blades"
    if not (page / "index.html").is_file():
        sys.exit(f"no dashboard page in {resources}")
    found = [f"theme file {path.relative_to(resources)}" for path in resources.rglob("*.macxenostheme")]
    code = {path: path.read_text("utf-8", "replace") for path in page.rglob("*") if path.suffix in (".js", ".css", ".html")}
    own = set().union(*(classes(path.read_text("utf-8")) for path in (UI / "src").rglob("*.css")))
    # Tailwind's classes are in the app's markup, not in its styles.
    own |= set(re.findall(r"[\w-]+", " ".join(path.read_text("utf-8") for path in (UI / "src").rglob("*.tsx"))))
    built = set().union(*(classes(text) for path, text in code.items() if path.suffix == ".css"))
    pictures = {path.stat().st_size: path for path in page.rglob("*") if path.is_file()}
    # Themes may override dashboard labels (e.g. Day becomes Dusk).
    # Shared keys alone do not indicate that the override was bundled.
    named = {path: unlisted(text) for path, text in code.items()}
    english = (UI / "src/i18n/en.ts").read_text("utf-8")
    shared = set(re.findall(r'^\s*"([^"]+)":', english, re.M))
    for about in (UI / "themes").glob("*/*/theme.json"):
        name = json.loads(about.read_text("utf-8"))["name"]
        for path, text in named.items():
            if name != DEMO and name in text:
                found.append(f"the name {name} in {path.name}")
        style = about.with_name("style.css")
        for style_class in sorted((classes(style.read_text("utf-8")) - own) & built if style.is_file() else ()):
            found.append(f"{name}'s style .{style_class}")
        strings = about.with_name("strings.json")
        keys = json.loads(strings.read_text("utf-8"))["en"] if strings.is_file() else {}
        for path, text in code.items():
            for key, value in keys.items():
                marker = f'"{key}":'
                if key in shared:
                    marker += json.dumps(value, ensure_ascii=False)
                if marker in text:
                    found.append(f"{name}'s text {key} in {path.name}")
        for art in about.parent.glob("art/*"):
            twin = pictures.get(art.stat().st_size)
            if twin and twin.read_bytes() == art.read_bytes():
                found.append(f"{name}'s {art.name} as {twin.relative_to(resources)}")
    if found:
        sys.exit("only Blades may be in the app, but it has:\n  " + "\n  ".join(found))
    print("Themes in the app: Blades only")


if __name__ == "__main__":
    main()
