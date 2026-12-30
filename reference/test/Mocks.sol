// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {CovenantAccount} from "../src/CovenantAccount.sol";
import {IAccountCovenants} from "../src/IAccountCovenants.sol";
import {SuccessorConsents} from "../src/SuccessorConsents.sol";

contract Cash is ERC20("Test dollar", "tUSD") {
    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    /// Simulates a loss inside a vault.
    function burn(address from, uint256 amount) external {
        _burn(from, amount);
    }
}

/// Transferable ERC-4626 shares with a permit that accepts ERC-1271 signatures.
contract Vault is ERC4626 {
    constructor(IERC20 asset_) ERC20("Vault share", "vUSD") ERC4626(asset_) {}

    function permit(address owner, address spender, uint256 value, bytes32 hash, bytes calldata signature) external {
        require(IERC1271(owner).isValidSignature(hash, signature) == IERC1271.isValidSignature.selector, "permit");
        _approve(owner, spender, value);
    }
}

/// Shares that only the original holder can redeem, as in an allowlisted fund.
contract BoundVault is Vault {
    constructor(IERC20 asset_) Vault(asset_) {}

    function _update(address from, address to, uint256 value) internal override {
        require(from == address(0) || to == address(0), "bound");
        super._update(from, to, value);
    }
}

/// The same shares can also be moved through a second contract address.
contract TwoAddressVault is Vault {
    SecondAddress public immutable second = new SecondAddress(this);

    constructor(IERC20 asset_) Vault(asset_) {}

    AliasVault public immutable alias_ = new AliasVault(this);

    function withdrawFor(uint256 assets, address to, address owner) external returns (uint256 shares) {
        require(msg.sender == address(alias_), "alias");
        shares = previewWithdraw(assets);
        _withdraw(owner, to, owner, assets, shares);
    }

    function moveFor(address from, address to, uint256 amount) external {
        require(msg.sender == address(second), "second");
        _transfer(from, to, amount);
    }
}

contract SecondAddress {
    TwoAddressVault immutable vault;

    constructor(TwoAddressVault vault_) {
        vault = vault_;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        vault.moveFor(msg.sender, to, amount);
        return true;
    }
}

/// A second vault address over the same shares. Both report one balance.
contract AliasVault {
    TwoAddressVault immutable vault;

    constructor(TwoAddressVault vault_) {
        vault = vault_;
    }

    function asset() external view returns (address) {
        return vault.asset();
    }

    function balanceOf(address owner) external view returns (uint256) {
        return vault.balanceOf(owner);
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        return vault.previewRedeem(shares);
    }

    function withdraw(uint256 assets, address to, address owner) external returns (uint256) {
        return vault.withdrawFor(assets, to, owner);
    }
}

/// An ERC-20 interface over the chain's native coin, as some chains provide. The test moves ETH by cheat code.
contract NativeToken {
    Vm constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function balanceOf(address owner) external view returns (uint256) {
        return owner.balance;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        vm.deal(msg.sender, msg.sender.balance - amount);
        vm.deal(to, to.balance + amount);
        return true;
    }
}

/// A vault that its owner can make fail.
contract FailingVault is Vault {
    bool public failing;

    constructor(IERC20 asset_) Vault(asset_) {}

    function setFailing(bool value) external {
        failing = value;
    }

    function balanceOf(address owner) public view override(ERC20, IERC20) returns (uint256) {
        require(!failing, "failing");
        return super.balanceOf(owner);
    }
}

/// Burns the shares and pays later, as a fund with a redemption queue does.
contract QueuedVault is Vault {
    constructor(IERC20 asset_) Vault(asset_) {}

    function _withdraw(address, address, address owner, uint256, uint256 shares) internal override {
        _burn(owner, shares);
    }
}

/// A plain dedicated escrow for the same lending terms, used for comparison.
contract ShareEscrow {
    using SafeERC20 for IERC20;

    IERC4626 public immutable vault;
    address public immutable borrower;
    address public immutable lender;
    uint256 public immutable debt;
    uint48 public immutable from;

    constructor(IERC4626 vault_, address borrower_, address lender_, uint256 debt_, uint48 from_) {
        (vault, borrower, lender, debt, from) = (vault_, borrower_, lender_, debt_, from_);
    }

    function fund(uint256 shares) external {
        IERC20(address(vault)).safeTransferFrom(borrower, address(this), shares);
    }

    function collect() external {
        require(msg.sender == lender && block.timestamp >= from, "early");
        vault.withdraw(debt, lender, address(this));
    }
}

/// A successor that keeps the rights and adds a function.
contract CovenantAccountV2 is CovenantAccount {
    constructor(SuccessorConsents consents_) CovenantAccount(consents_, new bytes32[](0)) {}

    function version() external pure returns (uint256) {
        return 2;
    }
}

/// A destination that would let its controller take everything.
contract PlainWallet {
    function sweep(IERC20 token, address to) external {
        token.transfer(to, token.balanceOf(address(this)));
    }

    receive() external payable {}
}

/// Earlier wallet code that writes a right into storage, then installs the reviewed wallet.
contract Seeder {
    struct Book {
        address signer;
        address pendingController;
        uint48 maxDuration;
        bool busy;
        uint256 last;
        uint256[] open;
        mapping(uint256 => IAccountCovenants.Covenant) covenants;
        mapping(uint256 => uint256) pledged;
    }

    function _book() private pure returns (Book storage b) {
        bytes32 slot = keccak256("accountcovenants.reference.book.v1");
        assembly ("memory-safe") { b.slot := slot }
    }

    function seed(uint256 id, uint256 amount, address back) public {
        _book().covenants[id] = IAccountCovenants.Covenant(
            msg.sender,
            keccak256("AccountCovenants.NativePayment"),
            0,
            type(uint48).max,
            IAccountCovenants.Status.Open,
            amount,
            ""
        );
        ERC1967Utils.upgradeToAndCall(back, "");
    }

    /// Clears the list and starts the IDs again.
    function reset(address back) external {
        _book().last = 0;
        delete _book().open;
        ERC1967Utils.upgradeToAndCall(back, "");
    }

    /// Lists ID 0, which the reviewed wallet never issues.
    function seedZero(uint256 amount, address back) external {
        _book().open.push(0);
        seed(0, amount, back);
    }

    function seedListed(uint256 id, uint256 amount, address back) external {
        _book().last = id;
        _book().open.push(id);
        seed(id, amount, back);
    }

    receive() external payable {}
}
