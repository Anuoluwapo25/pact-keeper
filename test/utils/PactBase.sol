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
import {PactManager} from "../../src/PactManager.sol";
import {PactFactory} from "../../src/PactFactory.sol";
import {CuratorRegistry} from "../../src/CuratorRegistry.sol";

/// @notice Shared setup: PoolManager + routers (v4-core Deployers), CuratorRegistry, PactFactory, a PactHook mined
///         with the factory as registrar, a pool at 1:1, and a vault created through the factory in Autonomous
///         mode with one curator (the v1 behaviour), plus funded users.
/// @dev `manager` is v4-core's PoolManager (from Deployers); the Pact manager of `vault` is `pact`.
abstract contract PactBase is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for *;

    PactHook hook;
    PactVault vault;
    PactManager pact;
    PactFactory factory;
    CuratorRegistry registry;
    PoolId poolId;

    address curator = makeAddr("curator");
    address curator2 = makeAddr("curator2");
    address curator3 = makeAddr("curator3");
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
    // Rebalance funding rules, off by default so the base suite tests the no-swap vault.
    uint16 constant SWAP_SLIPPAGE_BPS = 0;
    uint16 constant MIN_DEPLOYED_BPS = 0;
    uint16 constant MAX_EXPOSURE_BPS = 10_000;
    uint256 constant MIN_BOND = 10e18;
    uint16 constant SLASH_BPS = 5000; // 50%
    uint16 constant BOUNTY_BPS = 1000; // 10% of the slash
    uint32 constant TTL = 1 hours;
    uint32 constant CHANGE_DELAY = 2 days;
    int24 constant INIT_LOWER = -300;
    int24 constant INIT_UPPER = 300;

    uint256 constant USER_FUNDS = 1_000_000e18;

    function setUp() public virtual {
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();

        uint160 flags = uint160(Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG);
        registry = new CuratorRegistry();
        factory = new PactFactory(manager, registry, address(new PactManager()));
        registry.setFactory(address(factory));
        bytes memory args = abi.encode(manager, address(factory));
        (, bytes32 salt) = HookMiner.find(address(this), flags, type(PactHook).creationCode, args);
        hook = new PactHook{salt: salt}(manager, address(factory));
        factory.setHook(hook);

        (key, poolId) = initPool(currency0, currency1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);

        address[3] memory curators = [curator, curator2, curator3];
        for (uint256 i; i < curators.length; ++i) {
            vm.prank(curators[i]);
            registry.register(string.concat("Curator ", vm.toString(i + 1)), "ipfs://profile");
        }

        (vault, pact) = _createVault(key, _config(PactManager.Mode.Autonomous, 0), _one(curator));

        address[6] memory users = [curator, curator2, curator3, alice, bob, reporter];
        for (uint256 i; i < users.length; ++i) {
            MockERC20(Currency.unwrap(currency0)).transfer(users[i], USER_FUNDS);
            MockERC20(Currency.unwrap(currency1)).transfer(users[i], USER_FUNDS);
        }
    }

    function _config(PactManager.Mode mode, uint8 threshold) internal pure returns (PactManager.Config memory) {
        return PactManager.Config({
            mode: mode,
            threshold: threshold,
            proposalTtl: mode == PactManager.Mode.Autonomous ? 0 : TTL,
            changeDelay: CHANGE_DELAY,
            minBond: MIN_BOND,
            slashBps: SLASH_BPS,
            reporterBountyBps: BOUNTY_BPS,
            bondIsCurrency0: true,
            seatTaxBpsPerDay: 0,
            priceFeed: address(0),
            feedPricesToken1: false,
            maxOracleDeviationBps: 0,
            performanceFeeBps: 0
        });
    }

    function _params(PoolKey memory k, PactManager.Config memory cfg, address[] memory curators)
        internal
        pure
        returns (PactFactory.CreateParams memory)
    {
        return PactFactory.CreateParams({
            key: k,
            minWidthTicks: MIN_WIDTH,
            maxWidthTicks: MAX_WIDTH,
            minRebalanceInterval: INTERVAL,
            maxPriceDeviationBps: MAX_DEV_BPS,
            maxOutOfRangeDuration: MAX_OOR,
            maxSwapSlippageBps: SWAP_SLIPPAGE_BPS,
            minDeployedBps: MIN_DEPLOYED_BPS,
            maxExposureBps: MAX_EXPOSURE_BPS,
            initialTickLower: INIT_LOWER,
            initialTickUpper: INIT_UPPER,
            management: cfg,
            curators: curators,
            name: "Pact LP",
            symbol: "PACT"
        });
    }

    /// @dev Creates a vault through the factory. The test contract is the vault owner.
    function _createVault(PoolKey memory k, PactManager.Config memory cfg, address[] memory curators)
        internal
        returns (PactVault v, PactManager m)
    {
        (address va, address ma) = factory.createVault(_params(k, cfg, curators));
        v = PactVault(va);
        m = PactManager(ma);
        address[6] memory users = [curator, curator2, curator3, alice, bob, reporter];
        for (uint256 i; i < users.length; ++i) {
            vm.startPrank(users[i]);
            MockERC20(Currency.unwrap(currency0)).approve(va, type(uint256).max);
            MockERC20(Currency.unwrap(currency1)).approve(va, type(uint256).max);
            MockERC20(Currency.unwrap(currency0)).approve(ma, type(uint256).max);
            vm.stopPrank();
        }
    }

    function _one(address a) internal pure returns (address[] memory l) {
        l = new address[](1);
        l[0] = a;
    }

    function _three(address a, address b, address c) internal pure returns (address[] memory l) {
        l = new address[](3);
        (l[0], l[1], l[2]) = (a, b, c);
    }

    // ---------------------------------------------------------------- helpers

    function _postBond(uint256 amount) internal {
        _postBond(pact, curator, amount);
    }

    function _postBond(PactManager m, address who, uint256 amount) internal {
        vm.prank(who);
        m.postBond(amount);
    }

    function _bond() internal view returns (uint256) {
        return pact.curatorInfo(curator).bond;
    }

    function _suspended() internal view returns (bool) {
        return pact.curatorInfo(curator).suspended;
    }

    function _oor() internal view returns (uint256) {
        return hook.outOfRangeSince(address(vault));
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
