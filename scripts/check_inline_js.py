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
        self.labels_for = set()
        self.controls_without_names = []
        self.images_without_alt = []
        self.blank_links_without_rel = []
        self.inline_scripts = []
        self._capture_script = False
        self._script_has_src = False
        self._script_parts = []

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        tag = tag.lower()
        element_id = attrs.get("id")
        if element_id:
            if element_id in self.ids:
                self.duplicates.add(element_id)
            self.ids.add(element_id)

        if tag == "label" and attrs.get("for"):
            self.labels_for.add(attrs["for"])

        if tag in ("input", "select", "textarea"):
            if not (tag == "input" and attrs.get("type", "").lower() == "hidden"):
                has_name = bool(
                    attrs.get("aria-label")
                    or attrs.get("data-i18n-aria-label")
                    or attrs.get("aria-labelledby")
                    or attrs.get("title")
                    or (element_id and element_id in self.labels_for)
                )
                if not has_name:
                    self.controls_without_names.append(
                        f"<{tag}> id={element_id or '(missing)'}"
                    )

        if tag == "img" and "alt" not in attrs:
            self.images_without_alt.append(element_id or "(image without id)")

        if tag == "a" and attrs.get("target", "").lower() == "_blank":
            rel = set((attrs.get("rel") or "").lower().split())
            if not {"noopener", "noreferrer"}.issubset(rel):
                self.blank_links_without_rel.append(element_id or "(link without id)")

        if tag == "script":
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
            if parser.controls_without_names:
                failures.append(f"{page}: controls missing accessible names: {', '.join(parser.controls_without_names)}")
            if parser.images_without_alt:
                failures.append(f"{page}: images missing alt attributes: {', '.join(parser.images_without_alt)}")
            if parser.blank_links_without_rel:
                failures.append(f"{page}: target=_blank links need noopener+noreferrer: {', '.join(parser.blank_links_without_rel)}")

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
    print(
        f"PASS: checked {len(PAGES)} HTML pages, {checked_scripts} inline JavaScript blocks, "
        "form-control names, image alt attributes, external-link protections, and duplicate IDs."
    )


if __name__ == "__main__":
    main()
