// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {IAccountCovenants} from "./IAccountCovenants.sol";
import {SuccessorConsents} from "./SuccessorConsents.sol";

/// @notice Reference ERC-1967 account with two covenant profiles behind one lifecycle.
/// @dev Independent of LeanAccount. One signer calls the account directly. Not audited.
///      The account may have run other code before, which could have written any of its storage. Every reserve
///      is therefore computed from the visible list of open rights, and only listed rights can be used.
contract CovenantAccount is IAccountCovenants, IERC1271, IERC165 {
    using SafeERC20 for IERC20;

    /// Terms are empty. The amount is reserved in native ETH.
    bytes32 public constant NATIVE_PAYMENT = keccak256("AccountCovenants.NativePayment");
    /// Terms are abi.encode(address vault, uint256 shares). The amount is in the vault's asset.
    bytes32 public constant VAULT_COLLATERAL = keccak256("AccountCovenants.VaultCollateral");
    uint256 public constant MAX_OPEN = 16;

    struct Book {
        address signer;
        address pendingController;
        uint48 maxDuration;
        bool busy;
        uint256 last;
        uint256[] open;
        mapping(uint256 => Covenant) covenants;
        mapping(uint256 => uint256) pledged;
    }

    /// Not an ERC-7201 location. It is the one earlier versions used, so an account that ran them keeps its signer.
    bytes32 private constant SLOT = keccak256("accountcovenants.reference.book.v1");
    address private immutable SELF = address(this);
    /// Code hashes of the proxies this code grants rights behind. Written in the constructor, into the storage of the
    /// implementation, and never again. An account reads it there. The deployer has to review every proxy listed: none
    /// may let anyone change the implementation, or act as the account, except through this code.
    mapping(bytes32 codeHash => bool) private _proxies;
    SuccessorConsents public immutable consents;

    error Denied();
    error Terms();
    error Unbacked();
    error Unavailable();
    error RightsOpen();
    error SuccessorRefused(uint256 id);
    error PaymentFailed();

    event SignerChanged(address indexed signer);
    event ControlOffered(address indexed next);
    event MaxDurationChanged(uint48 maxDuration);

    function _book() private pure returns (Book storage b) {
        bytes32 slot = SLOT;
        assembly ("memory-safe") { b.slot := slot }
    }

    /// This code runs behind an ERC-1967 slot that names it. Without that, `migrate` would have no effect.
    function _running() private view returns (bool) {
        return address(this) != SELF && ERC1967Utils.getImplementation() == SELF;
    }

    /// Nothing but this code can move the assets or change the code: the account is a listed proxy. Any other proxy may
    /// have an administrator. The key of an EIP-7702 delegated account can act without this code, whatever the
    /// delegation points to.
    function _hosted() private view returns (bool) {
        return _running() && !_delegated(address(this)) && acceptsProxy(address(this).codehash);
    }

    /// Whether this code grants rights behind a proxy with this code hash.
    function acceptsProxy(bytes32 codeHash) public view returns (bool) {
        return address(this) == SELF ? _proxies[codeHash] : CovenantAccount(payable(SELF)).acceptsProxy(codeHash);
    }

    /// Reading the code of a delegated account returns its EIP-7702 indicator and not the code it points to.
    function _delegated(address account) private view returns (bool) {
        return bytes3(account.code) == 0xef0100;
    }

    /// Works behind any ERC-1967 proxy, so that an account that moves here is never locked out. Only grants need a
    /// listed one.
    modifier guarded() {
        Book storage b = _book();
        require(_running() && !b.busy, Denied());
        b.busy = true;
        _;
        b.busy = false;
    }

    modifier onlySigner() {
        require(msg.sender == _book().signer, Denied());
        _;
    }

    /// The action may not lower a pledged vault balance or the ETH reserve below its floor. This checks balances and
    /// not the token address used, because shares or ETH can be reachable through more than one contract.
    modifier keepsPledges() {
        uint256[] memory held = _balances(type(uint256).max);
        _;
        _requireKept(held, type(uint256).max);
    }

    /// Vault balance for each open right with an ID below `before`, then the ETH balance.
    /// Later vaults are never called. The controller could choose one that fails and block an earlier beneficiary.
    function _balances(uint256 before) private view returns (uint256[] memory held) {
        Book storage b = _book();
        uint256 n = b.open.length;
        held = new uint256[](n + 1);
        for (uint256 i; i < n; ++i) {
            Covenant storage c = b.covenants[b.open[i]];
            if (b.open[i] < before && c.profile == VAULT_COLLATERAL) held[i] = _vaultBalance(c);
        }
        held[n] = address(this).balance;
    }

    /// Protects the pledges of rights with an ID below `before`, and all reserved ETH.
    function _requireKept(uint256[] memory held, uint256 before) private view {
        Book storage b = _book();
        uint256 n = b.open.length;
        for (uint256 i; i < n; ++i) {
            uint256 id = b.open[i];
            Covenant storage c = b.covenants[id];
            if (id >= before || c.profile != VAULT_COLLATERAL) continue;
            uint256 left = _vaultBalance(c);
            require(left >= held[i] || left >= b.pledged[id], Unbacked());
        }
        _requireEthKept(held[n]);
    }

    function _requireEthKept(uint256 held) private view {
        require(address(this).balance >= held || address(this).balance >= reservedEth(), Unbacked());
    }

    function _vaultBalance(Covenant storage c) private view returns (uint256) {
        (address vault,) = abi.decode(c.terms, (address, uint256));
        return IERC4626(vault).balanceOf(address(this));
    }

    /// @param proxies Code hashes of further proxies. The plain ERC-1967 proxy of this build is always listed.
    constructor(SuccessorConsents consents_, bytes32[] memory proxies) {
        consents = consents_;
        _proxies[keccak256(type(ERC1967Proxy).runtimeCode)] = true;
        for (uint256 i; i < proxies.length; ++i) {
            // An account whose constructor is still running has the hash of empty code.
            require(proxies[i] != 0 && proxies[i] != keccak256(""), Terms());
            _proxies[proxies[i]] = true;
        }
    }

    /// The implementation has no signer, so ETH sent to its own address could never leave.
    receive() external payable {
        require(address(this) != SELF, Denied());
    }

    /// A claim of support. It does not prove enforcement. Only an account that can grant a right makes it,
    /// so it needs a signer and a listed proxy.
    function supportsInterface(bytes4 id) external view returns (bool) {
        return id == type(IERC165).interfaceId
            || (id == type(IAccountCovenants).interfaceId && _hosted() && _book().signer != address(0));
    }

    /// Call this in the transaction that deploys the proxy or moves an account to this code. Until a signer is set,
    /// anyone can call it. It succeeds behind any ERC-1967 proxy and nowhere else. To grant rights the proxy has to be
    /// listed, so compare its code hash with `acceptsProxy` before funding the account.
    function initialize(address first, uint48 maxDuration_) external {
        Book storage b = _book();
        require(_running() && b.signer == address(0) && first != address(0), Denied());
        b.signer = first;
        b.maxDuration = maxDuration_;
        emit SignerChanged(first);
        emit MaxDurationChanged(maxDuration_);
    }

    // ---------------------------------------------------------------- control and credentials

    function signer() external view returns (address) {
        return _book().signer;
    }

    function maxDuration() external view returns (uint48) {
        return _book().maxDuration;
    }

    /// Key rotation never looks at open rights.
    function rotateSigner(address next) external guarded onlySigner {
        require(next != address(0), Terms());
        _setSigner(next);
    }

    function offerControl(address next) external guarded onlySigner {
        _book().pendingController = next;
        emit ControlOffered(next);
    }

    /// The incoming controller accepts the exact open rights it has inspected. This does not cover assets outside the
    /// pledges, which the current controller can still move. A buyer has to check balances in the same transaction.
    function acceptControl(bytes32 expected) external guarded {
        Book storage b = _book();
        require(msg.sender == b.pendingController && msg.sender != address(0), Denied());
        require(expected == rightsDigest(), Terms());
        _setSigner(msg.sender);
    }

    function _setSigner(address next) private {
        Book storage b = _book();
        b.signer = next;
        b.pendingController = address(0);
        emit SignerChanged(next);
    }

    function setMaxDuration(uint48 value) external guarded onlySigner {
        _book().maxDuration = value;
        emit MaxDurationChanged(value);
    }

    function rightsDigest() public view returns (bytes32 digest) {
        Book storage b = _book();
        digest = keccak256(abi.encode(b.last, b.open));
        for (uint256 i; i < b.open.length; ++i) {
            digest = keccak256(abi.encode(digest, b.covenants[b.open[i]], b.pledged[b.open[i]]));
        }
    }

    // ---------------------------------------------------------------- account actions

    /// Unrestricted calls exist only while no right is open. An approval given here outlives the call.
    function execute(address target, uint256 value, bytes calldata data)
        external
        guarded
        onlySigner
        returns (bytes memory)
    {
        require(_book().open.length == 0, RightsOpen());
        (bool ok, bytes memory output) = target.call{value: value}(data);
        require(ok, PaymentFailed());
        return output;
    }

    function pay(address payable to, uint256 amount) external guarded onlySigner {
        require(amount <= spendableEth(), Unbacked());
        _sendEth(to, amount);
    }

    /// Moves a token no open right depends on, including a vault's underlying asset.
    function payToken(IERC20 token, address to, uint256 amount) external guarded onlySigner keepsPledges {
        require(pledgedShares(address(token)) == 0, RightsOpen());
        token.safeTransfer(to, amount);
    }

    /// Adds to a position. Leaves no allowance behind.
    function depositToVault(IERC4626 vault, uint256 assets)
        external
        guarded
        onlySigner
        keepsPledges
        returns (uint256 shares)
    {
        IERC20 asset = IERC20(vault.asset());
        require(pledgedShares(address(asset)) == 0, RightsOpen());
        asset.forceApprove(address(vault), assets);
        shares = vault.deposit(assets, address(this));
        asset.forceApprove(address(vault), 0);
    }

    /// Takes out shares above the pledge at their current value. Yield on pledged shares stays with them.
    function withdrawFromVault(IERC4626 vault, uint256 assets, address to)
        external
        guarded
        onlySigner
        keepsPledges
        returns (uint256 shares)
    {
        shares = vault.withdraw(assets, to, address(this));
    }

    /// No signatures while a right is open. A permit could otherwise move pledged tokens.
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        Book storage b = _book();
        if (b.open.length != 0 || b.busy) return 0xffffffff;
        bytes32 bound = keccak256(abi.encode(block.chainid, address(this), hash));
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecoverCalldata(bound, signature);
        return err == ECDSA.RecoverError.NoError && recovered == b.signer
            ? IERC1271.isValidSignature.selector
            : bytes4(0xffffffff);
    }

    // ---------------------------------------------------------------- creation

    function openNativePayment(address payable beneficiary, uint256 amount, uint48 from, uint48 until)
        external
        guarded
        onlySigner
        returns (uint256 id)
    {
        require(amount <= spendableEth(), Unbacked());
        id = _open(beneficiary, NATIVE_PAYMENT, amount, from, until, "");
    }

    /// Pledges shares the account already holds. Later rights over the same shares rank behind earlier ones.
    function openVaultCollateral(
        address beneficiary,
        IERC4626 vault,
        uint256 shares,
        uint256 amount,
        uint48 from,
        uint48 until
    ) external guarded onlySigner returns (uint256 id) {
        require(shares > 0 && vault.asset() != address(0), Terms());
        require(vault.balanceOf(address(this)) >= shares, Unbacked());
        id = _open(beneficiary, VAULT_COLLATERAL, amount, from, until, abi.encode(vault, shares));
        _book().pledged[id] = shares;
    }

    function _open(address beneficiary, bytes32 profile, uint256 amount, uint48 from, uint48 until, bytes memory terms)
        private
        returns (uint256 id)
    {
        Book storage b = _book();
        require(_hosted(), Denied());
        require(beneficiary != address(0) && beneficiary != address(this) && amount > 0, Terms());
        require(from < until && until > block.timestamp && until <= block.timestamp + b.maxDuration, Terms());
        uint256 n = b.open.length;
        require(n < MAX_OPEN, Terms());
        // Numbered outside the account. Other code may have reset or erased what is stored here.
        id = consents.nextId(b.last);
        b.last = id;
        // Earlier code may have left a list. It must hold distinct nonzero IDs in order, all below the new one.
        uint256 previous;
        for (uint256 i; i < n; ++i) {
            require(b.open[i] > previous && b.open[i] < id, Terms());
            previous = b.open[i];
        }
        b.covenants[id] = Covenant(beneficiary, profile, from, until, Status.Open, amount, terms);
        b.open.push(id);
        emit CovenantOpened(id, beneficiary, profile, amount, from, until, terms);
    }

    // ---------------------------------------------------------------- discovery and allocation

    function lastCovenantId() external view returns (uint256) {
        uint256 numbered = consents.lastId(address(this));
        return numbered > _book().last ? numbered : _book().last;
    }

    function openCovenants() external view returns (uint256[] memory) {
        return _book().open;
    }

    /// A record that is not listed was never granted by this code and is reported as missing.
    function covenant(uint256 id) external view returns (Covenant memory c) {
        c = _book().covenants[id];
        if (c.status == Status.Open && !_isOpen(id)) c.status = Status.Missing;
    }

    function spendableEth() public view returns (uint256) {
        uint256 reserved = reservedEth();
        return address(this).balance > reserved ? address(this).balance - reserved : 0;
    }

    function reservedEth() public view returns (uint256 sum) {
        Book storage b = _book();
        for (uint256 i; i < b.open.length; ++i) {
            Covenant storage c = b.covenants[b.open[i]];
            if (c.profile == NATIVE_PAYMENT) sum += c.outstanding;
        }
    }

    /// Shares still committed to one right. Exercise uses them up.
    function pledgeRemaining(uint256 id) external view returns (uint256) {
        return _book().pledged[id];
    }

    /// Rights over one vault overlap, so the floor is the largest remaining pledge and not their sum.
    function pledgedShares(address vault) public view returns (uint256) {
        return _floor(vault, type(uint256).max);
    }

    function _floor(address vault, uint256 before) private view returns (uint256 floor) {
        Book storage b = _book();
        for (uint256 i; i < b.open.length; ++i) {
            uint256 id = b.open[i];
            Covenant storage c = b.covenants[id];
            if (id >= before || c.profile != VAULT_COLLATERAL) continue;
            (address held,) = abi.decode(c.terms, (address, uint256));
            if (held == vault && b.pledged[id] > floor) floor = b.pledged[id];
        }
    }

    /// Shares this right can reach now. Everything pledged to an earlier open right is out of reach.
    function availableShares(uint256 id) public view returns (uint256) {
        Covenant storage c = _book().covenants[id];
        if (!_isOpen(id) || c.profile != VAULT_COLLATERAL) return 0;
        (address vault,) = abi.decode(c.terms, (address, uint256));
        uint256 shares = _book().pledged[id];
        uint256 held = IERC4626(vault).balanceOf(address(this));
        uint256 senior = _floor(vault, id);
        if (held <= senior) return 0;
        held -= senior;
        return held < shares ? held : shares;
    }

    /// Zero during another call of the account, when `exercise` is refused.
    function exercisable(uint256 id) external view returns (uint256) {
        Covenant storage c = _book().covenants[id];
        if (_book().busy || !_running()) return 0;
        if (!_isOpen(id) || block.timestamp < c.from || block.timestamp >= c.until) return 0;
        if (c.profile == NATIVE_PAYMENT) {
            return address(this).balance < c.outstanding ? address(this).balance : c.outstanding;
        }
        (address vault,) = abi.decode(c.terms, (address, uint256));
        uint256 value = IERC4626(vault).previewRedeem(availableShares(id));
        return value < c.outstanding ? value : c.outstanding;
    }

    // ---------------------------------------------------------------- exercise and discharge

    /// A payment by someone else can land first, so a larger request pays what is left.
    function exercise(uint256 id, uint256 amount) external guarded returns (uint256 paid) {
        Covenant storage c = _openRight(id);
        require(msg.sender == c.beneficiary && block.timestamp >= c.from && block.timestamp < c.until, Unavailable());
        paid = _reduce(id, c, amount);
        if (c.profile == NATIVE_PAYMENT) {
            if (c.outstanding == 0) _close(id, c, Status.Exercised);
            _sendEth(payable(c.beneficiary), paid);
        } else {
            Book storage b = _book();
            (address vault,) = abi.decode(c.terms, (address, uint256));
            uint256 available = availableShares(id);
            uint256 held = IERC4626(vault).balanceOf(address(this));
            uint256[] memory balances = _balances(id);
            IERC20 asset = IERC20(IERC4626(vault).asset());
            uint256 beforePayment = asset.balanceOf(c.beneficiary);
            IERC4626(vault).withdraw(paid, c.beneficiary, address(this));
            require(asset.balanceOf(c.beneficiary) >= beforePayment + paid, PaymentFailed());
            uint256 used = held - IERC4626(vault).balanceOf(address(this));
            require(used <= available, Unbacked());
            _requireKept(balances, id);
            b.pledged[id] -= used;
            // Nothing is left to enforce once the pledge is used up, even if a debt remains outside the account.
            if (c.outstanding == 0 || b.pledged[id] == 0) _close(id, c, Status.Exercised);
        }
    }

    /// Anyone can pay. A token payer approves this account, and its controller could later spend any allowance left
    /// over. Approve the exact amount, in the same transaction where possible.
    function settle(uint256 id, uint256 amount) external payable guarded returns (uint256 paid) {
        Covenant storage c = _openRight(id);
        paid = _reduce(id, c, amount);
        if (c.outstanding == 0) _close(id, c, Status.Settled);
        if (c.profile == NATIVE_PAYMENT) {
            require(msg.value == amount, Terms());
            _sendEth(payable(c.beneficiary), paid);
            if (paid < amount) _sendEth(payable(msg.sender), amount - paid);
        } else {
            require(msg.value == 0, Terms());
            (address vault,) = abi.decode(c.terms, (address, uint256));
            IERC20 asset = IERC20(IERC4626(vault).asset());
            uint256 beforePayment = asset.balanceOf(c.beneficiary);
            uint256 eth = address(this).balance;
            asset.safeTransferFrom(msg.sender, c.beneficiary, paid);
            _requireEthKept(eth);
            require(asset.balanceOf(c.beneficiary) >= beforePayment + paid, PaymentFailed());
        }
    }

    function release(uint256 id) external guarded {
        Covenant storage c = _openRight(id);
        require(msg.sender == c.beneficiary, Denied());
        _close(id, c, Status.Released);
    }

    function expire(uint256 id) external guarded {
        Covenant storage c = _openRight(id);
        require(block.timestamp >= c.until, Unavailable());
        _close(id, c, Status.Expired);
    }

    function _isOpen(uint256 id) private view returns (bool) {
        Book storage b = _book();
        if (b.covenants[id].status != Status.Open) return false;
        for (uint256 i; i < b.open.length; ++i) {
            if (b.open[i] == id) return true;
        }
        return false;
    }

    function _openRight(uint256 id) private view returns (Covenant storage c) {
        require(_isOpen(id), Unavailable());
        c = _book().covenants[id];
    }

    function _reduce(uint256 id, Covenant storage c, uint256 amount) private returns (uint256 paid) {
        require(amount > 0, Terms());
        paid = amount < c.outstanding ? amount : c.outstanding;
        c.outstanding -= paid;
        emit CovenantReduced(id, c.outstanding);
    }

    function _close(uint256 id, Covenant storage c, Status finalStatus) private {
        Book storage b = _book();
        c.status = finalStatus;
        // Shift rather than swap. IDs in the list stay in order of priority.
        uint256 n = b.open.length;
        bool found;
        for (uint256 i; i < n; ++i) {
            if (found) b.open[i - 1] = b.open[i];
            else if (b.open[i] == id) found = true;
        }
        b.open.pop();
        consents.close(id);
        emit CovenantClosed(id, finalStatus);
    }

    function _sendEth(address payable to, uint256 amount) private {
        (bool ok,) = to.call{value: amount}("");
        require(ok, PaymentFailed());
    }

    // ---------------------------------------------------------------- continuity

    /// Identifies one right. A beneficiary uses it to record consent. IDs are numbered outside the account, so a later
    /// right never has the same key, even if other code has reset the storage. A record that other code wrote under an
    /// ID not numbered yet has a different key from the right that later receives the ID. The key also changes when the
    /// right closes, so consent does not outlive it.
    function rightKey(uint256 id) public view returns (bytes32) {
        Book storage b = _book();
        Covenant storage c = b.covenants[id];
        bool numbered = id <= consents.lastId(address(this));
        bool closed = consents.closed(address(this), id);
        return keccak256(abi.encode(id, numbered, closed, c.profile, c.from, c.until, c.terms));
    }

    function acceptsSuccessor(address implementation) public view returns (bool) {
        (bool refused,) = _refusal(implementation);
        return implementation.code.length != 0 && !refused;
    }

    function _refusal(address implementation) private view returns (bool refused, uint256 by) {
        Book storage b = _book();
        // The key of a delegated successor could replace its code after this check. A successor that does not list this
        // account's proxy would stop claiming support while a right is open.
        bool unfit = _delegated(implementation) || _rejectsProxy(implementation);
        for (uint256 i; i < b.open.length; ++i) {
            uint256 id = b.open[i];
            if (unfit || !consents.accepts(b.covenants[id].beneficiary, address(this), rightKey(id), implementation)) {
                return (true, id);
            }
        }
    }

    /// A successor that keeps no list has no such function. Whether it keeps the rights is for the beneficiaries to judge.
    function _rejectsProxy(address implementation) private view returns (bool) {
        (bool ok, bytes memory answer) =
            implementation.staticcall(abi.encodeCall(this.acceptsProxy, (address(this).codehash)));
        return ok && answer.length == 32 && bytes32(answer) == 0;
    }

    /// Setup data is not supported, so no destination code runs before the switch.
    function migrate(address implementation) external guarded onlySigner {
        require(implementation.code.length != 0, Terms());
        (bool refused, uint256 by) = _refusal(implementation);
        require(!refused, SuccessorRefused(by));
        ERC1967Utils.upgradeToAndCall(implementation, "");
    }
}
