// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {CovenantAccount} from "../src/CovenantAccount.sol";
import {IAccountCovenants as I} from "../src/IAccountCovenants.sol";
import {SuccessorConsents} from "../src/SuccessorConsents.sol";
import {
    Cash,
    Vault,
    BoundVault,
    TwoAddressVault,
    FailingVault,
    NativeToken,
    QueuedVault,
    ShareEscrow,
    CovenantAccountV2,
    PlainWallet,
    Seeder
} from "./Mocks.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

contract CovenantAccountTest is Test {
    uint256 constant USD = 1e6;
    SuccessorConsents consents = new SuccessorConsents();
    CovenantAccount a;
    CovenantAccountV2 next;
    PlainWallet plain;
    Cash cash;
    Vault vault;
    BoundVault fundShares;
    address alice;
    uint256 aliceKey;
    address bob = makeAddr("Bob, senior lender");
    address charlie = makeAddr("Charlie, junior lender");
    address david = makeAddr("David, next controller");
    uint48 due;
    uint48 end;
    bool reject;
    bool reentered;

    receive() external payable {
        if (reject) revert();
        (reentered,) = address(a).call(abi.encodeCall(a.exercise, (1, 1)));
    }

    function setUp() public {
        (alice, aliceKey) = makeAddrAndKey("Alice");
        a = CovenantAccount(
            payable(new ERC1967Proxy(
                    address(new CovenantAccount(consents, new bytes32[](0))),
                    abi.encodeCall(CovenantAccount.initialize, (alice, 365 days))
                ))
        );
        next = new CovenantAccountV2(consents);
        plain = new PlainWallet();
        cash = new Cash();
        vault = new Vault(cash);
        fundShares = new BoundVault(cash);
        due = uint48(block.timestamp + 30 days);
        end = uint48(block.timestamp + 60 days);
        cash.mint(address(a), 3_000 * USD);
        vm.deal(address(a), 10 ether);
        vm.startPrank(alice);
        a.depositToVault(vault, 1_000 * USD);
        a.depositToVault(fundShares, 1_000 * USD);
        vm.stopPrank();
    }

    function _yield(Vault v, uint256 amount) internal {
        cash.mint(address(v), amount);
    }

    function _pledge(address lender, IERC4626 v, uint256 shares, uint256 debt) internal returns (uint256) {
        vm.prank(alice);
        return a.openVaultCollateral(lender, v, shares, debt, due, end);
    }

    function _consent(address from, uint256 id, address implementation) internal {
        bytes32 key = a.rightKey(id);
        vm.prank(from);
        consents.set(address(a), key, implementation, true);
    }

    function _status(uint256 id) internal view returns (I.Status) {
        return a.covenant(id).status;
    }

    // ------------------------------------------------------------ the productive position

    /// The whole lifecycle over a position that cannot be moved into an escrow.
    function test_lifecycleOverNonTransferablePosition() public {
        uint256 id = _pledge(bob, fundShares, 800 * USD, 600 * USD);
        assertEq(a.openCovenants().length, 1);
        assertEq(a.pledgedShares(address(fundShares)), 800 * USD);

        _yield(fundShares, 250 * USD); // each share is now worth about 1.25
        vm.prank(alice);
        a.withdrawFromVault(fundShares, 240 * USD, alice); // surplus shares at their higher value
        assertEq(cash.balanceOf(alice), 240 * USD);
        vm.prank(alice);
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.withdrawFromVault(fundShares, 20 * USD, alice);

        bytes32 seen = a.rightsDigest();
        vm.prank(alice);
        a.offerControl(david);
        vm.prank(david);
        a.acceptControl(seen);
        address rotated = makeAddr("David, new key");
        vm.prank(david);
        a.rotateSigner(rotated);

        vm.prank(rotated);
        vm.expectRevert(abi.encodeWithSelector(CovenantAccount.SuccessorRefused.selector, id));
        a.migrate(address(plain));
        _consent(bob, id, address(next));
        assertTrue(a.acceptsSuccessor(address(next)));
        vm.prank(rotated);
        a.migrate(address(next));
        assertEq(CovenantAccountV2(payable(address(a))).version(), 2);
        assertEq(a.covenant(id).beneficiary, bob);
        assertEq(a.covenant(id).outstanding, 600 * USD);

        vm.prank(bob);
        vm.expectRevert(CovenantAccount.Unavailable.selector);
        a.exercise(id, 600 * USD);
        vm.warp(due);
        assertEq(a.exercisable(id), 600 * USD);
        vm.prank(bob);
        a.exercise(id, 600 * USD);
        assertEq(cash.balanceOf(bob), 600 * USD);
        assertTrue(_status(id) == I.Status.Exercised);
        vm.prank(rotated);
        a.migrate(address(plain));
    }

    /// Two lenders, one position. The junior right reaches the shares only behind the senior one.
    function test_overlappingRightsKeepPriority() public {
        uint256 senior = _pledge(bob, vault, 1_000 * USD, 500 * USD);
        uint256 junior = _pledge(charlie, vault, 1_000 * USD, 300 * USD);
        assertEq(a.pledgedShares(address(vault)), 1_000 * USD, "overlap, not a sum");
        vm.warp(due);
        assertEq(a.exercisable(junior), 0);
        vm.prank(charlie);
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.exercise(junior, 1);
        vm.prank(bob);
        a.exercise(senior, 500 * USD);
        assertEq(a.exercisable(junior), 300 * USD);
        vm.prank(charlie);
        a.exercise(junior, 300 * USD);
        assertEq(cash.balanceOf(bob), 500 * USD);
        assertEq(cash.balanceOf(charlie), 300 * USD);
        assertEq(a.openCovenants().length, 0);
    }

    function test_juniorReachesOnlySharesAboveSeniorPledge() public {
        _pledge(bob, vault, 700 * USD, 500 * USD);
        uint256 junior = _pledge(charlie, vault, 1_000 * USD, 300 * USD);
        vm.warp(due);
        assertEq(a.availableShares(junior), 300 * USD);
        vm.prank(charlie);
        a.exercise(junior, 300 * USD);
        assertEq(vault.balanceOf(address(a)), 700 * USD);
    }

    /// A pledge reserves shares. It does not guarantee their value.
    function test_lossLeavesShortfallWithBeneficiary() public {
        uint256 id = _pledge(bob, vault, 1_000 * USD, 800 * USD);
        cash.burn(address(vault), 500 * USD);
        vm.warp(due);
        uint256 reachable = a.exercisable(id);
        assertApproxEqAbs(reachable, 500 * USD, 1);
        vm.prank(bob);
        vm.expectRevert();
        a.exercise(id, 800 * USD);
        vm.prank(bob);
        a.exercise(id, reachable);
        assertEq(a.covenant(id).outstanding, 800 * USD - reachable);
        assertEq(a.pledgeRemaining(id), 0);
        assertTrue(_status(id) == I.Status.Exercised, "nothing left to enforce");
    }

    function test_settlementEndsMigrationRestriction() public {
        uint256 id = _pledge(bob, vault, 1_000 * USD, 600 * USD);
        cash.mint(alice, 600 * USD);
        vm.startPrank(alice);
        cash.approve(address(a), 600 * USD);
        a.settle(id, 200 * USD);
        assertEq(a.covenant(id).outstanding, 400 * USD);
        vm.expectRevert(abi.encodeWithSelector(CovenantAccount.SuccessorRefused.selector, id));
        a.migrate(address(plain));
        a.settle(id, 400 * USD);
        assertTrue(_status(id) == I.Status.Settled);
        assertEq(cash.balanceOf(bob), 600 * USD);
        a.migrate(address(plain));
        vm.stopPrank();
    }

    // ------------------------------------------------------------ comparison with an escrow

    /// For transferable shares, a plain escrow earns the same yield and protects the lender.
    function test_comparison_escrowSufficesForTransferableShares() public {
        ShareEscrow escrow = new ShareEscrow(vault, address(a), bob, 600 * USD, due);
        vm.prank(alice);
        a.execute(address(vault), 0, abi.encodeCall(IERC20.approve, (address(escrow), 800 * USD)));
        escrow.fund(800 * USD);
        _yield(vault, 250 * USD);
        assertGt(vault.convertToAssets(vault.balanceOf(address(escrow))), 990 * USD);
        vm.warp(due);
        vm.prank(bob);
        escrow.collect();
        assertEq(cash.balanceOf(bob), 600 * USD);
    }

    function test_comparison_escrowCannotTakeBoundShares() public {
        ShareEscrow escrow = new ShareEscrow(fundShares, address(a), bob, 600 * USD, due);
        vm.prank(alice);
        a.execute(address(fundShares), 0, abi.encodeCall(IERC20.approve, (address(escrow), 800 * USD)));
        vm.expectRevert(bytes("bound"));
        escrow.fund(800 * USD);
    }

    // ------------------------------------------------------------ native payments, same lifecycle

    function test_nativePaymentUsesSameLifecycle() public {
        vm.startPrank(alice);
        uint256 one = a.openNativePayment(payable(bob), 3 ether, 0, end);
        uint256 two = a.openNativePayment(payable(charlie), 2 ether, 0, end);
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.pay(payable(alice), 5 ether + 1);
        a.pay(payable(alice), 5 ether);
        vm.stopPrank();
        vm.prank(bob);
        a.exercise(one, 3 ether);
        assertEq(bob.balance, 3 ether);
        assertEq(a.spendableEth(), 0);
        vm.prank(charlie);
        a.release(two);
        assertEq(a.spendableEth(), 2 ether);
    }

    function test_mixedProfilesStayIndependent() public {
        uint256 pledge = _pledge(bob, vault, 1_000 * USD, 600 * USD);
        vm.prank(alice);
        uint256 payment = a.openNativePayment(payable(charlie), 4 ether, 0, end);
        _consent(bob, pledge, address(next));
        assertFalse(a.acceptsSuccessor(address(next)), "every open right must accept");
        vm.prank(charlie);
        a.exercise(payment, 4 ether);
        assertTrue(a.acceptsSuccessor(address(next)));
        assertEq(a.pledgedShares(address(vault)), 1_000 * USD);
    }

    function test_nativeSettlementAndPartialExercise() public {
        vm.prank(alice);
        uint256 id = a.openNativePayment(payable(bob), 3 ether, 0, end);
        vm.prank(bob);
        a.exercise(id, 1 ether);
        assertEq(a.spendableEth(), 7 ether);
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.settle{value: 1 ether}(id, 2 ether);
        uint256 before = address(this).balance;
        assertEq(a.settle{value: 5 ether}(id, 5 ether), 2 ether);
        assertEq(before - address(this).balance, 2 ether, "excess returned");
        assertEq(bob.balance, 3 ether);
        assertEq(a.spendableEth(), 9 ether);
        assertTrue(_status(id) == I.Status.Settled);
    }

    function test_failedPaymentAndReentryKeepRight() public {
        vm.prank(alice);
        uint256 id = a.openNativePayment(payable(address(this)), 2 ether, 0, end);
        reject = true;
        vm.expectRevert(CovenantAccount.PaymentFailed.selector);
        a.exercise(id, 1 ether);
        assertEq(a.covenant(id).outstanding, 2 ether);
        reject = false;
        a.exercise(id, 1 ether);
        assertFalse(reentered);
        assertEq(a.covenant(id).outstanding, 1 ether);
    }

    // ------------------------------------------------------------ ways around a pledge

    function test_attack_genericCallAndTokenTransferRefused() public {
        _pledge(bob, vault, 500 * USD, 400 * USD);
        vm.startPrank(alice);
        vm.expectRevert(CovenantAccount.RightsOpen.selector);
        a.execute(address(vault), 0, abi.encodeCall(IERC20.transfer, (alice, 1)));
        vm.expectRevert(CovenantAccount.RightsOpen.selector);
        a.payToken(IERC20(address(vault)), alice, 1);
        a.payToken(cash, alice, 1_000 * USD); // unrelated token
        vm.stopPrank();
    }

    /// A vault of vault shares would otherwise take the pledged shares as its deposit.
    function test_attack_depositPledgedSharesElsewhere() public {
        Vault outer = new Vault(IERC20(address(vault)));
        _pledge(bob, vault, 500 * USD, 400 * USD);
        vm.prank(alice);
        vm.expectRevert(CovenantAccount.RightsOpen.selector);
        a.depositToVault(outer, 1);
    }

    /// The pledged shares are also reachable through another token address.
    function test_attack_secondTokenAddress() public {
        TwoAddressVault v = new TwoAddressVault(cash);
        vm.prank(alice);
        a.depositToVault(v, 1_000 * USD);
        _pledge(bob, v, 800 * USD, 400 * USD);
        IERC20 second = IERC20(address(v.second()));
        vm.startPrank(alice);
        a.payToken(second, alice, 200 * USD);
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.payToken(second, alice, 1);
        vm.stopPrank();
    }

    /// A later right names another vault address over the same shares. It must not jump ahead of Bob.
    function test_attack_laterRightOverVaultAlias() public {
        TwoAddressVault v = new TwoAddressVault(cash);
        IERC4626 other = IERC4626(address(v.alias_()));
        vm.prank(alice);
        a.depositToVault(v, 1_000 * USD);
        uint256 senior = _pledge(bob, v, 800 * USD, 800 * USD);
        uint256 later = _pledge(charlie, other, 1_000 * USD, 1_000 * USD);
        vm.warp(due);
        vm.startPrank(charlie);
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.exercise(later, 201 * USD);
        a.exercise(later, 200 * USD);
        vm.stopPrank();
        vm.prank(bob);
        a.exercise(senior, 800 * USD);
        assertEq(cash.balanceOf(bob), 800 * USD);
    }

    /// The holder opens a later right over a vault that stops answering. Bob ranks first and must not notice.
    function test_attack_laterVaultCannotBlockEarlierRight() public {
        FailingVault v = new FailingVault(cash);
        vm.prank(alice);
        a.depositToVault(v, 100 * USD);
        uint256 first = _pledge(bob, vault, 800 * USD, 600 * USD);
        uint256 later = _pledge(charlie, v, 100 * USD, 50 * USD);
        v.setFailing(true);
        vm.warp(due);
        vm.prank(bob);
        a.exercise(first, 600 * USD);
        assertEq(cash.balanceOf(bob), 600 * USD);
        v.setFailing(false);
        vm.prank(charlie);
        a.exercise(later, 50 * USD);
    }

    /// Known limitation. A payer who approves the account for more than the debt leaves the rest to its controller.
    function test_limitation_payerAllowanceOutlivesSettlement() public {
        uint256 id = _pledge(bob, vault, 800 * USD, 600 * USD);
        address payer = makeAddr("payer");
        cash.mint(payer, 1_000 * USD);
        vm.startPrank(payer);
        cash.approve(address(a), 1_000 * USD);
        a.settle(id, 600 * USD);
        vm.stopPrank();
        vm.prank(alice);
        a.execute(address(cash), 0, abi.encodeCall(cash.transferFrom, (payer, alice, 400 * USD)));
        assertEq(cash.balanceOf(alice), 400 * USD);
    }

    /// Known limitation. The incoming controller agrees to the open rights and not to a balance.
    function test_limitation_freeAssetsCanLeaveBeforeHandover() public {
        _pledge(bob, vault, 800 * USD, 600 * USD);
        address buyer = makeAddr("buyer");
        vm.prank(alice);
        a.offerControl(buyer);
        bytes32 seen = a.rightsDigest();
        vm.prank(alice);
        a.pay(payable(alice), 10 ether);
        vm.prank(buyer);
        a.acceptControl(seen);
        assertEq(address(a).balance, 0);
    }

    /// Known limitation. A later right waits if the vault of an earlier one stops answering.
    function test_limitation_earlierVaultCanBlockLaterRight() public {
        FailingVault v = new FailingVault(cash);
        vm.prank(alice);
        a.depositToVault(v, 100 * USD);
        _pledge(charlie, v, 100 * USD, 50 * USD);
        uint256 later = _pledge(bob, vault, 800 * USD, 600 * USD);
        v.setFailing(true);
        vm.warp(due);
        vm.prank(bob);
        vm.expectRevert(bytes("failing"));
        a.exercise(later, 600 * USD);
    }

    /// On some chains the native coin also has an ERC-20 address.
    function test_attack_nativeCoinThroughTokenAddress() public {
        NativeToken token = new NativeToken();
        vm.prank(alice);
        a.openNativePayment(payable(bob), 9 ether, 0, end);
        vm.startPrank(alice);
        a.payToken(IERC20(address(token)), alice, 1 ether);
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.payToken(IERC20(address(token)), alice, 1);
        vm.stopPrank();
    }

    /// Earlier code lists ID 0. Accepting it would confuse "refused by 0" with "accepted".
    function test_attack_listedZeroId() public {
        Seeder seeder = new Seeder();
        address back = a_implementation();
        vm.startPrank(alice);
        a.migrate(address(seeder));
        Seeder(payable(address(a))).seedZero(1 ether, back);
        assertEq(a.openCovenants().length, 1);
        assertFalse(a.acceptsSuccessor(address(plain)));
        vm.expectRevert(abi.encodeWithSelector(CovenantAccount.SuccessorRefused.selector, 0));
        a.migrate(address(plain));
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.openNativePayment(payable(bob), 3 ether, 0, end);
        vm.stopPrank();
    }

    /// A vault that burns shares and pays later must not consume the right.
    function test_undeliveredWithdrawalKeepsRight() public {
        QueuedVault v = new QueuedVault(cash);
        vm.prank(alice);
        a.depositToVault(v, 1_000 * USD);
        uint256 id = _pledge(bob, v, 800 * USD, 400 * USD);
        vm.warp(due);
        vm.prank(bob);
        vm.expectRevert(CovenantAccount.PaymentFailed.selector);
        a.exercise(id, 400 * USD);
        assertEq(a.covenant(id).outstanding, 400 * USD);
        assertEq(v.balanceOf(address(a)), 1_000 * USD);
    }

    /// Known limitation. A beneficiary that cannot be paid cannot be settled, so migration waits for expiry.
    function test_limitation_beneficiaryRefusesSettlement() public {
        vm.prank(alice);
        uint256 id = a.openNativePayment(payable(address(this)), 1, 0, end);
        reject = true;
        vm.deal(alice, 1);
        vm.prank(alice);
        vm.expectRevert(CovenantAccount.PaymentFailed.selector);
        a.settle{value: 1}(id, 1);
        vm.warp(end);
        a.expire(id);
        vm.prank(alice);
        a.migrate(address(plain));
    }

    /// Known limitation. A small settlement changes the digest, so the incoming controller has to read it again.
    function test_limitation_settlementDelaysHandover() public {
        vm.startPrank(alice);
        uint256 id = a.openNativePayment(payable(bob), 1 ether, 0, end);
        a.offerControl(david);
        vm.stopPrank();
        bytes32 seen = a.rightsDigest();
        a.settle{value: 1}(id, 1);
        vm.startPrank(david);
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.acceptControl(seen);
        a.acceptControl(a.rightsDigest());
        vm.stopPrank();
        assertEq(a.signer(), david);
    }

    function test_supportIsReportedThroughErc165() public view {
        assertTrue(a.supportsInterface(type(I).interfaceId));
        assertTrue(a.supportsInterface(type(IERC165).interfaceId));
        assertFalse(a.supportsInterface(0xffffffff));
    }

    function test_attack_permitSignature() public {
        bytes32 hash = keccak256("permit");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(aliceKey, keccak256(abi.encode(block.chainid, address(a), hash)));
        bytes memory signature = abi.encodePacked(r, s, v);
        uint256 before = vm.snapshotState();
        vault.permit(address(a), alice, 1, hash, signature);
        assertEq(vault.allowance(address(a), alice), 1, "valid without a right");
        vm.revertToState(before);
        _pledge(bob, vault, 500 * USD, 400 * USD);
        vm.expectRevert(bytes("permit"));
        vault.permit(address(a), alice, 1, hash, signature);
    }

    /// Known limitation. The account cannot list approvals given before the pledge.
    function test_limitation_earlierApprovalStillMovesShares() public {
        vm.prank(alice);
        a.execute(address(vault), 0, abi.encodeCall(IERC20.approve, (alice, type(uint256).max)));
        _pledge(bob, vault, 1_000 * USD, 600 * USD);
        vm.prank(alice);
        vault.transferFrom(address(a), alice, 1_000 * USD);
        vm.warp(due);
        assertEq(a.exercisable(1), 0);
    }

    function test_attack_successorCodeSwapped() public {
        uint256 id = _pledge(bob, vault, 500 * USD, 400 * USD);
        _consent(bob, id, address(next));
        vm.etch(address(next), address(plain).code);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CovenantAccount.SuccessorRefused.selector, id));
        a.migrate(address(next));
    }

    function test_attack_controllerCannotConsentForBeneficiary() public {
        uint256 id = _pledge(bob, vault, 500 * USD, 400 * USD);
        _consent(alice, id, address(plain));
        assertFalse(a.acceptsSuccessor(address(plain)));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CovenantAccount.SuccessorRefused.selector, id));
        a.migrate(address(plain));
        assertFalse(a.acceptsSuccessor(makeAddr("no code")));
    }

    /// Repeated partial exercise must stop at the pledge, even if the debt is larger.
    function test_attack_repeatedExerciseStopsAtPledge() public {
        uint256 id = _pledge(bob, vault, 100 * USD, 500 * USD);
        uint256 junior = _pledge(charlie, vault, 1_000 * USD, 100 * USD);
        vm.warp(due);
        vm.startPrank(bob);
        a.exercise(id, 60 * USD);
        assertEq(a.pledgeRemaining(id), 40 * USD);
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.exercise(id, 60 * USD);
        a.exercise(id, 40 * USD);
        vm.expectRevert(CovenantAccount.Unavailable.selector);
        a.exercise(id, 1);
        vm.stopPrank();
        assertEq(vault.balanceOf(address(a)), 900 * USD);
        assertEq(a.exercisable(junior), 100 * USD);
    }

    /// Someone pays 1 wei just before the beneficiary asks for the full amount.
    function test_attack_smallSettlementDoesNotBlockExercise() public {
        vm.prank(alice);
        uint256 id = a.openNativePayment(payable(bob), 3 ether, 0, end);
        a.settle{value: 1}(id, 1);
        vm.prank(bob);
        assertEq(a.exercise(id, 3 ether), 3 ether - 1);
        assertEq(bob.balance, 3 ether);
        assertTrue(_status(id) == I.Status.Exercised);
    }

    /// Before the first grant the account ran code that prepared its storage.
    function test_attack_storagePreparedByEarlierCode() public {
        Seeder seeder = new Seeder();
        address back = a_implementation();
        vm.startPrank(alice);
        a.migrate(address(seeder));
        Seeder(payable(address(a))).seed(99, 3 ether, back);
        assertEq(a.covenant(99).outstanding, 3 ether, "the record exists in storage");
        assertTrue(_status(99) == I.Status.Missing, "it is not reported as open");
        uint256 id = a.openNativePayment(payable(bob), 10 ether, 0, end);
        assertEq(a.openCovenants().length, 1, "it is not listed");
        vm.expectRevert(CovenantAccount.Unavailable.selector);
        a.release(99);
        vm.expectRevert(CovenantAccount.Unavailable.selector);
        a.exercise(99, 1 ether);
        vm.expectRevert(CovenantAccount.Unavailable.selector);
        a.settle{value: 0}(99, 1 ether);
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.pay(payable(alice), 1);
        vm.expectRevert(abi.encodeWithSelector(CovenantAccount.SuccessorRefused.selector, id));
        a.migrate(address(plain));
        vm.stopPrank();
        vm.prank(bob);
        a.exercise(id, 10 ether);
        assertEq(bob.balance, 10 ether);
    }

    /// Bob accepts other code for a right of 1 wei. That code resets the storage. A later right with the same terms
    /// has a new ID, and his earlier consent must not apply to it.
    function test_attack_consentCannotBeReusedAfterReset() public {
        Seeder seeder = new Seeder();
        address back = a_implementation();
        vm.prank(alice);
        uint256 first = a.openNativePayment(payable(bob), 1, 0, end);
        _consent(bob, first, address(seeder));
        vm.startPrank(alice);
        a.migrate(address(seeder));
        Seeder(payable(address(a))).reset(back);
        uint256 second = a.openNativePayment(payable(bob), 10 ether, 0, end);
        assertEq(second, first + 1, "the ID is not issued again");
        vm.expectRevert(abi.encodeWithSelector(CovenantAccount.SuccessorRefused.selector, second));
        a.migrate(address(seeder));
        vm.stopPrank();
        vm.prank(bob);
        a.exercise(second, 10 ether);
        assertEq(bob.balance, 10 ether);
    }

    /// A right listed by earlier code is visible and counts towards the reserve.
    function test_listedEarlierRightIsReserved() public {
        Seeder seeder = new Seeder();
        address back = a_implementation();
        vm.startPrank(alice);
        a.migrate(address(seeder));
        Seeder(payable(address(a))).seedListed(1, 3 ether, back);
        assertEq(a.reservedEth(), 3 ether);
        a.openNativePayment(payable(bob), 7 ether, 0, end);
        a.release(1);
        assertEq(a.reservedEth(), 7 ether);
        vm.stopPrank();
    }

    function test_withdrawnConsentNoLongerCounts() public {
        uint256 id = _pledge(bob, vault, 500 * USD, 400 * USD);
        _consent(bob, id, address(next));
        assertTrue(a.acceptsSuccessor(address(next)));
        bytes32 key = a.rightKey(id);
        vm.prank(bob);
        consents.set(address(a), key, address(next), false);
        assertFalse(a.acceptsSuccessor(address(next)));
        vm.expectRevert(SuccessorConsents.NoCode.selector);
        consents.set(address(a), key, makeAddr("no code"), true);
    }

    function a_implementation() private view returns (address) {
        return address(
            uint160(uint256(vm.load(address(a), 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc)))
        );
    }

    // ------------------------------------------------------------ callers, terms and handover

    function test_onlyBeneficiaryExercisesOrReleases() public {
        uint256 id = _pledge(bob, vault, 500 * USD, 400 * USD);
        vm.warp(due);
        vm.startPrank(alice);
        vm.expectRevert(CovenantAccount.Unavailable.selector);
        a.exercise(id, 1);
        vm.expectRevert(CovenantAccount.Denied.selector);
        a.release(id);
        vm.expectRevert(CovenantAccount.Unavailable.selector);
        a.expire(id);
        vm.stopPrank();
        vm.warp(end);
        vm.prank(bob);
        vm.expectRevert(CovenantAccount.Unavailable.selector);
        a.exercise(id, 1);
        a.expire(id);
        assertTrue(_status(id) == I.Status.Expired);
        assertEq(a.pledgedShares(address(vault)), 0);
    }

    function test_invalidTermsRefused() public {
        uint48 current = uint48(block.timestamp);
        vm.startPrank(alice);
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.openNativePayment(payable(address(0)), 1, 0, end);
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.openNativePayment(payable(address(a)), 1, 0, end);
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.openNativePayment(payable(bob), 0, 0, end);
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.openNativePayment(payable(bob), 1, end, end);
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.openNativePayment(payable(bob), 1, 0, current);
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.openNativePayment(payable(bob), 10 ether + 1, 0, end);
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.openVaultCollateral(bob, vault, 1_000 * USD + 1, 1, due, end);
        vm.stopPrank();
        assertEq(a.lastCovenantId(), 0);
    }

    /// The account holder chooses the limit. A longer right needs a separate, visible step.
    function test_durationLimitNeedsSeparateChange() public {
        uint48 far = uint48(block.timestamp + 3650 days);
        vm.startPrank(alice);
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.openNativePayment(payable(bob), 1, 0, far);
        a.setMaxDuration(3650 days);
        a.openNativePayment(payable(bob), 1, 0, far);
        vm.stopPrank();
    }

    function test_openRightsAreBounded() public {
        vm.startPrank(alice);
        for (uint256 i; i < a.MAX_OPEN(); ++i) {
            a.openNativePayment(payable(bob), 1, 0, end);
        }
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.openNativePayment(payable(bob), 1, 0, end);
        vm.stopPrank();
    }

    function test_handoverRefusesChangedRights() public {
        vm.prank(alice);
        a.offerControl(david);
        bytes32 seen = a.rightsDigest();
        _pledge(bob, vault, 500 * USD, 400 * USD);
        vm.prank(david);
        vm.expectRevert(CovenantAccount.Terms.selector);
        a.acceptControl(seen);
    }

    function test_strangerCannotAct() public {
        vm.startPrank(david);
        vm.expectRevert(CovenantAccount.Denied.selector);
        a.withdrawFromVault(vault, 1, david);
        vm.expectRevert(CovenantAccount.Denied.selector);
        a.rotateSigner(david);
        vm.expectRevert(CovenantAccount.Denied.selector);
        a.acceptControl(bytes32(0));
        vm.expectRevert(CovenantAccount.Denied.selector);
        a.migrate(address(next));
        vm.stopPrank();
    }

    function testFuzz_controllerNeverReachesPledge(uint96 pledge, uint96 yieldAmount, uint96 take) public {
        uint256 shares = bound(pledge, 1, 1_000 * USD);
        _pledge(bob, vault, shares, 1);
        _yield(vault, bound(yieldAmount, 0, 10_000 * USD));
        vm.prank(alice);
        try a.withdrawFromVault(vault, bound(take, 1, 11_000 * USD), alice) {} catch {}
        assertGe(vault.balanceOf(address(a)), shares);
    }
}

/// Random sequences by a hostile controller. Lenders act only through their rights.
contract Handler is Test {
    CovenantAccount public a;
    Vault public vault;
    Cash public cash;
    address public signer;
    address public lender = makeAddr("lender");
    bool public pledgeReduced;
    mapping(uint256 => uint256) public sharesUsed;

    constructor(CovenantAccount a_, Vault vault_, Cash cash_, address signer_) {
        (a, vault, cash, signer) = (a_, vault_, cash_, signer_);
    }

    function pledge(uint96 shares, uint96 debt) external {
        uint256 held = vault.balanceOf(address(a));
        if (held == 0) return;
        vm.prank(signer);
        a.openVaultCollateral(lender, vault, 1 + shares % held, 1 + debt % 2_000e6, 0, uint48(block.timestamp + 9 days));
    }

    function pay(uint96 amount) external {
        vm.prank(signer);
        a.pay(payable(signer), amount);
    }

    function openEth(uint96 amount) external {
        vm.prank(signer);
        a.openNativePayment(payable(lender), 1 + amount % 3 ether, 0, uint48(block.timestamp + 9 days));
    }

    function withdraw(uint96 assets) external {
        vm.prank(signer);
        a.withdrawFromVault(vault, 1 + assets % 3_000e6, signer);
        if (vault.balanceOf(address(a)) < a.pledgedShares(address(vault))) pledgeReduced = true;
    }

    function move(uint96 shares) external {
        vm.prank(signer);
        a.execute(address(vault), 0, abi.encodeCall(IERC20.transfer, (signer, shares % 100e6)));
        if (a.openCovenants().length != 0) pledgeReduced = true;
    }

    function exercise(uint256 seed, uint96 amount) external {
        uint256[] memory open = a.openCovenants();
        if (open.length == 0) return;
        uint256 id = open[seed % open.length];
        uint256 held = vault.balanceOf(address(a));
        vm.prank(lender);
        a.exercise(id, 1 + amount % 2_000e6);
        sharesUsed[id] += held - vault.balanceOf(address(a));
    }

    function close(uint256 seed) external {
        uint256[] memory open = a.openCovenants();
        if (open.length == 0) return;
        vm.prank(lender);
        a.release(open[seed % open.length]);
    }

    function earn(uint96 amount) external {
        cash.mint(address(vault), amount % 100e6);
    }

    function pass(uint32 time) external {
        vm.warp(block.timestamp + time % 3 days);
    }
}

contract CovenantInvariantTest is Test {
    SuccessorConsents consents = new SuccessorConsents();
    CovenantAccount a;
    Vault vault;
    Handler handler;

    function setUp() public {
        address signer = makeAddr("signer");
        a = CovenantAccount(
            payable(new ERC1967Proxy(
                    address(new CovenantAccount(consents, new bytes32[](0))),
                    abi.encodeCall(CovenantAccount.initialize, (signer, 365 days))
                ))
        );
        Cash cash = new Cash();
        vault = new Vault(cash);
        cash.mint(address(a), 1_000e6);
        vm.deal(address(a), 10 ether);
        vm.prank(signer);
        a.depositToVault(vault, 1_000e6);
        handler = new Handler(a, vault, cash, signer);
        targetContract(address(handler));
    }

    function invariant_controllerNeverReducesPledge() public view {
        assertFalse(handler.pledgeReduced());
    }

    function invariant_exerciseStaysWithinPledges() public view {
        for (uint256 id = 1; id <= a.lastCovenantId(); ++id) {
            I.Covenant memory c = a.covenant(id);
            if (c.profile != a.VAULT_COLLATERAL()) continue;
            (, uint256 shares) = abi.decode(c.terms, (address, uint256));
            assertEq(handler.sharesUsed(id) + a.pledgeRemaining(id), shares);
        }
    }

    function invariant_ethReserveMatchesOpenRights() public view {
        uint256[] memory open = a.openCovenants();
        uint256 sum;
        for (uint256 i; i < open.length; ++i) {
            I.Covenant memory c = a.covenant(open[i]);
            assertTrue(c.status == I.Status.Open && c.outstanding > 0);
            if (i > 0) assertGt(open[i], open[i - 1], "priority order");
            if (c.profile == a.NATIVE_PAYMENT()) sum += c.outstanding;
        }
        assertEq(address(a).balance - a.spendableEth(), sum);
        assertGe(address(a).balance, sum);
    }
}
