// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Beneficiaries record here which wallet code they accept for one right.
/// @dev Kept outside the account. Code the account ran earlier could have written any consent stored inside it.
///      It also numbers the grants of each account. Code that resets the account's own IDs cannot reset this number,
///      so consent given for one right never applies to another.
contract SuccessorConsents {
    mapping(address => mapping(address => mapping(bytes32 => mapping(address => bytes32)))) private _codeHash;

    /// Grants numbered so far for each account.
    mapping(address => uint256) public grants;

    event ConsentChanged(
        address indexed beneficiary,
        address indexed account,
        bytes32 indexed right,
        address implementation,
        bytes32 codeHash
    );

    error NoCode();

    /// @notice Called by an account when it grants a right. The number is never issued to that account again.
    function numberGrant() external returns (uint256) {
        return ++grants[msg.sender];
    }

    /// @param right The value of the account's `rightKey(id)`, read while the account runs code the caller trusts.
    function set(address account, bytes32 right, address implementation, bool accepted) external {
        require(!accepted || implementation.code.length != 0, NoCode());
        bytes32 codeHash = accepted ? implementation.codehash : bytes32(0);
        _codeHash[msg.sender][account][right][implementation] = codeHash;
        emit ConsentChanged(msg.sender, account, right, implementation, codeHash);
    }

    function accepts(address beneficiary, address account, bytes32 right, address implementation)
        external
        view
        returns (bool)
    {
        return implementation.code.length != 0
            && _codeHash[beneficiary][account][right][implementation] == implementation.codehash;
    }
}
