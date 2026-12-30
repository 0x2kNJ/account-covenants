"""Remove one rule at a time from a temporary copy, one build at a time. At least one test must fail each time."""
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
    "eth floor": ("_requireEthKept(held[n]);", ""),
    "senior floors in exercise": ("_requireKept(balances, id);", "balances;"),
    "later vaults never called": ("_balances(id);", "_balances(type(uint256).max);"),
    "consent bound to one grant": ("abi.encode(id, numbered, closed, ", "abi.encode(numbered, closed, "),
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
    "listed proxy only": (" && acceptsProxy(address(this).codehash)", ""),
    "indicator is never a proxy": (" && !_delegated(address(this))", ""),
    "grants only behind a listed proxy": ("require(_hosted(), Denied());", ""),
    "nothing runs without the slot": ("require(_running() && !b.busy, Denied());", "require(!b.busy, Denied());"),
    "plain proxy always listed": ("_proxies[keccak256(type(ERC1967Proxy).runtimeCode)] = true;", ""),
    "further proxies listed": ("_proxies[proxies[i]] = true;", ""),
    "empty code is not a proxy": ('require(proxies[i] != 0 && proxies[i] != keccak256(""), Terms());', ""),
    "delegated successor": ("_delegated(implementation) || ", ""),
    "successor lists the proxy": (" || _rejectsProxy(implementation)", ""),
    "successor without a list": ("return ok && answer.length == 32 && bytes32(answer) == 0;", "return !ok || bytes32(answer) == 0;"),
    "claim of support": ("interfaceId && _hosted() && ", "interfaceId && "),
    "IDs numbered outside the account": ("id = consents.nextId(b.last);", "id = b.last + 1;"),
    "IDs above those already recorded": ("consents.nextId(b.last)", "consents.nextId(0)"),
    "last ID survives a reset": ("return numbered > _book().last ? numbered : _book().last;", "numbered; return _book().last;"),
    "key of an unnumbered record": ("bool numbered = id <= consents.lastId(address(this));", "bool numbered = true;"),
    "nothing exercisable during a call": ("if (_book().busy || !_running()) return 0;", "if (!_running()) return 0;"),
    "nothing exercisable without the slot": ("if (_book().busy || !_running()) return 0;", "if (_book().busy) return 0;"),
    "exercisable ETH is held": ("return address(this).balance < c.outstanding ? address(this).balance : c.outstanding;", "return c.outstanding;"),
    "a beneficiary is named": ("beneficiary != address(0) && ", ""),
    "beneficiary is not the account": (" && beneficiary != address(this)", ""),
    "nonzero amount": (" && amount > 0, Terms());\n        require(from", ", Terms());\n        require(from"),
    "end after start": ("require(from < until && ", "require("),
    "end after now": (" && until > block.timestamp", ""),
    "opening event": ("emit CovenantOpened(id, beneficiary, profile, amount, from, until, terms);", ""),
    "reduction event": ("emit CovenantReduced(id, c.outstanding);", ""),
    "closing event": ("emit CovenantClosed(id, finalStatus);", ""),
    "delivery of a settlement": ("""_requireEthKept(eth);
            require(asset.balanceOf(c.beneficiary) >= beforePayment + paid, PaymentFailed());""", "_requireEthKept(eth);\n            beforePayment;"),
    "grants by the signer": (""", uint48 until)
        external
        guarded
        onlySigner
        returns (uint256 id)""", """, uint48 until)
        external
        guarded
        returns (uint256 id)"""),
    "collateral grants by the signer": (""") external guarded onlySigner returns (uint256 id) {
        require(shares""", """) external guarded returns (uint256 id) {
        require(shares"""),
    "migration by the signer": ("function migrate(address implementation) external guarded onlySigner", "function migrate(address implementation) external guarded"),
    "indicator matched exactly": ("bytes3(account.code) == 0xef0100", "bytes1(account.code) == 0xef"),
    "eth kept in a settlement": ("_requireEthKept(eth);", "eth;"),
    "no free ETH below the reserve": ("return address(this).balance > reserved ? address(this).balance - reserved : 0;", "return address(this).balance - reserved;"),
    "no claim without a signer": (" && _book().signer != address(0)", ""),
    "initialize only once": ("b.signer == address(0) && first", "first"),
    "consent ends with the right": ("consents.close(id);", ""),
    "key of a closed right": ("bool closed = consents.closed(address(this), id);", "bool closed;"),
    "signer pays": ("function pay(address payable to, uint256 amount) external guarded onlySigner", "function pay(address payable to, uint256 amount) external guarded"),
    "signer calls": ("""        external
        guarded
        onlySigner
        returns (bytes memory)""", """        external
        guarded
        returns (bytes memory)"""),
    "signer rotates": ("function rotateSigner(address next) external guarded onlySigner", "function rotateSigner(address next) external guarded"),
    "signer sets the limit": ("function setMaxDuration(uint48 value) external guarded onlySigner", "function setMaxDuration(uint48 value) external guarded"),
    "signer offers control": ("function offerControl(address next) external guarded onlySigner", "function offerControl(address next) external guarded"),
    "signer pays tokens": ("uint256 amount) external guarded onlySigner keepsPledges {", "uint256 amount) external guarded keepsPledges {"),
    "signer deposits": ("""function depositToVault(IERC4626 vault, uint256 assets)
        external
        guarded
        onlySigner""", """function depositToVault(IERC4626 vault, uint256 assets)
        external
        guarded"""),
    "signer withdraws": ("""function withdrawFromVault(IERC4626 vault, uint256 assets, address to)
        external
        guarded
        onlySigner""", """function withdrawFromVault(IERC4626 vault, uint256 assets, address to)
        external
        guarded"""),
    "control accepted by the one offered": ("require(msg.sender == b.pendingController && msg.sender != address(0), Denied());", ""),
    "offer cleared": ("b.pendingController = address(0);", ""),
    "allowance reset": ("asset.forceApprove(address(vault), 0);", ""),
    "no ETH with a token settlement": ("require(msg.value == 0, Terms());", ""),
    "initialize only behind the slot": ("require(_running() && b.signer", "require(address(this) != SELF && b.signer"),
    "initialize not at the implementation": ("require(_running() && b.signer", "require(b.signer"),
    "first signer is named": (" && first != address(0), Denied()", ", Denied()"),
    "signer is never erased": ("        require(next != address(0), Terms());\n", ""),
    "no ETH at the implementation": ("        require(address(this) != SELF, Denied());\n", ""),
    "accepted successor has code": ("return implementation.code.length != 0 && !refused;", "return !refused;"),
    "migration to code": ("        require(implementation.code.length != 0, Terms());\n", ""),
    "nonzero request": ("        require(amount > 0, Terms());\n", ""),
    "nonzero pledge": ("require(shares > 0 && ", "require("),
    "vault has an asset": (" && vault.asset() != address(0)", ""),
    "handover digest covers the pledge": ("b.covenants[b.open[i]], b.pledged[b.open[i]]", "b.covenants[b.open[i]]"),
    "paid ETH right closes": ("if (c.outstanding == 0) _close(id, c, Status.Exercised);\n", ""),
    "used up pledge closes": ("c.outstanding == 0 || b.pledged[id] == 0", "c.outstanding == 0"),
    "open right limit": ("require(n < MAX_OPEN, Terms());", ""),
}
CONSENTS = "SuccessorConsents.sol"
RULES |= {
    "consents: numbers only rise": ("lastId[msg.sender] = ++id;", "++id;", CONSENTS),
    "consents: number per account": ("        id = lastId[msg.sender];", "        id = lastId[address(0)];", CONSENTS),
    "consents: continue above recorded IDs": ("            id = used;\n", "", CONSENTS),
    "consents: bounded skip": ("require(used - id <= type(uint64).max, IdTooFar());", "", CONSENTS),
    "consents: closing per account": ("closed[msg.sender][id] = true;", "closed[tx.origin][id] = true;", CONSENTS),
    "consents: a numbered right is open": ("delete closed[msg.sender][id];", "", CONSENTS),
    "consents: only for code": ("require(!accepted || implementation.code.length != 0, NoCode());", "", CONSENTS),
    "consents: withdrawal": ("accepted ? implementation.codehash : bytes32(0)", "implementation.codehash", CONSENTS),
    "consents: recorded for the caller": ("_codeHash[msg.sender][account][right][implementation] = codeHash;", "_codeHash[tx.origin][account][right][implementation] = codeHash;", CONSENTS),
    "consents: bound to the account": ("[beneficiary][account][right][implementation] == ", "[beneficiary][msg.sender][right][implementation] == ", CONSENTS),
    "consents: code hash compared": ("_codeHash[beneficiary][account][right][implementation] == implementation.codehash", "_codeHash[beneficiary][account][right][implementation] != 0", CONSENTS),
    "consents: no code is no consent": ("return implementation.code.length != 0\n            && ", "return ", CONSENTS),
    "consents: event": ("emit ConsentChanged(msg.sender, account, right, implementation, codeHash);", "", CONSENTS),
}


def run(name, copy):
    """`copy` is a working copy that is reused, so only the changed contract is compiled again."""
    old, new, *file = RULES[name]
    source = copy / "src" / (file[0] if file else "CovenantAccount.sol")
    text = source.read_text()
    if text.count(old) != 1:
        return f"rule text found {text.count(old)} times", False
    source.write_text(text.replace(old, new))
    done = sp.run(["forge", "test", "--offline"], cwd=copy, capture_output=True, text=True)
    source.write_text(text)
    output = done.stdout + done.stderr
    failed = sorted(set(re.findall(r"\[FAIL[^\n]*\] (\w+)", output)))
    if "Compiler run failed" in output:
        return "did not compile", False
    return ", ".join(failed) or "NOT CAUGHT", bool(failed)


if __name__ == "__main__":
    caught = 0
    with tempfile.TemporaryDirectory() as work:
        copy = Path(work) / "reference"
        shutil.copytree(ROOT, copy, ignore=shutil.ignore_patterns("out", "cache"))
        (Path(work) / "lib").symlink_to((ROOT.parent / "lib").resolve())
        # The unchanged copy has to pass, or every removal would look caught.
        sp.run(["forge", "test", "--offline"], cwd=copy, check=True, stdout=sp.DEVNULL)
        for name in RULES:
            detail, ok = run(name, copy)
            caught += ok
            print(f"{'ok ' if ok else 'BAD'} {name}: {detail}", flush=True)
    print(f"{caught} of {len(RULES)} removals caught")
    sys.exit(caught != len(RULES))
