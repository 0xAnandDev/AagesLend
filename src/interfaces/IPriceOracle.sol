// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Price source used by the LendingPool.
interface IPriceOracle {
    /// @notice USD price of one whole unit of `asset`, scaled to 1e18. Reverts if the price is unusable.
    function getPrice(address asset) external view returns (uint256);

    /// @notice True when a secondary source is configured for `asset` and it is unusable or disagrees with the
    ///         primary by more than the allowed deviation. The pool refuses new borrows while this is true.
    function isPriceDeviated(address asset) external view returns (bool);
}
