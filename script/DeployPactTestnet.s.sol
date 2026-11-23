// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {AddressConstants} from "hookmate/constants/AddressConstants.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {PactHook} from "../src/PactHook.sol";
import {PactVault} from "../src/PactVault.sol";
import {Mandate} from "../src/interfaces/IPactVault.sol";

/// @notice Testnet demo: uses the chain's official Uniswap v4 PoolManager and deploys two demo tokens,
///         a swap router, the mined PactHook, a pool and a PactVault; registers the vault; then posts a
///         bond, deposits and swaps. Only testnet ETH for gas is needed.
/// @dev Uses an encrypted Foundry keystore (never a raw key on the command line):
///      forge script script/DeployPactTestnet.s.sol --rpc-url <RPC_URL> --account pact-deployer --broadcast
///      The broadcaster acts as registrar, curator and LP for the demo.
contract DeployPactTestnet is Script {
    IPoolManager manager;
    PoolSwapTest router;
    MockERC20 t0;
    MockERC20 t1;
    PactHook hook;
    PactVault vault;
    PoolKey key;

    function run() external {
        vm.startBroadcast();
        // The real broadcasting wallet. With --account, msg.sender in a script is Foundry's placeholder.
        (, address me,) = vm.readCallers();
        console.log("Deployer   ", me);
        _deployCore(me);
        _deployPact(me);
        uint256 shares = _demo();
        vm.stopBroadcast();

        console.log("Chain id   ", block.chainid);
        console.log("PoolManager", address(manager));
        console.log("SwapRouter ", address(router));
        console.log("PactHook   ", address(hook));
        console.log("PactVault  ", address(vault));
        console.log("token0     ", address(t0));
        console.log("token1     ", address(t1));
        console.log("LP shares  ", shares);
    }

    function _deployCore(address me) internal {
        require(block.chainid != 31337, "use DeployPactLocal for anvil");
        manager = IPoolManager(AddressConstants.getPoolManagerAddress(block.chainid)); // reverts if unknown chain
        require(address(manager).code.length > 0, "no PoolManager on this chain");
        router = new PoolSwapTest(manager);
        MockERC20 tA = new MockERC20("Token A", "TKA", 18);
        MockERC20 tB = new MockERC20("Token B", "TKB", 18);
        (t0, t1) = address(tA) < address(tB) ? (tA, tB) : (tB, tA);
        t0.mint(me, 1_000_000e18);
        t1.mint(me, 1_000_000e18);
    }

    function _deployPact(address me) internal {
        // Mine and deploy the hook via the CREATE2 deployer forge uses when broadcasting.
        uint160 flags = uint160(
            Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
                | Hooks.AFTER_SWAP_FLAG
        );
        bytes memory args = abi.encode(manager, me);
        (address expected, bytes32 salt) = HookMiner.find(CREATE2_FACTORY, flags, type(PactHook).creationCode, args);
        hook = new PactHook{salt: salt}(manager, me);
        require(address(hook) == expected, "hook address mismatch");

        key = PoolKey(Currency.wrap(address(t0)), Currency.wrap(address(t1)), 3000, 60, IHooks(address(hook)));
        manager.initialize(key, TickMath.getSqrtPriceAtTick(0));

        Mandate memory m = Mandate({
            poolKey: key,
            curator: me,
            minWidthTicks: 120,
            maxWidthTicks: 1200,
            minRebalanceInterval: 1 hours,
            maxPriceDeviationBps: 100,
            maxOutOfRangeDuration: 1 days,
            minBond: 10e18,
            slashBps: 5000,
            reporterBountyBps: 1000
        });
        vault = new PactVault(manager, m, key.currency0, -300, 300, "Pact LP", "PACT");
        hook.registerVault(key, address(vault));
    }

    function _demo() internal returns (uint256 shares) {
        t0.approve(address(vault), type(uint256).max);
        t1.approve(address(vault), type(uint256).max);
        t0.approve(address(router), type(uint256).max);
        t1.approve(address(router), type(uint256).max);
        vault.postBond(10e18);
        (shares,,) = vault.deposit(100e18, 100e18);
        router.swap(
            key,
            SwapParams(true, -1e18, TickMath.getSqrtPriceAtTick(-299)),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
    }
}
