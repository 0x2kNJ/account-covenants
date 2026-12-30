// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {CovenantAccount} from "../src/CovenantAccount.sol";
import {SuccessorConsents} from "../src/SuccessorConsents.sol";

/// Optional. Runs against a deployed yield-bearing vault when MAINNET_RPC is set.
contract ForkTest is Test {
    IERC4626 constant VAULT = IERC4626(0x83F20F44975D03b1b09e64809B757c47f942BEeA); // sDAI

    function test_fork_pledgedSharesKeepEarning() public {
        string memory rpc = vm.envOr("MAINNET_RPC", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc);
        address alice = makeAddr("Alice");
        address bob = makeAddr("Bob");
        CovenantAccount a = CovenantAccount(
            payable(new ERC1967Proxy(
                    address(new CovenantAccount(new SuccessorConsents(), new bytes32[](0))),
                    abi.encodeCall(CovenantAccount.initialize, (alice, 365 days))
                ))
        );
        deal(VAULT.asset(), address(a), 10_000 ether);
        uint48 due = uint48(block.timestamp + 180 days);
        vm.startPrank(alice);
        uint256 shares = a.depositToVault(VAULT, 10_000 ether);
        uint256 id = a.openVaultCollateral(bob, VAULT, shares * 9 / 10, 8_000 ether, due, due + 30 days);
        vm.stopPrank();
        uint256 beforeYield = VAULT.convertToAssets(shares);
        vm.warp(due);
        uint256 afterYield = VAULT.convertToAssets(shares);
        emit log_named_decimal_uint("position at pledge", beforeYield, 18);
        emit log_named_decimal_uint("position at maturity", afterYield, 18);
        assertGt(afterYield, beforeYield);
        uint256 surplus = VAULT.convertToAssets(shares / 10) - 1 ether;
        vm.prank(alice);
        a.withdrawFromVault(VAULT, surplus, alice);
        vm.prank(alice);
        vm.expectRevert(CovenantAccount.Unbacked.selector);
        a.withdrawFromVault(VAULT, 2 ether, alice);
        vm.prank(bob);
        a.exercise(id, 8_000 ether);
        assertEq(IERC20(VAULT.asset()).balanceOf(bob), 8_000 ether);
    }
}
