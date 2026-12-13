#!/usr/bin/env python3
"""Static quality checks for DBS HTML pages and their inline JavaScript."""
from html.parser import HTMLParser
from pathlib import Path
import subprocess
import tempfile

PAGES = ("index.html", "dashboard.html", "orders.html", "store.html")


class PageParser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=False)
        self.ids = set()
        self.duplicates = set()
        self.inline_scripts = []
        self._capture_script = False
        self._script_has_src = False
        self._script_parts = []

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        element_id = attrs.get("id")
        if element_id:
            if element_id in self.ids:
                self.duplicates.add(element_id)
            self.ids.add(element_id)
        if tag.lower() == "script":
            self._capture_script = True
            self._script_has_src = bool(attrs.get("src"))
            self._script_parts = []

    def handle_data(self, data):
        if self._capture_script and not self._script_has_src:
            self._script_parts.append(data)

    def handle_endtag(self, tag):
        if tag.lower() == "script" and self._capture_script:
            source = "".join(self._script_parts)
            if source.strip() and not self._script_has_src:
                self.inline_scripts.append(source)
            self._capture_script = False
            self._script_has_src = False
            self._script_parts = []


def main():
    failures = []
    checked_scripts = 0
    with tempfile.TemporaryDirectory() as temp_dir:
        for page in PAGES:
            path = Path(page)
            if not path.is_file():
                failures.append(f"{page}: file not found")
                continue
            parser = PageParser()
            parser.feed(path.read_text(encoding="utf-8"))
            parser.close()
            if parser.duplicates:
                failures.append(f"{page}: duplicate HTML IDs: {', '.join(sorted(parser.duplicates))}")
            for number, source in enumerate(parser.inline_scripts, start=1):
                js_path = Path(temp_dir) / f"{path.stem}-{number}.js"
                js_path.write_text(source, encoding="utf-8")
                result = subprocess.run(
                    ["node", "--check", str(js_path)],
                    text=True,
                    capture_output=True,
                    check=False,
                )
                checked_scripts += 1
                if result.returncode:
                    failures.append(f"{page} inline script {number}:\n{result.stderr.strip()}")

    if failures:
        print("\n".join(failures))
        raise SystemExit(1)
    print(f"PASS: checked {len(PAGES)} HTML pages and {checked_scripts} inline JavaScript blocks; no duplicate IDs.")


if __name__ == "__main__":
    main()
