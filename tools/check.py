"""Runs every check of the addon: python tools/check.py [options]

    --godot PATH    the Godot program (default: the GODOT variable, else "godot")
    --gpu N         the graphics card, as Godot numbers them (default: its choice)
    --all-gpus      one run on each graphics card
    --only WORDS    only the checks whose name holds one of these, comma separated
    --update        save new reference pictures instead of comparing with them

Needs a graphics card with hardware ray tracing: the checks draw real pictures.
Exit code 0 when everything passed.
"""
import argparse
import os
import pathlib
import re
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
# name, arguments for the lab
CHECKS = [
    ("pictures", ["--check"]),
    ("pictures without ray queries", ["--check", "--no-queries"]),
    ("quality", ["--features"]),
    ("features", ["res://lab/gallery.tscn", "--features"]),
    ("budget", ["--budget"]),
    ("guides", ["--guides"]),
    ("fallback prepare", ["--fail=prepare"]),
    ("fallback resize", ["--fail=resize"]),
    ("fallback compile", ["--fail=compile"]),
]
# Lines Godot prints that mean nothing is wrong.
HARMLESS = re.compile(r"OpTypeAccelerationStructureKHR|Unreferenced static string")


def run(godot, gpu, arguments, seconds=300, frames=0):
    command = [godot, "--path", str(ROOT), "--fixed-fps", "60"]
    if frames:
        command += ["--quit-after", str(frames)]
    if gpu is not None:
        command += ["--gpu-index", str(gpu)]
    command += [a for a in arguments if a.startswith("res://")]
    command += ["--"] + [a for a in arguments if not a.startswith("res://")]
    try:
        done = subprocess.run(command, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=seconds)
        return done.returncode, done.stdout + done.stderr
    except subprocess.TimeoutExpired as late:
        output = late.stdout or b""
        return None, output.decode("utf-8", "replace") if isinstance(output, bytes) else output


def card(output):
    found = re.search(r"Using Device #(\d+): (.+)", output)
    return (int(found[1]), found[2].strip()) if found else (None, "an unknown graphics card")


def check(godot, gpu, options):
    """One graphics card. Returns (its name, failures)."""
    name, failures, shown = "", 0, False
    for label, arguments in CHECKS:
        if options.only and not any(word in label for word in options.only.split(",")):
            continue
        started = time.time()
        extra = ["--update"] if options.update and arguments == ["--check"] else []
        code, output = run(godot, gpu, arguments + extra)
        _, name = card(output)
        if not shown:
            print(f"\n{name}")
            shown = True
        problems = [line for line in output.splitlines()
                    if ("SCRIPT ERROR" in line or "Parse Error" in line or line.startswith("CHECK FAIL")) and not HARMLESS.search(line)]
        ended = re.search(r"^CHECKS passed", output, re.M) is not None
        passed = code == 0 and ended and not problems
        failures += 0 if passed else 1
        print(f"  {'ok  ' if passed else 'FAIL'} {label} ({time.time() - started:.0f} s)")
        for line in output.splitlines():
            if line.startswith(("TIME", "MEASURE")):
                print("       " + line)
        if not passed:
            why = problems or (["did not finish in time"] if code is None else output.splitlines()[-8:])
            for line in why[:12]:
                print("       " + line)
    return name, failures


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--godot", default=os.environ.get("GODOT", "godot"))
    parser.add_argument("--gpu", type=int)
    parser.add_argument("--all-gpus", action="store_true")
    parser.add_argument("--only", default="")
    parser.add_argument("--update", action="store_true")
    options = parser.parse_args()
    failures = 0
    if options.all_gpus:
        for index in range(8):
            code, output = run(options.godot, index, [], 60, 3)
            found, _ = card(output)
            if found != index:
                break
            failures += check(options.godot, index, options)[1]
    else:
        failures = check(options.godot, options.gpu, options)[1]
    print("\nAll checks passed." if failures == 0 else f"\n{failures} checks failed.")
    sys.exit(1 if failures else 0)


main()
