// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

import {IPactVault} from "../interfaces/IPactVault.sol";
import {IPactHook} from "../interfaces/IPactHook.sol";

/// @title PerformanceFee
/// @notice Pays curators only when they beat doing nothing.
///
///         The measuring stick ("the mark") is a snapshot of how many tokens one vault share held at some moment:
///         say 1 share = 0.001 WETH + 3 USDC. Later, we ask one question: is a share now worth more than that same
///         0.001 WETH + 3 USDC would be worth if the LP had simply kept them in a wallet? If yes, the difference is
///         the curator's gain, and the curator gets `feeBps` of it (10% in the demo). If no, the curator gets nothing.
///
///         How we stop curators gaming the stick:
///         - Same price on both sides. The snapshot and today's vault are both valued at today's price, so ETH going
///           up or down doesn't count. Only swap fees earned and good range choices count.
///         - The price is the one at the start of the block, so a swap earlier in the same transaction can't move it,
///           and a claim reverts if the price has already moved too far within the block.
///         - The manager also checks the price against Chainlink before calling us, so a price pushed and held over
///           several blocks can't be used either.
///         - The mark only moves up when a fee is paid. If the curator loses money, they must earn it back before
///           they're paid again (a high-water mark).
///         - Money LPs receive from slashes and seat tax is the curator's own money coming back to LPs, not a gain,
///           so it's subtracted.
///         - At most one payment a day, so nobody can claim on every small blip.
///
///         The fee is paid as new vault shares, not tokens taken out of the pool, so the curator only has value if
///         the vault keeps its value.
/// @dev An external library so PactManager stays under the 24 KB contract size limit. It runs by DELEGATECALL: it
///      reads and writes the manager's storage, and the vault sees the manager as the caller.
library PerformanceFee {
    /// @notice Shortest time between two fee payments.
    uint256 internal constant CLAIM_INTERVAL = 1 days;
    /// @notice Per-share amounts are scaled by this.
    uint256 internal constant PRECISION = 1e36;
    uint256 internal constant BPS = 10_000;

    /// @dev The measuring stick, stored in the manager.
    struct State {
        uint256 base0; // token0 one share held at the mark, times PRECISION
        uint256 base1; // token1 one share held at the mark, times PRECISION
        uint64 baseAt; // when the mark was taken; 0 means not taken yet
        uint256 credits; // slash and seat-tax money paid to LPs since the mark, per share, times PRECISION
    }

    error FeeClaimTooSoon();
    error NoGainOverHolding();
    error PriceMoved();

    /// @notice The high-water mark was set: tokens per share, scaled by 1e36.
    event FeeBaseSet(uint256 base0, uint256 base1);
    /// @notice Curators were paid `feeShares` vault shares (split equally among `recipients`) for a gain over
    ///         holding worth `gainValue`, of which the fee is `feeValue` (both in the vault's value unit).
    event PerformanceFeePaid(uint256 gainValue, uint256 feeValue, uint256 feeShares, uint256 recipients);

    /// @notice Called when a slash or seat tax pays `amount` of bond token into the vault. That makes shares worth
    ///         more, but the curator didn't earn it, so we remember it and subtract it from the gain later.
    /// @dev Stored per share at today's supply. If it were stored as a total, a big deposit right before a claim
    ///      would spread it thinner and part of it would wrongly show up as gain.
    function addCredit(State storage s, IPactVault vault, uint256 amount) external {
        s.credits += FullMath.mulDiv(amount, PRECISION, IERC20(address(vault)).totalSupply());
    }

    /// @notice Takes the first snapshot just before the curators' first rebalance, so the stick measures their work
    ///         from the start. Does nothing if a snapshot already exists. Collects pending swap fees first so they
    ///         count as already earned.
    function start(State storage s, IPactVault vault) external {
        if (s.baseAt != 0) return;
        vault.collectFees();
        _setBase(s, vault);
    }

    /// @notice Pays the fee to the curators in `to`, or, on the very first call, just takes the snapshot.
    ///         Step by step: collect swap fees; refuse if the price moved too much inside this block; refuse if the
    ///         last payment was under a day ago; work out the gain over holding; mint the curators' cut as new
    ///         shares; move the stick up to the new value per share. Called by PactManager.claimPerformanceFee,
    ///         which checks Chainlink first.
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
        // How many new shares are worth exactly feeValue? Minting shares dilutes everyone, so solve
        // shares / (supply + shares) = feeValue / total, which gives shares = feeValue * supply / (total - feeValue).
        // Split equally; leftovers from the division stay with the LPs.
        uint256 each = FullMath.mulDiv(feeValue, supply, total - feeValue) / to.length;
        if (each == 0) revert NoGainOverHolding();
        for (uint256 i; i < to.length; ++i) {
            vault.mintFeeShares(to[i], each);
        }
        emit PerformanceFeePaid(gain, feeValue, each * to.length, to.length);
        _setBase(s, vault);
    }

    /// @notice For the app: what one share at the mark would be worth if held (`baseValue`), and what one share is
    ///         worth in the vault now (`nowValue`), both at today's price. nowValue above baseValue means the curator
    ///         is beating holding. Swap fees not yet collected aren't included.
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

    /// @dev gain = what the whole vault is worth now - what the snapshot tokens would be worth for the same number of
    ///      shares - slash and seat-tax credits. Zero if that comes out negative. Also returns the vault's total value
    ///      and share supply, which the share calculation needs.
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

    /// @dev Moves the stick: records the tokens one share holds right now and clears the credits. Skipped while the
    ///      vault has no LPs, because there is nothing to measure.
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

    /// @dev The credits are in the bond token (WETH or USDC); this values them like any other token amount.
    function _creditValue(State storage s, uint160 p, bool bondIsCurrency0) private view returns (uint256) {
        return bondIsCurrency0 ? _valueOf(s.credits, 0, p) : _valueOf(0, s.credits, p);
    }

    /// @dev Puts token0 and token1 on one scale so they can be added. The unit is odd (token1 divided by the square
    ///      root of the price, same as PactVault) but we only ever compare or subtract values, so the unit cancels.
    ///      It's chosen because neither term can overflow at any price.
    function _valueOf(uint256 amount0, uint256 amount1, uint160 sqrtPriceX96) private pure returns (uint256) {
        return FullMath.mulDiv(amount0, sqrtPriceX96, 1 << 96) + FullMath.mulDiv(amount1, 1 << 96, sqrtPriceX96);
    }
}
