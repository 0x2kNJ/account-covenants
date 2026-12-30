// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {Proxy} from "@openzeppelin/contracts/proxy/Proxy.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CovenantAccount} from "../src/CovenantAccount.sol";
import {IAccountCovenants as I} from "../src/IAccountCovenants.sol";
import {SuccessorConsents} from "../src/SuccessorConsents.sol";
import {Cash, Vault, CovenantAccountV2, PlainWallet, Seeder} from "./Mocks.sol";

/// Earlier code that lists a record under an ID of its choice, without raising the last ID.
contract Forger {
    struct Book {
        address signer;
        address pendingController;
        uint48 maxDuration;
        bool busy;
        uint256 last;
        uint256[] open;
        mapping(uint256 => I.Covenant) covenants;
    }

    function _book() private pure returns (Book storage b) {
        bytes32 slot = keccak256("accountcovenants.reference.book.v1");
        assembly ("memory-safe") { b.slot := slot }
    }

    function list(uint256 id, address beneficiary, uint48 until, address back) external {
        _book().open.push(id);
        _book().covenants[id] =
            I.Covenant(beneficiary, keccak256("AccountCovenants.NativePayment"), 0, until, I.Status.Open, 1, "");
        // A grant number kept in the account could be prepared as well.
        bytes32 slot = keccak256("accountcovenants.reference.book.v1");
        bytes32 grant = keccak256(abi.encode(id, uint256(slot) + 6));
        assembly ("memory-safe") { sstore(grant, id) }
        ERC1967Utils.upgradeToAndCall(back, "");
    }

    function clear(address back) external {
        delete _book().open;
        ERC1967Utils.upgradeToAndCall(back, "");
    }

    receive() external payable {}
}

/// An ERC-20 address of the native coin. The coin leaves the account during the transfer and may come back within it.
/// Meanwhile the beneficiary tries to collect. ETH is moved by cheat code.
contract BorrowingToken {
    Vm constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    bool public restore;
    uint256 public lowest;
    uint256 public reported;
    bool public collected;

    function setRestore(bool value) external {
        restore = value;
    }

    function balanceOf(address owner) external view returns (uint256) {
        return owner.balance;
    }

    function transfer(address, uint256 amount) external returns (bool) {
        uint256 held = msg.sender.balance;
        vm.deal(msg.sender, held - amount);
        CovenantAccount a = CovenantAccount(payable(msg.sender));
        lowest = msg.sender.balance;
        reported = a.exercisable(1);
        (collected,) = address(a).call(abi.encodeCall(a.exercise, (1, 1)));
        if (restore) vm.deal(msg.sender, held);
        return true;
    }
}

/// Delivers less than the amount sent.
contract FeeCash is Cash {
    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to != address(0)) super._update(to, address(0), value / 100);
    }
}

/// An ERC-20 address of the native coin, with allowances. ETH is moved by cheat code.
contract NativeAllowance {
    Vm constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    mapping(address => mapping(address => uint256)) public allowance;

    function approve(address spender, uint256 value) external returns (bool) {
        allowance[msg.sender][spender] = value;
        return true;
    }

    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        allowance[from][msg.sender] -= value;
        vm.deal(from, from.balance - value);
        vm.deal(to, to.balance + value);
        return true;
    }
}

/// During a transfer it spends the account's allowance for the native coin.
contract DrainingAsset {
    NativeAllowance immutable native;
    address immutable account;
    mapping(address => uint256) public balanceOf;

    constructor(NativeAllowance native_, address account_) {
        (native, account) = (native_, account_);
    }

    function transferFrom(address, address to, uint256 value) external returns (bool) {
        native.transferFrom(account, address(this), native.allowance(account, address(this)));
        balanceOf[to] += value;
        return true;
    }
}

contract HostileVault {
    address private immutable ASSET;

    constructor(address asset_) {
        ASSET = asset_;
    }

    function asset() external view virtual returns (address) {
        return ASSET;
    }

    function balanceOf(address) external pure returns (uint256) {
        return 1e18;
    }
}

contract ChangingVault is HostileVault {
    address private _asset;

    constructor(address asset_) HostileVault(asset_) {
        _asset = asset_;
    }

    function setAsset(address asset_) external {
        _asset = asset_;
    }

    function asset() external view override returns (address) {
        return _asset;
    }
}

/// Takes half of the deposit.
contract PartialVault is Vault {
    constructor(IERC20 asset_) Vault(asset_) {}

    function deposit(uint256 assets, address receiver) public override returns (uint256) {
        return super.deposit(assets / 2, receiver);
    }
}

/// Earlier code that lists a closed right again with another amount.
contract Relister {
    function relist(uint256 id, uint256 amount, address back) external {
        Forger.Book storage b;
        bytes32 slot = keccak256("accountcovenants.reference.book.v1");
        assembly ("memory-safe") { b.slot := slot }
        b.open.push(id);
        b.covenants[id].status = I.Status.Open;
        b.covenants[id].outstanding = amount;
        ERC1967Utils.upgradeToAndCall(back, "");
    }

    receive() external payable {}
}

/// Its own code never changes. The code at its target can.
contract FixedForwarder is Proxy {
    address immutable target;

    constructor(address target_) {
        target = target_;
    }

    function _implementation() internal view override returns (address) {
        return target;
    }

    receive() external payable {}
}

/// Its constructor gives an approval as the account, then installs the plain proxy's code.
contract PreparedProxy {
    constructor(address implementation, IERC20 shares, address spender, bytes memory runtime) {
        ERC1967Utils.upgradeToAndCall(
            implementation, abi.encodeCall(CovenantAccount.initialize, (msg.sender, 365 days))
        );
        shares.approve(spender, type(uint256).max);
        assembly ("memory-safe") { return(add(runtime, 32), mload(runtime)) }
    }
}

/// One test for each rule of the specification that no other test covers.
contract SpecificationTest is Test {
    SuccessorConsents consents = new SuccessorConsents();
    CovenantAccount implementation = new CovenantAccount(consents, new bytes32[](0));
    CovenantAccountV2 next = new CovenantAccountV2(consents);
    CovenantAccount a;
    Cash cash = new Cash();
    Vault vault = new Vault(cash);
    address alice = makeAddr("Alice");
    address bob = makeAddr("Bob");
    address charlie = makeAddr("Charlie");
    uint48 end = uint48(block.timestamp + 60 days);

    function setUp() public {
        a = _account(implementation);
        cash.mint(address(a), 1_000);
        vm.prank(alice);
        a.depositToVault(vault, 1_000);
    }

    function _account(CovenantAccount code) private returns (CovenantAccount account) {
        account = CovenantAccount(
            payable(new ERC1967Proxy(address(code), abi.encodeCall(CovenantAccount.initialize, (alice, 365 days))))
        );
        vm.deal(address(account), 10 ether);
    }

    function _payment(address to, uint256 amount) private returns (uint256 id) {
        vm.prank(alice);
        id = a.openNativePayment(payable(to), amount, 0, end);
    }

    function _consent(address from, uint256 id, address code) private {
        bytes32 key = a.rightKey(id);
        vm.prank(from);
        consents.set(address(a), key, code, true);
    }

    // ------------------------------------------------------------ IDs

    /// The code changes twice while no right is open, which nobody has to accept. Bob's record must survive.
    function test_ids_neverRepeatAfterOtherCodeResetsTheAccount() public {
        uint256 first = _payment(bob, 1 ether);
        vm.prank(bob);
        a.release(first);
        address seeder = address(new Seeder());
        vm.prank(alice);
        a.migrate(seeder);
        Seeder(payable(address(a))).reset(address(implementation));
        assertEq(a.lastCovenantId(), first, "the last ID is still known");
        uint256 second = _payment(charlie, 2 ether);
        assertEq(second, first + 1);
        assertEq(a.lastCovenantId(), second);
        I.Covenant memory c = a.covenant(first);
        assertEq(c.beneficiary, bob);
        assertTrue(c.status == I.Status.Released);
    }

    /// Other code numbered its rights elsewhere. The next ID is above both.
    function test_ids_continueAboveThoseOfOtherCode() public {
        address seeder = address(new Seeder());
        vm.prank(alice);
        a.migrate(seeder);
        Seeder(payable(address(a))).seedListed(41, 1 ether, address(implementation));
        assertEq(a.lastCovenantId(), 41);
        assertEq(_payment(bob, 1 ether), 42);
    }

    /// Earlier code lists a record of 1 wei under an ID not numbered yet. Bob accepts other code for it. His consent
    /// must not apply to the real right that receives the ID later.
    function test_ids_consentForUnnumberedRecordDoesNotReachLaterRight() public {
        address forger = address(new Forger());
        vm.prank(alice);
        a.migrate(forger);
        Forger(payable(address(a))).list(2, bob, end, address(implementation));
        _consent(bob, 2, forger);
        vm.prank(alice);
        a.migrate(forger);
        Forger(payable(address(a))).clear(address(implementation));
        uint256 other = _payment(charlie, 1);
        uint256 id = _payment(bob, 5 ether);
        assertEq(id, 2);
        vm.prank(charlie);
        a.release(other);
        assertFalse(a.acceptsSuccessor(forger));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CovenantAccount.SuccessorRefused.selector, id));
        a.migrate(forger);
    }

    // ------------------------------------------------------------ the ETH reserve during a call

    /// No account code runs while the token does. The reserve is whole again when the call returns, and Bob collects.
    function test_reserve_restoredWithinTheCall() public {
        _payment(bob, 10 ether);
        BorrowingToken token = new BorrowingToken();
        token.setRestore(true);
        vm.prank(alice);
        a.payToken(IERC20(address(token)), alice, 4 ether);
        assertEq(token.lowest(), 6 ether, "below the reserve during the call");
        assertEq(token.reported(), 0, "nothing is reported as collectable meanwhile");
        assertFalse(token.collected());
        assertEq(a.exercisable(1), 10 ether);
        vm.prank(bob);
        assertEq(a.exercise(1, 10 ether), 10 ether);
        assertEq(bob.balance, 10 ether);
    }

    function test_reserve_notRestoredRevertsTheAction() public {
        _payment(bob, 10 ether);
        BorrowingToken token = new BorrowingToken();
        vm.prank(alice);
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.payToken(IERC20(address(token)), alice, 1);
    }

    /// ETH can be missing only if something outside the account took it. The report follows the balance.
    function test_exercisableNeverExceedsTheEthHeld() public {
        _payment(bob, 10 ether);
        vm.deal(address(a), 4 ether);
        assertEq(a.exercisable(1), 4 ether);
        vm.prank(bob);
        a.exercise(1, 4 ether);
        assertEq(bob.balance, 4 ether);
    }

    /// A delegated EOA whose earlier code listed a right and then cleared the slot. `exercise` is refused there, so
    /// nothing is reported as collectable.
    function test_exercisableIsZeroWithoutTheSlot() public {
        vm.setEvmVersion("prague");
        (address eoa, uint256 key) = makeAddrAndKey("No slot");
        vm.deal(eoa, 1 ether);
        vm.signAndAttachDelegation(address(new Forger()), key);
        Forger(payable(eoa)).list(1, bob, end, address(implementation));
        vm.signAndAttachDelegation(address(implementation), key);
        assertEq(CovenantAccount(payable(eoa)).exercisable(1), 1);
        vm.store(eoa, ERC1967Utils.IMPLEMENTATION_SLOT, 0);
        assertEq(CovenantAccount(payable(eoa)).exercisable(1), 0);
        vm.prank(bob);
        vm.expectRevert(CovenantAccount.Denied.selector);
        CovenantAccount(payable(eoa)).exercise(1, 1);
    }

    /// Whatever the share price, the reported amount can be collected in one call and nothing senior is touched.
    function testFuzz_exercisableCanBeCollected(uint256 yieldAmount, uint256 pledge, uint256 debt, uint256 senior)
        public
    {
        cash.mint(address(vault), bound(yieldAmount, 0, 1e12));
        uint256 first = bound(senior, 1, 999);
        vm.startPrank(alice);
        a.openVaultCollateral(charlie, vault, first, 1, 0, end);
        uint256 id = a.openVaultCollateral(bob, vault, bound(pledge, 1, 1_000), bound(debt, 1, 1e13), 0, end);
        vm.stopPrank();
        uint256 amount = a.exercisable(id);
        if (amount == 0) return;
        vm.prank(bob);
        assertEq(a.exercise(id, amount), amount);
        assertEq(cash.balanceOf(bob), amount);
        assertGe(vault.balanceOf(address(a)), first);
    }

    // ------------------------------------------------------------ the token call in a settlement

    /// The asset of a later right spends an approval given before the grant and takes reserved ETH.
    function test_reserve_checkedAfterTheTokenCallInSettle() public {
        NativeAllowance native = new NativeAllowance();
        DrainingAsset asset = new DrainingAsset(native, address(a));
        address hostile = address(new HostileVault(address(asset)));
        vm.startPrank(alice);
        a.execute(address(native), 0, abi.encodeCall(native.approve, (address(asset), 1 ether)));
        a.openNativePayment(payable(bob), 10 ether, 0, end);
        uint256 id = a.openVaultCollateral(charlie, IERC4626(hostile), 1, 1, 0, end);
        vm.stopPrank();
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.settle(id, 1);
    }

    function test_settleInTokensRefusesEth() public {
        vm.prank(alice);
        uint256 id = a.openVaultCollateral(bob, vault, 100, 50, 0, end);
        cash.mint(address(this), 50);
        cash.approve(address(a), 50);
        vm.deal(address(this), 1);
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.settle{value: 1}(id, 50);
    }

    /// Only something outside the account can cause this. The account then reports no free ETH and says why it refuses.
    function test_reserve_belowIsReportedAsUnbacked() public {
        _payment(bob, 10 ether);
        vm.deal(address(a), 4 ether);
        assertEq(a.spendableEth(), 0);
        vm.startPrank(alice);
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.pay(payable(alice), 1);
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.openNativePayment(payable(bob), 1, 0, end);
        vm.stopPrank();
    }

    // ------------------------------------------------------------ initialization and control

    function test_initializeOnlyOnce() public {
        vm.prank(charlie);
        vm.expectRevert(CovenantAccount.Denied.selector);
        a.initialize(charlie, 1);
        assertEq(a.signer(), alice);
    }

    function test_noSupportClaimedWithoutSigner() public {
        CovenantAccount b = CovenantAccount(payable(new ERC1967Proxy(address(implementation), "")));
        assertFalse(b.supportsInterface(type(I).interfaceId));
        b.initialize(alice, 1);
        assertTrue(b.supportsInterface(type(I).interfaceId));
    }

    function test_everyControllerActionNeedsTheSigner() public {
        bytes[8] memory calls = [
            abi.encodeCall(a.pay, (payable(charlie), 1)),
            abi.encodeCall(a.execute, (charlie, 1, "")),
            abi.encodeCall(a.rotateSigner, (charlie)),
            abi.encodeCall(a.setMaxDuration, (1)),
            abi.encodeCall(a.offerControl, (charlie)),
            abi.encodeCall(a.payToken, (IERC20(address(vault)), charlie, 1)),
            abi.encodeCall(a.depositToVault, (vault, 0)),
            abi.encodeCall(a.withdrawFromVault, (vault, 1, charlie))
        ];
        for (uint256 i; i < calls.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            vm.prank(charlie);
            (bool ok, bytes memory output) = address(a).call(calls[i]);
            assertFalse(ok);
            assertEq(bytes4(output), CovenantAccount.Denied.selector);
            vm.prank(alice);
            (ok,) = address(a).call(calls[i]);
            assertTrue(ok, "the signer can");
            vm.revertToState(snapshot);
        }
    }

    function test_signerIsNeverErased() public {
        vm.prank(alice);
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.rotateSigner(address(0));
        CovenantAccount b = CovenantAccount(payable(new ERC1967Proxy(address(implementation), "")));
        vm.expectRevert(CovenantAccount.Denied.selector);
        b.initialize(address(0), 1);
    }

    /// The incoming controller also accepts what is left of each pledge.
    function test_handoverDigestCoversThePledge() public {
        vm.prank(alice);
        uint256 id = a.openVaultCollateral(bob, vault, 100, 50, 0, end);
        bytes32 digest = a.rightsDigest();
        uint256 book = uint256(keccak256("accountcovenants.reference.book.v1"));
        vm.store(address(a), keccak256(abi.encode(id, book + 5)), bytes32(uint256(99)));
        assertEq(a.pledgeRemaining(id), 99);
        assertTrue(a.rightsDigest() != digest);
    }

    /// A key change withdraws an offer made before it.
    function test_rotationClearsPendingOffer() public {
        vm.startPrank(alice);
        a.offerControl(charlie);
        a.rotateSigner(bob);
        vm.stopPrank();
        bytes32 digest = a.rightsDigest();
        vm.prank(charlie);
        vm.expectRevert(CovenantAccount.Denied.selector);
        a.acceptControl(digest);
    }

    /// The vault takes less than it was allowed to.
    function test_depositLeavesNoAllowance() public {
        cash.mint(address(a), 100);
        PartialVault partialVault = new PartialVault(cash);
        vm.prank(alice);
        a.depositToVault(IERC4626(address(partialVault)), 100);
        assertEq(cash.balanceOf(address(partialVault)), 50);
        assertEq(cash.allowance(address(a), address(partialVault)), 0);
    }

    // ------------------------------------------------------------ consent and the counter

    /// Bob accepts other code for a right of 1 wei and collects. Code he never accepted lists the closed right again
    /// with a larger amount. His consent does not apply to it.
    function test_consent_endsWithTheRight() public {
        uint256 id = _payment(bob, 1);
        address wallet = address(new PlainWallet());
        _consent(bob, id, wallet);
        assertTrue(a.acceptsSuccessor(wallet));
        vm.prank(bob);
        a.exercise(id, 1);
        address relister = address(new Relister());
        vm.prank(alice);
        a.migrate(relister);
        Relister(payable(address(a))).relist(id, 5 ether, address(implementation));
        assertEq(a.exercisable(id), 5 ether);
        assertFalse(a.acceptsSuccessor(wallet));
    }

    /// The same for a right that earlier code numbered elsewhere.
    function test_consent_endsWithRightNumberedElsewhere() public {
        address seeder = address(new Seeder());
        vm.prank(alice);
        a.migrate(seeder);
        vm.prank(bob);
        Seeder(payable(address(a))).seedListed(7, 1, address(implementation));
        address wallet = address(new PlainWallet());
        _consent(bob, 7, wallet);
        assertTrue(a.acceptsSuccessor(wallet));
        vm.prank(bob);
        a.release(7);
        address relister = address(new Relister());
        vm.prank(alice);
        a.migrate(relister);
        Relister(payable(address(a))).relist(7, 5 ether, address(implementation));
        assertFalse(a.acceptsSuccessor(wallet));
    }

    /// Closing a number ahead of time has no effect, so consent for the right that receives it still ends with it.
    function test_consent_numbersCannotBeClosedAhead() public {
        vm.prank(alice);
        a.execute(address(consents), 0, abi.encodeCall(consents.close, (1)));
        uint256 id = _payment(bob, 1);
        assertEq(id, 1);
        bytes32 key = a.rightKey(id);
        vm.prank(bob);
        a.release(id);
        assertTrue(a.rightKey(id) != key);
    }

    /// Consent belongs to the caller, one account, one right and one code hash.
    function test_consent_boundToEachPart() public {
        address code = address(next);
        bytes32 right = keccak256("right");
        vm.prank(bob);
        consents.set(address(a), right, code, true);
        assertTrue(consents.accepts(bob, address(a), right, code));
        assertFalse(consents.accepts(charlie, address(a), right, code));
        assertFalse(consents.accepts(bob, address(this), right, code));
        assertFalse(consents.accepts(bob, address(a), keccak256("other"), code));
        assertFalse(consents.accepts(bob, address(a), right, address(implementation)));
        assertFalse(consents.accepts(bob, address(a), right, makeAddr("no code")));
        vm.etch(code, address(vault).code);
        assertFalse(consents.accepts(bob, address(a), right, code));
    }

    function test_consent_eventNamesTheCodeHash() public {
        vm.expectEmit(address(consents));
        emit SuccessorConsents.ConsentChanged(bob, address(a), "right", address(next), address(next).codehash);
        vm.prank(bob);
        consents.set(address(a), "right", address(next), true);
        vm.expectEmit(address(consents));
        emit SuccessorConsents.ConsentChanged(bob, address(a), "right", address(next), 0);
        vm.prank(bob);
        consents.set(address(a), "right", address(next), false);
    }

    /// The signer can skip numbers. It cannot use them up, for itself or for a later controller.
    function test_ids_cannotBeExhausted() public {
        vm.startPrank(alice);
        vm.expectRevert(CovenantAccount.PaymentFailed.selector);
        a.execute(address(consents), 0, abi.encodeCall(consents.nextId, (type(uint256).max - 1)));
        a.execute(address(consents), 0, abi.encodeCall(consents.nextId, (type(uint64).max)));
        vm.stopPrank();
        assertEq(_payment(bob, 1), uint256(type(uint64).max) + 2);
    }

    function test_ids_eachAccountHasItsOwn() public {
        vm.prank(charlie);
        consents.nextId(500);
        assertEq(consents.lastId(address(a)), 0);
        assertEq(_payment(bob, 1), 1);
        vm.prank(charlie);
        consents.close(1);
        assertFalse(consents.closed(address(a), 1));
    }

    // ------------------------------------------------------------ successors

    /// The answer and the migration agree, with and without an open right.
    function test_acceptsSuccessorAgreesWithMigrate() public {
        address[4] memory targets = [address(0), charlie, address(new PlainWallet()), address(next)];
        for (uint256 round; round < 2; ++round) {
            for (uint256 i; i < targets.length; ++i) {
                uint256 snapshot = vm.snapshotState();
                bool accepted = a.acceptsSuccessor(targets[i]);
                assertEq(accepted, round == 0 && i > 1);
                vm.prank(alice);
                (bool ok, bytes memory output) = address(a).call(abi.encodeCall(a.migrate, (targets[i])));
                assertEq(ok, accepted);
                if (i < 2) assertEq(bytes4(output), CovenantAccount.Terms.selector);
                vm.revertToState(snapshot);
            }
            _payment(bob, 1);
        }
    }

    /// The rule names the EIP-7702 indicator only. Another format starting with 0xef is left to the beneficiary.
    function test_successorWithOtherEfCodeIsForTheBeneficiary() public {
        uint256 id = _payment(bob, 1 ether);
        address successor = makeAddr("Other format");
        vm.etch(successor, hex"ef");
        assertFalse(a.acceptsSuccessor(successor));
        _consent(bob, id, successor);
        assertTrue(a.acceptsSuccessor(successor));
    }

    /// Known limitation. The account reads the code of the successor and not of what it calls. Here a fixed forwarder
    /// leads to a delegated EOA, whose key replaces the code after the migration.
    function test_limitation_successorForwardsToDelegatedAccount() public {
        vm.setEvmVersion("prague");
        uint256 id = _payment(bob, 10 ether);
        (address eoa, uint256 key) = makeAddrAndKey("Delegated dependency");
        vm.signAndAttachDelegation(address(next), key);
        address forwarder = address(new FixedForwarder(eoa));
        assertFalse(a.acceptsSuccessor(forwarder), "not without consent");
        _consent(bob, id, forwarder);
        vm.prank(alice);
        a.migrate(forwarder);
        vm.signAndAttachDelegation(address(new PlainWallet()), key);
        PlainWallet(payable(address(a))).sweep(IERC20(address(vault)), charlie);
        assertEq(vault.balanceOf(charlie), 1_000);
    }

    // ------------------------------------------------------------ approvals given before a grant

    /// Known limitation. The proxy's code is the expected one, yet its constructor gave an approval. The signer can do
    /// the same through `execute` before a grant, so detecting the constructor would not help the beneficiary.
    function test_limitation_constructorApprovalStillMovesShares() public {
        CovenantAccount b = CovenantAccount(
            payable(address(new PreparedProxy(address(implementation), vault, charlie, type(ERC1967Proxy).runtimeCode)))
        );
        assertEq(vault.allowance(address(b), charlie), type(uint256).max);
        cash.mint(address(b), 100);
        b.depositToVault(vault, 100);
        b.openVaultCollateral(bob, vault, 100, 50, 0, end);
        vm.prank(charlie);
        vault.transferFrom(address(b), charlie, 100);
        assertEq(b.exercisable(1), 0);
    }

    // ------------------------------------------------------------ who can grant and migrate

    function test_onlySignerGrantsAndMigrates() public {
        vm.startPrank(charlie);
        vm.expectRevert(CovenantAccount.Denied.selector);
        a.openNativePayment(payable(charlie), 1, 0, end);
        vm.expectRevert(CovenantAccount.Denied.selector);
        a.openVaultCollateral(charlie, vault, 1, 1, 0, end);
        vm.expectRevert(CovenantAccount.Denied.selector);
        a.migrate(address(next));
        vm.stopPrank();
    }

    /// Bob did not agree to a new key, and the new signer cannot discharge or amend the right.
    function test_rotationNeedsNoConsentAndKeepsTheRight() public {
        uint256 id = _payment(bob, 3 ether);
        bytes32 before = keccak256(abi.encode(a.covenant(id)));
        vm.prank(alice);
        a.rotateSigner(charlie);
        assertEq(keccak256(abi.encode(a.covenant(id))), before);
        vm.startPrank(charlie);
        vm.expectRevert(CovenantAccount.Denied.selector);
        a.release(id);
        vm.expectRevert(CovenantAccount.Unavailable.selector);
        a.expire(id);
        vm.stopPrank();
    }

    function test_zeroAmountsRefused() public {
        uint256 id = _payment(bob, 1 ether);
        vm.prank(bob);
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.exercise(id, 0);
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.settle(id, 0);
        vm.startPrank(alice);
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.openVaultCollateral(bob, vault, 0, 1, 0, end);
        address noAsset = address(new HostileVault(address(0)));
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.openVaultCollateral(bob, IERC4626(noAsset), 1, 1, 0, end);
        vm.stopPrank();
    }

    /// Known limitation. The asset is not part of the terms. A vault that changes it changes what pays the right.
    function test_limitation_vaultCanChangeItsAsset() public {
        ChangingVault v = new ChangingVault(address(cash));
        vm.prank(alice);
        uint256 id = a.openVaultCollateral(bob, IERC4626(address(v)), 1, 50, 0, end);
        Cash worthless = new Cash();
        v.setAsset(address(worthless));
        worthless.mint(address(this), 50);
        worthless.approve(address(a), 50);
        a.settle(id, 50);
        assertTrue(a.covenant(id).status == I.Status.Settled);
        assertEq(cash.balanceOf(bob), 0);
    }

    /// The account checks what the beneficiary received from a payer, not what the payer sent.
    function test_settlementMustArriveInFull() public {
        FeeCash fee = new FeeCash();
        Vault v = new Vault(fee);
        fee.mint(address(a), 1_000);
        vm.startPrank(alice);
        a.depositToVault(v, 1_000);
        uint256 id = a.openVaultCollateral(bob, v, 500, 100, 0, end);
        vm.stopPrank();
        fee.mint(charlie, 100);
        vm.startPrank(charlie);
        fee.approve(address(a), 100);
        vm.expectRevert(CovenantAccount.PaymentFailed.selector);
        a.settle(id, 100);
        vm.stopPrank();
        assertEq(a.covenant(id).outstanding, 100);
    }

    // ------------------------------------------------------------ events

    function _expect(
        bytes32 kind,
        uint256 id,
        bytes32 beneficiary,
        bytes32 profile,
        bytes memory data,
        Vm.Log memory log
    ) private view {
        assertEq(log.emitter, address(a));
        assertEq(log.topics[0], kind);
        assertEq(uint256(log.topics[1]), id);
        if (kind == I.CovenantOpened.selector) {
            assertEq(log.topics[2], beneficiary);
            assertEq(log.topics[3], profile);
        }
        assertEq(log.data, data);
    }

    /// The covenant events of the account since the last call, in order.
    function _events() private view returns (Vm.Log[] memory found) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            bytes32 kind = logs[i].topics[0];
            if (
                logs[i].emitter == address(a)
                    && (kind == I.CovenantOpened.selector
                        || kind == I.CovenantReduced.selector
                        || kind == I.CovenantClosed.selector)
            ) logs[n++] = logs[i];
        }
        found = new Vm.Log[](n);
        for (uint256 i; i < n; ++i) {
            found[i] = logs[i];
        }
    }

    function _expectReducedThenClosed(uint256 id, uint256 left, bool closed, I.Status status) private view {
        Vm.Log[] memory logs = _events();
        assertEq(logs.length, closed ? 2 : 1);
        _expect(I.CovenantReduced.selector, id, 0, 0, abi.encode(left), logs[0]);
        if (closed) _expect(I.CovenantClosed.selector, id, 0, 0, abi.encode(status), logs[1]);
        assertTrue(a.covenant(id).status == (closed ? status : I.Status.Open));
    }

    function _expectOnlyClosed(uint256 id, I.Status status) private view {
        Vm.Log[] memory logs = _events();
        assertEq(logs.length, 1);
        _expect(I.CovenantClosed.selector, id, 0, 0, abi.encode(status), logs[0]);
        assertTrue(a.covenant(id).status == status);
    }

    function test_events_nativePayment() public {
        vm.deal(charlie, 10 ether);
        vm.recordLogs();
        uint256 id = _payment(bob, 3 ether);
        Vm.Log[] memory logs = _events();
        assertEq(logs.length, 1);
        _expect(
            I.CovenantOpened.selector,
            id,
            bytes32(uint256(uint160(bob))),
            a.NATIVE_PAYMENT(),
            abi.encode(3 ether, uint48(0), end, bytes("")),
            logs[0]
        );
        vm.prank(bob);
        a.exercise(id, 1 ether);
        _expectReducedThenClosed(id, 2 ether, false, I.Status.Open);
        vm.prank(charlie);
        a.settle{value: 0.5 ether}(id, 0.5 ether);
        _expectReducedThenClosed(id, 1.5 ether, false, I.Status.Open);
        vm.prank(bob);
        a.exercise(id, 5 ether);
        _expectReducedThenClosed(id, 0, true, I.Status.Exercised);

        id = _payment(bob, 1 ether);
        _events();
        vm.prank(charlie);
        a.settle{value: 1 ether}(id, 1 ether);
        _expectReducedThenClosed(id, 0, true, I.Status.Settled);

        id = _payment(bob, 1 ether);
        _events();
        vm.prank(bob);
        a.release(id);
        _expectOnlyClosed(id, I.Status.Released);

        id = _payment(bob, 1 ether);
        _events();
        vm.warp(end);
        a.expire(id);
        _expectOnlyClosed(id, I.Status.Expired);
        vm.expectRevert(CovenantAccount.Unavailable.selector);
        a.expire(id);
    }

    function test_events_vaultCollateral() public {
        vm.recordLogs();
        vm.prank(alice);
        uint256 id = a.openVaultCollateral(bob, vault, 100, 150, 0, end);
        Vm.Log[] memory logs = _events();
        assertEq(logs.length, 1);
        _expect(
            I.CovenantOpened.selector,
            id,
            bytes32(uint256(uint160(bob))),
            a.VAULT_COLLATERAL(),
            abi.encode(150, uint48(0), end, abi.encode(vault, 100)),
            logs[0]
        );
        cash.mint(charlie, 100);
        vm.prank(charlie);
        cash.approve(address(a), 100);
        vm.prank(charlie);
        a.settle(id, 10);
        _expectReducedThenClosed(id, 140, false, I.Status.Open);
        vm.prank(bob);
        a.exercise(id, 60);
        _expectReducedThenClosed(id, 80, false, I.Status.Open);
        vm.prank(bob);
        a.exercise(id, 40); // the pledge is used up and 40 stays unpaid
        _expectReducedThenClosed(id, 40, true, I.Status.Exercised);

        vm.prank(alice);
        id = a.openVaultCollateral(bob, vault, 100, 50, 0, end);
        _events();
        vm.prank(charlie);
        a.settle(id, 50);
        _expectReducedThenClosed(id, 0, true, I.Status.Settled);
    }
}

/// Random sequences of grants, payments, tokens that borrow the reserve, closings and changes of code, including code
/// that erases the account's storage. Beneficiaries act only through their rights.
contract SequenceHandler is Test {
    CovenantAccount public a;
    SuccessorConsents consents;
    address[2] codes;
    address immutable seeder = address(new Seeder());
    address signer;
    BorrowingToken immutable token = new BorrowingToken();
    address public immutable bob = makeAddr("Bob");
    uint256[] public issued;
    mapping(uint256 => bytes32) public terms;
    bool public repeated;
    uint256 public resets;

    constructor(CovenantAccount a_, SuccessorConsents consents_, address one, address two, address signer_) {
        (a, consents, signer) = (a_, consents_, signer_);
        codes = [one, two];
        vm.deal(address(this), 1_000 ether);
    }

    function count() external view returns (uint256) {
        return issued.length;
    }

    function termsOf(uint256 id) public view returns (bytes32) {
        I.Covenant memory c = a.covenant(id);
        return keccak256(abi.encode(c.beneficiary, c.profile, c.from, c.until, c.terms));
    }

    function open(uint96 amount, uint32 time) external {
        uint256 free = a.spendableEth();
        if (free == 0) return;
        vm.prank(signer);
        uint256 id =
            a.openNativePayment(payable(bob), 1 + amount % free, 0, uint48(block.timestamp + 1 + time % 9 days));
        if (terms[id] != 0) repeated = true;
        issued.push(id);
        terms[id] = termsOf(id);
    }

    function pay(uint96 amount) external {
        vm.prank(signer);
        a.pay(payable(address(0xdead)), amount % 11 ether);
    }

    function borrow(uint96 amount, bool restore) external {
        token.setRestore(restore);
        vm.prank(signer);
        a.payToken(IERC20(address(token)), signer, amount % 11 ether);
    }

    function collect(uint256 seed, uint96 amount) external {
        uint256[] memory list = a.openCovenants();
        if (list.length == 0) return;
        vm.prank(bob);
        a.exercise(list[seed % list.length], 1 + amount);
    }

    function settle(uint256 seed, uint96 amount) external {
        uint256[] memory list = a.openCovenants();
        if (list.length == 0) return;
        uint256 sum = 1 + amount % 5 ether;
        a.settle{value: sum}(list[seed % list.length], sum);
    }

    function close(uint256 seed) external {
        uint256[] memory list = a.openCovenants();
        if (list.length == 0) return;
        vm.prank(bob);
        a.release(list[seed % list.length]);
    }

    function expire(uint256 seed, uint32 time) external {
        uint256[] memory list = a.openCovenants();
        if (list.length == 0) return;
        vm.warp(block.timestamp + time % 5 days);
        a.expire(list[seed % list.length]);
    }

    function change(uint256 seed, bool consent) external {
        address code = codes[seed % 2];
        uint256[] memory list = a.openCovenants();
        for (uint256 i; consent && i < list.length; ++i) {
            bytes32 key = a.rightKey(list[i]);
            vm.prank(bob);
            consents.set(address(a), key, code, true);
        }
        vm.prank(signer);
        a.migrate(code);
    }

    /// The controller leaves for code that erases the list and the last ID, then returns.
    function reset(uint256 seed) external {
        vm.prank(signer);
        a.migrate(seeder);
        Seeder(payable(address(a))).reset(codes[seed % 2]);
        ++resets;
    }

    function fund(uint96 amount) external {
        vm.deal(address(a), address(a).balance + amount % 3 ether);
    }

    receive() external payable {}
}

contract SequenceInvariantTest is Test {
    CovenantAccount a;
    SequenceHandler handler;

    function setUp() public {
        SuccessorConsents consents = new SuccessorConsents();
        address one = address(new CovenantAccount(consents, new bytes32[](0)));
        address two = address(new CovenantAccountV2(consents));
        address signer = makeAddr("signer");
        a = CovenantAccount(
            payable(new ERC1967Proxy(one, abi.encodeCall(CovenantAccount.initialize, (signer, 365 days))))
        );
        vm.deal(address(a), 10 ether);
        handler = new SequenceHandler(a, consents, one, two, signer);
        targetContract(address(handler));
    }

    function invariant_noIdRepeatsAndNoRecordIsLost() public view {
        assertFalse(handler.repeated());
        for (uint256 i; i < handler.count(); ++i) {
            uint256 id = handler.issued(i);
            if (i > 0) assertGt(id, handler.issued(i - 1));
            assertEq(handler.termsOf(id), handler.terms(id));
        }
    }

    /// Every beneficiary can collect in full at any moment of the window, in any order.
    function invariant_everyOpenRightCanBeCollected() public {
        uint256[] memory list = a.openCovenants();
        uint256 snapshot = vm.snapshotState();
        address bob = handler.bob();
        for (uint256 i = list.length; i > 0; --i) {
            I.Covenant memory c = a.covenant(list[i - 1]);
            if (block.timestamp >= c.until) continue;
            assertEq(a.exercisable(list[i - 1]), c.outstanding);
            uint256 before = bob.balance;
            vm.prank(bob);
            a.exercise(list[i - 1], c.outstanding);
            assertEq(bob.balance - before, c.outstanding);
        }
        vm.revertToState(snapshot);
    }
}
