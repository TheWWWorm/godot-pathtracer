"""Copies the addon into a game: python tools/vendor.py path/to/game

Replaces <game>/addons/godot_pathtracer, and records the commit it came from
in its VERSION file. Refuses when that copy was edited since the last time.
"""
import hashlib
import pathlib
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
ADDON = ROOT / "addons" / "godot_pathtracer"


def digest(folder, *, legacy_windows=False):
    """One hash of every file but VERSION and Godot's own .uid files, whatever its line endings."""
    total = hashlib.sha256()
    # WindowsPath sorts without regard to case. Use the same order everywhere,
    # but still recognise copies made by the old Windows tool.
    order = pathlib.PureWindowsPath if legacy_windows else pathlib.PurePosixPath
    for path in sorted(folder.rglob("*"), key=lambda p: order(p.relative_to(folder))):
        if path.is_file() and path.name != "VERSION" and path.suffix != ".uid":
            total.update(path.relative_to(folder).as_posix().encode())
            total.update(path.read_bytes().replace(b"\r\n", b"\n"))
    return total.hexdigest()[:16]


def git(*args):
    return subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, text=True).stdout.strip()


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    game = pathlib.Path(sys.argv[1])
    if not (game / "project.godot").is_file():
        sys.exit(f"{game} is not a Godot project")
    target = game / "addons" / "godot_pathtracer"
    if target.exists() and "--force" not in sys.argv:
        version = target / "VERSION"
        recorded = version.read_text().split() if version.is_file() else []
        current = digest(target)
        if current not in recorded and current != digest(ADDON) and digest(target, legacy_windows=True) not in recorded:
            sys.exit(f"{target} was edited there: bring that change here first, or pass --force to lose it")
    if target.exists():
        shutil.rmtree(target)
    shutil.copytree(ADDON, target)
    dirty = "-changed" if git("status", "--porcelain", "--", "addons") else ""
    line = f"{(ADDON / 'VERSION').read_text().strip()} {git('rev-parse', '--short', 'HEAD')}{dirty} {digest(target)}\n"
    (target / "VERSION").write_text(line, newline="\n")
    print(f"{target}: {line.strip()}")


main()
