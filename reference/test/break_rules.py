"""Remove one rule at a time from a temporary copy. At least one test must fail each time."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import shutil
import subprocess as sp
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
RULES = {
    "successor consent": ("require(!refused, SuccessorRefused(by));", "refused; by;"),
    "listed rights only": ("            if (b.open[i] == id) return true;\n        }\n        return false;", "        }\n        return true;"),
    "pledge used up": ("b.pledged[id] -= used;", ""),
    "exercise clamp": ("paid = amount < c.outstanding ? amount : c.outstanding;", "require(amount <= c.outstanding); paid = amount;"),
    "settlement refund": ("if (paid < amount) _sendEth(payable(msg.sender), amount - paid);", ""),
    "no generic calls": ("require(_book().open.length == 0, RightsOpen());", ""),
    "no pledged token transfer": ("require(pledgedShares(address(token)) == 0, RightsOpen());", ""),
    "no deposit of pledged shares": ("require(pledgedShares(address(asset)) == 0, RightsOpen());", ""),
    "pledge floor": ("require(left >= held[i] || left >= b.pledged[id], Unbacked());", "left;"),
    "eth floor": ("require(address(this).balance >= held[n] || address(this).balance >= reservedEth(), Unbacked());", ""),
    "senior floors in exercise": ("_requireKept(balances, id);", "balances;"),
    "later vaults never called": ("_balances(id);", "_balances(type(uint256).max);"),
    "consent bound to one grant": ("abi.encode(id, b.grant[id], ", "abi.encode(id, "),
    "clean list at opening": ("require(b.open[i] > previous && b.open[i] < id, Terms());", ""),
    "refusal by ID zero": ("require(!refused, SuccessorRefused(by));", "refused; require(by == 0, SuccessorRefused(by));"),
    "floor on token payments": ("uint256 amount) external guarded onlySigner keepsPledges {", "uint256 amount) external guarded onlySigner {"),
    "delivery of collateral": ("""require(asset.balanceOf(c.beneficiary) >= beforePayment + paid, PaymentFailed());
            uint256 used""", "uint256 used"),
    "hidden record reported": ("if (c.status == Status.Open && !_isOpen(id)) c.status = Status.Missing;", ""),
    "pledge held at opening": ("require(vault.balanceOf(address(this)) >= shares, Unbacked());", ""),
    "no signatures": ("if (b.open.length != 0 || b.busy) return 0xffffffff;", ""),
    "seniority": ("<= available, Unbacked()", "<= type(uint256).max, Unbacked()"),
    "eth spend limit": ("require(amount <= spendableEth(), Unbacked());\n        _sendEth", "_sendEth"),
    "eth backing at opening": ("require(amount <= spendableEth(), Unbacked());\n        id", "id"),
    "eth reserve": ("if (c.profile == NATIVE_PAYMENT) sum += c.outstanding;", "c;"),
    "exercise caller": ("msg.sender == c.beneficiary && block.timestamp >= c.from", "block.timestamp >= c.from"),
    "exercise start": ("block.timestamp >= c.from && block.timestamp < c.until, Unavailable()", "block.timestamp < c.until, Unavailable()"),
    "exercise end": (" && block.timestamp < c.until, Unavailable()", ", Unavailable()"),
    "release caller": ("require(msg.sender == c.beneficiary, Denied());\n        _close", "_close"),
    "expiry": ("require(block.timestamp >= c.until, Unavailable());", ""),
    "duration limit": (" && until <= block.timestamp + b.maxDuration", ""),
    "handover digest": ("require(expected == rightsDigest(), Terms());", ""),
    "settlement value": ("require(msg.value == amount, Terms());", ""),
    "reentrancy": ("&& !b.busy, Denied()", ", Denied()"),
    "open right limit": ("require(n < MAX_OPEN, Terms());", ""),
}


def run(name):
    old, new = RULES[name]
    with tempfile.TemporaryDirectory() as work:
        copy = Path(work) / "reference"
        shutil.copytree(ROOT, copy, ignore=shutil.ignore_patterns("out", "cache"))
        (Path(work) / "lib").symlink_to((ROOT.parent / "lib").resolve())
        wallet = copy / "src/CovenantAccount.sol"
        text = wallet.read_text()
        if text.count(old) != 1:
            return name, f"rule text found {text.count(old)} times", False
        wallet.write_text(text.replace(old, new))
        done = sp.run(["forge", "test", "--offline"], cwd=copy, capture_output=True, text=True)
        output = done.stdout + done.stderr
        failed = sorted(set(re.findall(r"\[FAIL[^\n]*\] (\w+)\(", output)))
        if "Compiler run failed" in output:
            return name, "did not compile", False
        return name, ", ".join(failed) or ("a test failed" if done.returncode else "NOT CAUGHT"), done.returncode != 0


if __name__ == "__main__":
    with ThreadPoolExecutor(3) as pool:
        results = list(pool.map(run, RULES))
    for name, detail, caught in results:
        print(f"{'ok ' if caught else 'BAD'} {name}: {detail}")
    print(f"{sum(r[2] for r in results)} of {len(results)} removals caught")
    sys.exit(not all(r[2] for r in results))
