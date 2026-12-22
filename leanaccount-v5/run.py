"""Run V5 in disposable source trees. Never edit the checked-out wallet."""
import argparse
import hashlib
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tarfile
import tempfile

if sys.version_info < (3, 12):
    sys.exit("Python 3.12 or later is required.")

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
CACHE = ROOT / "cache/v5"
PINS = {"24": "4b850eee1656abe5b802fdb51ddddc6e9e19b7ca",
        "25": "6c262deb0d65c50765366a52cab713c2c016ae49"}
BASE = "c7b41de06c2dd47e38de9a50174bd767f01b182c"
UPSTREAM = "https://github.com/kassandraoftroy/lean-account.git"
PATHS = ("src", "test", "script", "yul", "foundry.toml")


def git(*args, cwd=ROOT):
    return sp.check_output(["git", *args], cwd=cwd, text=True).strip()


def fetch_pins():
    """Add the pinned upstream commits to the local object store without creating refs."""
    for sha in (BASE, *PINS.values()):
        if sp.run(["git", "cat-file", "-e", sha + "^{commit}"], cwd=ROOT, stderr=sp.DEVNULL).returncode:
            sp.run(["git", "fetch", "--depth", "1", "--no-tags", "--no-write-fetch-head", UPSTREAM, sha],
                   cwd=ROOT, check=True)


def fingerprint(folder):
    digest = hashlib.sha256()
    for path in sorted(folder.rglob("*")):
        if path.is_file():
            digest.update(path.relative_to(folder).as_posix().encode() + b"\0")
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def sources(n, dest):
    cached = CACHE / "upstream" / n
    if cached.exists():
        if fingerprint(cached) != (HERE / f"pr{n}/snapshot.sha256").read_text().strip():
            raise ValueError(f"Cached source mismatch in {cached}")
        shutil.copytree(cached, dest, dirs_exist_ok=True)
    else:
        with tempfile.TemporaryFile() as archive:
            sp.run(["git", "archive", PINS[n], *PATHS], cwd=ROOT, stdout=archive, check=True)
            archive.seek(0)
            with tarfile.open(fileobj=archive) as tf:
                tf.extractall(dest, filter="data")


def change(path, old, new):
    text = path.read_text()
    if text.count(old) != 1:
        raise ValueError(f"Expected exactly one occurrence of {old!r} in {path}")
    path.write_text(text.replace(old, new))


def build(n, experiment, full, extra):
    label = f"pr{n}" + ("-init" if experiment else "")
    print(label, PINS[n], "local hook backport" if n == "24" else "upstream hook", flush=True)
    dest = CACHE / label
    dest.mkdir(parents=True, exist_ok=True)
    for sub in PATHS:
        path = dest / sub
        if path.is_symlink() or path.is_file():
            path.unlink()
        elif path.exists():
            shutil.rmtree(path)
    sources(n, dest)
    lib = dest / "lib"
    if not lib.exists():
        lib.symlink_to(ROOT / "lib", target_is_directory=True)
    if lib.resolve() != (ROOT / "lib").resolve():
        raise ValueError("Unexpected dependencies")
    for path in [*HERE.glob("*.sol"), *(HERE / f"pr{n}").glob("*.sol")]:
        shutil.copyfile(path, dest / ("test" if path.name.endswith(".t.sol") else "src") / path.name)
    core = dest / "src/PortableAccountCore.sol"
    wallet = dest / "src/AccountV5.sol"
    if n == "24":
        auth = "function _authorizeMigration() internal virtual;"
        prepare = "function _prepareMigration(address target, bytes calldata initData) internal {"
        change(core, auth, auth + "\n    function _checkMigration(address target) internal view virtual {}")
        change(core, prepare, prepare + "\n        _checkMigration(target);")
    if experiment:
        change(core, "_checkMigration(target);", "_checkMigration(target, initData);")
        # Forward to the original hook so existing one-argument policies still run.
        hook = "function _checkMigration(address target) internal view virtual {}"
        change(core, hook, hook + "\n    function _checkMigration(address target, bytes calldata) internal view virtual {"
               "\n        _checkMigration(target);\n    }")
        change(wallet, "_checkMigration(address target)", "_checkMigration(address target, bytes calldata initData)")
        change(wallet, "        // Upstream exposes only the destination to the hook.\n"
               "        if (b.total != 0) require(setup.length == 0, NotCompatible());\n", "")
        change(wallet, "target == peer &&", "initData.length == 0 && target == peer &&")
    selection = [] if full else ["--match-contract", "^V5Test$"]
    sp.run(["forge", "test", *selection, *extra], cwd=dest, check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pr", choices=PINS)
    parser.add_argument("--init-data", action="store_true", help="test proposed two-argument hook locally")
    parser.add_argument("--full", action="store_true", help="include upstream tests")
    args, extra = parser.parse_known_args()
    fetch_pins()
    for line in git("ls-tree", BASE, "lib/").splitlines():
        _, kind, sha, name = line.split()
        if kind == "commit" and git("rev-parse", "HEAD", cwd=ROOT / name) != sha:
            raise ValueError(f"Unexpected dependency revision for {name}")
    for branch in [args.pr] if args.pr else PINS:
        build(branch, args.init_data, args.full, extra)
