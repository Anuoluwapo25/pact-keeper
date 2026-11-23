// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {PactHook} from "../src/PactHook.sol";
import {PactVault} from "../src/PactVault.sol";
import {Mandate} from "../src/interfaces/IPactVault.sol";

/// @notice Live slash demo on Sepolia, reusing the PactHook, tokens and router from DeployPactTestnet.
///         The demo vault's mandate allows only 2 minutes out of range, so the whole story fits in a demo:
///
///   1. setup()          new pool + demo vault, bond, deposit, then a swap pushes the price out of range
///   2. status(vault)    shows the out-of-range clock counting toward the 2-minute limit (read-only)
///   3. slash(vault)     after 2 minutes, anyone can slash: bounty to reporter, rest to LPs, curator suspended
///   4. withdraw(vault)  the LP withdraws everything, including their share of the slashed bond
///
/// Usage (always pass --gas-estimate-multiplier 1000 on Sepolia):
///   forge script script/SlashDemo.s.sol --sig "setup()" --rpc-url $SEPOLIA_RPC_URL --account pact-deployer \
///     --broadcast --slow --gas-estimate-multiplier 1000
///   forge script script/SlashDemo.s.sol --sig "status(address)" <VAULT> --rpc-url $SEPOLIA_RPC_URL
contract SlashDemo is Script {
    using StateLibrary for IPoolManager;

    // Deployed by DeployPactTestnet on Ethereum Sepolia.
    IPoolManager constant MANAGER = IPoolManager(0xE03A1074c86CFeDd5C142C4F04F1a1536e203543);
    PoolSwapTest constant ROUTER = PoolSwapTest(0x2c872981cD2970BFb946baA2094A70A647e45Bf6);
    PactHook constant HOOK = PactHook(0x0A1C5cf673303A051798e0A5d38709d3e6688ac0);
    MockERC20 constant TOKEN0 = MockERC20(0xBcA49D46406182249074dD51fC51c44c8D6acAB9);
    MockERC20 constant TOKEN1 = MockERC20(0xf1591933888b76b84688938F4Fe434F937BE8041);

    uint24 constant DEMO_FEE = 500; // a second pool on the same hook (the first uses fee 3000)
    int24 constant SPACING = 60;
    uint32 constant DEMO_MAX_OUT_OF_RANGE = 2 minutes;

    function setup() external {
        PoolKey memory key = _key();
        vm.startBroadcast();
        (, address me,) = vm.readCallers();

        MANAGER.initialize(key, TickMath.getSqrtPriceAtTick(0));
        PactVault vault = new PactVault(MANAGER, _mandate(key, me), key.currency0, -300, 300, "Pact Demo LP", "PACTD");
        HOOK.registerVault(key, address(vault));

        TOKEN0.approve(address(vault), type(uint256).max);
        TOKEN1.approve(address(vault), type(uint256).max);
        TOKEN0.approve(address(ROUTER), type(uint256).max);
        TOKEN1.approve(address(ROUTER), type(uint256).max);
        vault.postBond(10e18);
        (uint256 shares,,) = vault.deposit(100e18, 100e18);

        // Trader pushes the price below the vault's range (-300..300) to tick -600. The curator does nothing.
        ROUTER.swap(
            key,
            SwapParams(true, -1_000e18, TickMath.getSqrtPriceAtTick(-600)),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        vm.stopBroadcast();

        console.log("Demo vault ", address(vault));
        console.log("LP shares  ", shares);
        console.log("Price pushed out of range. Slash possible after", DEMO_MAX_OUT_OF_RANGE, "seconds.");
        _status(vault);
    }

    function status(address vault) external view {
        _status(PactVault(vault));
    }

    function slash(address vault) external {
        vm.startBroadcast();
        PactVault(vault).slashForNegligence();
        vm.stopBroadcast();
        console.log("Slashed.");
        _status(PactVault(vault));
    }

    function withdraw(address vault) external {
        PactVault v = PactVault(vault);
        vm.startBroadcast();
        (, address me,) = vm.readCallers();
        uint256 shares = v.balanceOf(me);
        (uint256 out0, uint256 out1) = v.withdraw(shares);
        vm.stopBroadcast();
        console.log("Withdrew shares", shares);
        console.log("  token0 out   ", out0);
        console.log("  token1 out   ", out1);
        _status(v);
    }

    function _status(PactVault vault) internal view {
        PoolId id = vault.poolId();
        (, int24 tick,,) = MANAGER.getSlot0(id);
        (int24 lo, int24 hi) = vault.activeRange();
        uint256 since = HOOK.outOfRangeSince(id);
        console.log("---- status ----");
        console.log("tick", vm.toString(tick), "range", string.concat(vm.toString(lo), " .. ", vm.toString(hi)));
        if (since == 0) {
            console.log("out of range since: - (in range, or clock cleared by a slash)");
        } else {
            uint256 elapsed = block.timestamp - since;
            console.log("out of range for (s)", elapsed, "limit (s)", vault.maxOutOfRangeDuration());
            console.log(elapsed > vault.maxOutOfRangeDuration() ? "-> SLASHABLE NOW" : "-> not slashable yet");
        }
        console.log("curator suspended", vault.curatorSuspended());
        console.log("bond             ", vault.bond());
        console.log("idle0 / idle1    ", vault.idle0(), vault.idle1());
        (uint256 t0, uint256 t1) = vault.totalAmounts();
        console.log("LP assets 0 / 1  ", t0, t1);
    }

    function _key() internal pure returns (PoolKey memory) {
        return PoolKey(
            Currency.wrap(address(TOKEN0)), Currency.wrap(address(TOKEN1)), DEMO_FEE, SPACING, IHooks(address(HOOK))
        );
    }

    function _mandate(PoolKey memory key, address curator) internal pure returns (Mandate memory) {
        return Mandate({
            poolKey: key,
            curator: curator,
            minWidthTicks: 120,
            maxWidthTicks: 1200,
            minRebalanceInterval: 1 minutes,
            maxPriceDeviationBps: 100,
            maxOutOfRangeDuration: DEMO_MAX_OUT_OF_RANGE,
            minBond: 10e18,
            slashBps: 5000,
            reporterBountyBps: 1000
        });
    }
}
