// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Local-chain stand-in for a Chainlink price feed (DEMO ONLY). Always reports a fresh answer.
contract MockPriceFeed {
    uint8 public immutable decimals;
    int256 public answer;

    constructor(uint8 decimals_, int256 answer_) {
        decimals = decimals_;
        answer = answer_;
    }

    function setAnswer(int256 answer_) external {
        answer = answer_;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, block.timestamp, block.timestamp, 1);
    }
}
