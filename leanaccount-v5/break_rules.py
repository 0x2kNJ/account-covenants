"""Remove one V5 rule at a time from the #25 build. At least one V5 test must fail each time.

Run `python3 leanaccount-v5/run.py --pr 25` first. It prepares cache/v5/pr25.
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import shutil
import subprocess as sp
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "cache/v5/pr25"
RULES = {
    "migration policy": ("if (b.total != 0) require(target == peer && _family() == b.family, NotCompatible());", "target;b;"),
    "empty setup data": ("if (b.total != 0) require(setup.length == 0, NotCompatible());", "setup;"),
    "spend limit": ("require(p.amount <= free, Unbacked());", "if (p.amount > free) free = p.amount;"),
    "backing at grant": ("require(amount <= spendableBalance(), Unbacked());", ""),
    "grant terms": ("amount > 0 && from < until && until > block.timestamp", "true"),
    "consistent total": ("require(sum == b.total, Terms());", "sum;"),
    "rights before this period": ("id >= b.start && ", ""),
    "rights after the last ID": (" && id <= b.last, Unavailable()", ", Unavailable()"),
    "claim caller": ("require(msg.sender == r.beneficiary && block.timestamp >= r.from", "require(block.timestamp >= r.from"),
    "claim start": ("block.timestamp >= r.from && ", ""),
    "claim end": (" && block.timestamp < r.until, Unavailable()", ", Unavailable()"),
    "release caller": ("require(msg.sender == r.beneficiary, Denied());", ""),
    "early expiry": ("require(block.timestamp >= r.until, Unavailable());", ""),
    "missing prefund": ("missing != 0 || ", ""),
    "native approval": ("internal pure override {\n        revert Denied();", "internal pure override {"),
}


def run(name):
    old, new = RULES[name]
    with tempfile.TemporaryDirectory() as work:
        copy = Path(work)
        for part in ("src", "test", "script", "yul"):
            shutil.copytree(BUILD / part, copy / part)
        shutil.copy(BUILD / "foundry.toml", copy)
        (copy / "lib").symlink_to((ROOT / "lib").resolve())
        wallet = copy / "src/AccountV5.sol"
        text = wallet.read_text()
        if text.count(old) != 1:
            return name, f"rule text found {text.count(old)} times", False
        wallet.write_text(text.replace(old, new))
        done = sp.run(["forge", "test", "--offline", "--match-contract", "^V5Test$"], cwd=copy, capture_output=True, text=True)
        output = done.stdout + done.stderr
        if "Compiler run failed" in output:
            return name, "did not compile", False
        failed = sorted(set(re.findall(r"\[FAIL[^\n]*\] (\w+)\(", output)))
        return name, ", ".join(failed) or "NOT CAUGHT", bool(failed)


if __name__ == "__main__":
    if not BUILD.exists():
        sys.exit("Run python3 leanaccount-v5/run.py --pr 25 first.")
    with ThreadPoolExecutor(3) as pool:
        results = list(pool.map(run, RULES))
    for name, detail, caught in results:
        print(f"{'ok ' if caught else 'BAD'} {name}: {detail}")
    print(f"{sum(r[2] for r in results)} of {len(results)} removals caught")
    sys.exit(not all(r[2] for r in results))
