#!/usr/bin/env python3
"""Fail when any of NeatSafari's four locales is missing a message or a format placeholder."""
from pathlib import Path
import json
import re
import sys

ROOT = Path(__file__).resolve().parent.parent
APP_LOCALES = {
    "en": ROOT / "App/Resources/en.lproj/Localizable.strings",
    "zh_Hant": ROOT / "App/Resources/zh-Hant.lproj/Localizable.strings",
    "zh_Hans": ROOT / "App/Resources/zh-Hans.lproj/Localizable.strings",
    "ja": ROOT / "App/Resources/ja.lproj/Localizable.strings",
}
EXT_LOCALES = {code: ROOT / "extension/_locales" / code / "messages.json"
               for code in ("en", "zh_TW", "zh_CN", "ja")}
PLACEHOLDER = re.compile(r"%(?:\d+\$)?[-+0-9.#]*[@ds%]")
STRING_LINE = re.compile(r'^\s*"((?:\\.|[^"\\])*)"\s*=\s*"((?:\\.|[^"\\])*)"\s*;\s*$')


def fail(message: str) -> None:
    print("ERROR: " + message, file=sys.stderr)


def load_app_strings(path: Path) -> dict[str, str]:
    result: dict[str, str] = {}
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        stripped = line.strip()
        if not stripped or stripped.startswith("/*") or stripped.startswith("//"):
            continue
        match = STRING_LINE.match(line)
        if not match:
            raise ValueError(f"{path.relative_to(ROOT)}:{number}: unparsable .strings line")
        result[match.group(1)] = match.group(2)
    return result


def main() -> int:
    errors = 0
    app_tables = {code: load_app_strings(path) for code, path in APP_LOCALES.items()}
    ext_tables = {code: json.loads(path.read_text(encoding="utf-8")) for code, path in EXT_LOCALES.items()}
    for label, tables in (("app", app_tables), ("extension", ext_tables)):
        reference = next(iter(tables.values()))
        for code, table in tables.items():
            for key in reference.keys() - table.keys():
                fail(f"{label} {code}: missing key from catalog: {key}")
                errors += 1
            if label == "extension":
                for key, value in table.items():
                    if not isinstance(value, dict) or not isinstance(value.get("message"), str):
                        fail(f"{label} {code}: bad message entry: {key}")
                        errors += 1
        if label == "app":
            reference_placeholders = {k: PLACEHOLDER.findall(v) for k, v in reference.items()}
            for code, table in tables.items():
                for key, value in table.items():
                    if not value.strip():
                        fail(f"app {code}: empty message: {key}")
                        errors += 1
                    if key in reference and PLACEHOLDER.findall(value) != reference_placeholders[key]:
                        fail(f"app {code}: placeholder mismatch for {key}: {value!r}")
                        errors += 1

    swift_sources = "\n".join(p.read_text(encoding="utf-8") for p in (ROOT / "App/Sources").glob("*.swift"))
    swift_keys = set(re.findall(r'L10n\.[tf]\("([^"]+)"', swift_sources))
    for key in sorted(swift_keys - app_tables["en"].keys()):
        fail(f"app: Swift references missing localization key: {key}")
        errors += 1

    js_sources = "\n".join(p.read_text(encoding="utf-8") for p in (ROOT / "extension").glob("*.js"))
    js_keys = set(re.findall(r"\bt\(['\"]([^'\"]+)['\"]", js_sources))
    for key in sorted(js_keys - ext_tables["en"].keys()):
        fail(f"extension: JavaScript references missing localization key: {key}")
        errors += 1
    manifest = json.loads((ROOT / "extension/manifest.json").read_text(encoding="utf-8"))
    for placeholder in re.findall(r"__MSG_([A-Za-z0-9_]+)__", json.dumps(manifest)):
        if placeholder not in ext_tables["en"]:
            fail(f"extension: manifest references missing localization key: {placeholder}")
            errors += 1

    if errors:
        print(f"Localization check failed: {errors} problem(s)")
        return 1
    print(f"Localization check passed: app {len(app_tables['en'])} keys x {len(app_tables)} locales; "
          f"extension {len(ext_tables['en'])} keys x {len(ext_tables)} locales")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
