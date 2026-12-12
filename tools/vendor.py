"""Copies the addon into a game: python tools/vendor.py path/to/game

Replaces <game>/addons/godot_pathtracer, and records the commit it came from
in its VERSION file. Keeps the game's existing script UIDs. Refuses when
that copy was edited since the last time.
"""
import hashlib
import pathlib
import shutil
import subprocess
import sys
import tempfile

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


def install(game, *, force=False):
    if not (game / "project.godot").is_file():
        sys.exit(f"{game} is not a Godot project")
    target = game.resolve() / "addons" / "godot_pathtracer"
    if target.resolve() == ADDON.resolve():
        sys.exit("Cannot vendor the addon into its own source project")
    current = digest(target) if target.exists() else None
    if current is not None and not force:
        version = target / "VERSION"
        recorded = version.read_text().split() if version.is_file() else []
        if current not in recorded and current != digest(ADDON) and digest(target, legacy_windows=True) not in recorded:
            sys.exit(f"{target} was edited there: bring that change here first, or pass --force to lose it")
    # Finish all copying before moving the old addon out of the way. A
    # failed install should still leave a runnable game.
    target.parent.mkdir(parents=True, exist_ok=True)
    stage = pathlib.Path(tempfile.mkdtemp(prefix=".pt-vendor-", dir=target.parent))
    new, old = stage / "new", stage / "old"
    try:
        shutil.copytree(ADDON, new)
        # A game may have imported a script before the addon shipped its
        # UID. Scenes already reference the project's local identifier.
        for uid in new.rglob("*.gd.uid"):
            local = target / uid.relative_to(new)
            if local.is_file() and local.read_bytes().strip().startswith(b"uid://"):
                shutil.copyfile(local, uid)
        dirty = "-changed" if git("status", "--porcelain", "--", "addons") else ""
        line = f"{(new / 'VERSION').read_text().strip()} {git('rev-parse', '--short', 'HEAD')}{dirty} {digest(new)}\n"
        (new / "VERSION").write_text(line, newline="\n")
        if current is not None:
            if not target.is_dir() or digest(target) != current:
                sys.exit(f"{target} changed while preparing the update")
            target.rename(old)
        try:
            new.rename(target)
        except OSError:
            if old.exists():
                old.rename(target)
            raise
    finally:
        # If even the rollback failed, keep the old files for recovery.
        if not old.exists() or not new.exists():
            shutil.rmtree(stage)
    print(f"{target}: {line.strip()}")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    install(pathlib.Path(sys.argv[1]), force="--force" in sys.argv)
