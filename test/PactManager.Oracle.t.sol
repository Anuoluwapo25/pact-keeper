// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {PactBase} from "./utils/PactBase.sol";
import {PactFactory} from "../src/PactFactory.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactVault} from "../src/PactVault.sol";
import {MockAggregator} from "./mocks/MockAggregator.sol";
import {DemoMarket} from "../script/lib/DemoMarket.sol";

/// @notice The Chainlink price guard: a rebalance only runs while the pool price is within `maxOracleDeviationBps`
///         of the feed's price. A blocked curator attempt counts as their action; execution of an approved proposal
///         reverts; an unusable feed steps aside.
contract OracleGuardTest is PactBase {
    uint16 constant ORACLE_DEV = 300; // 3%
    MockAggregator feed;

    function setUp() public override {
        super.setUp();
        feed = new MockAggregator(8, 1e8); // the pool starts at 1:1
    }

    /// @dev A vault in the test pool guarded by `feed`. `pricesToken1`: the feed prices currency1 in currency0.
    function _guarded(PactManager.Mode mode, bool pricesToken1) internal returns (PactVault v, PactManager m) {
        PactManager.Config memory cfg = _config(mode, 0);
        cfg.priceFeed = address(feed);
        cfg.feedPricesToken1 = pricesToken1;
        cfg.maxOracleDeviationBps = ORACLE_DEV;
        address[] memory cs = _one(curator2);
        PactFactory.CreateParams memory p = _params(key, cfg, cs);
        (address va, address ma) = factory.createVault(p);
        (v, m) = (PactVault(va), PactManager(ma));
        vm.startPrank(curator2);
        MockERC20(Currency.unwrap(currency0)).approve(ma, type(uint256).max);
        m.postBond(MIN_BOND);
        vm.stopPrank();
        vm.startPrank(alice);
        MockERC20(Currency.unwrap(currency0)).approve(va, type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(va, type(uint256).max);
        v.deposit(100e18, 100e18);
        vm.stopPrank();
    }

    /// @dev Pushes the price down about 5% (to tick -500) and moves to a new block, so the in-block check passes:
    ///      a manipulation held across blocks, which only an outside price can catch.
    function _pushDownAcrossBlocks() internal {
        _swap(true, 1e30, -500);
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + INTERVAL);
    }

    // ---------------------------------------------------------------- the guard

    function test_rebalance_nearOracle_runs() public {
        (PactVault v, PactManager m) = _guarded(PactManager.Mode.Autonomous, false);
        (bool guarded, uint256 dev) = m.oracleDeviationBps();
        assertTrue(guarded);
        assertLe(dev, 1);
        vm.warp(vm.getBlockTimestamp() + INTERVAL);
        vm.prank(curator2);
        m.rebalance(-240, 240);
        assertEq(v.rebalanceCount(), 1);
    }

    /// @notice A price pushed 5% and held into the next block passes the in-block check, but not the guard: the
    ///         vault doesn't move, and the curator's valid attempt still counts as their action.
    function test_rebalance_farFromOracle_isRefusedButCounts() public {
        (PactVault v, PactManager m) = _guarded(PactManager.Mode.Autonomous, false);
        _pushDownAcrossBlocks();
        assertLe(v.priceDeviationBps(), MAX_DEV_BPS, "the in-block check alone would allow it");
        (bool guarded, uint256 dev) = m.oracleDeviationBps();
        assertTrue(guarded);
        assertGt(dev, ORACLE_DEV);

        vm.expectEmit(true, false, false, false, address(m));
        emit PactManager.RebalanceBlockedByOracle(curator2, -780, -240, 0);
        vm.prank(curator2);
        m.rebalance(-780, -240);

        assertEq(v.rebalanceCount(), 0, "position not moved");
        assertEq(v.tickLower(), INIT_LOWER);
        assertEq(m.curatorInfo(curator2).lastActionAt, vm.getBlockTimestamp(), "attempt counts as an action");
    }

    /// @notice The blocked attempt must still be a range the vault could take: an invalid one reverts.
    function test_rebalance_farFromOracle_invalidRangeReverts() public {
        (, PactManager m) = _guarded(PactManager.Mode.Autonomous, false);
        _pushDownAcrossBlocks();
        vm.prank(curator2);
        vm.expectRevert(PactVault.RangeNotContainingPrice.selector);
        m.rebalance(-240, 240); // doesn't contain the price at -500
    }

    /// @notice Once the feed agrees with the pool, the same rebalance runs.
    function test_rebalance_afterFeedCatchesUp_runs() public {
        (PactVault v, PactManager m) = _guarded(PactManager.Mode.Autonomous, false);
        _pushDownAcrossBlocks();
        feed.set(0.951e8); // tick -500 is about 0.951 currency1 per currency0
        vm.prank(curator2);
        m.rebalance(-780, -240);
        assertEq(v.rebalanceCount(), 1);
    }

    /// @notice With the feed pricing currency1 in currency0, the same pool price is the inverse.
    function test_feedPricingToken1_usesInverse() public {
        (PactVault v, PactManager m) = _guarded(PactManager.Mode.Autonomous, true);
        _pushDownAcrossBlocks();
        feed.set(0.951e8); // the wrong direction for this feed
        (, uint256 dev) = m.oracleDeviationBps();
        assertGt(dev, ORACLE_DEV);

        feed.set(1.0513e8); // 1 / 0.951
        (, dev) = m.oracleDeviationBps();
        assertLe(dev, 10);
        vm.prank(curator2);
        m.rebalance(-780, -240);
        assertEq(v.rebalanceCount(), 1);
    }

    /// @notice An approved proposal can't be executed while the guard objects; it can once the feed agrees.
    function test_execute_farFromOracle_reverts() public {
        (PactVault v, PactManager m) = _guarded(PactManager.Mode.Approval, false);
        _pushDownAcrossBlocks();
        vm.prank(curator2);
        uint256 id = m.propose(-780, -240);
        m.approve(id); // the test contract is the owner

        vm.prank(bob);
        vm.expectPartialRevert(PactManager.PriceFarFromOracle.selector);
        m.execute(id);

        feed.set(0.951e8);
        vm.prank(bob);
        m.execute(id);
        assertEq(v.rebalanceCount(), 1);
    }

    /// @notice A curator who keeps trying while the guard objects is never slashed for it.
    function test_blockedCurator_isNotSlashed() public {
        (, PactManager m) = _guarded(PactManager.Mode.Autonomous, false);
        _pushDownAcrossBlocks();
        _swap(true, 1e30, -540); // below the range [-300, 300): the clock runs
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + MAX_OOR - 1 hours);
        vm.prank(curator2);
        m.rebalance(-780, -240); // refused by the guard, but counts
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        assertFalse(m.isSlashable(curator2));
    }

    // ---------------------------------------------------------------- an unusable feed steps aside

    function test_staleFeed_guardStepsAside() public {
        (PactVault v, PactManager m) = _guarded(PactManager.Mode.Autonomous, false);
        _pushDownAcrossBlocks();
        vm.warp(vm.getBlockTimestamp() + m.ORACLE_MAX_AGE() + 1);
        (bool guarded,) = m.oracleDeviationBps();
        assertFalse(guarded);
        vm.prank(curator2);
        m.rebalance(-780, -240);
        assertEq(v.rebalanceCount(), 1);
    }

    function test_brokenFeed_guardStepsAside() public {
        (PactVault v, PactManager m) = _guarded(PactManager.Mode.Autonomous, false);
        _pushDownAcrossBlocks();
        feed.setBroken(true);
        vm.prank(curator2);
        m.rebalance(-780, -240);
        assertEq(v.rebalanceCount(), 1);
    }

    function test_nonPositiveAnswer_guardStepsAside() public {
        (, PactManager m) = _guarded(PactManager.Mode.Autonomous, false);
        feed.set(0);
        (bool guarded,) = m.oracleDeviationBps();
        assertFalse(guarded);
        feed.set(-1);
        (guarded,) = m.oracleDeviationBps();
        assertFalse(guarded);
    }

    function test_noFeed_noGuard() public view {
        (bool guarded, uint256 dev) = pact.oracleDeviationBps();
        assertFalse(guarded);
        assertEq(dev, 0);
    }

    // ---------------------------------------------------------------- validation

    function test_feedWithoutDeviationLimit_reverts() public {
        PactManager.Config memory cfg = _config(PactManager.Mode.Autonomous, 0);
        cfg.priceFeed = address(feed);
        vm.expectRevert(PactManager.InvalidConfig.selector);
        factory.createVault(_params(key, cfg, _one(curator2)));

        cfg.maxOracleDeviationBps = 10_001;
        vm.expectRevert(PactManager.InvalidConfig.selector);
        factory.createVault(_params(key, cfg, _one(curator2)));
    }

    // ---------------------------------------------------------------- real decimals

    /// @notice USDC (6 decimals) / WETH (18 decimals) at $3,000 with an 8-decimal ETH / USD feed, with USDC as
    ///         currency0 and as currency1: the guard sees the pool and the feed agree, and a 10% move on the feed.
    function test_usdcWethDecimals_usdcIsCurrency0() public {
        _checkUsdcWeth(address(0x1000), address(0x2000));
    }

    function test_usdcWethDecimals_usdcIsCurrency1() public {
        _checkUsdcWeth(address(0x2000), address(0x1000));
    }

    function _checkUsdcWeth(address usdcAt, address wethAt) internal {
        deployCodeTo("MockERC20.sol:MockERC20", abi.encode("USD Coin", "USDC", uint8(6)), usdcAt);
        deployCodeTo("MockERC20.sol:MockERC20", abi.encode("Wrapped Ether", "WETH", uint8(18)), wethAt);
        bool usdcIs0 = usdcAt < wethAt;
        (address t0, address t1) = usdcIs0 ? (usdcAt, wethAt) : (wethAt, usdcAt);
        PoolKey memory k = PoolKey(Currency.wrap(t0), Currency.wrap(t1), 3000, SPACING, IHooks(address(hook)));
        int24 centre = DemoMarket.tickForEthPrice(usdcIs0, 3000, SPACING);
        factory.initializePool(k, TickMath.getSqrtPriceAtTick(centre));

        MockAggregator ethUsd = new MockAggregator(8, 3000e8);
        PactManager.Config memory cfg = _config(PactManager.Mode.Autonomous, 0);
        cfg.priceFeed = address(ethUsd);
        cfg.feedPricesToken1 = usdcIs0; // ETH / USD prices WETH
        cfg.maxOracleDeviationBps = ORACLE_DEV;
        PactFactory.CreateParams memory p = _params(k, cfg, _one(curator2));
        p.initialTickLower = centre - 300;
        p.initialTickUpper = centre + 300;
        (, address ma) = factory.createVault(p);

        (bool guarded, uint256 dev) = PactManager(ma).oracleDeviationBps();
        assertTrue(guarded);
        assertLe(dev, 100, "within 1% (the centre tick is rounded to the tick spacing)");

        ethUsd.set(3300e8); // ETH up 10% on the feed
        (, dev) = PactManager(ma).oracleDeviationBps();
        assertGt(dev, 800);
        assertLt(dev, 1200);
    }
}
