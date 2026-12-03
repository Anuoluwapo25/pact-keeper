// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {PactBase} from "./utils/PactBase.sol";
import {PactFactory} from "../src/PactFactory.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactVault} from "../src/PactVault.sol";
import {PerformanceFee} from "../src/libraries/PerformanceFee.sol";
import {MockAggregator} from "./mocks/MockAggregator.sol";

/// @notice The performance fee: curators are paid a share of the vault's gain over simply holding, in new vault
///         shares, with a high-water mark. A market move, slash credits and seat tax are not a gain; a pushed price,
///         an objecting Chainlink guard or a claim within a day of the last one pays nothing.
contract PerformanceFeeTest is PactBase {
    uint16 constant FEE_BPS = 1000; // 10% of the gain
    uint256 constant DEPOSIT = 100e18;

    PactVault v;
    PactManager m;
    /// @dev Fee vaults need a Chainlink guard; this feed agrees with the pool's 1:1 price.
    MockAggregator feed;

    function setUp() public override {
        super.setUp();
        feed = new MockAggregator(8, 1e8);
        (v, m) = _feeVault(_feeConfig(PactManager.Mode.Autonomous), _one(curator2));
    }

    function _feeConfig(PactManager.Mode mode) internal view returns (PactManager.Config memory cfg) {
        cfg = _config(mode, 0);
        cfg.performanceFeeBps = FEE_BPS;
        cfg.priceFeed = address(feed);
        cfg.maxOracleDeviationBps = 1000; // 10%: the tests' price moves stay well inside it
    }

    /// @dev A vault with the given config, every curator bonded, and alice's deposit.
    function _feeVault(PactManager.Config memory cfg, address[] memory cs)
        internal
        returns (PactVault va, PactManager ma)
    {
        (va, ma) = _createVault(key, cfg, cs);
        for (uint256 i; i < cs.length; ++i) {
            _postBond(ma, cs[i], MIN_BOND * 100);
        }
        vm.prank(alice);
        va.deposit(DEPOSIT, DEPOSIT);
    }

    /// @dev Round trips through the vault's range: the vault (the only liquidity) earns the 0.3% fee on each leg,
    ///      and the price ends where it started.
    function _trade(uint256 rounds) internal {
        for (uint256 i; i < rounds; ++i) {
            _swap(true, 5e18, -280);
            _swap(false, 5e18, 280);
        }
        // Back to the starting tick, so no price move is left over.
        int24 t = _tick();
        if (t < 0) _swap(false, 1e30, 0);
        else if (t > 0) _swap(true, 1e30, 0);
    }

    function _nextDay() internal {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + PerformanceFee.CLAIM_INTERVAL);
    }

    function _baseAt(PactManager ma) internal view returns (uint64 at) {
        (,, at,) = ma.feeState();
    }

    // ---------------------------------------------------------------- setup and the mark

    function test_noFeeConfigured_reverts() public {
        vm.expectRevert(PactManager.NoPerformanceFee.selector);
        pact.claimPerformanceFee();
    }

    function test_feeAboveMaximum_reverts() public {
        PactManager.Config memory cfg = _feeConfig(PactManager.Mode.Autonomous);
        cfg.performanceFeeBps = m.MAX_PERFORMANCE_FEE_BPS() + 1;
        vm.expectRevert(PactManager.InvalidConfig.selector);
        factory.createVault(_params(key, cfg, _one(curator3)));
    }

    /// @notice A performance fee needs the Chainlink guard.
    function test_feeWithoutFeed_reverts() public {
        PactManager.Config memory cfg = _feeConfig(PactManager.Mode.Autonomous);
        (cfg.priceFeed, cfg.maxOracleDeviationBps) = (address(0), 0);
        vm.expectRevert(PactManager.InvalidConfig.selector);
        factory.createVault(_params(key, cfg, _one(curator3)));
    }

    function test_firstClaim_onlySetsTheMark() public {
        assertEq(_baseAt(m), 0);
        uint256 supply = v.totalSupply();
        m.claimPerformanceFee();
        assertEq(_baseAt(m), vm.getBlockTimestamp());
        assertEq(v.totalSupply(), supply, "nothing paid");
        assertEq(v.balanceOf(curator2), 0);
    }

    function test_curatorsFirstMove_setsTheMark() public {
        vm.warp(vm.getBlockTimestamp() + INTERVAL);
        vm.prank(curator2);
        m.rebalance(-240, 240);
        assertEq(_baseAt(m), vm.getBlockTimestamp());
    }

    function test_markNeedsLPs() public {
        (, PactManager empty) = _createVault(key, _feeConfig(PactManager.Mode.Autonomous), _one(curator3));
        empty.claimPerformanceFee();
        assertEq(_baseAt(empty), 0, "nothing to measure");
    }

    /// @notice The mark can't be set at a price pushed within the block either.
    function test_markAtPushedPrice_reverts() public {
        _swap(false, 1e30, 240);
        vm.expectRevert(PerformanceFee.PriceMoved.selector);
        m.claimPerformanceFee();
        vm.roll(vm.getBlockNumber() + 1);
        m.claimPerformanceFee();
        assertEq(_baseAt(m), vm.getBlockTimestamp());
    }

    function test_claimWithinADay_reverts() public {
        m.claimPerformanceFee();
        _trade(5);
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + PerformanceFee.CLAIM_INTERVAL - 1);
        vm.expectRevert(PerformanceFee.FeeClaimTooSoon.selector);
        m.claimPerformanceFee();
    }

    // ---------------------------------------------------------------- paying the fee

    /// @notice Trading fees are a gain over holding: the curator gets 10% of it as new shares, the LPs keep the rest
    ///         and stay above the old mark, and the mark moves up to the value after the fee.
    function test_tradingFees_payTheCurator() public {
        m.claimPerformanceFee();
        _trade(10);
        _nextDay();
        v.collectFees();
        (, uint256 base, uint256 nowValue) = m.performance();
        assertGt(nowValue, base, "the vault beat holding");

        m.claimPerformanceFee();
        uint256 paid = v.balanceOf(curator2);
        assertGt(paid, 0, "curator paid in shares");

        (, uint256 newBase, uint256 after_) = m.performance();
        assertEq(after_, newBase, "the mark is the value after the fee");
        assertGe(newBase, base, "LPs keep their gain over the old mark");
        assertLt(newBase, nowValue, "the fee came out of the gain");
        // The per-share value the fee took is 10% of the gain (rounding aside).
        assertApproxEqRel(nowValue - newBase, (nowValue - base) * FEE_BPS / 10_000, 0.01e18);
    }

    /// @notice The fee shares are real shares: the curator can withdraw them like any LP.
    function test_feeShares_areWithdrawable() public {
        m.claimPerformanceFee();
        _trade(10);
        _nextDay();
        m.claimPerformanceFee();
        uint256 shares = v.balanceOf(curator2);
        uint256 b0 = _bal(currency0, curator2);
        uint256 b1 = _bal(currency1, curator2);
        vm.prank(curator2);
        v.withdraw(shares);
        assertGt(_bal(currency0, curator2) - b0 + _bal(currency1, curator2) - b1, 0);
    }

    /// @notice After a payment the mark is the new value: with no new gain the next claim pays nothing.
    function test_noNewGain_paysNothingTwice() public {
        m.claimPerformanceFee();
        _trade(10);
        _nextDay();
        m.claimPerformanceFee();
        _nextDay();
        vm.expectRevert(PerformanceFee.NoGainOverHolding.selector);
        m.claimPerformanceFee();
    }

    /// @notice A market move alone is not a gain: with the price moved and held, the position is worth less than
    ///         holding (impermanent loss), so nothing is paid and the mark stays where it was.
    function test_priceMoveAlone_isNotAGain() public {
        m.claimPerformanceFee();
        (uint256 b0, uint256 b1, uint64 at,) = m.feeState();
        _swap(true, 1e30, -240);
        _nextDay();
        vm.expectRevert(PerformanceFee.NoGainOverHolding.selector);
        m.claimPerformanceFee();
        (uint256 c0, uint256 c1, uint64 at2,) = m.feeState();
        assertEq(c0, b0);
        assertEq(c1, b1);
        assertEq(at2, at, "the mark doesn't move on a loss");
    }

    /// @notice High-water mark: a loss must be made back before the next fee. Fees too small to cover the loss
    ///         pay nothing; once the price comes back, the gain is paid on.
    function test_lossMustBeMadeBack() public {
        m.claimPerformanceFee();
        _swap(true, 1e30, -270); // a loss against holding while the price is away
        _swap(true, 1e17, -275);
        _swap(false, 1e17, -265); // a little fee income
        _nextDay();
        vm.expectRevert(PerformanceFee.NoGainOverHolding.selector);
        m.claimPerformanceFee();

        _trade(10); // the price comes back, with more fees
        _nextDay();
        m.claimPerformanceFee();
        assertGt(v.balanceOf(curator2), 0);
    }

    /// @notice Collaborative and Approval vaults split the fee equally among their active, unsuspended curators.
    function test_feeSplitAmongCurators() public {
        (PactVault va, PactManager ma) =
            _feeVault(_feeConfig(PactManager.Mode.Approval), _three(curator, curator2, curator3));
        ma.claimPerformanceFee();
        _trade(10);
        _nextDay();
        ma.claimPerformanceFee();
        uint256 each = va.balanceOf(curator);
        assertGt(each, 0);
        assertEq(va.balanceOf(curator2), each);
        assertEq(va.balanceOf(curator3), each);
    }

    // ---------------------------------------------------------------- what is not a gain

    /// @notice Seat tax raises the LPs' share value, but it's the curator's own money: it isn't a gain to charge on.
    function test_seatTax_isNotAGain() public {
        PactManager.Config memory cfg = _feeConfig(PactManager.Mode.Autonomous);
        cfg.seatTaxBpsPerDay = 1000; // 10% of the seat price per day
        (PactVault va, PactManager ma) = _feeVault(cfg, _one(curator3));
        ma.claimPerformanceFee();
        _nextDay();
        ma.settleSeatTax();
        assertGt(va.idle0(), 0, "tax paid to the LPs");
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.expectRevert(PerformanceFee.NoGainOverHolding.selector);
        ma.claimPerformanceFee();
    }

    /// @notice Review finding: credits are kept per share. A large deposit after the seat tax was paid (say, a flash
    ///         deposit around the claim) pays for the credit pro rata, so it must not turn part of it into gain.
    function test_creditThenBigDeposit_isStillNotAGain() public {
        PactManager.Config memory cfg = _feeConfig(PactManager.Mode.Autonomous);
        cfg.seatTaxBpsPerDay = 1000;
        (PactVault va, PactManager ma) = _feeVault(cfg, _one(curator3));
        ma.claimPerformanceFee();
        _nextDay();
        ma.settleSeatTax();
        vm.prank(bob);
        va.deposit(DEPOSIT * 50, DEPOSIT * 50); // 50x the vault, after the credit
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 1);
        // The deposit rounds in the vault's favour, a real but dust-sized gain; the 20-token credit is not counted.
        // Kept as a total (the bug), about 98% of it would have been, paying the curator ~2 tokens of shares.
        try ma.claimPerformanceFee() {} catch {}
        assertLt(va.balanceOf(curator3) * 1e12, va.totalSupply(), "at most dust paid");
    }

    // ---------------------------------------------------------------- manipulation

    /// @notice A price pushed within the block (past the mandate's 1%) can't be used to claim.
    function test_pricePushedInBlock_reverts() public {
        m.claimPerformanceFee();
        _trade(10);
        _nextDay();
        _swap(false, 1e30, 240); // about 2.4% up within the block
        vm.expectRevert(PerformanceFee.PriceMoved.selector);
        m.claimPerformanceFee();
    }

    /// @notice A price held away from Chainlink's across blocks can't be used to claim either.
    function test_chainlinkGuard_blocksClaim() public {
        PactManager.Config memory cfg = _feeConfig(PactManager.Mode.Autonomous);
        cfg.maxOracleDeviationBps = 300;
        (PactVault va, PactManager ma) = _feeVault(cfg, _one(curator3));
        ma.claimPerformanceFee();
        _trade(10);
        _nextDay();
        feed.set(1.1e8); // the feed says 10% higher than the pool
        vm.expectPartialRevert(PactManager.PriceFarFromOracle.selector);
        ma.claimPerformanceFee();

        feed.set(1e8);
        ma.claimPerformanceFee();
        assertGt(va.balanceOf(curator3), 0);
    }

    /// @notice Once every LP has left, only the dead shares remain: there is nobody to charge.
    function test_noLPsLeft_paysNothing() public {
        m.claimPerformanceFee();
        _trade(10);
        uint256 shares = v.balanceOf(alice);
        vm.prank(alice);
        v.withdraw(shares);
        _trade(5); // fees earned by the dead shares alone
        _nextDay();
        vm.expectRevert(PerformanceFee.NoGainOverHolding.selector);
        m.claimPerformanceFee();
    }

    /// @notice Unlike a rebalance, a fee waits while the feed is unusable (stale, broken or non-positive).
    function test_unusableFeed_blocksClaim() public {
        m.claimPerformanceFee();
        _trade(10);
        _nextDay();
        vm.warp(vm.getBlockTimestamp() + m.ORACLE_MAX_AGE() + 1); // the feed is now stale
        vm.expectPartialRevert(PactManager.PriceFarFromOracle.selector);
        m.claimPerformanceFee();
        feed.setBroken(true);
        vm.expectPartialRevert(PactManager.PriceFarFromOracle.selector);
        m.claimPerformanceFee();
        feed.setBroken(false);
        feed.set(1e8); // a fresh answer
        m.claimPerformanceFee();
        assertGt(v.balanceOf(curator2), 0);
    }

    /// @notice Only the manager mints fee shares.
    function test_onlyManagerMints() public {
        vm.prank(curator2);
        vm.expectRevert(PactVault.NotManager.selector);
        v.mintFeeShares(curator2, 1e18);
    }

    /// @notice A suspended (slashed) curator isn't paid.
    function test_suspendedCurator_isNotPaid() public {
        (PactVault va, PactManager ma) =
            _feeVault(_feeConfig(PactManager.Mode.Approval), _three(curator, curator2, curator3));
        _swap(true, 1e30, -600); // out of range: the clock runs
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        vm.prank(curator);
        ma.propose(-660, -540); // curator acts; curator2 and curator3 don't
        vm.startPrank(reporter);
        ma.slash(curator2);
        ma.slash(curator3);
        vm.stopPrank();
        _swap(false, 1e30, 0); // the price comes back into the range
        vm.roll(vm.getBlockNumber() + 1);
        ma.claimPerformanceFee(); // sets the mark
        _trade(10);
        _nextDay();
        feed.set(1e8); // a fresh answer: days have passed since the feed was deployed
        ma.claimPerformanceFee();
        assertGt(va.balanceOf(curator), 0, "the active curator is paid");
        assertEq(va.balanceOf(curator2), 0, "suspended: not paid");
        assertEq(va.balanceOf(curator3), 0, "suspended: not paid");
    }

    // ---------------------------------------------------------------- fuzz

    /// @notice Whatever the trading, a fee is never more than 10% of the gain and the LPs never end below the mark.
    function testFuzz_feeBounded(uint8 rounds, uint96 size, bool endAway) public {
        rounds = uint8(bound(rounds, 0, 12));
        uint256 amt = bound(size, 1e15, 20e18);
        m.claimPerformanceFee();
        for (uint256 i; i < rounds; ++i) {
            _swap(true, amt, -280);
            _swap(false, amt, 280);
        }
        if (endAway) _swap(true, 1e30, -200);
        _nextDay();
        v.collectFees();
        (, uint256 base, uint256 nowValue) = m.performance();
        try m.claimPerformanceFee() {
            (, uint256 newBase,) = m.performance();
            assertGe(newBase, base, "LPs stay at or above the mark");
            // Per-share amounts round down (in the LPs' favour), so allow a rounding error of 1e-15 of the value.
            assertLe(
                nowValue - newBase, (nowValue - base) * FEE_BPS / 10_000 + nowValue / 1e15, "at most 10% of the gain"
            );
        } catch (bytes memory err) {
            assertEq(bytes4(err), PerformanceFee.NoGainOverHolding.selector);
        }
    }
}
