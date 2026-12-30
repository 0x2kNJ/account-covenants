// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {CovenantAccount} from "../src/CovenantAccount.sol";
import {IAccountCovenants} from "../src/IAccountCovenants.sol";
import {SuccessorConsents} from "../src/SuccessorConsents.sol";
import {PlainWallet} from "./Mocks.sol";

contract Taker {
    function sweep(address payable to) external {
        to.transfer(address(this).balance);
    }
}

/// An ERC-1967 proxy whose deployer can replace the implementation at any time.
contract AdminProxy is ERC1967Proxy {
    address immutable admin = msg.sender;

    constructor(address implementation, bytes memory data) ERC1967Proxy(implementation, data) {}

    function adminUpgrade(address implementation) external {
        require(msg.sender == admin);
        ERC1967Utils.upgradeToAndCall(implementation, "");
    }

    receive() external payable {}
}

/// Tries to grant from its constructor, before it has any code to inspect.
contract ConstructorGrant {
    constructor(address implementation, address bob) {
        ERC1967Utils.upgradeToAndCall(
            implementation, abi.encodeCall(CovenantAccount.initialize, (msg.sender, 365 days))
        );
        (bool ok, bytes memory output) = implementation.delegatecall(
            abi.encodeCall(
                CovenantAccount.openNativePayment, (payable(bob), 1 ether, 0, uint48(block.timestamp + 30 days))
            )
        );
        if (!ok) {
            assembly ("memory-safe") { revert(add(output, 32), mload(output)) }
        }
    }
}

/// The plain proxy from another build. It has the same functions and another code hash.
contract OtherBuildProxy is ERC1967Proxy {
    constructor(address implementation, bytes memory data) ERC1967Proxy(implementation, data) {}
}

/// An ordinary upgradeable wallet that an existing account may run today.
contract OldWallet {
    bytes32 private constant OWNER = keccak256("old wallet owner");

    function setOwner(address owner) external {
        bytes32 slot = OWNER;
        assembly ("memory-safe") {
            if sload(slot) { revert(0, 0) }
            sstore(slot, owner)
        }
    }

    function upgradeToAndCall(address implementation, bytes calldata data) external {
        bytes32 slot = OWNER;
        address owner;
        assembly ("memory-safe") { owner := sload(slot) }
        require(msg.sender == owner);
        ERC1967Utils.upgradeToAndCall(implementation, data);
    }

    receive() external payable {}
}

/// The specification excludes an administrator who can upgrade a proxy outside the succession policy. The reference
/// grants rights only behind proxies its deployer has listed, and works as a wallet without rights behind any other.
contract ProxyAdministratorTest is Test {
    SuccessorConsents consents = new SuccessorConsents();
    CovenantAccount implementation = new CovenantAccount(consents, new bytes32[](0));
    CovenantAccount listing;
    bytes32 other;
    address bob = makeAddr("Bob, beneficiary");
    address payable taker = payable(makeAddr("Taker"));

    function setUp() public {
        other = address(new OtherBuildProxy(address(implementation), "")).codehash;
        listing = new CovenantAccount(consents, _list(other));
    }

    function _list(bytes32 codeHash) private pure returns (bytes32[] memory list) {
        list = new bytes32[](1);
        list[0] = codeHash;
    }

    function _initialize() private view returns (bytes memory) {
        return abi.encodeCall(CovenantAccount.initialize, (address(this), 365 days));
    }

    function _claims(CovenantAccount a) private view returns (bool) {
        return a.supportsInterface(type(IAccountCovenants).interfaceId);
    }

    function _grant(CovenantAccount a) private returns (uint256) {
        return a.openNativePayment(payable(bob), 1 ether, 0, uint48(block.timestamp + 30 days));
    }

    function _expectNoRights(CovenantAccount a) private {
        assertFalse(_claims(a));
        vm.expectRevert(CovenantAccount.Denied.selector);
        _grant(a);
        assertEq(a.openCovenants().length, 0);
    }

    function _collect(CovenantAccount a, uint256 id) private {
        uint256 before = bob.balance;
        vm.prank(bob);
        a.exercise(id, 1 ether);
        assertEq(bob.balance - before, 1 ether);
    }

    // ------------------------------------------------------------ proxies that are not listed

    /// The administrator still controls the ETH, and no beneficiary was told otherwise.
    function test_proxy_administratorCannotClaimSupportOrGrant() public {
        AdminProxy proxy = new AdminProxy(address(listing), _initialize());
        CovenantAccount a = CovenantAccount(payable(proxy));
        vm.deal(address(a), 1 ether);
        _expectNoRights(a);
        proxy.adminUpgrade(address(new Taker()));
        Taker(address(proxy)).sweep(taker);
        assertEq(taker.balance, 1 ether, "unreserved ETH");
    }

    function test_proxy_cannotGrantInsideConstructor() public {
        vm.deal(vm.computeCreateAddress(address(this), vm.getNonce(address(this))), 1 ether);
        vm.expectRevert(CovenantAccount.Denied.selector);
        new ConstructorGrant(address(implementation), bob);
    }

    /// Nobody is locked out. The account pays, calls and moves on. It cannot grant.
    function test_proxy_unlistedKeepsWorkingWithoutRights() public {
        CovenantAccount a = CovenantAccount(payable(new OtherBuildProxy(address(implementation), "")));
        a.initialize(address(this), 365 days);
        vm.deal(address(a), 3 ether);
        _expectNoRights(a);
        a.pay(taker, 1 ether);
        a.execute(taker, 1 ether, "");
        assertEq(taker.balance, 2 ether);
        a.rotateSigner(taker);
        vm.prank(taker);
        a.migrate(address(listing));
        assertTrue(_claims(a), "the next code lists this proxy");
        vm.prank(taker);
        _grant(a);
        _collect(a, 1);
    }

    // ------------------------------------------------------------ proxies that are listed

    function test_proxy_plainProxyIsAlwaysListed() public {
        CovenantAccount a = CovenantAccount(payable(new ERC1967Proxy(address(listing), _initialize())));
        vm.deal(address(a), 1 ether);
        assertTrue(a.acceptsProxy(address(a).codehash));
        assertTrue(_claims(a));
        _collect(a, _grant(a));
    }

    function test_proxy_secondListedBuild() public {
        CovenantAccount a = CovenantAccount(payable(new OtherBuildProxy(address(listing), _initialize())));
        assertTrue(address(a).codehash != keccak256(type(ERC1967Proxy).runtimeCode));
        vm.deal(address(a), 1 ether);
        assertTrue(_claims(a));
        _collect(a, _grant(a));
    }

    /// The account exists, holds ETH and runs another wallet. Its owner upgrades it as usual.
    function test_proxy_existingAccountAdopts() public {
        address old = address(new OldWallet());
        address account = address(new OtherBuildProxy(old, abi.encodeCall(OldWallet.setOwner, (address(this)))));
        vm.deal(account, 1 ether);
        OldWallet(payable(account)).upgradeToAndCall(address(listing), _initialize());
        CovenantAccount a = CovenantAccount(payable(account));
        assertEq(a.openCovenants().length, 0, "adoption creates no rights");
        assertTrue(_claims(a));
        _collect(a, _grant(a));
    }

    function test_proxy_emptyCodeCannotBeListed() public {
        vm.expectRevert(CovenantAccount.Terms.selector);
        new CovenantAccount(consents, _list(keccak256("")));
        vm.expectRevert(CovenantAccount.Terms.selector);
        new CovenantAccount(consents, _list(0));
    }

    /// A deployer lists an indicator by mistake. It is still not a proxy.
    function test_proxy_listedIndicatorIsRefused() public {
        vm.setEvmVersion("prague");
        address forwarder = address(new OtherBuildProxy(address(implementation), ""));
        CovenantAccount careless =
            new CovenantAccount(consents, _list(keccak256(abi.encodePacked(hex"ef0100", forwarder))));
        (address eoa, uint256 key) = makeAddrAndKey("Delegated EOA");
        vm.store(eoa, ERC1967Utils.IMPLEMENTATION_SLOT, bytes32(uint256(uint160(address(careless)))));
        vm.signAndAttachDelegation(forwarder, key);
        CovenantAccount a = CovenantAccount(payable(eoa));
        assertTrue(a.acceptsProxy(eoa.codehash));
        a.initialize(address(this), 365 days);
        vm.deal(eoa, 1 ether);
        _expectNoRights(a);
    }

    // ------------------------------------------------------------ successors

    /// The successor would stop claiming support behind this proxy, so consent is not enough while a right is open.
    /// Without one the controller may choose it. The account then works without rights and can come back.
    function test_proxy_successorHasToListTheProxyWhileRightOpen() public {
        CovenantAccount a = CovenantAccount(payable(new OtherBuildProxy(address(listing), _initialize())));
        vm.deal(address(a), 1 ether);
        uint256 id = _grant(a);
        CovenantAccount wider = new CovenantAccount(consents, _list(other));
        bytes32 right = a.rightKey(id);
        vm.startPrank(bob);
        consents.set(address(a), right, address(implementation), true);
        consents.set(address(a), right, address(wider), true);
        vm.stopPrank();
        assertFalse(a.acceptsSuccessor(address(implementation)));
        vm.expectRevert(abi.encodeWithSelector(CovenantAccount.SuccessorRefused.selector, id));
        a.migrate(address(implementation));
        assertTrue(a.acceptsSuccessor(address(wider)));
        a.migrate(address(wider));
        assertTrue(_claims(a));
        vm.prank(bob);
        a.release(id);
        assertTrue(a.acceptsSuccessor(address(implementation)));
        a.migrate(address(implementation));
        _expectNoRights(a);
        a.migrate(address(listing));
        _collect(a, _grant(a));
    }

    /// A successor with another design keeps no list. Whether it keeps the right is for the beneficiary to judge.
    function test_proxy_successorWithoutListIsForTheBeneficiary() public {
        CovenantAccount a = CovenantAccount(payable(new ERC1967Proxy(address(implementation), _initialize())));
        vm.deal(address(a), 1 ether);
        uint256 id = _grant(a);
        address wallet = address(new PlainWallet());
        assertFalse(a.acceptsSuccessor(wallet));
        bytes32 right = a.rightKey(id);
        vm.prank(bob);
        consents.set(address(a), right, wallet, true);
        assertTrue(a.acceptsSuccessor(wallet));
    }

    /// A minimal clone never sets the slot. An account there could be funded and never used, so it gets no signer.
    function test_proxy_cloneCannotBeInitialized() public {
        CovenantAccount a = CovenantAccount(payable(Clones.clone(address(implementation))));
        vm.expectRevert(CovenantAccount.Denied.selector);
        a.initialize(address(this), 365 days);
        assertEq(a.signer(), address(0));
    }

    function test_proxy_implementationTakesNoSignerAndNoEth() public {
        vm.expectRevert(CovenantAccount.Denied.selector);
        implementation.initialize(address(this), 365 days);
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(implementation).call{value: 1 ether}("");
        assertFalse(ok);
        CovenantAccount a = CovenantAccount(payable(new ERC1967Proxy(address(implementation), _initialize())));
        (ok,) = address(a).call{value: 1 ether}("");
        assertTrue(ok, "an account takes ETH");
    }

    /// Without the slot `migrate` would have no effect, so nothing runs.
    function test_proxy_nothingRunsWithoutTheSlot() public {
        vm.setEvmVersion("prague");
        (address eoa, uint256 key) = makeAddrAndKey("No slot");
        vm.signAndAttachDelegation(address(implementation), key);
        CovenantAccount a = CovenantAccount(payable(eoa));
        vm.expectRevert(CovenantAccount.Denied.selector);
        a.initialize(address(this), 365 days);
        vm.expectRevert(CovenantAccount.Denied.selector);
        a.pay(taker, 0);
        assertFalse(_claims(implementation));
    }
}
