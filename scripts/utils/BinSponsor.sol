// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 * @title BinSponsor
 * @notice Names for bin sponsor IDs, for tests and scripts only. Contracts take a bin sponsor as a
 *         plain uint8, so a new one needs only a `setSettlementDispatcher` call; add its name here.
 * @dev 0-3 match the former `BinSponsor` enum.
 */
library BinSponsor {
    uint8 internal constant Reap = 0;
    uint8 internal constant Rain = 1;
    uint8 internal constant PIX = 2;
    uint8 internal constant CardOrder = 3;
    uint8 internal constant Corporate = 4;
}
