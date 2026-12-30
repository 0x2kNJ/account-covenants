// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice ETH payment rights of V5. This is not the interface of the specification, `IAccountCovenants`.
/// @dev Issuance uses the account's own authorization path.
interface IEthPaymentCovenants {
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

    /// @dev family identifies a wallet policy. It is not proof of enforcement.
    event Granted(
        uint256 indexed id, address indexed beneficiary, uint256 amount, uint48 from, uint48 until, bytes32 family
    );
    event Closed(uint256 indexed id, State state);

    function lastId() external view returns (uint256);
    function right(uint256 id) external view returns (Right memory);
    function locked() external view returns (uint256);
    function spendableBalance() external view returns (uint256);
    function claim(uint256 id) external;
    function release(uint256 id) external;
    function expire(uint256 id) external;
}
