// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Candidate lifecycle shared by different covenant profiles.
/// @dev These functions report and operate on rights. They do not prove that the account enforces them.
interface IAccountCovenants {
    enum Status {
        Missing,
        Open,
        Exercised,
        Settled,
        Released,
        Expired
    }

    struct Covenant {
        address beneficiary;
        bytes32 profile;
        uint48 from;
        uint48 until;
        Status status;
        uint256 outstanding;
        bytes terms;
    }

    event CovenantOpened(
        uint256 indexed id,
        address indexed beneficiary,
        bytes32 indexed profile,
        uint256 amount,
        uint48 from,
        uint48 until,
        bytes terms
    );
    event CovenantReduced(uint256 indexed id, uint256 outstanding);
    event CovenantClosed(uint256 indexed id, Status status);

    function lastCovenantId() external view returns (uint256);
    function openCovenants() external view returns (uint256[] memory);
    function covenant(uint256 id) external view returns (Covenant memory);

    /// @notice Amount the beneficiary could collect now, before any limit of an external protocol.
    function exercisable(uint256 id) external view returns (uint256);

    /// @notice Beneficiary only, within the window. Pays the smaller of `amount` and the outstanding amount.
    function exercise(uint256 id, uint256 amount) external returns (uint256 paid);

    /// @notice Anyone may pay the beneficiary from their own funds, up to the outstanding amount.
    function settle(uint256 id, uint256 amount) external payable returns (uint256 paid);

    /// @notice Beneficiary only.
    function release(uint256 id) external;

    /// @notice Anyone, at or after the end.
    function expire(uint256 id) external;

    /// @notice Whether the account's succession policy accepts this implementation now.
    function acceptsSuccessor(address implementation) external view returns (bool);
}
