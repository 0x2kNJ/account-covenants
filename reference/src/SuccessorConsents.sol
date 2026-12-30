// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Beneficiaries record here which wallet code they accept for one right.
/// @dev Kept outside the account. Code the account ran earlier could have written any consent stored inside it.
///      It also numbers the rights of each account. Code that resets the account's own storage cannot lower this
///      number, so accounts using this contract never repeat an ID, and consent for one right never applies to another.
contract SuccessorConsents {
    mapping(address => mapping(address => mapping(bytes32 => mapping(address => bytes32)))) private _codeHash;

    /// The highest ID numbered so far for each account.
    mapping(address => uint256) public lastId;
    /// Rights an account has closed. The key of a closed right differs, so consent for it lapses.
    mapping(address => mapping(uint256 => bool)) public closed;

    event ConsentChanged(
        address indexed beneficiary,
        address indexed account,
        bytes32 indexed right,
        address implementation,
        bytes32 codeHash
    );

    error NoCode();
    error IdTooFar();

    /// @notice Called by an account when it grants a right. The ID is never issued to that account again.
    /// @param used The highest ID the account has recorded itself. It may come from code that numbered elsewhere. One
    /// call can skip at most 2^64 IDs, so no account can run out of them.
    function nextId(uint256 used) external returns (uint256 id) {
        id = lastId[msg.sender];
        if (used > id) {
            require(used - id <= type(uint64).max, IdTooFar());
            id = used;
        }
        lastId[msg.sender] = ++id;
        // The account may have closed this ID ahead of time. The right that receives it is open.
        delete closed[msg.sender][id];
    }

    /// @notice Called by an account when a right closes, including one numbered elsewhere.
    function close(uint256 id) external {
        closed[msg.sender][id] = true;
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
