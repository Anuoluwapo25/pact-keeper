// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

import {IPactVault} from "../interfaces/IPactVault.sol";
import {IPactHook} from "../interfaces/IPactHook.sol";

/// @title PerformanceFee
/// @notice The performance fee of a PactManager: curators are paid a share of the vault's gain over simply holding
///         the tokens it had per share at a high-water mark, in new vault shares.
/// @dev An external library, run by the manager through DELEGATECALL: it reads and writes the manager's storage, and
///      the vault sees the manager as the caller. Both bundles (now, and the mark) are valued at the same price, the
///      start-of-block price, so a market move is not a gain: only fees and the curators' range and swap choices are.
///      The mark only moves when a fee is paid, so losses must be made back before the next fee.
library PerformanceFee {
    /// @notice Shortest time between two fee payments.
    uint256 internal constant CLAIM_INTERVAL = 1 days;
    /// @notice Per-share amounts are scaled by this.
    uint256 internal constant PRECISION = 1e36;
    uint256 internal constant BPS = 10_000;

    struct State {
        uint256 base0; // tokens per share at the mark, scaled by PRECISION
        uint256 base1;
        uint64 baseAt; // when the mark was set (0 = not yet)
        uint256 credits; // bond token credited to LPs (slashes, seat tax) since the mark, per share (scaled by PRECISION)
    }

    error FeeClaimTooSoon();
    error NoGainOverHolding();
    error PriceMoved();

    /// @notice The high-water mark was set: tokens per share, scaled by 1e36.
    event FeeBaseSet(uint256 base0, uint256 base1);
    /// @notice Curators were paid `feeShares` vault shares (split equally among `recipients`) for a gain over
    ///         holding worth `gainValue`, of which the fee is `feeValue` (both in the vault's value unit).
    event PerformanceFeePaid(uint256 gainValue, uint256 feeValue, uint256 feeShares, uint256 recipients);

    /// @notice Records `amount` of bond token credited to the LPs (a slash or seat tax). It raises share value without
    ///         being the curators' work, so it is taken out of the gain. Kept per share, at the supply it was paid
    ///         to, so later deposits (which pay for it pro rata) can't turn part of it into gain.
    function addCredit(State storage s, IPactVault vault, uint256 amount) external {
        s.credits += FullMath.mulDiv(amount, PRECISION, IERC20(address(vault)).totalSupply());
    }

    /// @notice Sets the mark if it isn't set yet (the curators' first move). Collects fees first.
    function start(State storage s, IPactVault vault) external {
        if (s.baseAt != 0) return;
        vault.collectFees();
        _setBase(s, vault);
    }

    /// @notice Pays the fee to `to`, or sets the mark if this is the first call. See PactManager.claimPerformanceFee.
    function claim(
        State storage s,
        IPactVault vault,
        IPactHook hook,
        uint16 feeBps,
        bool bondIsCurrency0,
        address[] memory to
    ) external {
        vault.collectFees();
        if (vault.priceDeviationBps() > vault.maxPriceDeviationBps()) revert PriceMoved();
        if (s.baseAt == 0) {
            _setBase(s, vault);
            return;
        }
        if (block.timestamp < s.baseAt + CLAIM_INTERVAL) revert FeeClaimTooSoon();
        // With no LPs (only the dead shares) there is nobody to charge.
        if (!vault.hasLPs()) revert NoGainOverHolding();

        (uint256 gain, uint256 total, uint256 supply) = _gain(s, vault, hook, bondIsCurrency0);
        uint256 feeValue = gain * feeBps / BPS;
        if (feeValue == 0 || to.length == 0) revert NoGainOverHolding();
        // New shares worth feeValue out of the total: shares / (supply + shares) = feeValue / total.
        uint256 each = FullMath.mulDiv(feeValue, supply, total - feeValue) / to.length;
        if (each == 0) revert NoGainOverHolding();
        for (uint256 i; i < to.length; ++i) {
            vault.mintFeeShares(to[i], each);
        }
        emit PerformanceFeePaid(gain, feeValue, each * to.length, to.length);
        _setBase(s, vault);
    }

    /// @notice The vault's value per share at the mark and now (credits taken out), both at the start-of-block price
    ///         and in the same unit. The gain over holding is `nowValue - baseValue` when positive. Trading fees not
    ///         yet collected are not included.
    function performance(State storage s, IPactVault vault, IPactHook hook, bool bondIsCurrency0)
        external
        view
        returns (uint64 baseSetAt, uint256 baseValue, uint256 nowValue)
    {
        if (s.baseAt == 0 || !vault.hasLPs()) return (s.baseAt, 0, 0);
        uint160 p = hook.getStartOfBlockPrice(vault.poolId());
        (uint256 a0, uint256 a1) = vault.totalAmounts();
        uint256 supply = IERC20(address(vault)).totalSupply();
        baseValue = _valueOf(s.base0, s.base1, p);
        nowValue = _valueOf(FullMath.mulDiv(a0, PRECISION, supply), FullMath.mulDiv(a1, PRECISION, supply), p);
        uint256 credit = _creditValue(s, p, bondIsCurrency0);
        nowValue = nowValue > credit ? nowValue - credit : 0;
        return (s.baseAt, baseValue, nowValue);
    }

    /// @dev The gain over holding since the mark, the vault's total value (same unit) and its share supply.
    function _gain(State storage s, IPactVault vault, IPactHook hook, bool bondIsCurrency0)
        private
        view
        returns (uint256 gain, uint256 total, uint256 supply)
    {
        uint160 p = hook.getStartOfBlockPrice(vault.poolId());
        (uint256 a0, uint256 a1) = vault.totalAmounts();
        supply = IERC20(address(vault)).totalSupply();
        total = _valueOf(a0, a1, p);
        uint256 held = FullMath.mulDiv(_valueOf(s.base0, s.base1, p), supply, PRECISION);
        uint256 credit = FullMath.mulDiv(_creditValue(s, p, bondIsCurrency0), supply, PRECISION);
        if (total > held + credit) gain = total - held - credit;
    }

    /// @dev Sets the mark to the vault's tokens per share now. Nothing to measure while the vault has no LPs.
    function _setBase(State storage s, IPactVault vault) private {
        if (!vault.hasLPs()) return;
        (uint256 a0, uint256 a1) = vault.totalAmounts();
        uint256 supply = IERC20(address(vault)).totalSupply();
        s.base0 = FullMath.mulDiv(a0, PRECISION, supply);
        s.base1 = FullMath.mulDiv(a1, PRECISION, supply);
        s.baseAt = uint64(block.timestamp);
        s.credits = 0;
        emit FeeBaseSet(s.base0, s.base1);
    }

    /// @dev Value of the credits per share (scaled by PRECISION).
    function _creditValue(State storage s, uint160 p, bool bondIsCurrency0) private view returns (uint256) {
        return bondIsCurrency0 ? _valueOf(s.credits, 0, p) : _valueOf(0, s.credits, p);
    }

    /// @dev Value of (amount0, amount1) in token1 divided by the sqrt price, as in PactVault: only differences and
    ///      ratios are used, and both terms stay within 256 bits at any price.
    function _valueOf(uint256 amount0, uint256 amount1, uint160 sqrtPriceX96) private pure returns (uint256) {
        return FullMath.mulDiv(amount0, sqrtPriceX96, 1 << 96) + FullMath.mulDiv(amount1, 1 << 96, sqrtPriceX96);
    }
}
