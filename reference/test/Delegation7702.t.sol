// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {CovenantAccount} from "../src/CovenantAccount.sol";
import {IAccountCovenants} from "../src/IAccountCovenants.sol";
import {SuccessorConsents} from "../src/SuccessorConsents.sol";
import {Cash, Vault, CovenantAccountV2} from "./Mocks.sol";

/// Earlier delegate code that writes the ERC-1967 slot of the delegating EOA.
contract SlotWriter {
    function setImplementation(address implementation) external {
        bytes32 slot = ERC1967Utils.IMPLEMENTATION_SLOT;
        assembly ("memory-safe") {
            sstore(slot, implementation)
        }
    }
}

/// Code a key can delegate to later. Takes everything the account holds.
contract Sweeper {
    function sweep(IERC20 token, address payable to) external {
        if (address(token) != address(0)) token.transfer(to, token.balanceOf(address(this)));
        to.transfer(address(this).balance);
    }
}

/// Vault shares with an ERC-2612 permit. The token recovers the signer itself and never calls the owner.
contract PermitVault is ERC4626, ERC20Permit {
    constructor(IERC20 asset_) ERC20("Vault share", "vUSD") ERC20Permit("Vault share") ERC4626(asset_) {}

    function decimals() public view override(ERC20, ERC4626) returns (uint8) {
        return ERC4626.decimals();
    }
}

/// The specification excludes "an EIP-7702 account whose original key can still send transactions or change the
/// delegation", as an account and as a successor. The tests with the names from pull request #1 keep their steps. Each
/// name says what was possible before, and each test now expects it to fail.
contract Delegation7702Test is Test {
    uint256 constant USD = 1e6;
    SuccessorConsents consents = new SuccessorConsents();
    CovenantAccount implementation = new CovenantAccount(consents, new bytes32[](0));
    address bob = makeAddr("Bob, beneficiary");
    address payable taker = payable(makeAddr("Taker"));

    function setUp() public {
        vm.setEvmVersion("prague");
    }

    function _isDelegation(address account) internal view returns (bool) {
        return account.code.length == 23 && bytes3(account.code) == 0xef0100;
    }

    /// An EOA delegates to a slot writer, then to the reference account. The account works as a wallet. The grant is
    /// refused, so the key never holds ETH that is owed to someone.
    function _delegatedAccount() internal returns (address payable eoa, uint256 key) {
        (eoa, key) = makeAddrAndKeyPayable("Delegated EOA");
        vm.signAndAttachDelegation(address(new SlotWriter()), key);
        SlotWriter(eoa).setImplementation(address(implementation));
        vm.signAndAttachDelegation(address(implementation), key);
        CovenantAccount(eoa).initialize(eoa, 365 days);
        vm.deal(eoa, 1 ether);
        vm.prank(eoa);
        vm.expectRevert(CovenantAccount.Denied.selector);
        CovenantAccount(eoa)
            .openNativePayment(payable(bob), 1 ether, uint48(block.timestamp), uint48(block.timestamp + 30 days));
    }

    function makeAddrAndKeyPayable(string memory name) internal returns (address payable addr, uint256 key) {
        address a;
        (a, key) = makeAddrAndKey(name);
        addr = payable(a);
    }

    function _expectNoRight(CovenantAccount account) internal {
        assertEq(account.openCovenants().length, 0);
        assertEq(account.reservedEth(), 0);
        assertEq(account.exercisable(1), 0);
        vm.prank(bob);
        vm.expectRevert(CovenantAccount.Unavailable.selector);
        account.exercise(1, 1 ether);
    }

    function test_7702_delegatedEoaClaimsSupportAndGrants() public {
        (address payable eoa,) = _delegatedAccount();
        CovenantAccount account = CovenantAccount(eoa);
        assertTrue(_isDelegation(eoa), "the account can see it is a delegated EOA");
        assertFalse(account.supportsInterface(type(IAccountCovenants).interfaceId), "does not claim support");
        _expectNoRight(account);
        vm.prank(eoa);
        account.pay(taker, 1); // nothing is reserved
        assertEq(taker.balance, 1);
    }

    function test_7702_keyRedelegatesAndTakesTheReserve() public {
        (address payable eoa, uint256 key) = _delegatedAccount();
        _expectNoRight(CovenantAccount(eoa));
        // A Type-4 authorization by the original key replaces the code. It takes the EOA's own ETH and no reserve.
        vm.signAndAttachDelegation(address(new Sweeper()), key);
        Sweeper(eoa).sweep(IERC20(address(0)), taker);
        assertEq(taker.balance, 1 ether);
        vm.signAndAttachDelegation(address(implementation), key);
        _expectNoRight(CovenantAccount(eoa));
    }

    function test_7702_keySendsReservedEthWithoutRunningCode() public {
        (address payable eoa,) = _delegatedAccount();
        // A plain transaction from the key moves value without executing the delegate. None of it is reserved.
        vm.prank(eoa, eoa);
        (bool ok,) = taker.call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(eoa.balance, 0);
        _expectNoRight(CovenantAccount(eoa));
    }

    /// The beneficiary consents to a successor address that is a delegated EOA running reviewed code. The consent
    /// pins the code hash of the 23-byte indicator, which is checked only at migration. The account refuses the
    /// migration, so the successor's key changes nothing for it.
    function test_7702_delegatedSuccessorChangesCodeAfterMigration() public {
        Cash cash = new Cash();
        Vault vault = new Vault(cash);
        (address alice,) = makeAddrAndKey("Alice");
        CovenantAccount a = CovenantAccount(
            payable(new ERC1967Proxy(
                    address(implementation), abi.encodeCall(CovenantAccount.initialize, (alice, 365 days))
                ))
        );
        cash.mint(address(a), 1_000 * USD);
        vm.startPrank(alice);
        a.depositToVault(vault, 1_000 * USD);
        uint256 id = a.openVaultCollateral(
            bob, vault, 800 * USD, 600 * USD, uint48(block.timestamp), uint48(block.timestamp + 30 days)
        );
        vm.stopPrank();

        (address successor, uint256 successorKey) = makeAddrAndKey("Delegated successor");
        vm.signAndAttachDelegation(address(new CovenantAccountV2(consents)), successorKey);
        assertTrue(_isDelegation(successor));

        bytes32 right = a.rightKey(id);
        vm.prank(bob);
        consents.set(address(a), right, successor, true);
        assertTrue(consents.accepts(bob, address(a), right, successor), "Bob did consent");
        assertFalse(a.acceptsSuccessor(successor));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CovenantAccount.SuccessorRefused.selector, id));
        a.migrate(successor);

        vm.signAndAttachDelegation(address(new Sweeper()), successorKey);
        vm.expectRevert();
        Sweeper(address(a)).sweep(IERC20(address(vault)), taker);
        assertEq(vault.balanceOf(taker), 0);
        vm.prank(bob);
        a.exercise(id, 600 * USD);
        assertEq(cash.balanceOf(bob), 600 * USD);
    }

    /// Without an open right the choice of successor is the controller's.
    function test_7702_delegatedSuccessorAllowedWithoutOpenRight() public {
        CovenantAccount a = CovenantAccount(
            payable(new ERC1967Proxy(
                    address(implementation), abi.encodeCall(CovenantAccount.initialize, (address(this), 365 days))
                ))
        );
        (address successor, uint256 key) = makeAddrAndKey("Delegated successor");
        vm.signAndAttachDelegation(address(new CovenantAccountV2(consents)), key);
        assertTrue(a.acceptsSuccessor(successor));
        a.migrate(successor);
        assertEq(CovenantAccountV2(payable(address(a))).version(), 2);
    }

    /// The indicator can name a forwarder, here a plain ERC-1967 proxy, which then runs the account's code.
    /// A check for an indicator naming this implementation would miss it.
    function test_7702_delegationThroughForwarderRefused() public {
        address forwarder = address(new ERC1967Proxy(address(new SlotWriter()), ""));
        (address eoa, uint256 key) = makeAddrAndKey("Forwarded EOA");
        vm.signAndAttachDelegation(address(new SlotWriter()), key);
        SlotWriter(eoa).setImplementation(address(implementation));
        vm.signAndAttachDelegation(forwarder, key);
        CovenantAccount account = CovenantAccount(payable(eoa));
        assertEq(address(account.consents()), address(consents), "the account code runs");
        assertFalse(account.supportsInterface(type(IAccountCovenants).interfaceId));
        account.initialize(eoa, 365 days);
        vm.deal(eoa, 1 ether);
        vm.prank(eoa);
        vm.expectRevert(CovenantAccount.Denied.selector);
        account.openNativePayment(payable(bob), 1 ether, 0, uint48(block.timestamp + 30 days));
    }

    /// Vault shares leave on a permit from the original key. No code of the account runs, and the account itself does
    /// not accept the signature. The token compares the recovered address with the owner and does not look at the
    /// owner's code, so a delegation that only stops the key from sending transactions and changing the code would not by
    /// itself prevent this.
    function test_7702_keyMovesSharesByPermit() public {
        Cash cash = new Cash();
        PermitVault vault = new PermitVault(cash);
        (address eoa, uint256 key) = makeAddrAndKey("Delegated EOA");
        vm.store(eoa, ERC1967Utils.IMPLEMENTATION_SLOT, bytes32(uint256(uint160(address(implementation)))));
        vm.signAndAttachDelegation(address(implementation), key);
        CovenantAccount account = CovenantAccount(payable(eoa));
        account.initialize(address(this), 365 days);
        cash.mint(eoa, 1_000 * USD);
        account.depositToVault(vault, 1_000 * USD);
        // The account refuses to pledge them, so nobody relies on the shares that leave below.
        assertFalse(account.supportsInterface(type(IAccountCovenants).interfaceId));
        vm.expectRevert(CovenantAccount.Denied.selector);
        account.openVaultCollateral(bob, vault, 800 * USD, 600 * USD, 0, uint48(block.timestamp + 30 days));

        bytes32 permit = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                eoa,
                taker,
                1_000 * USD,
                vault.nonces(eoa),
                block.timestamp
            )
        );
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", vault.DOMAIN_SEPARATOR(), permit));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        assertTrue(account.signer() != eoa, "the key is not the account's signer");
        assertTrue(account.isValidSignature(digest, abi.encodePacked(r, s, v)) != IERC1271.isValidSignature.selector);

        vm.expectCall(eoa, "", 0);
        vault.permit(eoa, taker, 1_000 * USD, block.timestamp, v, r, s);
        vm.prank(taker);
        vault.transferFrom(eoa, taker, 1_000 * USD);
        assertEq(vault.balanceOf(taker), 1_000 * USD);
    }
}
