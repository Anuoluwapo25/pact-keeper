// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {AddressConstants} from "hookmate/constants/AddressConstants.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {PactHook} from "../src/PactHook.sol";
import {PactVault} from "../src/PactVault.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactFactory} from "../src/PactFactory.sol";
import {CuratorRegistry} from "../src/CuratorRegistry.sol";
import {DemoMarket} from "./lib/DemoMarket.sol";
import {MockPriceFeed} from "./lib/MockPriceFeed.sol";
import {IAggregatorV3} from "../src/interfaces/IAggregatorV3.sol";

interface IWETH {
    function deposit() external payable;
}

/// @notice Deploys PactLiquidity v2 and seeds a USDC/WETH demo.
///
///   Core:  CuratorRegistry, PactManager implementation, PactFactory, PactHook (address mined, registrar = factory)
///   Pool:  USDC/WETH, 0.30% fee, tick spacing 60, created with the hook at 1 WETH = PACT_ETH_PRICE USDC
///   Demo:  the broadcaster registers as a curator and creates "Seat A", an Autonomous vault with an open Harberger
///          seat. With DEMO_CURATOR_KEYS (comma-separated private keys of throwaway testnet wallets, DEMO ONLY), those
///          wallets register as curators and the script also creates "Seat B" (a second seat vault, for the curator
///          league), an Approval vault and a 2-of-3 Collaborative vault.
///          Curator bonds are in WETH. Seed deposits are small (DEMO_USDC_PER_VAULT USDC each, plus matching WETH).
///
/// Tokens:
///   Sepolia: Circle's USDC (6 decimals) and WETH9 (18 decimals). The broadcaster needs USDC from
///            https://faucet.circle.com (default seed: 8 USDC with demo curators, 2 without) and Sepolia ETH (it wraps
///            what it needs: ~0.10 ETH with demo curators, ~0.04 without, and tops each demo curator wallet up to
///            DEMO_CURATOR_GAS, default 0.05 ETH, for gas).
///   Anvil:   mock tokens with the same symbols and decimals, minted freely.
///
/// Environment (all optional): PACT_USDC, PACT_WETH, PACT_ROUTER, PACT_ETH_PRICE (default 3000),
///   DEMO_USDC_PER_VAULT (in USDC, default 2 on Sepolia and 10000 locally), DEMO_CURATOR_KEYS, DEMO_CURATOR_GAS
///   (wei each demo curator is topped up to; lower it when gas is cheap, e.g. 10000000000000000 for 0.01 ETH)
///
/// Anvil:   forge script script/DeployPact.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --private-key <anvil key>
///          (script/local-demo.sh needs the demo curators: DEMO_CURATOR_KEYS=<anvil key 1>,<anvil key 2>, see its header)
/// Sepolia: forge script script/DeployPact.s.sol --rpc-url $SEPOLIA_RPC_URL --account pact-deployer --broadcast \
///            --slow --gas-estimate-multiplier 1000
contract DeployPact is Script {
    address constant SEPOLIA_USDC = 0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238;
    address constant SEPOLIA_WETH = 0xfFf9976782d46CC05630D1f6eBAb18b2324d6B14;
    address constant SEPOLIA_ROUTER = 0x9B6b46e2c869aa39918Db7f52f5557FE577B6eEe;
    address constant SEPOLIA_ETH_USD = 0x694AA1769357215DE4FAC081bf1f309aDC325306; // Chainlink ETH / USD
    address constant UNICHAIN_SEPOLIA_USDC = 0x31d0220469e10c4E71834a79b1f276d740d3768F;
    address constant UNICHAIN_SEPOLIA_WETH = 0x4200000000000000000000000000000000000006;
    address constant UNICHAIN_SEPOLIA_ETH_USD = 0xd9c93081210dFc33326B2af4C2c11848095E6a9a; // Chainlink ETH / USD
    uint16 constant ORACLE_DEVIATION_BPS = 1000; // demo vaults refuse rebalances 10% or more off the Chainlink price
    uint16 constant PERFORMANCE_FEE_BPS = 1000; // demo vaults pay curators 10% of the gain over holding
    int24 constant SPACING = 60;
    int24 constant HALF_RANGE = 300; // initial vault range: centre ± 300 ticks (about ±3%)
    uint256 constant BOND = 0.005 ether; // WETH per curator (the mandate's minimum)
    // Seat holders pay tax from their bond, so they post the minimum plus 30 days of tax at the initial seat price
    // (20 × minimum at 1% per day): otherwise the first day's tax would drop them below the minimum.
    uint256 constant SEAT_BOND = BOND + (BOND * 20) * 100 / 10_000 * 30;
    // ETH each demo curator wallet is topped up to for gas. The Sepolia command's 10x gas multiplier gives a curator's
    // `register` a gas limit of about 2M, and a node only accepts a transaction when the sender's balance covers
    // gas limit × max fee per gas: 0.05 ETH covers a curator's seven transactions up to a max fee of about 15 gwei.
    // DEMO_CURATOR_GAS overrides it.
    uint256 constant CURATOR_GAS = 0.05 ether;

    IPoolManager poolManager;
    PoolSwapTest router;
    MockERC20 usdc; // MockERC20 is only used for its ERC20 interface on Sepolia
    MockERC20 weth;
    CuratorRegistry registry;
    PactFactory factory;
    PactHook hook;
    PoolKey key;
    int24 centre;
    uint256 ethPrice;
    uint256 usdcPerVault;
    address priceFeed; // Chainlink ETH / USD (a mock locally)
    bool local;
    address me;

    function run() external {
        local = block.chainid == 31337;
        ethPrice = vm.envOr("PACT_ETH_PRICE", uint256(0)); // 0: start the pool at the Chainlink price
        usdcPerVault = vm.envOr("DEMO_USDC_PER_VAULT", local ? uint256(10_000) : uint256(2)) * 1e6;

        vm.startBroadcast();
        (, me,) = vm.readCallers(); // the real broadcaster (msg.sender is a placeholder with --account)
        _core();
        _pact();
        vm.stopBroadcast();

        (address autoVault, address autoManager) = _demoAutonomous();
        _demoMultiCurator();

        console.log("Chain id          ", block.chainid);
        console.log("PoolManager       ", address(poolManager));
        console.log("SwapRouter        ", address(router));
        console.log("USDC              ", address(usdc));
        console.log("WETH              ", address(weth));
        console.log("CuratorRegistry   ", address(registry));
        console.log("PactFactory       ", address(factory));
        console.log("PactManager impl  ", factory.managerImplementation());
        console.log("PactHook          ", address(hook));
        console.log("Chainlink ETH/USD ", priceFeed);
        console.log("Pool start price  ", ethPrice);
        console.log("Pool centre tick  ", vm.toString(centre));
        console.log("Autonomous vault  ", autoVault);
        console.log("  manager         ", autoManager);
        console.log("Vaults created    ", factory.vaultCount());
    }

    // ------------------------------------------------------------------ core

    function _core() internal {
        if (local) {
            poolManager = new PoolManager(me);
            router = new PoolSwapTest(poolManager);
            usdc = new MockERC20("USD Coin", "USDC", 6);
            weth = new MockERC20("Wrapped Ether", "WETH", 18);
            usdc.mint(me, 10_000_000e6);
            weth.mint(me, 10_000e18);
            if (ethPrice == 0) ethPrice = 3000;
            priceFeed = address(new MockPriceFeed(8, int256(ethPrice * 1e8)));
        } else {
            poolManager = IPoolManager(AddressConstants.getPoolManagerAddress(block.chainid));
            require(address(poolManager).code.length > 0, "no PoolManager on this chain");
            bool unichain = block.chainid == 1301;
            require(unichain || block.chainid == 11155111, "set up for Sepolia and Unichain Sepolia");
            address r = vm.envOr("PACT_ROUTER", unichain ? address(0) : SEPOLIA_ROUTER);
            router = r == address(0) ? new PoolSwapTest(poolManager) : PoolSwapTest(r);
            usdc = MockERC20(vm.envOr("PACT_USDC", unichain ? UNICHAIN_SEPOLIA_USDC : SEPOLIA_USDC));
            weth = MockERC20(vm.envOr("PACT_WETH", unichain ? UNICHAIN_SEPOLIA_WETH : SEPOLIA_WETH));
            require(usdc.decimals() == 6 && weth.decimals() == 18, "unexpected token decimals");
            priceFeed = vm.envOr("PACT_PRICE_FEED", unichain ? UNICHAIN_SEPOLIA_ETH_USD : SEPOLIA_ETH_USD);
            if (ethPrice == 0) ethPrice = _feedPrice();
        }
    }

    function _pact() internal {
        registry = new CuratorRegistry();
        factory = new PactFactory(poolManager, registry, address(new PactManager()));
        registry.setFactory(address(factory));

        uint160 flags = uint160(Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG);
        bytes memory args = abi.encode(poolManager, address(factory));
        (address expected, bytes32 salt) = HookMiner.find(CREATE2_FACTORY, flags, type(PactHook).creationCode, args);
        hook = new PactHook{salt: salt}(poolManager, address(factory));
        require(address(hook) == expected, "hook address mismatch");
        factory.setHook(hook);

        bool usdcIs0 = address(usdc) < address(weth);
        (address t0, address t1) = usdcIs0 ? (address(usdc), address(weth)) : (address(weth), address(usdc));
        key = PoolKey(Currency.wrap(t0), Currency.wrap(t1), 3000, SPACING, IHooks(address(hook)));
        centre = DemoMarket.tickForEthPrice(usdcIs0, ethPrice, SPACING);
        factory.initializePool(key, TickMath.getSqrtPriceAtTick(centre));

        registry.register("Pact Labs", "Demo curator run by the Pact team. Tight ranges around the current price.");
        if (local) _outsideLiquidity();
    }

    /// @dev Local chain only: an ordinary LP outside Pact, about $1M across ±3000 ticks of the starting price, as a
    ///      real pool would have. Vault rebalances swap against it; without it, a pool holding only out-of-range
    ///      vaults has nobody to trade with and the vaults' minimum-deployment rule rejects every recovery.
    function _outsideLiquidity() internal {
        PoolModifyLiquidityTest lp = new PoolModifyLiquidityTest(poolManager);
        usdc.mint(me, 1_000_000e6);
        weth.mint(me, 1_000_000e6 * 1e12 / ethPrice);
        usdc.approve(address(lp), type(uint256).max);
        weth.approve(address(lp), type(uint256).max);
        int24 lo = centre - 3000;
        int24 hi = centre + 3000;
        bool usdcIs0 = address(usdc) < address(weth);
        (uint256 a0, uint256 a1) = usdcIs0
            ? (uint256(500_000e6), 500_000e6 * 1e12 / ethPrice)
            : (500_000e6 * 1e12 / ethPrice, uint256(500_000e6));
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            TickMath.getSqrtPriceAtTick(centre),
            TickMath.getSqrtPriceAtTick(lo),
            TickMath.getSqrtPriceAtTick(hi),
            a0,
            a1
        );
        lp.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, int256(uint256(liquidity)), bytes32(0)), "");
    }

    // ------------------------------------------------------------------ demo vaults

    function _demoAutonomous() internal returns (address vault, address manager) {
        bool multi = bytes(vm.envOr("DEMO_CURATOR_KEYS", string(""))).length != 0;
        // Vaults: seat A (+ seat B, approval, 2-of-3 with demo curators). Bonds: own = seat A (+ 2-of-3);
        // demo curators = seat B + approval + 2-of-3 (c1), 2-of-3 (c2).
        // WETH bonds: own = seat A (+ 2-of-3); demo curators = seat B + approval + 2-of-3 (c1), 2-of-3 (c2).
        _requireFunds(multi ? 4 : 1, multi ? SEAT_BOND + 5 * BOND + SEAT_BOND : SEAT_BOND);

        vm.startBroadcast();
        (vault, manager) =
            factory.createVault(_params(_seatCfg(), _list(me), string.concat("Pact Seat ", _pair(), " A"), "pSEATA"));
        _bondAmount(manager, SEAT_BOND);
        _deposit(vault);
        vm.stopBroadcast();
    }

    /// @dev Optional: needs DEMO_CURATOR_KEYS with at least two throwaway testnet keys.
    function _demoMultiCurator() internal {
        string memory raw = vm.envOr("DEMO_CURATOR_KEYS", string(""));
        if (bytes(raw).length == 0) {
            console.log("DEMO_CURATOR_KEYS not set: skipping Approval and Collaborative demo vaults");
            return;
        }
        string[] memory parts = vm.split(raw, ",");
        require(parts.length >= 2, "DEMO_CURATOR_KEYS needs at least two keys");
        uint256 k1 = vm.parseUint(parts[0]);
        uint256 k2 = vm.parseUint(parts[1]);
        address c1 = vm.addr(k1);
        address c2 = vm.addr(k2);

        // Gas money and bond WETH for the throwaway curator wallets (testnet only).
        uint256 gasMoney = vm.envOr("DEMO_CURATOR_GAS", CURATOR_GAS);
        vm.startBroadcast();
        if (c1.balance < gasMoney) payable(c1).transfer(gasMoney - c1.balance);
        if (c2.balance < gasMoney) payable(c2).transfer(gasMoney - c2.balance);
        weth.transfer(c1, SEAT_BOND + 2 * BOND); // c1 curates three vaults (one seat)
        weth.transfer(c2, BOND);
        vm.stopBroadcast();

        _registerDemoCurator(k1, "Range Desk", "Medium-width ranges, rebalances after roughly 1% moves.");
        _registerDemoCurator(k2, "Delta Works", "Wide ranges, low rebalance frequency.");

        vm.startBroadcast();
        (address sv, address sm) =
            factory.createVault(_params(_seatCfg(), _list(c1), string.concat("Pact Seat ", _pair(), " B"), "pSEATB"));
        (address av, address am) = factory.createVault(
            _params(_cfg(PactManager.Mode.Approval, 0), _list(c1), string.concat("Pact Approval ", _pair()), "pAPPR")
        );
        // `threshold` counts approvals from curators other than the proposer, so 1 makes this vault 2-of-3.
        (address cv, address cm) = factory.createVault(
            _params(
                _cfg(PactManager.Mode.Collaborative, 1),
                _list3(me, c1, c2),
                string.concat("Pact 2-of-3 ", _pair()),
                "pCOLL"
            )
        );
        _bond(cm);
        vm.stopBroadcast();

        _bondAs(k1, sm, SEAT_BOND);
        _bondAs(k1, am, BOND);
        _bondAs(k1, cm, BOND);
        _bondAs(k2, cm, BOND);

        // Deposits open only once every curator of a vault is bonded.
        vm.startBroadcast();
        _deposit(sv);
        _deposit(av);
        _deposit(cv);
        vm.stopBroadcast();

        console.log("Seat vault B      ", sv);
        console.log("Approval vault    ", av);
        console.log("Collaborative vault", cv);
        console.log("Demo curators     ", c1, c2);
    }

    // ------------------------------------------------------------------ funding helpers

    /// @dev Fails early with a clear message instead of halfway through the broadcast. On Sepolia, wraps the ETH
    ///      needed for bonds and deposits.
    function _requireFunds(uint256 deposits, uint256 bondWeth) internal {
        if (local) return; // minted in _core
        uint256 usdcNeeded = deposits * usdcPerVault;
        uint256 wethNeeded = bondWeth + deposits * 2 * DemoMarket.wethFor(usdcPerVault, ethPrice);
        require(
            usdc.balanceOf(me) >= usdcNeeded,
            string.concat(
                "Need ", vm.toString(usdcNeeded / 1e6), " USDC: get Sepolia USDC from https://faucet.circle.com"
            )
        );
        uint256 have = weth.balanceOf(me);
        if (have < wethNeeded) {
            vm.startBroadcast();
            IWETH(address(weth)).deposit{value: wethNeeded - have}();
            vm.stopBroadcast();
        }
    }

    function _registerDemoCurator(uint256 pk, string memory name, string memory uri) internal {
        vm.startBroadcast(pk);
        registry.register(name, uri);
        vm.stopBroadcast();
    }

    function _bondAs(uint256 pk, address manager, uint256 amount) internal {
        vm.startBroadcast(pk);
        weth.approve(manager, type(uint256).max);
        PactManager(manager).postBond(amount);
        vm.stopBroadcast();
    }

    function _bond(address manager) internal {
        _bondAmount(manager, BOND);
    }

    function _bondAmount(address manager, uint256 amount) internal {
        weth.approve(manager, type(uint256).max);
        PactManager(manager).postBond(amount);
    }

    /// @dev Deposits `usdcPerVault` USDC with up to twice the matching WETH; the vault takes what fits its mix.
    function _deposit(address vault) internal {
        usdc.approve(vault, type(uint256).max);
        weth.approve(vault, type(uint256).max);
        uint256 wethMax = 2 * DemoMarket.wethFor(usdcPerVault, ethPrice);
        (uint256 a0, uint256 a1) = address(usdc) < address(weth) ? (usdcPerVault, wethMax) : (wethMax, usdcPerVault);
        PactVault(vault).deposit(a0, a1);
    }

    // ------------------------------------------------------------------ params

    /// @dev Autonomous vault with an open Harberger seat: 1% of the seat price per day in tax, to LPs.
    function _seatCfg() internal view returns (PactManager.Config memory c) {
        c = _cfg(PactManager.Mode.Autonomous, 0);
        c.seatTaxBpsPerDay = 100;
    }

    function _cfg(PactManager.Mode mode, uint8 threshold) internal view returns (PactManager.Config memory) {
        return PactManager.Config({
            mode: mode,
            threshold: threshold,
            proposalTtl: mode == PactManager.Mode.Autonomous ? 0 : 1 days,
            changeDelay: 1 days,
            minBond: BOND,
            slashBps: 5000,
            reporterBountyBps: 1000,
            bondIsCurrency0: address(weth) < address(usdc),
            seatTaxBpsPerDay: 0,
            priceFeed: priceFeed,
            feedPricesToken1: address(usdc) < address(weth), // ETH / USD prices WETH, which is currency1 here
            maxOracleDeviationBps: priceFeed == address(0) ? 0 : ORACLE_DEVIATION_BPS,
            performanceFeeBps: priceFeed == address(0) ? 0 : PERFORMANCE_FEE_BPS // a fee needs the Chainlink guard
        });
    }

    /// @dev The feed's ETH price in whole dollars, rounded (3000 without a feed).
    function _feedPrice() internal view returns (uint256) {
        if (priceFeed == address(0)) return 3000;
        (, int256 answer,,,) = IAggregatorV3(priceFeed).latestRoundData();
        require(answer > 0, "price feed has no answer");
        uint256 unit = 10 ** IAggregatorV3(priceFeed).decimals();
        return (uint256(answer) + unit / 2) / unit;
    }

    function _params(PactManager.Config memory cfg, address[] memory curators, string memory name, string memory sym)
        internal
        view
        returns (PactFactory.CreateParams memory)
    {
        return PactFactory.CreateParams({
            key: key,
            minWidthTicks: 120,
            maxWidthTicks: 1200,
            minRebalanceInterval: 1 hours,
            maxPriceDeviationBps: 100,
            maxOutOfRangeDuration: 1 days,
            maxSwapSlippageBps: 200, // a rebalance may swap, moving the price at most 2%
            minDeployedBps: 8000, // and must put at least 80% of the vault's value to work
            maxExposureBps: 10_000,
            initialTickLower: centre - HALF_RANGE,
            initialTickUpper: centre + HALF_RANGE,
            management: cfg,
            curators: curators,
            name: name,
            symbol: sym
        });
    }

    function _pair() internal view returns (string memory) {
        return string.concat(weth.symbol(), "/", usdc.symbol());
    }

    function _list(address a) internal pure returns (address[] memory l) {
        l = new address[](1);
        l[0] = a;
    }

    function _list3(address a, address b, address c) internal pure returns (address[] memory l) {
        l = new address[](3);
        (l[0], l[1], l[2]) = (a, b, c);
    }
}
