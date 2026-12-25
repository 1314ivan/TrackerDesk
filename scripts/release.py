"""Prepare versioned links locally or validate a macOS release in CI."""
import argparse
import plistlib
import re
import subprocess
from pathlib import Path

PLIST = Path("Info.plist")
README = Path("README.md")
CHANGELOG = Path("CHANGELOG.md")
PROJECT = "https://github.com/1314ivan/TrackerDesk"
UNRELEASED = "## Не выпущено"


def version_number(version):
    if not re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", version):
        raise SystemExit(f"Ожидается номер версии X.Y.Z, получено {version!r}")
    return tuple(map(int, version.split(".")))


def archive_url(version):
    return f"{PROJECT}/releases/download/v{version}/TrackerDesk-{version}-macOS-arm64.zip"


def prepare(info, version):
    current = info["CFBundleShortVersionString"]
    if version_number(version) <= version_number(current):
        raise SystemExit("Новая версия должна быть выше текущей.")
    changelog = CHANGELOG.read_text()
    before, marker, after = changelog.partition(UNRELEASED)
    pending, next_heading, history = after.partition("\n## ")
    if not marker or not pending.strip() or not next_heading:
        raise SystemExit("Сначала опишите изменения в разделе «Не выпущено».")
    build = int(info["CFBundleVersion"]) + 1
    minimum = info["LSMinimumSystemVersion"].removesuffix(".0")
    release = (f"## {version}\n\n[Скачать TrackerDesk для Mac с чипом Apple]"
               f"({archive_url(version)}) · macOS {minimum} или новее · сборка {build}")
    readme = README.read_text()
    if archive_url(current) not in readme:
        raise SystemExit("Проверьте ссылку на текущий выпуск в README.")
    readme = readme.replace("CHANGELOG.md#" + current.replace(".", ""),
                            "CHANGELOG.md#" + version.replace(".", ""))
    readme = re.sub(rf"(?<![\d.]){re.escape(current)}(?!\d)", version, readme)
    # Preserve the compact formatting of the project's plist.
    xml = PLIST.read_text()
    for key, value in (("CFBundleShortVersionString", version), ("CFBundleVersion", str(build))):
        xml = xml.replace(f"<key>{key}</key><string>{info[key]}</string>",
                          f"<key>{key}</key><string>{value}</string>")
    updated = plistlib.loads(xml.encode())
    if updated["CFBundleShortVersionString"] != version or updated["CFBundleVersion"] != str(build):
        raise SystemExit("Не удалось обновить формат Info.plist.")
    PLIST.write_text(xml)
    README.write_text(readme)
    CHANGELOG.write_text(f"{before}{marker}\n\n{release}\n\n{pending.strip()}\n\n## {history}")
    print(f"TrackerDesk {version}, сборка {build}. Проверьте git diff и запустите ./build.sh.")


def check(info, previous):
    version = info["CFBundleShortVersionString"]
    number = version_number(version)
    if previous:
        old = plistlib.loads(subprocess.check_output(["git", "show", f"{previous}:Info.plist"]))
        if version == old["CFBundleShortVersionString"]:
            return
        if number <= version_number(old["CFBundleShortVersionString"]) or int(info["CFBundleVersion"]) <= int(old["CFBundleVersion"]):
            raise SystemExit("Повысьте версию и номер сборки перед публикацией.")
    link = archive_url(version)
    readme = README.read_text()
    if f"({link})" not in readme or f"({link}.sha256)" not in readme:
        raise SystemExit("Сверьте ссылки на архив и SHA-256 в README.")
    notes = CHANGELOG.read_text().partition(f"\n## {version}\n")[2].split("\n## ", 1)[0].strip()
    if link not in notes or not notes.partition("\n")[2].strip():
        raise SystemExit("В CHANGELOG нет ссылки или описания этого выпуска.")
    notes = notes.replace("](docs/", f"]({PROJECT}/blob/v{version}/docs/")
    notes += "\n\nСборка для Apple Silicon (arm64). Подпись ad hoc, без нотариализации Apple.\n"
    Path("dist").mkdir(exist_ok=True)
    Path("dist/release.md").write_text(notes)
    print(version)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--prepare", metavar="X.Y.Z")
    mode.add_argument("--check", action="store_true")
    mode.add_argument("--since", metavar="COMMIT")
    args = parser.parse_args()
    settings = plistlib.loads(PLIST.read_bytes())
    if args.prepare:
        prepare(settings, args.prepare)
    else:
        check(settings, args.since)
