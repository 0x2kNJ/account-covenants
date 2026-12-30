// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;
import {Origin} from "./Origin.t.sol";
import {AccountV5 as Wallet, BatchV5} from "../src/AccountV5.sol";
import {IPortableAccountCore as Core} from "../src/interfaces/IPortableAccountCore.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {LeanSphincsSigner} from "./utils/LeanSphincsSigner.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/// Earlier code of a delegated EOA. It writes the ERC-1967 slot.
contract SlotWriter {
    function setImplementation(address target) external {
        bytes32 slot = ERC1967Utils.IMPLEMENTATION_SLOT;
        assembly ("memory-safe") {
            sstore(slot, target)
        }
    }
}

/// A proxy whose deployer can replace the implementation at any time.
contract AdminProxy is ERC1967Proxy {
    address immutable admin = msg.sender;

    constructor(address target) ERC1967Proxy(target, "") {}

    function adminUpgrade(address target) external {
        require(msg.sender == admin);
        ERC1967Utils.upgradeToAndCall(target, "");
    }

    receive() external payable {}
}

/// The plain proxy from another build. It has the same functions and another code hash.
contract OtherBuildProxy is ERC1967Proxy {
    constructor(address target) ERC1967Proxy(target, "") {}
}

contract V5Test is Origin {
    using LeanSphincsSigner for LeanSphincsSigner.Key;
    bytes32 constant SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    Wallet a;
    Wallet first;
    BatchV5 second;
    address payable bob;
    address payable charlie;
    address david;
    uint256 davidKey;
    uint48 end;
    uint256 epoch;
    bool reject;
    bool reentered;

    receive() external payable {
        if (reject) revert();
        (reentered,) = address(a).call(abi.encodeCall(a.claim, (1)));
    }

    function _keyFor(address owner) internal view returns (Core.Signer memory) {
        return _signer(ecdsaVerifier, abi.encodePacked(owner));
    }

    function _slot() internal view returns (address) {
        return address(uint160(uint256(vm.load(address(a), SLOT))));
    }

    function setUp() public override {
        super.setUp();
        (david, davidKey) = makeAddrAndKey("David");
        bob = payable(makeAddr("Bob"));
        charlie = payable(makeAddr("Charlie"));
        end = uint48(block.timestamp + 1 days);
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        first = new Wallet(entryPoint, frameHelper, predicted, new bytes32[](0));
        second = new BatchV5(entryPoint, frameHelper, address(first), new bytes32[](0));
        assertEq(address(second), predicted);
        assertLe(address(first).code.length, 24576);
        assertLe(address(second).code.length, 24576);
        a = Wallet(payable(_boot(_keyFor(alice))));
        assertEq(_slot(), address(implementation));
        _checkOwner(address(a), _keyFor(alice));
        vm.deal(address(this), 100 ether);
        entryPoint.depositTo{value: 1 ether}(address(a));
        vm.deal(address(a), 10 ether);
        PackedUserOperation memory op = _op(address(a), "", abi.encodeCall(a.migrate, (address(first), "")));
        op.signature = _pack(_ecdsa(aliceKey, entryPoint.getUserOpHash(op)));
        _handle(op);
        assertEq(_slot(), address(first));
        epoch = a.updateNonce();
        assertEq(a.locked(), 0);
    }

    function _signed(uint256 key, Wallet.Action action, bytes memory data)
        internal
        view
        returns (PackedUserOperation memory op)
    {
        op = _op(address(a), "", abi.encodeCall(a.run, (a.updateNonce(), action, data)));
        op.signature = _pack(_ecdsa(key, entryPoint.getUserOpHash(op)));
    }

    function _grant(address to, uint256 amount) internal {
        uint256 beforeTotal = a.locked();
        _handle(_signed(aliceKey, Wallet.Action.Grant, abi.encode(to, amount, uint48(0), end)));
        assertEq(a.locked(), beforeTotal + amount);
    }

    function _consent(Wallet.Action action, uint256 key, uint256 minimum) internal view returns (bytes memory) {
        Core.Signer[] memory next = new Core.Signer[](1);
        next[0] = _keyFor(vm.addr(key));
        bytes32 h = a.acceptanceHash(action, next, minimum, end);
        return abi.encode(next, minimum, end, _pack(_ecdsa(key, h)));
    }

    function _move(uint256 key, address dest) internal {
        uint256 nonce = a.updateNonce();
        _handle(_signed(key, Wallet.Action.Migrate, abi.encode(dest, bytes(""))));
        assertEq(_slot(), dest);
        assertEq(a.implementation(), dest);
        assertEq(a.updateNonce(), nonce + 1);
    }

    function _plan(uint256 amount, uint256 extra) internal view returns (bytes memory) {
        Wallet.Payment[] memory plan = new Wallet.Payment[](extra > 0 ? 2 : 1);
        plan[0] = Wallet.Payment(recipient, amount);
        if (extra > 0) plan[1] = Wallet.Payment(recipient, extra);
        return abi.encode(plan);
    }

    function _snapshot(string memory step) private {
        emit log_string(step);
        emit log_named_address("Account", address(a));
        emit log_named_address("ERC-1967 implementation", _slot());
        emit log_named_decimal_uint("ETH held", address(a).balance, 18);
        emit log_named_decimal_uint("ETH committed", a.locked(), 18);
        emit log_named_decimal_uint("ETH free", a.spendableBalance(), 18);
    }

    function test_V5_Lifecycle() public {
        _snapshot("Alice starts with no imported rights");
        _grant(bob, 3 ether);
        _grant(charlie, 2 ether);
        _snapshot("Bob and Charlie receive independent rights");
        bytes32 history = a.history();
        bytes32 family = a.family();
        _handle(_signed(aliceKey, Wallet.Action.Handover, _consent(Wallet.Action.Handover, davidKey, 10 ether)));
        _checkOwner(address(a), _keyFor(david));
        (address rotated, uint256 key) = makeAddrAndKey("David rotated");
        _handle(_signed(davidKey, Wallet.Action.Rotate, _consent(Wallet.Action.Rotate, key, 10 ether)));
        _checkOwner(address(a), _keyFor(rotated));
        assertEq(a.updateNonce(), epoch + 2);
        _snapshot("David accepts and rotates his key");
        _handleFailedExecution(_signed(key, Wallet.Action.Migrate, abi.encode(address(implementation), bytes(""))));
        _handleFailedExecution(_signed(key, Wallet.Action.Pay, _plan(2 ether, 3 ether)));
        _move(key, address(second));
        assertEq(a.maxTransfers(), 16);
        _checkOwner(address(a), _keyFor(rotated));
        assertEq(a.history(), history);
        assertEq(a.family(), family);
        assertEq(a.right(1).beneficiary, bob);
        assertEq(a.right(2).beneficiary, charlie);
        _snapshot("Batch wallet replaces the full implementation");
        _handle(_signed(key, Wallet.Action.Pay, _plan(2 ether, 3 ether)));
        assertEq(recipient.balance, 5 ether);
        _handleFailedExecution(_signed(key, Wallet.Action.Pay, _plan(1, 0)));
        _snapshot("Five ETH spent, next wei refused");
        vm.prank(bob);
        a.claim(1);
        assertEq(bob.balance, 3 ether);
        _handleFailedExecution(_signed(key, Wallet.Action.Migrate, abi.encode(address(implementation), bytes(""))));
        _snapshot("Bob collected, Charlie still protected");
        vm.prank(charlie);
        a.release(2);
        assertEq(a.locked(), 0);
        assertEq(a.family(), bytes32(0));
        assertEq(a.spendableBalance(), 2 ether);
        _snapshot("Charlie released his right");
        _move(key, address(implementation));
        _checkOwner(address(a), _keyFor(rotated));
        emit log_named_address("Back on original LeanAccount wallet", _slot());
        PackedUserOperation memory op = _op(address(a), "", _singleCall(recipient, 2 ether, ""));
        op.signature = _pack(_ecdsa(key, entryPoint.getUserOpHash(op)));
        _handle(op);
        assertEq(address(a).balance, 0);
        assertEq(recipient.balance, 7 ether);
    }

    function test_postQuantumRotationAndSignedMigration() public {
        _grant(bob, 3 ether);
        LeanSphincsSigner.Key memory k = _key("David PQ");
        Core.Signer[] memory next = new Core.Signer[](1);
        next[0] = _signer(leanSphincsVerifier, _publicKey(k));
        bytes32 h = a.acceptanceHash(Wallet.Action.Rotate, next, 10 ether, end);
        _handle(_signed(aliceKey, Wallet.Action.Rotate, abi.encode(next, 10 ether, end, _pack(k.sign(h, 0)))));
        _checkOwner(address(a), next[0]);
        PackedUserOperation memory op = _op(
            address(a),
            "",
            abi.encodeCall(a.run, (a.updateNonce(), Wallet.Action.Migrate, abi.encode(address(second), bytes(""))))
        );
        op.signature = _pack(k.sign(entryPoint.getUserOpHash(op), 0));
        _handle(op);
        assertEq(_slot(), address(second));
        _checkOwner(address(a), next[0]);
        vm.prank(bob);
        a.claim(1);
        assertEq(bob.balance, 3 ether);
    }

    function test_roundTripAndExpiry() public {
        _grant(bob, 3 ether);
        _move(aliceKey, address(second));
        _move(aliceKey, address(first));
        assertEq(a.maxTransfers(), 1);
        assertEq(a.locked(), 3 ether);
        vm.warp(end);
        vm.prank(bob);
        vm.expectRevert(Wallet.Unavailable.selector);
        a.claim(1);
        a.expire(1);
        _move(aliceKey, address(implementation));
    }

    function test_rejectedMigrationThenIndependentRotationAndCollection() public {
        _grant(bob, 3 ether);
        bytes32 history = a.history();
        _handleFailedExecution(_signed(aliceKey, Wallet.Action.Migrate, abi.encode(address(implementation), bytes(""))));
        assertEq(a.updateNonce(), epoch);
        _handle(_signed(aliceKey, Wallet.Action.Rotate, _consent(Wallet.Action.Rotate, davidKey, 10 ether)));
        _checkOwner(address(a), _keyFor(david));
        assertEq(a.history(), history);
        assertEq(a.locked(), 3 ether);
        vm.prank(bob);
        a.claim(1);
        assertEq(bob.balance, 3 ether);
        _move(davidKey, address(implementation));
    }

    function test_sameDestinationSetupDependsOnOpenRights() public {
        _grant(bob, 3 ether);
        // A read-only setup call is valid, yet our policy requires empty data during a grant.
        bytes memory request = abi.encode(address(second), abi.encodeCall(a.history, ()));
        _handleFailedExecution(_signed(aliceKey, Wallet.Action.Migrate, request));
        assertEq(_slot(), address(first));
        assertEq(a.updateNonce(), epoch);
        assertEq(a.locked(), 3 ether);
        vm.prank(bob);
        a.release(1);
        _handle(_signed(aliceKey, Wallet.Action.Migrate, request));
        assertEq(_slot(), address(second));
        assertEq(a.updateNonce(), epoch + 1);
        assertEq(a.spendableBalance(), 10 ether);
    }

    function test_setupAndRuntimeChangeRefused() public {
        _grant(bob, 3 ether);
        _handleFailedExecution(
            _signed(aliceKey, Wallet.Action.Migrate, abi.encode(address(second), abi.encodeCall(a.history, ())))
        );
        vm.etch(address(second), address(first).code);
        _handleFailedExecution(_signed(aliceKey, Wallet.Action.Migrate, abi.encode(address(second), bytes(""))));
        assertEq(a.updateNonce(), epoch);
        assertEq(_slot(), address(first));
        vm.prank(bob);
        a.claim(1);
        assertEq(bob.balance, 3 ether);
    }

    function test_rejectStaleConsentAtSameTotal() public {
        _grant(bob, 3 ether);
        bytes memory approval = _consent(Wallet.Action.Handover, davidKey, 10 ether);
        vm.prank(bob);
        a.release(1);
        _grant(charlie, 3 ether);
        _handleFailedExecution(_signed(aliceKey, Wallet.Action.Handover, approval));
        _checkOwner(address(a), _keyFor(alice));
    }

    function test_prevalidatedOldOwnerCannotSpend() public {
        _grant(bob, 1 ether);
        PackedUserOperation[] memory ops = new PackedUserOperation[](2);
        ops[0] = _signed(aliceKey, Wallet.Action.Handover, _consent(Wallet.Action.Handover, davidKey, 10 ether));
        ops[1] = _signed(aliceKey, Wallet.Action.Pay, _plan(1 ether, 0));
        ++ops[1].nonce;
        ops[1].signature = _pack(_ecdsa(aliceKey, entryPoint.getUserOpHash(ops[1])));
        vm.prank(bundler, bundler);
        entryPoint.handleOps(ops, beneficiary);
        _checkOwner(address(a), _keyFor(david));
        assertEq(recipient.balance, 0);
    }

    function test_directAndValidationTimeUpdatesRefused() public {
        _grant(bob, 1 ether);
        vm.prank(address(a));
        vm.expectRevert(Wallet.Denied.selector);
        a.migrate(address(implementation), "");
        PackedUserOperation memory op = _op(address(a), "", abi.encodeCall(a.migrate, (address(implementation), "")));
        op.signature = _pack(_ecdsa(aliceKey, entryPoint.getUserOpHash(op)));
        _expectFailedOp("AA24 signature error");
        _handle(op);
        op = _op(address(a), "", "");
        bytes memory update = abi.encodePacked(address(implementation));
        op.signature = _updateSignature(update, _pack(_ecdsa(aliceKey, entryPoint.getUserOpHash(op))));
        _expectFailedOp("AA24 signature error");
        _handle(op);
        assertEq(_slot(), address(first));
    }

    function test_claimFailureAndReentry() public {
        _grant(address(this), 2 ether);
        _move(aliceKey, address(second));
        reject = true;
        vm.expectRevert(Wallet.FailedPayment.selector);
        a.claim(1);
        assertEq(a.locked(), 2 ether);
        reject = false;
        a.claim(1);
        assertFalse(reentered);
        assertEq(address(a).balance, 8 ether);
    }

    function test_collectionWindowSurvivesTransferAndMigration() public {
        uint48 start = uint48(block.timestamp + 1 hours);
        _handle(_signed(aliceKey, Wallet.Action.Grant, abi.encode(bob, 4 ether, start, end)));
        _handle(_signed(aliceKey, Wallet.Action.Handover, _consent(Wallet.Action.Handover, davidKey, 10 ether)));
        _move(davidKey, address(second));
        Wallet.Right memory r = a.right(1);
        assertEq(r.from, start);
        assertEq(r.until, end);
        assertEq(r.amount, 4 ether);
        assertEq(r.beneficiary, bob);
        vm.warp(start - 1);
        vm.expectRevert(Wallet.Unavailable.selector);
        vm.prank(bob);
        a.claim(1);
        vm.warp(start);
        vm.prank(bob);
        a.claim(1);
        assertEq(bob.balance, 4 ether);
        assertEq(a.locked(), 0);
        assertEq(a.spendableBalance(), 6 ether);
    }

    function test_fullyReservedUntilLastRightCloses() public {
        _grant(bob, 4 ether);
        _grant(charlie, 6 ether);
        assertEq(a.spendableBalance(), 0);
        _move(aliceKey, address(second));
        _handleFailedExecution(_signed(aliceKey, Wallet.Action.Pay, _plan(1, 0)));
        vm.prank(charlie);
        a.claim(2);
        assertEq(address(a).balance, 4 ether);
        assertEq(a.locked(), 4 ether);
        assertEq(a.spendableBalance(), 0);
        vm.prank(bob);
        a.claim(1);
        assertEq(address(a).balance, 0);
        assertEq(a.locked(), 0);
        assertEq(a.family(), bytes32(0));
        _move(aliceKey, address(implementation));
    }

    function testFuzz_backingAfterMigration(uint96 seed) public {
        uint256 n = bound(seed, 1, 9 ether);
        _grant(bob, n);
        _handleFailedExecution(
            _signed(aliceKey, Wallet.Action.Grant, abi.encode(charlie, 10 ether - n + 1, uint48(0), end))
        );
        _move(aliceKey, address(second));
        _handleFailedExecution(_signed(aliceKey, Wallet.Action.Pay, _plan(10 ether - n, 1)));
        assertEq(recipient.balance, 0);
        _handle(_signed(aliceKey, Wallet.Action.Pay, _plan(10 ether - n, 0)));
        assertEq(address(a).balance, n);
        vm.prank(bob);
        a.claim(1);
        assertEq(bob.balance, n);
    }

    function _pqOp(LeanSphincsSigner.Key memory k, bytes memory callData) private {
        PackedUserOperation memory op = _op(address(a), "", callData);
        op.signature = _pack(k.sign(entryPoint.getUserOpHash(op), 0));
        _handle(op);
    }

    function _pqRun(LeanSphincsSigner.Key memory k, Wallet.Action action, bytes memory data) private {
        _pqOp(k, abi.encodeCall(a.run, (a.updateNonce(), action, data)));
    }

    function _pqChange(LeanSphincsSigner.Key memory current, LeanSphincsSigner.Key memory next, Wallet.Action action)
        private
    {
        Core.Signer[] memory list = new Core.Signer[](1);
        list[0] = _signer(leanSphincsVerifier, _publicKey(next));
        bytes32 h = a.acceptanceHash(action, list, 10 ether, end);
        _pqRun(current, action, abi.encode(list, 10 ether, end, _pack(next.sign(h, 0))));
        _checkOwner(address(a), list[0]);
    }

    function test_V5_PQFromFirstGrant() public {
        LeanSphincsSigner.Key memory original = _key("PQ Alice");
        LeanSphincsSigner.Key memory successor = _key("PQ David");
        LeanSphincsSigner.Key memory rotated = _key("PQ rotated");
        Core.Signer memory initial = _signer(leanSphincsVerifier, _publicKey(original));
        a = Wallet(payable(_boot(initial)));
        _checkOwner(address(a), initial);
        assertEq(_slot(), address(implementation));
        entryPoint.depositTo{value: 1 ether}(address(a));
        vm.deal(address(a), 10 ether);
        _pqOp(original, abi.encodeCall(a.migrate, (address(first), "")));
        assertEq(_slot(), address(first));
        assertEq(a.lastId(), 0);
        _snapshot("PQ account established before first grant");
        _pqRun(original, Wallet.Action.Grant, abi.encode(bob, 3 ether, uint48(0), end));
        _pqRun(original, Wallet.Action.Grant, abi.encode(charlie, 2 ether, uint48(0), end));
        assertEq(a.locked(), 5 ether);
        bytes32 root = a.history();
        _pqChange(original, successor, Wallet.Action.Handover);
        _pqChange(successor, rotated, Wallet.Action.Rotate);
        _snapshot("David accepted and rotated to another PQ key");
        _pqRun(rotated, Wallet.Action.Migrate, abi.encode(address(second), bytes("")));
        assertEq(_slot(), address(second));
        assertEq(a.history(), root);
        _snapshot("Implementation switched while both rights remained live");
        _pqRun(rotated, Wallet.Action.Pay, _plan(2 ether, 3 ether));
        assertEq(recipient.balance, 5 ether);
        vm.prank(bob);
        a.claim(1);
        assertEq(bob.balance, 3 ether);
        vm.prank(charlie);
        a.release(2);
        assertEq(a.spendableBalance(), 2 ether);
        _snapshot("Bob paid, Charlie released");
        _pqRun(rotated, Wallet.Action.Migrate, abi.encode(address(implementation), bytes("")));
        assertEq(_slot(), address(implementation));
        _checkOwner(address(a), _signer(leanSphincsVerifier, _publicKey(rotated)));
        emit log_named_address("Original wallet restored", _slot());
    }

    function test_onlyBeneficiaryCanClaimOrRelease() public {
        _grant(bob, 3 ether);
        address[2] memory others = [address(alice), address(charlie)];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(Wallet.Unavailable.selector);
            a.claim(1);
            vm.prank(others[i]);
            vm.expectRevert(Wallet.Denied.selector);
            a.release(1);
        }
        assertEq(a.locked(), 3 ether);
        assertEq(address(a).balance, 10 ether);
    }

    function test_expireRefusedBeforeEnd() public {
        _grant(bob, 3 ether);
        vm.warp(end - 1);
        vm.expectRevert(Wallet.Unavailable.selector);
        a.expire(1);
        assertEq(a.locked(), 3 ether);
        vm.warp(end);
        a.expire(1);
        assertEq(a.locked(), 0);
        vm.expectRevert(Wallet.Unavailable.selector);
        a.expire(1);
    }

    function _refusedGrant(address to, uint256 amount, uint48 from, uint48 until) private {
        _handleFailedExecution(_signed(aliceKey, Wallet.Action.Grant, abi.encode(to, amount, from, until)));
        assertEq(a.lastId(), 0);
    }

    function test_invalidGrantTermsRefused() public {
        uint48 current = uint48(block.timestamp);
        _refusedGrant(address(0), 1 ether, 0, end);
        _refusedGrant(address(a), 1 ether, 0, end);
        _refusedGrant(bob, 0, 0, end);
        _refusedGrant(bob, 1 ether, end, end);
        _refusedGrant(bob, 1 ether, end + 1, end);
        _refusedGrant(bob, 1 ether, 0, current);
        _refusedGrant(bob, 10 ether + 1, 0, end);
        assertEq(a.locked(), 0);
    }

    function test_missingPrefundRefused() public {
        _grant(bob, 3 ether);
        PackedUserOperation memory op = _signed(aliceKey, Wallet.Action.Pay, _plan(1 ether, 0));
        bytes32 digest = entryPoint.getUserOpHash(op);
        vm.startPrank(address(entryPoint));
        assertEq(a.validateUserOp(op, digest, 0), 0);
        assertEq(a.validateUserOp(op, digest, 1), 1);
        vm.stopPrank();
        assertEq(address(a).balance, 10 ether);
    }

    /// Every simulated frame read succeeds, so only the wallet's own refusal can stop approval.
    function test_nativeFrameApprovalRefused() public {
        _grant(bob, 3 ether);
        vm.mockCall(frameHelper, bytes(""), abi.encode(uint256(1)));
        vm.prank(address(0xaa));
        vm.expectRevert(Wallet.Denied.selector);
        a.verifyFrame();
        vm.clearMockedCalls();
    }

    /// Known limitation: V5 has no maximum duration. A tiny long-dated right blocks ordinary migration.
    function test_limitation_longDatedDustBlocksMigration() public {
        uint48 far = type(uint48).max;
        _handle(_signed(aliceKey, Wallet.Action.Grant, abi.encode(bob, uint256(1), far - 1, far)));
        vm.warp(block.timestamp + 36500 days);
        _handleFailedExecution(_signed(aliceKey, Wallet.Action.Migrate, abi.encode(address(implementation), bytes(""))));
        vm.expectRevert(Wallet.Unavailable.selector);
        a.expire(1);
        assertEq(_slot(), address(first));
        vm.prank(bob);
        a.release(1);
        _move(aliceKey, address(implementation));
    }

    /// Writes an open right directly, as wallet code used before V5 could have done.
    function _seedRight(uint256 id, address owner, uint256 amount) private {
        uint256 slot = uint256(keccak256("leanaccount.experiment.v5.eth.book"));
        uint256 record = uint256(keccak256(abi.encode(id, slot + 5)));
        vm.store(address(a), bytes32(record), bytes32(uint256(uint160(owner))));
        vm.store(address(a), bytes32(record + 1), bytes32(amount));
        vm.store(address(a), bytes32(record + 2), bytes32((uint256(1) << 96) | (uint256(type(uint48).max) << 48)));
        assertEq(a.right(id).amount, amount);
        assertTrue(a.right(id).state == Wallet.State.Missing, "not reported as open");
    }

    function test_hiddenEarlierRightCannotReduceReserve() public {
        _seedRight(999, alice, 3 ether);
        _grant(bob, 3 ether);
        vm.startPrank(alice);
        vm.expectRevert(Wallet.Unavailable.selector);
        a.release(999);
        vm.expectRevert(Wallet.Unavailable.selector);
        a.claim(999);
        vm.stopPrank();
        assertEq(a.locked(), 3 ether);
        vm.prank(bob);
        a.claim(1);
        assertEq(bob.balance, 3 ether);
    }

    /// The same attack with an ID below the first grant of this period.
    function test_earlierIdCannotReduceReserve() public {
        uint256 slot = uint256(keccak256("leanaccount.experiment.v5.eth.book"));
        vm.store(address(a), bytes32(slot + 1), bytes32(uint256(5)));
        _seedRight(3, alice, 3 ether);
        _grant(bob, 3 ether);
        assertEq(a.lastId(), 6);
        vm.prank(alice);
        vm.expectRevert(Wallet.Unavailable.selector);
        a.release(3);
        assertEq(a.locked(), 3 ether);
    }

    /// Earlier code left a total smaller than the right it covers. No new right may rely on that total.
    function test_inconsistentEarlierTotalBlocksGrant() public {
        _grant(bob, 1 ether);
        vm.store(address(a), keccak256("leanaccount.experiment.v5.eth.book"), bytes32(uint256(1)));
        assertEq(a.locked(), 1);
        _handleFailedExecution(_signed(aliceKey, Wallet.Action.Grant, abi.encode(charlie, 1 ether, uint48(0), end)));
        assertEq(a.lastId(), 1);
    }

    /// Calls the account as the EntryPoint does after validation.
    function _refusedBehind(address host) private {
        vm.deal(host, 10 ether);
        assertEq(Wallet(payable(host)).implementation(), address(first), "V5 code runs");
        vm.prank(address(entryPoint));
        vm.expectRevert(Wallet.Denied.selector);
        Wallet(payable(host)).run(0, Wallet.Action.Grant, abi.encode(bob, 1 ether, uint48(0), end));
        assertEq(Wallet(payable(host)).lastId(), 0);
    }

    function test_delegatedAccountCannotGrant() public {
        vm.setEvmVersion("prague");
        (address eoa, uint256 key) = makeAddrAndKey("Delegated EOA");
        vm.signAndAttachDelegation(address(new SlotWriter()), key);
        SlotWriter(eoa).setImplementation(address(first));
        vm.signAndAttachDelegation(address(first), key);
        _refusedBehind(eoa);
        vm.prank(address(entryPoint));
        vm.expectRevert(Wallet.Denied.selector);
        Wallet(payable(eoa)).run(0, Wallet.Action.Pay, _plan(1, 0));
    }

    /// A deployer lists an indicator by mistake. It is still not a proxy.
    function test_listedIndicatorCannotGrant() public {
        vm.setEvmVersion("prague");
        address forwarder = address(new OtherBuildProxy(address(first)));
        bytes32[] memory list = new bytes32[](1);
        list[0] = keccak256(abi.encodePacked(hex"ef0100", forwarder));
        Wallet careless = new Wallet(entryPoint, frameHelper, address(second), list);
        (address eoa, uint256 key) = makeAddrAndKey("Listed EOA");
        vm.signAndAttachDelegation(address(new SlotWriter()), key);
        SlotWriter(eoa).setImplementation(address(careless));
        vm.signAndAttachDelegation(forwarder, key);
        assertTrue(careless.acceptsProxy(eoa.codehash));
        vm.deal(eoa, 10 ether);
        vm.prank(address(entryPoint));
        vm.expectRevert(Wallet.Denied.selector);
        Wallet(payable(eoa)).run(0, Wallet.Action.Grant, abi.encode(bob, 1 ether, uint48(0), end));
    }

    /// The indicator names a plain proxy, which then runs V5 in the account of the EOA.
    function test_delegationThroughForwarderCannotGrant() public {
        vm.setEvmVersion("prague");
        address forwarder = address(new ERC1967Proxy(address(first), ""));
        (address eoa, uint256 key) = makeAddrAndKey("Forwarded EOA");
        vm.signAndAttachDelegation(address(new SlotWriter()), key);
        SlotWriter(eoa).setImplementation(address(first));
        vm.signAndAttachDelegation(forwarder, key);
        _refusedBehind(eoa);
    }

    function test_proxyWithAdministratorCannotGrant() public {
        _refusedBehind(address(new AdminProxy(address(first))));
    }

    /// The peer is a delegated EOA whose key could change its code after the migration. The core refuses it.
    function test_delegatedPeerRefusedAsSuccessor() public {
        vm.setEvmVersion("prague");
        (address eoa, uint256 key) = makeAddrAndKey("Delegated peer");
        Wallet source = new Wallet(entryPoint, frameHelper, eoa, new bytes32[](0));
        vm.signAndAttachDelegation(
            address(new BatchV5(entryPoint, frameHelper, address(source), new bytes32[](0))), key
        );
        _move(aliceKey, address(implementation));
        PackedUserOperation memory op = _op(address(a), "", abi.encodeCall(a.migrate, (address(source), "")));
        op.signature = _pack(_ecdsa(aliceKey, entryPoint.getUserOpHash(op)));
        _handle(op);
        _grant(bob, 3 ether);
        _handleFailedExecution(_signed(aliceKey, Wallet.Action.Migrate, abi.encode(eoa, bytes(""))));
        assertEq(_slot(), address(source));
        vm.prank(bob);
        a.claim(1);
        assertEq(bob.balance, 3 ether);
    }

    function _otherList() private returns (bytes32[] memory list) {
        list = new bytes32[](1);
        list[0] = address(new OtherBuildProxy(address(first))).codehash;
    }

    /// An existing LeanAccount behind a proxy from another build. The code is swapped by cheat code.
    function _behindOtherBuild() private returns (bytes32[] memory list) {
        list = _otherList();
        vm.etch(address(a), address(new OtherBuildProxy(address(first))).code);
        assertEq(address(a).codehash, list[0]);
    }

    /// Nobody is locked out. The account pays and moves on. It cannot grant.
    function test_unlistedProxyKeepsWorkingWithoutRights() public {
        _behindOtherBuild();
        _handleFailedExecution(_signed(aliceKey, Wallet.Action.Grant, abi.encode(bob, 1 ether, uint48(0), end)));
        assertEq(a.lastId(), 0);
        _handle(_signed(aliceKey, Wallet.Action.Pay, _plan(1 ether, 0)));
        assertEq(recipient.balance, 1 ether);
        _move(aliceKey, address(implementation));
    }

    /// The first wallet lists the other build and its peer does not. The account grants, and the migration is refused
    /// while the right is open.
    function test_listedProxyGrantsAndPeerHasToListItToo() public {
        bytes32[] memory list = _behindOtherBuild();
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        Wallet source = new Wallet(entryPoint, frameHelper, predicted, list);
        BatchV5 target = new BatchV5(entryPoint, frameHelper, address(source), new bytes32[](0));
        assertEq(address(target), predicted);
        _move(aliceKey, address(implementation));
        PackedUserOperation memory op = _op(address(a), "", abi.encodeCall(a.migrate, (address(source), "")));
        op.signature = _pack(_ecdsa(aliceKey, entryPoint.getUserOpHash(op)));
        _handle(op);
        _grant(bob, 3 ether);
        _handleFailedExecution(_signed(aliceKey, Wallet.Action.Migrate, abi.encode(address(target), bytes(""))));
        assertEq(_slot(), address(source));
        vm.prank(bob);
        a.claim(1);
        assertEq(bob.balance, 3 ether);
        _move(aliceKey, address(target));
    }

    /// A V5 wallet that lists the proxy and passes every check of the core. It is not the reviewed peer.
    function test_onlyThePeerIsASuccessorWhileRightOpen() public {
        address other = address(new Wallet(entryPoint, frameHelper, address(first), new bytes32[](0)));
        _grant(bob, 3 ether);
        _handleFailedExecution(_signed(aliceKey, Wallet.Action.Migrate, abi.encode(other, bytes(""))));
        assertEq(_slot(), address(first));
        vm.prank(bob);
        a.release(1);
        _move(aliceKey, other);
    }

    /// The peer still works. One byte that never runs has changed since the grant.
    function test_changedPeerRefusedWhileRightOpen() public {
        _grant(bob, 3 ether);
        vm.etch(address(second), bytes.concat(address(second).code, hex"00"));
        _handleFailedExecution(_signed(aliceKey, Wallet.Action.Migrate, abi.encode(address(second), bytes(""))));
        assertEq(_slot(), address(first));
        vm.prank(bob);
        a.release(1);
        _move(aliceKey, address(second));
    }

    function test_emptyCodeCannotBeListed() public {
        bytes32[] memory list = new bytes32[](1);
        list[0] = keccak256("");
        vm.expectRevert(Wallet.Terms.selector);
        new Wallet(entryPoint, frameHelper, address(second), list);
    }

    function test_eventsOnGrantAndEveryClosing() public {
        PackedUserOperation memory op = _signed(aliceKey, Wallet.Action.Grant, abi.encode(bob, 1 ether, uint48(0), end));
        bytes32 family = keccak256(
            address(first) < address(second)
                ? abi.encode(address(first), address(first).codehash, address(second), address(second).codehash)
                : abi.encode(address(second), address(second).codehash, address(first), address(first).codehash)
        );
        vm.expectEmit(address(a));
        emit Wallet.Granted(1, bob, 1 ether, 0, end, family);
        _handle(op);
        _grant(bob, 1 ether);
        _grant(bob, 1 ether);
        vm.expectEmit(address(a));
        emit Wallet.Closed(1, Wallet.State.Paid);
        vm.prank(bob);
        a.claim(1);
        vm.expectEmit(address(a));
        emit Wallet.Closed(2, Wallet.State.Released);
        vm.prank(bob);
        a.release(2);
        vm.warp(end);
        vm.expectEmit(address(a));
        emit Wallet.Closed(3, Wallet.State.Expired);
        a.expire(3);
    }
}
