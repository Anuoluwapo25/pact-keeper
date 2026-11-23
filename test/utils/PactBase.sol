// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {PactHook} from "../../src/PactHook.sol";
import {PactVault} from "../../src/PactVault.sol";
import {Mandate} from "../../src/interfaces/IPactVault.sol";

/// @notice Shared setup: PoolManager + routers (v4-core Deployers), mined PactHook, pool at 1:1,
///         PactVault with a test mandate, and funded users.
abstract contract PactBase is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for *;

    PactHook hook;
    PactVault vault;
    PoolId poolId;

    address curator = makeAddr("curator");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address reporter = makeAddr("reporter");

    // Mandate used by the tests.
    int24 constant SPACING = 60;
    int24 constant MIN_WIDTH = 120;
    int24 constant MAX_WIDTH = 1200;
    uint32 constant INTERVAL = 1 hours;
    uint16 constant MAX_DEV_BPS = 100; // 1%
    uint32 constant MAX_OOR = 1 days;
    uint256 constant MIN_BOND = 10e18;
    uint16 constant SLASH_BPS = 5000; // 50%
    uint16 constant BOUNTY_BPS = 1000; // 10% of the slash
    int24 constant INIT_LOWER = -300;
    int24 constant INIT_UPPER = 300;

    uint256 constant USER_FUNDS = 1_000_000e18;

    function setUp() public virtual {
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();

        uint160 flags = uint160(
            Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
                | Hooks.AFTER_SWAP_FLAG
        );
        bytes memory args = abi.encode(manager, address(this));
        (, bytes32 salt) = HookMiner.find(address(this), flags, type(PactHook).creationCode, args);
        hook = new PactHook{salt: salt}(manager, address(this));

        (key, poolId) = initPool(currency0, currency1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);

        vault = new PactVault(manager, _mandate(), currency0, INIT_LOWER, INIT_UPPER, "Pact LP", "PACT");
        hook.registerVault(key, address(vault));

        address[4] memory users = [curator, alice, bob, reporter];
        for (uint256 i; i < users.length; ++i) {
            MockERC20(Currency.unwrap(currency0)).transfer(users[i], USER_FUNDS);
            MockERC20(Currency.unwrap(currency1)).transfer(users[i], USER_FUNDS);
            vm.startPrank(users[i]);
            MockERC20(Currency.unwrap(currency0)).approve(address(vault), type(uint256).max);
            MockERC20(Currency.unwrap(currency1)).approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _mandate() internal view returns (Mandate memory) {
        return Mandate({
            poolKey: key,
            curator: curator,
            minWidthTicks: MIN_WIDTH,
            maxWidthTicks: MAX_WIDTH,
            minRebalanceInterval: INTERVAL,
            maxPriceDeviationBps: MAX_DEV_BPS,
            maxOutOfRangeDuration: MAX_OOR,
            minBond: MIN_BOND,
            slashBps: SLASH_BPS,
            reporterBountyBps: BOUNTY_BPS
        });
    }

    // ---------------------------------------------------------------- helpers

    function _postBond(uint256 amount) internal {
        vm.prank(curator);
        vault.postBond(amount);
    }

    function _deposit(address user, uint256 a0, uint256 a1) internal returns (uint256 shares) {
        vm.prank(user);
        (shares,,) = vault.deposit(a0, a1);
    }

    /// @dev Exact-input swap from the test contract that stops at `limitTick` at the latest.
    function _swap(bool zeroForOne, uint256 amountIn, int24 limitTick) internal returns (BalanceDelta) {
        return swapRouter.swap(
            key,
            SwapParams(zeroForOne, -int256(amountIn), TickMath.getSqrtPriceAtTick(limitTick)),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    /// @dev Pushes the price below the vault's range (to tick -600).
    function _pushOutOfRangeDown() internal {
        _swap(true, 1e30, -600);
    }

    function _tick() internal view returns (int24 tick) {
        (, tick,,) = manager.getSlot0(poolId);
    }

    function _bal(Currency c, address who) internal view returns (uint256) {
        return MockERC20(Currency.unwrap(c)).balanceOf(who);
    }
}
