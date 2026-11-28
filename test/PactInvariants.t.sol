// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";

import {PactBase} from "./utils/PactBase.sol";
import {PactVault} from "../src/PactVault.sol";
import {PactManager} from "../src/PactManager.sol";

/// @dev Drives random sequences of LP, trader, curator, reporter and attacker actions.
contract Handler is Test {
    using StateLibrary for IPoolManager;

    PactVault vault;
    PactManager pact;
    IPoolManager manager;
    PoolSwapTest swapRouter;
    PoolModifyLiquidityTest lpRouter;
    PoolKey key;
    PoolId poolId;
    address curator;
    address[2] lps;

    bool public withdrawFailed;
    uint256 public vaultPositionTouched; // outside actions that changed the vault's position
    uint256 public rebalancesWhileSuspended;
    uint256 public curatorBondIn;
    uint256 public curatorBondOut;
    uint256 public nDeposits;
    uint256 public nWithdraws;
    uint256 public nRebalances;
    uint256 public nSlashes;

    constructor(
        PactVault v,
        PactManager pm,
        IPoolManager m,
        PoolSwapTest s,
        PoolModifyLiquidityTest l,
        PoolKey memory k,
        PoolId id,
        address c,
        address a,
        address b
    ) {
        vault = v;
        pact = pm;
        manager = m;
        swapRouter = s;
        lpRouter = l;
        key = k;
        poolId = id;
        curator = c;
        lps = [a, b];
        MockERC20(Currency.unwrap(k.currency0)).approve(address(s), type(uint256).max);
        MockERC20(Currency.unwrap(k.currency1)).approve(address(s), type(uint256).max);
        MockERC20(Currency.unwrap(k.currency0)).approve(address(l), type(uint256).max);
        MockERC20(Currency.unwrap(k.currency1)).approve(address(l), type(uint256).max);
    }

    function deposit(uint256 who, uint256 a0, uint256 a1) external {
        vm.prank(lps[who % 2]);
        try vault.deposit(bound(a0, 1e12, 1e22), bound(a1, 1e12, 1e22)) {
            nDeposits++;
        } catch {}
    }

    /// @dev Withdraw MUST succeed for any holder with shares, in any state.
    function withdraw(uint256 who, uint256 frac) external {
        address lp = lps[who % 2];
        uint256 bal = vault.balanceOf(lp);
        if (bal == 0) return;
        uint256 shares = bound(frac, 1, bal);
        vm.prank(lp);
        try vault.withdraw(shares) {
            nWithdraws++;
        } catch {
            withdrawFailed = true;
        }
    }

    function swap(bool zeroForOne, uint256 amount, int256 limitTick) external {
        int24 t = int24(bound(limitTick, -1500, 1500));
        (, int24 cur,,) = manager.getSlot0(poolId);
        if (zeroForOne ? t >= cur : t <= cur) return;
        try swapRouter.swap(
            key,
            SwapParams(zeroForOne, -int256(bound(amount, 1e9, 1e21)), TickMath.getSqrtPriceAtTick(t)),
            PoolSwapTest.TestSettings(false, false),
            ""
        ) {}
            catch {}
    }

    function rebalance(int256 lower, int256 width) external {
        int24 lo = int24(bound(lower, -30, 30)) * 60;
        int24 w = int24(bound(width, 1, 30)) * 60; // includes out-of-mandate widths
        bool suspended = pact.curatorInfo(curator).suspended;
        vm.prank(curator);
        try pact.rebalance(lo, lo + w) {
            nRebalances++;
            if (suspended) rebalancesWhileSuspended++;
        } catch {}
    }

    function bond(uint256 amount, bool withdrawIt) external {
        amount = bound(amount, 1, 100e18);
        vm.startPrank(curator);
        if (withdrawIt) {
            try pact.requestBondWithdrawal(amount) {} catch {}
            uint256 before = pact.bondToken().balanceOf(curator);
            try pact.executeBondWithdrawal() {
                curatorBondOut += pact.bondToken().balanceOf(curator) - before;
            } catch {}
        } else {
            try pact.postBond(amount) {
                curatorBondIn += amount;
            } catch {}
        }
        vm.stopPrank();
    }

    function slash() external {
        try pact.slash(curator) {
            nSlashes++;
        } catch {}
    }

    /// @dev Attacker tries to add or remove liquidity directly. Must always fail.
    /// @dev An outside LP adds or removes liquidity, including at the vault's own range. Pact pools are open, but
    ///      this must never change the vault's position.
    function attackerModifyLiquidity(int256 delta, bool atVaultRange) external {
        (int24 lo, int24 hi) = atVaultRange ? vault.activeRange() : (int24(-600), int24(600));
        uint128 before = vault.positionLiquidity();
        try lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, bound(delta, -1e18, 1e18), 0), "") {} catch {}
        if (vault.positionLiquidity() != before) vaultPositionTouched++;
    }

    function passTime(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 2 days));
        vm.roll(block.number + 1);
    }
}

/// @notice Stateful invariants from the brief.
contract PactInvariantsTest is PactBase {
    Handler handler;
    /// @dev A second vault in the same pool that the handler never touches: proves isolation.
    PactVault other;
    uint128 otherLiquidity;
    uint256 otherIdle0;
    uint256 otherIdle1;

    function setUp() public override {
        super.setUp();
        _postBond(MIN_BOND);
        _deposit(alice, 100e18, 100e18);

        PactManager otherManager;
        (other, otherManager) = _createVault(key, _config(PactManager.Mode.Autonomous, 0), _one(curator2));
        _postBond(otherManager, curator2, MIN_BOND);
        vm.prank(bob);
        other.deposit(50e18, 50e18);
        otherLiquidity = other.positionLiquidity();
        (otherIdle0, otherIdle1) = (other.idle0(), other.idle1());

        handler = new Handler(vault, pact, manager, swapRouter, modifyLiquidityRouter, key, poolId, curator, alice, bob);
        MockERC20(Currency.unwrap(currency0)).transfer(address(handler), 1e27);
        MockERC20(Currency.unwrap(currency1)).transfer(address(handler), 1e27);
        targetContract(address(handler));
    }

    /// @dev Shows that the runs actually reach deposits, withdrawals, rebalances and slashes.
    function afterInvariant() external view {
        console.log("deposits", handler.nDeposits(), "withdraws", handler.nWithdraws());
        console.log("rebalances", handler.nRebalances(), "slashes", handler.nSlashes());
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 40
    function invariant_outsideLPsCantTouchVaultPosition() public view {
        assertEq(handler.vaultPositionTouched(), 0);
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 40
    function invariant_withdrawAlwaysSucceeds() public view {
        assertFalse(handler.withdrawFailed());
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 40
    function invariant_noRebalanceWhileSuspended() public view {
        assertEq(handler.rebalancesWhileSuspended(), 0);
    }

    /// @notice The curator never gets back more than it put in as bond (no path to LP funds).
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 40
    function invariant_curatorCannotExtractLPFunds() public view {
        assertLe(handler.curatorBondOut(), handler.curatorBondIn() + MIN_BOND);
    }

    /// @notice The vault holds its idle balances and the manager holds the bonds it records.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 40
    function invariant_solvent() public view {
        assertGe(_bal(currency0, address(vault)), vault.idle0());
        assertGe(_bal(currency1, address(vault)), vault.idle1());
        assertGe(_bal(currency0, address(pact)), pact.curatorInfo(curator).bond);
    }

    /// @notice Nothing done to one vault (deposits, withdrawals, rebalances, slashes) changes another vault's
    ///         position or idle balances in the same pool.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 40
    function invariant_vaultsAreIsolated() public view {
        assertEq(other.positionLiquidity(), otherLiquidity);
        assertEq(other.idle0(), otherIdle0);
        assertEq(other.idle1(), otherIdle1);
    }
}
