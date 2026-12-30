// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;
import {IAccount} from "account-abstraction/interfaces/IAccount.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {LeanAccountBase} from "./LeanAccountBase.sol";
import {V5Keys} from "./V5Keys.sol";

/// Experimental ERC-1967 implementation, deployed as one of two mutually reviewed wallets.
/// Both runtime addresses and hashes freeze on the first grant of each live period.
contract AccountV5 is V5Keys, IAccount {
    enum Action {
        Grant,
        Handover,
        Rotate,
        Pay,
        Migrate
    }
    enum State {
        Missing,
        Open,
        Paid,
        Released,
        Expired
    }

    struct Right {
        address payable beneficiary;
        uint256 amount;
        uint48 from;
        uint48 until;
        State state;
    }

    struct Payment {
        address payable to;
        uint256 amount;
    }

    struct Book {
        uint256 total;
        uint256 last;
        bytes32 history;
        bytes32 family;
        bool busy;
        bool migrating;
        mapping(uint256 => Right) rights;
        // First ID of the current live period. Code the account ran earlier may have written other records.
        uint256 start;
    }
    bytes32 private constant SLOT = keccak256("leanaccount.experiment.v5.eth.book");
    bytes32 private constant ACCEPT = keccak256(
        "Accept(uint8 action,bytes32 current,bytes32 incoming,uint256 epoch,bytes32 history,uint256 locked,bytes32 family,address implementation,uint256 minimumBalance,uint48 deadline)"
    );
    address public immutable peer;
    IEntryPoint public immutable entryPoint;
    /// Code hashes of the proxies this wallet grants rights behind. Written in the constructor, into the storage of the
    /// implementation, and never again. The deployer has to review every proxy listed: none may let anyone change the
    /// implementation, or act as the account, except through this code.
    mapping(bytes32 codeHash => bool) private _proxies;

    error Denied();
    error Unbacked();
    error Terms();
    error NotCompatible();
    error Unavailable();
    error FailedPayment();
    event Granted(
        uint256 indexed id, address indexed beneficiary, uint256 amount, uint48 from, uint48 until, bytes32 family
    );
    event Closed(uint256 indexed id, State state);
    event ControllerChanged(Action indexed action, uint256 nonce, bytes32 acceptance);
    event Paid(address indexed to, uint256 amount);

    /// @param proxies Code hashes of further proxies. The one the LeanAccount factory of this build installs is always
    /// listed.
    constructor(IEntryPoint ep, address helper, address other, bytes32[] memory proxies) LeanAccountBase(helper) {
        require(address(ep).code.length > 0 && other != address(0) && other != address(this), Terms());
        entryPoint = ep;
        peer = other;
        _proxies[keccak256(type(ERC1967Proxy).runtimeCode)] = true;
        for (uint256 i; i < proxies.length; ++i) {
            require(proxies[i] != 0 && proxies[i] != keccak256(""), Terms());
            _proxies[proxies[i]] = true;
        }
    }

    function _book() private pure returns (Book storage b) {
        bytes32 slot = SLOT;
        assembly ("memory-safe") { b.slot := slot }
    }
    /// Works behind any proxy, so that an account that moves here is never locked out. Only grants need a listed one.
    modifier guarded() {
        Book storage b = _book();
        require(!b.busy && ERC1967Utils.getImplementation() == IMPLEMENTATION && !_isDelegated(), Denied());
        b.busy = true;
        _;
        b.busy = false;
    }

    /// Whether this wallet grants rights behind a proxy with this code hash.
    function acceptsProxy(bytes32 codeHash) public view returns (bool) {
        return address(this) == IMPLEMENTATION
            ? _proxies[codeHash]
            : AccountV5(payable(IMPLEMENTATION)).acceptsProxy(codeHash);
    }

    function locked() public view returns (uint256) {
        return _book().total;
    }

    function spendableBalance() public view returns (uint256) {
        return address(this).balance - locked();
    }

    function lastId() external view returns (uint256) {
        return _book().last;
    }

    /// A record outside the current period was left by other code. It cannot be used and is not reported as open.
    function right(uint256 id) external view returns (Right memory) {
        Book storage b = _book();
        Right memory r = b.rights[id];
        if (r.state == State.Open && (b.total == 0 || id < b.start || id > b.last)) r.state = State.Missing;
        return r;
    }

    function history() external view returns (bytes32) {
        return _book().history;
    }

    function family() external view returns (bytes32) {
        return _book().family;
    }

    function maxTransfers() public pure virtual returns (uint256) {
        return 1;
    }

    function _family() private view returns (bytes32) {
        (address x, address y) = IMPLEMENTATION < peer ? (IMPLEMENTATION, peer) : (peer, IMPLEMENTATION);
        return keccak256(abi.encode(x, x.codehash, y, y.codehash));
    }

    /// The only supported validation path is ordinary signed ERC-4337 execution.
    /// No validation-time upgrades or debits from the ETH backing claims.
    function validateUserOp(PackedUserOperation calldata op, bytes32 digest, uint256 missing)
        external
        view
        returns (uint256)
    {
        require(msg.sender == address(entryPoint), Denied());
        if (missing != 0 || op.callData.length < 4 || bytes4(op.callData[:4]) != this.run.selector) return 1;
        return _verify(_owners(), op.signature, digest) ? 0 : 1;
    }

    function run(uint256 epoch, Action action, bytes calldata data) external guarded {
        require(msg.sender == address(entryPoint) && epoch == updateNonce(), Denied());
        if (action == Action.Grant) _grant(data);
        else if (action == Action.Pay) _pay(data);
        else if (action == Action.Migrate) _move(data);
        else _change(action, data);
    }

    /// Another proxy may have an administrator, and the key of an EIP-7702 delegated account acts without this code,
    /// whatever the delegation points to.
    function _grant(bytes calldata data) private {
        require(bytes3(address(this).code) != 0xef0100 && acceptsProxy(address(this).codehash), Denied());
        (address payable to, uint256 amount, uint48 from, uint48 until) =
            abi.decode(data, (address, uint256, uint48, uint48));
        require(
            to != address(0) && to != address(this) && amount > 0 && from < until && until > block.timestamp, Terms()
        );
        require(amount <= spendableBalance(), Unbacked());
        Book storage b = _book();
        if (b.total == 0) {
            require(
                peer.code.length != 0 && AccountV5(payable(peer)).peer() == IMPLEMENTATION
                    && address(AccountV5(payable(peer)).entryPoint()) == address(entryPoint),
                NotCompatible()
            );
            b.family = _family();
            b.start = b.last + 1;
        } else {
            require(_family() == b.family, NotCompatible());
            uint256 sum;
            for (uint256 i = b.start; i <= b.last; ++i) {
                if (b.rights[i].state == State.Open) sum += b.rights[i].amount;
            }
            require(sum == b.total, Terms());
        }
        uint256 id = ++b.last;
        b.rights[id] = Right(to, amount, from, until, State.Open);
        b.total += amount;
        b.history = keccak256(abi.encode(b.history, id, to, amount, from, until, State.Open));
        emit Granted(id, to, amount, from, until, b.family);
    }

    function acceptanceHash(Action action, Signer[] memory next, uint256 minimum, uint48 deadline)
        public
        view
        returns (bytes32)
    {
        Book storage b = _book();
        return _typedDataHash(
            address(this),
            keccak256(
                abi.encode(
                    ACCEPT,
                    action,
                    keccak256(abi.encode(_owners())),
                    keccak256(abi.encode(next)),
                    updateNonce(),
                    b.history,
                    b.total,
                    b.family,
                    IMPLEMENTATION,
                    minimum,
                    deadline
                )
            )
        );
    }

    function _change(Action action, bytes calldata data) private {
        (Signer[] memory next, uint256 minimum, uint48 deadline, bytes memory proofs) =
            abi.decode(data, (Signer[], uint256, uint48, bytes));
        require(block.timestamp <= deadline && address(this).balance >= minimum, Terms());
        for (uint256 i; i < next.length; ++i) {
            require(next[i].verifier.isKey(next[i].key), Terms());
        }
        bytes32 digest = acceptanceHash(action, next, minimum, deadline);
        require(this.accepted(next, proofs, digest), Denied());
        _install(next);
        emit ControllerChanged(action, updateNonce(), digest);
    }

    function accepted(Signer[] calldata next, bytes calldata proofs, bytes32 digest) external view returns (bool) {
        return _verify(next, proofs, digest);
    }

    function _pay(bytes calldata data) private {
        Payment[] memory plan = abi.decode(data, (Payment[]));
        require(plan.length > 0 && plan.length <= maxTransfers(), Terms());
        uint256 free = spendableBalance();
        for (uint256 i; i < plan.length; ++i) {
            Payment memory p = plan[i];
            require(p.amount > 0 && p.to != address(this) && p.to != address(0), Terms());
            require(p.amount <= free, Unbacked());
            free -= p.amount;
            emit Paid(p.to, p.amount);
            _send(p.to, p.amount);
        }
    }

    function _send(address payable to, uint256 amount) private {
        (bool ok,) = to.call{value: amount}("");
        require(ok, FailedPayment());
    }

    /// Invoke the actual upstream external migrate -> _migrate -> _prepareMigration path.
    function _move(bytes calldata data) private {
        (address target, bytes memory setup) = abi.decode(data, (address, bytes));
        Book storage b = _book();
        // Upstream exposes only the destination to the hook.
        if (b.total != 0) require(setup.length == 0, NotCompatible());
        b.migrating = true;
        this.migrate(target, setup);
        b.migrating = false;
        require(ERC1967Utils.getImplementation() == target, NotCompatible());
    }

    function _checkMigration(address target) internal view override {
        Book storage b = _book();
        if (b.total != 0) {
            require(target == peer && _family() == b.family, NotCompatible());
            require(AccountV5(payable(target)).acceptsProxy(address(this).codehash), NotCompatible());
        }
    }

    function _authorizeMigration() internal override onlySelf {
        require(_book().migrating, Denied());
        _book().migrating = false;
    }

    /// No native authorization in this profile. A SENDER self-call could otherwise
    /// enter the upstream combined rotation path outside the signed V5 dispatcher.
    function _approve(uint256) internal pure override {
        revert Denied();
    }

    function claim(uint256 id) external guarded {
        Right storage r = _book().rights[id];
        require(msg.sender == r.beneficiary && block.timestamp >= r.from && block.timestamp < r.until, Unavailable());
        _close(id, r, State.Paid);
        _send(r.beneficiary, r.amount);
    }

    function release(uint256 id) external guarded {
        Right storage r = _book().rights[id];
        require(msg.sender == r.beneficiary, Denied());
        _close(id, r, State.Released);
    }

    function expire(uint256 id) external guarded {
        Right storage r = _book().rights[id];
        require(block.timestamp >= r.until, Unavailable());
        _close(id, r, State.Expired);
    }

    function _close(uint256 id, Right storage r, State state) private {
        Book storage b = _book();
        require(r.state == State.Open && id >= b.start && id <= b.last, Unavailable());
        r.state = state;
        b.total -= r.amount;
        if (b.total == 0) b.family = 0;
        b.history = keccak256(abi.encode(b.history, id, state));
        emit Closed(id, state);
    }
}

contract BatchV5 is AccountV5 {
    constructor(IEntryPoint ep, address helper, address other, bytes32[] memory proxies)
        AccountV5(ep, helper, other, proxies)
    {}

    function maxTransfers() public pure override returns (uint256) {
        return 16;
    }
}
