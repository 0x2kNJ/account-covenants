"""Remove one V5 rule at a time from the #25 build, one build at a time. At least one V5 test must fail each time.

Run `python3 leanaccount-v5/run.py --pr 25` first. It prepares cache/v5/pr25.
"""
from pathlib import Path
import re
import shutil
import subprocess as sp
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "cache/v5/pr25"
RULES = {
    "only the peer": ("target == peer && _family()", "_family()"),
    "peer unchanged since the grant": (" && _family() == b.family, NotCompatible());\n            require(AccountV5", ", NotCompatible());\n            require(AccountV5"),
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
    "delegation to this wallet": (" && !_isDelegated(), Denied()", ", Denied()"),
    "grants behind a listed proxy": (" && acceptsProxy(address(this).codehash), Denied()", ", Denied()"),
    "plain proxy always listed": ("_proxies[keccak256(type(ERC1967Proxy).runtimeCode)] = true;", ""),
    "further proxies listed": ("_proxies[proxies[i]] = true;", ""),
    "empty code is not a proxy": ('require(proxies[i] != 0 && proxies[i] != keccak256(""), Terms());', ""),
    "indicator is never a proxy": ("bytes3(address(this).code) != 0xef0100 && ", ""),
    "peer lists the proxy": ("require(AccountV5(payable(target)).acceptsProxy(address(this).codehash), NotCompatible());", ""),
    "unlisted right reported": ("if (r.state == State.Open && (b.total == 0 || id < b.start || id > b.last)) r.state = State.Missing;", ""),
    "grant event": ("emit Granted(id, to, amount, from, until, b.family);", ""),
    "closing event": ("emit Closed(id, state);", ""),
    "native approval": ("internal pure override {\n        revert Denied();", "internal pure override {"),
}


def run(name, copy):
    """`copy` is a working copy that is reused, so only the changed contract is compiled again."""
    old, new = RULES[name]
    source = copy / "src/AccountV5.sol"
    text = source.read_text()
    if text.count(old) != 1:
        return f"rule text found {text.count(old)} times", False
    source.write_text(text.replace(old, new))
    done = sp.run(TEST, cwd=copy, capture_output=True, text=True)
    source.write_text(text)
    output = done.stdout + done.stderr
    failed = sorted(set(re.findall(r"\[FAIL[^\n]*\] (\w+)", output)))
    if "Compiler run failed" in output:
        return "did not compile", False
    return ", ".join(failed) or "NOT CAUGHT", bool(failed)


TEST = ["forge", "test", "--offline", "--match-contract", "^V5Test$"]

if __name__ == "__main__":
    if not BUILD.exists():
        sys.exit("Run python3 leanaccount-v5/run.py --pr 25 first.")
    caught = 0
    with tempfile.TemporaryDirectory() as work:
        copy = Path(work)
        for part in ("src", "test", "script", "yul"):
            shutil.copytree(BUILD / part, copy / part)
        shutil.copy(BUILD / "foundry.toml", copy)
        (copy / "lib").symlink_to((ROOT / "lib").resolve())
        # The unchanged copy has to pass, or every removal would look caught.
        sp.run(TEST, cwd=copy, check=True, stdout=sp.DEVNULL)
        for name in RULES:
            detail, ok = run(name, copy)
            caught += ok
            print(f"{'ok ' if ok else 'BAD'} {name}: {detail}", flush=True)
    print(f"{caught} of {len(RULES)} removals caught")
    sys.exit(caught != len(RULES))
