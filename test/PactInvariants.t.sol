// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";

import {PactBase} from "./utils/PactBase.sol";
import {PactVault} from "../src/PactVault.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactHook} from "../src/PactHook.sol";
import {PactFactory} from "../src/PactFactory.sol";
import {MockAggregator} from "./mocks/MockAggregator.sol";

/// @dev Drives LPs, traders, curators, vault owners, reporters, outside LPs and vault creators over four vaults that
///      share one pool: Autonomous, Autonomous with a seat market, Approval, and Collaborative 2-of-3. Every target
///      call is wrapped in try/catch so the handler itself never reverts; `ok` counts the calls that went through.
contract Handler is Test {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    enum Act {
        Deposit,
        DepositWithMinShares,
        Withdraw,
        ExitVault,
        Swap,
        Warp,
        Rebalance,
        Propose,
        Approve,
        Execute,
        Cancel,
        PostBond,
        RequestBondWithdrawal,
        ExecuteBondWithdrawal,
        Slash,
        BuySeat,
        SetSeatPrice,
        SettleSeatTax,
        ScheduleCuratorChange,
        ExecuteCuratorChange,
        CancelCuratorChange,
        RemoveSuspendedCurator,
        CollectFees,
        OutsideLiquidity,
        CreateVault,
        PruneVault,
        ClaimPerformanceFee
    }

    uint256 internal constant N_ACTS = 27;
    uint256 public constant AUTONOMOUS = 0;
    uint256 public constant SEAT = 1;
    uint256 public constant APPROVAL = 2;
    uint256 public constant COLLABORATIVE = 3;

    struct Setup {
        PactHook hook;
        PactFactory factory;
        IPoolManager manager;
        PoolSwapTest swapRouter;
        PoolModifyLiquidityTest lpRouter;
        PoolKey key;
        PactVault[] vaults;
        PactManager[] managers;
        uint256[] initialBonds;
        address[] lps;
        address[] curators;
        address reporter;
        PactVault other;
    }

    /// @dev What a vault's shares are backed by. Outside a rebalance none of it may shrink per share.
    struct Snap {
        uint256 supply;
        uint256 liquidity;
        uint256 idle0;
        uint256 idle1;
        uint64 rebalances;
    }

    PactHook hook;
    PactFactory factory;
    IPoolManager manager;
    PoolSwapTest swapRouter;
    PoolModifyLiquidityTest lpRouter;
    PoolKey key;
    PoolId poolId;
    PactVault[] vaults;
    PactManager[] managers;
    address[] lps;
    address[] curators;
    address reporter;
    PactVault other;
    address[] extraVaults;
    address[] prunedVaults;

    Act internal _current;
    /// @notice Successful calls per action in the current run.
    uint256[N_ACTS] public ok;

    bool public withdrawFailed;
    uint256 public vaultPositionTouched;
    uint256 public shareValueDrops;
    Act public lastDropAction;
    uint256 public actedWhileSuspended;
    uint256 public executedWithoutApprovals;
    uint256 public slashedWhileNotNegligent;
    uint256 public seatScheduleSucceeded;
    uint256 public nonOwnerCancels;
    uint256 public seatPriceAboveMax;
    uint256 public minSharesIgnored;
    uint256 public carriedTimeLost;
    uint256 public approvedOutOfRange;
    uint256 public bondReleasedEarly;
    uint256 public depositBeforeSeatTax;
    uint256 public deploymentBelowMin;
    uint256 public deploymentAboveCap;
    uint256 public swapBeyondLimit;
    uint256 public swappedRebalances;
    uint256 public movedAgainstOracle;
    uint256 public feesPaid;
    uint256 public feeWithoutGain;
    uint256 public feeAboveShare;
    uint256 public feeBelowMark;
    uint256 public feeAgainstOracle;
    /// @dev The price feed of the guarded vaults. A real feed updates itself; the handler refreshes this one (same
    ///      answer, new timestamp) before a fee claim, since a claim fails closed on a stale feed.
    MockAggregator public oracle;
    mapping(address => uint256) public bondIn;
    mapping(address => uint256) public bondOut;

    constructor(Setup memory s) {
        hook = s.hook;
        factory = s.factory;
        manager = s.manager;
        swapRouter = s.swapRouter;
        lpRouter = s.lpRouter;
        key = s.key;
        poolId = s.key.toId();
        for (uint256 i; i < s.vaults.length; ++i) {
            vaults.push(s.vaults[i]);
            managers.push(s.managers[i]);
            bondIn[address(s.managers[i])] = s.initialBonds[i];
        }
        lps = s.lps;
        curators = s.curators;
        reporter = s.reporter;
        other = s.other;
        MockERC20(Currency.unwrap(s.key.currency0)).approve(address(s.swapRouter), type(uint256).max);
        MockERC20(Currency.unwrap(s.key.currency1)).approve(address(s.swapRouter), type(uint256).max);
        MockERC20(Currency.unwrap(s.key.currency0)).approve(address(s.lpRouter), type(uint256).max);
        MockERC20(Currency.unwrap(s.key.currency1)).approve(address(s.lpRouter), type(uint256).max);
    }

    function setOracle(MockAggregator o) external {
        oracle = o;
    }

    modifier tracked(Act a) {
        _current = a;
        Snap[] memory before = _snapAll();
        _;
        _checkShareValue(before);
    }

    // ---------------------------------------------------------------- LPs

    function deposit(uint256 vSeed, uint256 lpSeed, uint256 a0, uint256 a1) external tracked(Act.Deposit) {
        PactVault v = vaults[vSeed % vaults.length];
        address lp = lps[lpSeed % lps.length];
        uint256 m0 = _bound(a0, 1e15, 1e21);
        uint256 m1 = _bound(a1, 1e15, 1e21);
        vm.prank(lp);
        try v.deposit(m0, m1) {
            _ok();
            _checkSeatTaxSettled(v);
        } catch {}
    }

    /// @dev mode 0: minShares 0; 1: exactly the shares the same deposit mints; 2: one more than that (must revert).
    function depositWithMinShares(uint256 vSeed, uint256 lpSeed, uint256 a0, uint256 mode)
        external
        tracked(Act.DepositWithMinShares)
    {
        PactVault v = vaults[vSeed % vaults.length];
        address lp = lps[lpSeed % lps.length];
        uint256 m0 = _bound(a0, 1e15, 1e21);
        uint256 m1 = _bound(a0 >> 128, 1e15, 1e21);
        mode %= 3;
        uint256 minShares = mode == 0 ? 0 : _quote(v, lp, m0, m1) + mode - 1;
        vm.prank(lp);
        try v.deposit(m0, m1, minShares) {
            _ok();
            _checkSeatTaxSettled(v);
            if (mode == 2) minSharesIgnored++;
        } catch {}
    }

    /// @dev Part or (one time in four) all of the shares of an LP who has some, through either overload.
    function withdraw(uint256 vSeed, uint256 lpSeed, uint256 frac, bool withMins) external tracked(Act.Withdraw) {
        PactVault v = vaults[vSeed % vaults.length];
        address lp = _pickHolder(v, lpSeed);
        if (lp == address(0)) return;
        uint256 bal = v.balanceOf(lp);
        uint256 shares = frac % 4 == 0 ? bal : _bound(frac, 1, bal);
        vm.prank(lp);
        if (withMins) {
            try v.withdraw(shares, 0, 0) {
                _ok();
            } catch {
                withdrawFailed = true;
            }
        } else {
            try v.withdraw(shares) {
                _ok();
            } catch {
                withdrawFailed = true;
            }
        }
    }

    /// @dev One time in four every LP leaves the vault, reaching the no-LP state (no seat tax, unrestricted bond
    ///      withdrawals); otherwise one LP leaves.
    function exitVault(uint256 vSeed, uint256 mode) external tracked(Act.ExitVault) {
        PactVault v = vaults[vSeed % vaults.length];
        address one = mode % 4 == 0 ? address(0) : _pickHolder(v, mode >> 2);
        bool any;
        for (uint256 i; i < lps.length; ++i) {
            uint256 bal = v.balanceOf(lps[i]);
            if (bal == 0 || (one != address(0) && lps[i] != one)) continue;
            any = true;
            vm.prank(lps[i]);
            try v.withdraw(bal) {}
            catch {
                withdrawFailed = true;
            }
        }
        if (any) _ok();
    }

    // ---------------------------------------------------------------- market

    /// @dev mode 0: a random price move; 1: just below vault `vSeed`'s range; 2: just above it; 3: back to its middle.
    function swap(uint256 vSeed, uint256 mode, uint256 tickSeed, uint256 amount) external tracked(Act.Swap) {
        (int24 lo, int24 hi) = vaults[vSeed % vaults.length].activeRange();
        uint256 amountIn = 1e26;
        int24 target;
        mode %= 4;
        if (mode == 0) {
            target = int24(_bound(int256(tickSeed), -3000, 3000));
            amountIn = _bound(amount, 1e15, 1e21);
        } else if (mode == 1) {
            target = lo - int24(int256(_bound(tickSeed, 1, 600)));
        } else if (mode == 2) {
            target = hi + int24(int256(_bound(tickSeed, 1, 600)));
        } else {
            target = lo + (hi - lo) / 2;
        }
        int24 cur = _tick();
        if (target == cur) return;
        SwapParams memory p = SwapParams(target < cur, -int256(amountIn), TickMath.getSqrtPriceAtTick(target));
        try swapRouter.swap(key, p, PoolSwapTest.TestSettings(false, false), "") {
            _ok();
        } catch {}
    }

    function warp(uint256 secs, uint256 mode) external tracked(Act.Warp) {
        uint256 dt = mode % 16 == 0 ? _bound(secs, 1 days, 4 days) : _bound(secs, 1 minutes, 3 hours);
        _warpTo(vm.getBlockTimestamp() + dt);
        _ok();
    }

    /// @dev An outside LP adds or removes liquidity, including at a vault's own range. Pact pools are open, but this
    ///      must never change a vault's position.
    function outsideLiquidity(uint256 vSeed, int256 delta, bool atVaultRange) external tracked(Act.OutsideLiquidity) {
        (int24 lo, int24 hi) = atVaultRange ? vaults[vSeed % vaults.length].activeRange() : (int24(-600), int24(600));
        uint128[] memory before = _positions();
        try lpRouter.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, _bound(delta, -1e18, 1e18), 0), "") {
            _ok();
        } catch {}
        uint128[] memory afterwards = _positions();
        for (uint256 i; i < before.length; ++i) {
            if (afterwards[i] != before[i]) vaultPositionTouched++;
        }
    }

    function collectFees(uint256 vSeed) external tracked(Act.CollectFees) {
        try vaults[vSeed % vaults.length].collectFees() {
            _ok();
        } catch {}
    }

    // ---------------------------------------------------------------- curators

    function rebalance(uint256 vSeed, uint256 who, uint256 kSeed, uint256 wSeed) external tracked(Act.Rebalance) {
        uint256 i = vSeed % 2; // the Autonomous vaults
        PactManager m = managers[i];
        address c = _pickCurator(m, who);
        _prepareRebalance(vaults[i], who >> 32);
        (int24 lo, int24 hi) = _rangeAround(kSeed, wSeed);
        bool suspended = m.curatorInfo(c).suspended;
        (uint160 startOfBlock, uint160 pre) = _prices();
        bool objects = _guardObjects(m);
        uint64 count = vaults[i].rebalanceCount();
        vm.prank(c);
        try m.rebalance(lo, hi) {
            if (objects && vaults[i].rebalanceCount() != count) movedAgainstOracle++;
            _ok();
            if (suspended) actedWhileSuspended++;
            if (vaults[i].rebalanceCount() != count) _checkFunding(vaults[i], startOfBlock, pre); // a refused attempt moves nothing
        } catch {}
    }

    function propose(uint256 vSeed, uint256 who, uint256 kSeed, uint256 wSeed) external tracked(Act.Propose) {
        PactManager m = managers[APPROVAL + vSeed % 2];
        address c = _pickCurator(m, who);
        (int24 lo, int24 hi) = _rangeAround(kSeed, wSeed);
        bool suspended = m.curatorInfo(c).suspended;
        vm.prank(c);
        try m.propose(lo, hi) {
            _ok();
            if (suspended) actedWhileSuspended++;
        } catch {}
    }

    /// @dev Approval mode: the owner. Collaborative: one or two curators who have not approved yet, or the owner.
    function approve(uint256 vSeed, uint256 idSeed, uint256 who) external tracked(Act.Approve) {
        uint256 i = _proposalVault(vSeed, false);
        PactManager m = managers[i];
        if (m.proposalCount() == 0) return;
        uint256 id = _pickProposal(m, idSeed, false);
        uint256 rounds = i == COLLABORATIVE && who % 2 == 0 ? 2 : 1;
        for (uint256 r; r < rounds; ++r) {
            _approveOnce(m, i, id, who >> (8 * (r + 1)));
        }
    }

    function _approveOnce(PactManager m, uint256 i, uint256 id, uint256 who) internal {
        PactManager.Proposal memory p = m.getProposal(id);
        address a = i == APPROVAL ? m.owner() : _pickApprover(m, id, p.proposer, who);
        bool proposerLive = m.curatorInfo(p.proposer).active && !m.curatorInfo(p.proposer).suspended;
        PactManager.Curator memory ac = m.curatorInfo(a);
        vm.prank(a);
        try m.approve(id) {
            _ok();
            if (!proposerLive || (ac.active && ac.suspended)) actedWhileSuspended++;
            if (i == COLLABORATIVE && ac.active && !_inRange(p.tickLower, p.tickUpper)) approvedOutOfRange++;
        } catch {}
    }

    /// @dev Called by an LP: execution is permissionless once the approvals are in.
    function execute(uint256 vSeed, uint256 idSeed, uint256 who) external tracked(Act.Execute) {
        uint256 i = _proposalVault(vSeed, true);
        PactManager m = managers[i];
        if (m.proposalCount() == 0) return;
        uint256 id = _pickProposal(m, idSeed, true);
        _prepareRebalance(vaults[i], who);
        bool proposerGone = _proposerGone(m, id);
        bool underApproved = _underApproved(m, id);
        bool objects = _guardObjects(m);
        (uint160 startOfBlock, uint160 pre) = _prices();
        vm.prank(lps[(who >> 8) % lps.length]);
        try m.execute(id) {
            if (objects) movedAgainstOracle++;
            _ok();
            if (proposerGone) actedWhileSuspended++;
            if (underApproved) executedWithoutApprovals++;
            _checkFunding(vaults[i], startOfBlock, pre);
        } catch {}
    }

    /// @dev The owner, or (one time in two) an LP, whose cancel must fail.
    function cancel(uint256 vSeed, uint256 idSeed, uint256 who) external tracked(Act.Cancel) {
        PactManager m = managers[APPROVAL + vSeed % 2];
        if (m.proposalCount() == 0) return;
        uint256 id = _pickProposal(m, idSeed, false);
        address owner = m.owner();
        address caller = who % 2 == 0 ? lps[(who >> 8) % lps.length] : owner;
        vm.prank(caller);
        try m.cancel(id) {
            _ok();
            if (caller != owner) nonOwnerCancels++;
        } catch {}
    }

    function postBond(uint256 vSeed, uint256 who, uint256 amount) external tracked(Act.PostBond) {
        PactManager m = managers[vSeed % managers.length];
        address c = _pickCurator(m, who);
        amount = _bound(amount, 1e15, 30e18);
        vm.prank(c);
        try m.postBond(amount) {
            _ok();
            bondIn[address(m)] += amount;
        } catch {}
    }

    /// @dev An active curator mostly asks only for what stays above `minBond`, so the withdrawal can execute.
    function requestBondWithdrawal(uint256 vSeed, uint256 who, uint256 amount)
        external
        tracked(Act.RequestBondWithdrawal)
    {
        PactManager m = managers[vSeed % managers.length];
        address c = _scan(m, who, 0);
        if (c == address(0)) return;
        PactManager.Curator memory info = m.curatorInfo(c);
        if (info.bond == 0) return;
        uint256 minBond = m.config().minBond;
        uint256 max = info.bond;
        if (info.active && !info.suspended && info.bond > minBond && amount % 4 != 0) max = info.bond - minBond;
        amount = _bound(amount, 1, max);
        vm.prank(c);
        try m.requestBondWithdrawal(amount) {
            _ok();
        } catch {}
    }

    /// @dev Warps past the withdrawal delay one time in two, so withdrawals actually execute.
    function executeBondWithdrawal(uint256 vSeed, uint256 who, uint256 warpSeed)
        external
        tracked(Act.ExecuteBondWithdrawal)
    {
        PactManager m = managers[vSeed % managers.length];
        address c = _scan(m, who, 2);
        if (c == address(0)) return;
        uint256 unlockAt = m.curatorInfo(c).bondUnlockAt;
        if (warpSeed % 2 == 0) _warpTo(unlockAt);
        IERC20 token = m.bondToken();
        uint256 before = token.balanceOf(c);
        vm.prank(c);
        try m.executeBondWithdrawal() {
            _ok();
            if (vm.getBlockTimestamp() < unlockAt) bondReleasedEarly++;
            bondOut[address(m)] += token.balanceOf(c) - before;
        } catch {}
    }

    /// @dev Three times in four the reporter targets a curator (active or former) who is slashable now.
    /// @dev Claims the performance fee of a fee vault (seat, Approval or Collaborative). A payment dilutes that
    ///      vault's shares, so its per-share check is replaced by the fee's own: paid only on a gain over holding,
    ///      at most the fee share of it, never taking the LPs below the mark, and never while the guard objects.
    function claimPerformanceFee(uint256 vSeed, uint256 warpSeed) external {
        _current = Act.ClaimPerformanceFee;
        uint256 i = 1 + vSeed % 3;
        PactManager m = managers[i];
        PactVault v = vaults[i];
        if (warpSeed % 2 == 0) _warpTo(block.timestamp + bound(warpSeed, 1 hours, 2 days));
        try v.collectFees() {} catch {}
        if (address(oracle) != address(0)) oracle.set(oracle.answer());
        Snap[] memory before = _snapAll();
        (uint64 at, uint256 base, uint256 nowValue) = m.performance();
        bool objects = _guardObjects(m);
        uint256 supply = v.totalSupply();
        try m.claimPerformanceFee() {
            _ok();
            if (at != 0 && v.totalSupply() > supply) {
                feesPaid++;
                before[i].supply = 0; // diluted on purpose: checked below instead
                (, uint256 newBase,) = m.performance();
                uint256 bps = m.config().performanceFeeBps;
                if (nowValue + nowValue / 1e15 <= base) feeWithoutGain++; // per-share amounts round down
                else if (nowValue - newBase > (nowValue - base) * bps / 10_000 + nowValue / 1e15) feeAboveShare++;
                if (newBase + nowValue / 1e15 < base) feeBelowMark++;
                if (objects) feeAgainstOracle++;
            }
        } catch {}
        _checkShareValue(before);
    }

    function slash(uint256 vSeed, uint256 who) external tracked(Act.Slash) {
        PactManager m = managers[vSeed % managers.length];
        address c = who % 4 == 0 ? address(0) : _scan(m, who >> 2, 1);
        if (c == address(0)) c = _scan(m, who >> 2, 0);
        if (c == address(0)) return;
        bool slashable = m.isSlashable(c);
        vm.prank(reporter);
        try m.slash(c) {
            _ok();
            if (!slashable) slashedWhileNotNegligent++;
        } catch {}
    }

    // ---------------------------------------------------------------- seat market

    function buySeat(uint256 who, uint256 priceSeed, uint256 bondSeed) external tracked(Act.BuySeat) {
        PactManager m = managers[SEAT];
        address buyer = curators[who % curators.length];
        if (buyer == m.seatHolder()) buyer = curators[(who % curators.length + 1) % curators.length];
        uint256 price = m.currentSeatPrice();
        uint256 newPrice = _seatPrice(priceSeed);
        uint256 have = m.curatorInfo(buyer).bond;
        uint256 minBond = m.config().minBond;
        uint256 bondAmount = (have < minBond ? minBond - have : 0) + _bound(bondSeed, 0, 40e18);
        (uint256 carried, uint256 since) = _carried(m, buyer);
        vm.prank(buyer);
        try m.buySeat(price, newPrice, bondAmount) {
            _ok();
            bondIn[address(m)] += bondAmount;
            if (newPrice > m.MAX_SEAT_PRICE()) seatPriceAboveMax++;
            _checkCarried(m, buyer, carried, since);
        } catch {}
    }

    function setSeatPrice(uint256 priceSeed) external tracked(Act.SetSeatPrice) {
        PactManager m = managers[SEAT];
        address holder = m.seatHolder();
        if (holder == address(0)) return;
        uint256 newPrice = _seatPrice(priceSeed);
        vm.prank(holder);
        try m.setSeatPrice(newPrice) {
            _ok();
            if (newPrice > m.MAX_SEAT_PRICE()) seatPriceAboveMax++;
        } catch {}
    }

    function settleSeatTax() external tracked(Act.SettleSeatTax) {
        try managers[SEAT].settleSeatTax() {
            _ok();
        } catch {}
    }

    // ---------------------------------------------------------------- curator set (vault owners)

    /// @dev Always an addition while the vault has no curator.
    function scheduleCuratorChange(uint256 vSeed, uint256 who, bool add) external tracked(Act.ScheduleCuratorChange) {
        uint256 i = vSeed % managers.length;
        PactManager m = managers[i];
        if (m.activeCuratorCount() == 0) add = true;
        address c = add ? _pickInactive(m, who) : _pickCurator(m, who);
        address owner = m.owner();
        vm.prank(owner);
        try m.scheduleCuratorChange(c, add) {
            _ok();
            if (i == SEAT) seatScheduleSucceeded++;
        } catch {}
    }

    /// @dev Warps to the change's eta one time in two. Called by an LP: execution is permissionless.
    function executeCuratorChange(uint256 vSeed, uint256 idSeed, uint256 warpSeed)
        external
        tracked(Act.ExecuteCuratorChange)
    {
        PactManager m = managers[vSeed % managers.length];
        if (m.changeCount() == 0) return;
        uint256 id = _pickChange(m, idSeed);
        PactManager.CuratorChange memory ch = m.getChange(id);
        if (warpSeed % 2 == 0) _warpTo(ch.eta);
        (uint256 carried, uint256 since) = ch.add ? _carried(m, ch.curator) : (0, 0);
        vm.prank(lps[(warpSeed >> 8) % lps.length]);
        try m.executeCuratorChange(id) {
            _ok();
            if (ch.add) _checkCarried(m, ch.curator, carried, since);
        } catch {}
    }

    function cancelCuratorChange(uint256 vSeed, uint256 idSeed) external tracked(Act.CancelCuratorChange) {
        PactManager m = managers[vSeed % managers.length];
        if (m.changeCount() == 0) return;
        uint256 id = _pickChange(m, idSeed);
        address owner = m.owner();
        vm.prank(owner);
        try m.cancelCuratorChange(id) {
            _ok();
        } catch {}
    }

    function removeSuspendedCurator(uint256 vSeed, uint256 who) external tracked(Act.RemoveSuspendedCurator) {
        PactManager m = managers[vSeed % managers.length];
        address c = _scan(m, who, 3);
        if (c == address(0)) c = _pickCurator(m, who);
        address owner = m.owner();
        vm.prank(owner);
        try m.removeSuspendedCurator(c) {
            _ok();
        } catch {}
    }

    // ---------------------------------------------------------------- pool slots

    /// @dev Fills the pool's remaining vault slots with fresh, empty vaults.
    function createVault(uint256 creatorSeed, uint256 curatorSeed, uint256 kSeed) external tracked(Act.CreateVault) {
        address creator = lps[creatorSeed % lps.length];
        (int24 lo, int24 hi) = _rangeAround(kSeed, 2 + kSeed % 19);
        PactFactory.CreateParams memory p = _createParams(curators[curatorSeed % curators.length], lo, hi);
        vm.prank(creator);
        try factory.createVault(p) returns (address v, address) {
            _ok();
            extraVaults.push(v);
        } catch {}
    }

    /// @dev Waits out PRUNE_AFTER one time in four.
    function pruneVault(uint256 xSeed, uint256 warpSeed) external tracked(Act.PruneVault) {
        if (extraVaults.length == 0) return;
        uint256 j = xSeed % extraVaults.length;
        address v = extraVaults[j];
        if (warpSeed % 4 == 0) {
            _warpTo(factory.vaultAt(factory.indexOf(v) - 1).createdAt + factory.PRUNE_AFTER());
        }
        try factory.pruneVault(v) {
            _ok();
            prunedVaults.push(v);
            extraVaults[j] = extraVaults[extraVaults.length - 1];
            extraVaults.pop();
        } catch {}
    }

    // ---------------------------------------------------------------- views for the invariants

    function allPrunedVaults() external view returns (address[] memory) {
        return prunedVaults;
    }

    function printSummary() external view {
        string[N_ACTS] memory names = [
            string("deposit"),
            "depositWithMinShares",
            "withdraw",
            "exitVault",
            "swap",
            "warp",
            "rebalance",
            "propose",
            "approve",
            "execute",
            "cancel",
            "postBond",
            "requestBondWithdrawal",
            "executeBondWithdrawal",
            "slash",
            "buySeat",
            "setSeatPrice",
            "settleSeatTax",
            "scheduleCuratorChange",
            "executeCuratorChange",
            "cancelCuratorChange",
            "removeSuspendedCurator",
            "collectFees",
            "outsideLiquidity",
            "createVault",
            "pruneVault",
            "claimPerformanceFee"
        ];
        console.log("rebalances that swapped:", swappedRebalances);
        console.log("performance fees paid:", feesPaid);
        console.log("successful calls per action in this run:");
        for (uint256 i; i < N_ACTS; ++i) {
            console.log(string.concat("  ", names[i]), ok[i]);
        }
    }

    // ---------------------------------------------------------------- internals

    function _proposerGone(PactManager m, uint256 id) internal view returns (bool) {
        PactManager.Curator memory pc = m.curatorInfo(m.getProposal(id).proposer);
        return !pc.active || pc.suspended;
    }

    function _underApproved(PactManager m, uint256 id) internal view returns (bool) {
        (uint256 have, uint256 need) = m.approvalStatus(id);
        return have < need;
    }

    /// @dev Whether `m`'s price guard would refuse a rebalance right now.
    function _guardObjects(PactManager m) internal view returns (bool) {
        (bool guarded, uint256 dev) = m.oracleDeviationBps();
        return guarded && dev > m.config().maxOracleDeviationBps;
    }

    function _prices() internal view returns (uint160 startOfBlock, uint160 current) {
        startOfBlock = hook.getStartOfBlockPrice(poolId);
        (current,,,) = manager.getSlot0(poolId);
    }

    /// @dev After a successful rebalance: the share of the vault's value in its position lies between the mandate's
    ///      minimum (while the vault has LPs) and its cap, and a swap the rebalance made left the price within
    ///      `maxSwapSlippageBps` of the start-of-block price. 1 bps of tolerance for rounding, and the cap is not
    ///      judged on dust (a 25-wei vault is 4% over a cap by one wei).
    function _checkFunding(PactVault v, uint160 startOfBlock, uint160 pre) internal {
        (uint160 sqrtP,,,) = manager.getSlot0(poolId);
        uint256 priceX96 = uint256(sqrtP) * uint256(sqrtP) >> 96;
        (uint256 t0, uint256 t1) = v.totalAmounts();
        uint256 total = t0 * priceX96 / (1 << 96) + t1;
        if (total != 0) {
            uint256 idle = v.idle0() * priceX96 / (1 << 96) + v.idle1();
            uint256 deployedBps = (total - idle) * 10_000 / total;
            if (v.totalSupply() > v.MIN_SHARES() && deployedBps + 1 < v.minDeployedBps()) deploymentBelowMin++;
            // Rounding can put a few wei over the cap; only a vault worth more than dust can show it in bps.
            if (total > 1e9 && deployedBps > uint256(v.maxExposureBps()) + 1) deploymentAboveCap++;
        }
        if (sqrtP != pre) {
            swappedRebalances++;
            uint256 b = v.maxSwapSlippageBps();
            if (b == 0) {
                swapBeyondLimit++;
            } else {
                uint256 ratio = uint256(sqrtP) * uint256(sqrtP) / startOfBlock * 10_000 / startOfBlock;
                if (ratio + b + 1 < 10_000 || ratio > 10_000 + b + 1) swapBeyondLimit++;
            }
        }
    }

    function _ok() internal {
        ok[uint256(_current)]++;
    }

    function _warpTo(uint256 t) internal {
        if (t <= vm.getBlockTimestamp()) return;
        vm.warp(t);
        vm.roll(vm.getBlockNumber() + 1);
    }

    /// @dev Usually moves to a fresh block (no in-block price move to deviate from) and past the rebalance interval.
    function _prepareRebalance(PactVault v, uint256 seed) internal {
        if (seed % 4 != 0) vm.roll(vm.getBlockNumber() + 1);
        uint256 last = v.lastRebalance();
        if (last != 0 && (seed >> 2) % 4 != 0) _warpTo(last + v.minRebalanceInterval());
    }

    /// @dev A deposit into the seat-market vault pays the accrued seat tax in first, so it prices its shares with it.
    function _checkSeatTaxSettled(PactVault v) internal {
        if (v == vaults[SEAT] && managers[SEAT].seatTaxOwed() != 0) depositBeforeSeatTax++;
    }

    function _quote(PactVault v, address lp, uint256 m0, uint256 m1) internal returns (uint256 shares) {
        uint256 snap = vm.snapshotState();
        vm.prank(lp);
        try v.deposit(m0, m1) returns (uint256 s, uint256, uint256) {
            shares = s;
        } catch {}
        vm.revertToStateAndDelete(snap);
    }

    function _tick() internal view returns (int24 t) {
        (, t,,) = manager.getSlot0(poolId);
    }

    function _inRange(int24 lo, int24 hi) internal view returns (bool) {
        int24 t = _tick();
        return t >= lo && t < hi;
    }

    /// @dev `w` tick spacings (1..22; the mandate allows 2..20) containing the current tick, `k` spacings below it.
    function _rangeAround(uint256 kSeed, uint256 wSeed) internal view returns (int24 lo, int24 hi) {
        uint256 w = _bound(wSeed, 1, 22);
        uint256 k = _bound(kSeed, 0, w - 1);
        int24 t = _tick();
        int24 floor = t / 60 * 60;
        if (t < 0 && floor != t) floor -= 60;
        lo = floor - int24(int256(k)) * 60;
        hi = lo + int24(int256(w)) * 60;
    }

    function _seatPrice(uint256 seed) internal pure returns (uint256) {
        uint256 mode = seed % 16;
        if (mode == 0) return uint256(type(uint128).max) + 1 + (seed >> 8) % 1e18;
        if (mode == 1) return type(uint128).max;
        if (mode == 2) return 0;
        return _bound(seed >> 8, 1e18, 1000e18);
    }

    function _active(PactManager m) internal view returns (address[] memory a) {
        address[] memory list = m.curatorList();
        uint256 n;
        for (uint256 i; i < list.length; ++i) {
            if (m.curatorInfo(list[i]).active) ++n;
        }
        a = new address[](n);
        n = 0;
        for (uint256 i; i < list.length; ++i) {
            if (m.curatorInfo(list[i]).active) a[n++] = list[i];
        }
    }

    /// @dev An active curator seven times in eight, otherwise any registered curator.
    function _pickCurator(PactManager m, uint256 seed) internal view returns (address) {
        address[] memory a = _active(m);
        if (a.length == 0 || seed % 8 == 0) return curators[(seed >> 8) % curators.length];
        return a[(seed >> 8) % a.length];
    }

    function _pickInactive(PactManager m, uint256 seed) internal view returns (address) {
        for (uint256 k; k < curators.length; ++k) {
            address c = curators[(seed % curators.length + k) % curators.length];
            if (!m.curatorInfo(c).active) return c;
        }
        return curators[seed % curators.length];
    }

    /// @dev Collaborative: an active curator who is not the proposer and has not approved yet, seven times in eight.
    function _pickApprover(PactManager m, uint256 id, address proposer, uint256 seed) internal view returns (address) {
        if (seed % 8 == 0) return m.owner();
        address[] memory a = _active(m);
        for (uint256 k; k < a.length; ++k) {
            address c = a[(seed % a.length + k) % a.length];
            if (c != proposer && !m.hasApproved(id, c)) return c;
        }
        return a.length == 0 ? m.owner() : a[seed % a.length];
    }

    /// @dev mode 0: any listed curator; 1: slashable now; 2: has a pending bond withdrawal; 3: active and suspended.
    ///      address(0) if none matches.
    function _scan(PactManager m, uint256 seed, uint256 mode) internal view returns (address) {
        address[] memory list = m.curatorList();
        for (uint256 k; k < list.length; ++k) {
            address c = list[(seed % list.length + k) % list.length];
            if (mode == 0) return c;
            if (mode == 1 && m.isSlashable(c)) return c;
            PactManager.Curator memory info = m.curatorInfo(c);
            if (mode == 2 && info.pendingBondWithdrawal != 0) return c;
            if (mode == 3 && info.active && info.suspended) return c;
        }
        return address(0);
    }

    /// @dev One of the eight most recent proposals, preferring one still pending, unexpired and in the current epoch
    ///      (with enough approvals if `approved`).
    function _pickProposal(PactManager m, uint256 seed, bool approved) internal view returns (uint256 id) {
        uint256 n = m.proposalCount();
        uint256 span = n < 8 ? n : 8;
        for (uint256 k; k < span; ++k) {
            id = n - 1 - (seed % span + k) % span;
            if (!_open(m, id)) continue;
            if (!approved) return id;
            (uint256 have, uint256 need) = m.approvalStatus(id);
            if (have >= need) return id;
        }
        return n - 1 - seed % span;
    }

    function _open(PactManager m, uint256 id) internal view returns (bool) {
        PactManager.Proposal memory p = m.getProposal(id);
        return p.status == PactManager.Status.Pending && vm.getBlockTimestamp() <= p.deadline
            && p.epoch == m.vault().rebalanceCount();
    }

    /// @dev The Approval or Collaborative vault picked by `seed`, or the other one if only it has a pending proposal
    ///      (with enough approvals if `approved`).
    function _proposalVault(uint256 seed, bool approved) internal view returns (uint256) {
        for (uint256 k; k < 2; ++k) {
            uint256 i = APPROVAL + (seed % 2 + k) % 2;
            PactManager m = managers[i];
            if (m.proposalCount() == 0) continue;
            uint256 id = _pickProposal(m, 0, approved);
            if (!_open(m, id)) continue;
            (uint256 have, uint256 need) = m.approvalStatus(id);
            if (!approved || have >= need) return i;
        }
        return APPROVAL + seed % 2;
    }

    function _pickHolder(PactVault v, uint256 seed) internal view returns (address) {
        for (uint256 k; k < lps.length; ++k) {
            address lp = lps[(seed % lps.length + k) % lps.length];
            if (v.balanceOf(lp) != 0) return lp;
        }
        return address(0);
    }

    /// @dev One of the eight most recent curator changes, preferring one not done yet.
    function _pickChange(PactManager m, uint256 seed) internal view returns (uint256 id) {
        uint256 n = m.changeCount();
        uint256 span = n < 8 ? n : 8;
        for (uint256 k; k < span; ++k) {
            id = n - 1 - (seed % span + k) % span;
            if (!m.getChange(id).done) return id;
        }
        return n - 1 - seed % span;
    }

    /// @dev Time a former, unsuspended curator already spent in the current out-of-range episode before leaving.
    function _carried(PactManager m, address c) internal view returns (uint256 elapsed, uint256 since) {
        PactManager.Curator memory info = m.curatorInfo(c);
        since = hook.outOfRangeSince(address(m.vault()));
        if (!info.listed || info.active || info.suspended || since == 0) return (0, since);
        uint256 start = _max(_max(since, info.activatedAt), info.lastActionAt);
        if (info.removedAt > start) elapsed = info.removedAt - start;
    }

    /// @dev A curator who came back during the same episode must not have a shorter window than when they left.
    function _checkCarried(PactManager m, address c, uint256 elapsed, uint256 since) internal {
        if (elapsed == 0) return;
        PactManager.Curator memory info = m.curatorInfo(c);
        if (!info.active || hook.outOfRangeSince(address(m.vault())) != since) return;
        uint256 start = _max(_max(since, info.activatedAt), info.lastActionAt);
        if (vm.getBlockTimestamp() < start + elapsed) carriedTimeLost++;
    }

    function _createParams(address c, int24 lo, int24 hi) internal view returns (PactFactory.CreateParams memory) {
        PactVault v = vaults[AUTONOMOUS];
        address[] memory cs = new address[](1);
        cs[0] = c;
        return PactFactory.CreateParams({
            key: key,
            minWidthTicks: v.minWidthTicks(),
            maxWidthTicks: v.maxWidthTicks(),
            minRebalanceInterval: v.minRebalanceInterval(),
            maxPriceDeviationBps: v.maxPriceDeviationBps(),
            maxOutOfRangeDuration: v.maxOutOfRangeDuration(),
            maxSwapSlippageBps: v.maxSwapSlippageBps(),
            minDeployedBps: v.minDeployedBps(),
            maxExposureBps: v.maxExposureBps(),
            initialTickLower: lo,
            initialTickUpper: hi,
            management: managers[AUTONOMOUS].config(),
            curators: cs,
            name: "Extra",
            symbol: "XTRA"
        });
    }

    function _positions() internal view returns (uint128[] memory l) {
        l = new uint128[](vaults.length + 1);
        for (uint256 i; i < vaults.length; ++i) {
            l[i] = vaults[i].positionLiquidity();
        }
        l[vaults.length] = other.positionLiquidity();
    }

    function _snapAll() internal view returns (Snap[] memory s) {
        s = new Snap[](vaults.length);
        for (uint256 i; i < vaults.length; ++i) {
            PactVault v = vaults[i];
            s[i] = Snap(v.totalSupply(), v.positionLiquidity(), v.idle0(), v.idle1(), v.rebalanceCount());
        }
    }

    /// @dev Per share, position liquidity and idle balances only move through a rebalance. Deposits round up,
    ///      withdrawals round down, and fees, slashes and seat tax only add, so existing holders never lose a unit.
    function _checkShareValue(Snap[] memory b) internal {
        for (uint256 i; i < vaults.length; ++i) {
            PactVault v = vaults[i];
            if (b[i].supply == 0 || v.rebalanceCount() != b[i].rebalances) continue;
            uint256 s = v.totalSupply();
            if (
                v.positionLiquidity() * b[i].supply < b[i].liquidity * s || v.idle0() * b[i].supply < b[i].idle0 * s
                    || v.idle1() * b[i].supply < b[i].idle1 * s
            ) {
                shareValueDrops++;
                lastDropAction = _current;
            }
        }
    }

    function _max(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a : b;
    }
}

/// @notice Stateful invariants over a pool holding an Autonomous vault, a seat-market vault, an Approval vault, a
///         Collaborative vault, an untouched vault that proves isolation, and vaults created and pruned on the way.
contract PactInvariantsTest is PactBase {
    /// @dev Storage slot of PactManager._liableFormer (`forge inspect PactManager storage-layout`).
    uint256 constant LIABLE_FORMER_SLOT = 11;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint16 constant SEAT_TAX = 100; // 1% of the seat price per day

    address carol = makeAddr("carol");
    address dave = makeAddr("dave");
    address curator4 = makeAddr("curator4");
    /// @dev Owner of the seat-market, Approval and Collaborative vaults, and a registered curator too: it may join the
    ///      Collaborative vault and buy the seat, but must never curate the Approval vault.
    address boss = makeAddr("boss");

    Handler handler;
    PactVault[] vs;
    PactManager[] ms;
    address[] lps;
    address[] cs;

    /// @dev A vault in the same pool that the handler never touches: proves isolation.
    MockAggregator oracle;
    PactVault other;
    PactManager otherManager;
    uint128 otherLiquidity;
    uint256 otherIdle0;
    uint256 otherIdle1;

    function setUp() public override {
        super.setUp();
        address[4] memory l = [alice, bob, carol, dave];
        for (uint256 i; i < l.length; ++i) {
            lps.push(l[i]);
        }
        address[5] memory c = [curator, curator2, curator3, curator4, boss];
        for (uint256 i; i < c.length; ++i) {
            cs.push(c[i]);
        }
        for (uint256 i = 3; i < cs.length; ++i) {
            vm.prank(cs[i]);
            registry.register(string.concat("Curator ", vm.toString(i + 1)), "ipfs://profile");
        }
        address[3] memory newcomers = [carol, dave, boss];
        for (uint256 i; i < newcomers.length; ++i) {
            MockERC20(Currency.unwrap(currency0)).transfer(newcomers[i], USER_FUNDS);
            MockERC20(Currency.unwrap(currency1)).transfer(newcomers[i], USER_FUNDS);
        }
        MockERC20(Currency.unwrap(currency0)).transfer(curator4, USER_FUNDS);
        MockERC20(Currency.unwrap(currency1)).transfer(curator4, USER_FUNDS);

        _createVaults();
        _approveAll();
        uint256[] memory bonds = _bondAndDeposit();

        (other, otherManager) = _createVault(key, _config(PactManager.Mode.Autonomous, 0), _one(curator2));
        _postBond(otherManager, curator2, MIN_BOND);
        vm.prank(bob);
        other.deposit(50e18, 50e18);
        otherLiquidity = other.positionLiquidity();
        (otherIdle0, otherIdle1) = (other.idle0(), other.idle1());

        // Outside liquidity, so swaps move the price gradually and earn the vaults fees.
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-6000, 6000, 1e21, 0), ZERO_BYTES);

        handler = new Handler(
            Handler.Setup({
                hook: hook,
                factory: factory,
                manager: manager,
                swapRouter: swapRouter,
                lpRouter: modifyLiquidityRouter,
                key: key,
                vaults: vs,
                managers: ms,
                initialBonds: bonds,
                lps: lps,
                curators: cs,
                reporter: reporter,
                other: other
            })
        );
        handler.setOracle(oracle);
        MockERC20(Currency.unwrap(currency0)).transfer(address(handler), 1e27);
        MockERC20(Currency.unwrap(currency1)).transfer(address(handler), 1e27);
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: _selectors()}));
    }

    function _createVaults() internal {
        PactManager.Config memory seatCfg = _config(PactManager.Mode.Autonomous, 0);
        seatCfg.seatTaxBpsPerDay = SEAT_TAX;
        PactManager.Config memory approvalCfg = _config(PactManager.Mode.Approval, 0);
        approvalCfg.proposalTtl = 2 days;
        PactManager.Config memory collabCfg = _config(PactManager.Mode.Collaborative, 2);
        collabCfg.proposalTtl = 2 days;
        collabCfg.bondIsCurrency0 = false;
        // The seat-market, Approval and Collaborative vaults charge a 10% performance fee.
        (seatCfg.performanceFeeBps, approvalCfg.performanceFeeBps, collabCfg.performanceFeeBps) = (1000, 1000, 1000);
        // The seat-market and Collaborative vaults are guarded by a price feed fixed at the starting 1:1 price.
        oracle = new MockAggregator(8, 1e8);
        (seatCfg.priceFeed, seatCfg.maxOracleDeviationBps) = (address(oracle), 300);
        (collabCfg.priceFeed, collabCfg.maxOracleDeviationBps) = (address(oracle), 300);
        // A performance fee needs the guard, so the Approval vault has it too, with a wider limit.
        (approvalCfg.priceFeed, approvalCfg.maxOracleDeviationBps) = (address(oracle), 1000);

        vs.push(vault);
        ms.push(pact);
        // The seat-market and Collaborative vaults fund their rebalances with a swap, under a deployment minimum and
        // an exposure cap; the Autonomous and Approval vaults keep the no-swap rules.
        _createAsBoss(seatCfg, _one(curator2), true);
        _createAsBoss(approvalCfg, _one(curator3), false);
        _createAsBoss(collabCfg, _three(curator, curator2, curator4), true);
    }

    function _createAsBoss(PactManager.Config memory cfg, address[] memory curators, bool funded) internal {
        PactFactory.CreateParams memory p = _params(key, cfg, curators);
        if (funded) (p.maxSwapSlippageBps, p.minDeployedBps, p.maxExposureBps) = (200, 5000, 9000);
        vm.prank(boss);
        (address va, address ma) = factory.createVault(p);
        vs.push(PactVault(va));
        ms.push(PactManager(ma));
    }

    function _approveAll() internal {
        for (uint256 i; i < vs.length; ++i) {
            for (uint256 j; j < lps.length; ++j) {
                _approve(lps[j], address(vs[i]));
            }
            for (uint256 j; j < cs.length; ++j) {
                _approve(cs[j], address(ms[i]));
            }
        }
    }

    function _approve(address who, address spender) internal {
        vm.startPrank(who);
        MockERC20(Currency.unwrap(currency0)).approve(spender, type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(spender, type(uint256).max);
        vm.stopPrank();
    }

    function _bondAndDeposit() internal returns (uint256[] memory bonds) {
        bonds = new uint256[](4);
        _postBond(ms[0], curator, 30e18);
        _postBond(ms[1], curator2, 50e18);
        _postBond(ms[2], curator3, 30e18);
        _postBond(ms[3], curator, 30e18);
        _postBond(ms[3], curator2, 30e18);
        _postBond(ms[3], curator4, 30e18);
        (bonds[0], bonds[1], bonds[2], bonds[3]) = (30e18, 50e18, 30e18, 90e18);
        for (uint256 i; i < vs.length; ++i) {
            vm.prank(lps[i]);
            vs[i].deposit(100e18, 100e18);
        }
    }

    /// @dev Each action listed as often as its weight: the fuzzer picks selectors uniformly. The proposal flow, the LP
    ///      actions and the steps that follow a slash (slash, removeSuspendedCurator, executeCuratorChange) get more
    ///      weight so multi-step sequences complete within a run.
    function _selectors() internal pure returns (bytes4[] memory s) {
        bytes4[27] memory sel = [
            Handler.deposit.selector,
            Handler.depositWithMinShares.selector,
            Handler.withdraw.selector,
            Handler.exitVault.selector,
            Handler.swap.selector,
            Handler.warp.selector,
            Handler.rebalance.selector,
            Handler.propose.selector,
            Handler.approve.selector,
            Handler.execute.selector,
            Handler.cancel.selector,
            Handler.postBond.selector,
            Handler.requestBondWithdrawal.selector,
            Handler.executeBondWithdrawal.selector,
            Handler.slash.selector,
            Handler.buySeat.selector,
            Handler.setSeatPrice.selector,
            Handler.settleSeatTax.selector,
            Handler.scheduleCuratorChange.selector,
            Handler.executeCuratorChange.selector,
            Handler.cancelCuratorChange.selector,
            Handler.removeSuspendedCurator.selector,
            Handler.collectFees.selector,
            Handler.outsideLiquidity.selector,
            Handler.createVault.selector,
            Handler.pruneVault.selector,
            Handler.claimPerformanceFee.selector
        ];
        uint8[27] memory weight = [3, 2, 3, 1, 3, 2, 2, 3, 4, 3, 1, 2, 1, 1, 2, 2, 1, 1, 1, 2, 1, 2, 1, 1, 1, 1, 3];
        uint256 n;
        for (uint256 i; i < sel.length; ++i) {
            n += weight[i];
        }
        s = new bytes4[](n);
        n = 0;
        for (uint256 i; i < sel.length; ++i) {
            for (uint256 j; j < weight[i]; ++j) {
                s[n++] = sel[i];
            }
        }
    }

    /// @dev Shows which actions the run reached. Counters reset with every run, so this is the last run's tally.
    function afterInvariant() external view {
        handler.printSummary();
    }

    // ---------------------------------------------------------------- bonds

    /// @notice Every manager holds exactly the bonds it records: at least their sum, and nothing stranded beyond it.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_bondsAreBacked() public view {
        PactManager[] memory all = _allManagers();
        for (uint256 i; i < all.length; ++i) {
            PactManager m = all[i];
            address[] memory list = m.curatorList();
            uint256 sum;
            for (uint256 j; j < list.length; ++j) {
                sum += m.curatorInfo(list[j]).bond;
            }
            uint256 held = m.bondToken().balanceOf(address(m));
            assertGe(held, sum, "bonds not backed");
            assertEq(held, sum, "bond token stranded in the manager");
        }
    }

    /// @notice The curators never take out of a manager more bond than was put in, so there is no path to LP funds.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_curatorCannotExtractLPFunds() public view {
        for (uint256 i; i < ms.length; ++i) {
            assertLe(handler.bondOut(address(ms[i])), handler.bondIn(address(ms[i])));
        }
    }

    /// @notice A pending bond withdrawal of a curator who left unlocks no earlier than the full delay after leaving.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_removalRestartsBondDelay() public view {
        for (uint256 i; i < ms.length; ++i) {
            PactManager m = ms[i];
            address[] memory list = m.curatorList();
            for (uint256 j; j < list.length; ++j) {
                PactManager.Curator memory c = m.curatorInfo(list[j]);
                if (c.active || c.pendingBondWithdrawal == 0) continue;
                assertGe(c.bondUnlockAt, c.removedAt + m.BOND_WITHDRAWAL_DELAY(), "withdrawal unlocks too early");
            }
        }
        assertEq(handler.bondReleasedEarly(), 0, "bond paid out before its unlock time");
    }

    // ---------------------------------------------------------------- curator set

    /// @notice The active set matches the curator records, stays within MAX_CURATORS, and an Autonomous vault (seat
    ///         market or not) has at most one curator; the seat holder is that curator.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_activeCuratorCount() public view {
        for (uint256 i; i < ms.length; ++i) {
            PactManager m = ms[i];
            address[] memory list = m.curatorList();
            uint256 n;
            address last;
            for (uint256 j; j < list.length; ++j) {
                if (m.curatorInfo(list[j]).active) {
                    ++n;
                    last = list[j];
                }
            }
            assertEq(m.activeCuratorCount(), n, "active count out of sync");
            assertLe(n, m.MAX_CURATORS());
            if (m.mode() == PactManager.Mode.Autonomous) assertLe(n, 1, "Autonomous vault with several curators");
            if (m.config().seatTaxBpsPerDay > 0) assertEq(m.seatHolder(), last, "seat holder is not the curator");
        }
    }

    /// @notice In Approval mode the owner never curates: nobody could approve the owner's proposals.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_ownerNeverCuratesApprovalVault() public view {
        PactManager m = ms[handler.APPROVAL()];
        assertFalse(m.curatorInfo(m.owner()).active);
    }

    /// @notice In a seat-market vault only buySeat changes the curator: owner-scheduled changes never go through.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_seatChangesOnlyThroughMarket() public view {
        assertEq(handler.seatScheduleSucceeded(), 0);
        assertEq(ms[handler.SEAT()].changeCount(), 0);
    }

    /// @notice A curator who leaves and comes back during the same out-of-range episode keeps the time already spent.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_returningCuratorKeepsTime() public view {
        assertEq(handler.carriedTimeLost(), 0);
    }

    // ---------------------------------------------------------------- proposals and acting

    /// @notice Suspended curators never rebalance, propose or approve; proposals of curators who left or were suspended
    ///         never get approved or executed; nothing executes without enough approvals.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_noRebalanceWhileSuspended() public view {
        assertEq(handler.actedWhileSuspended(), 0);
        assertEq(handler.executedWithoutApprovals(), 0);
    }

    /// @notice Only curators past their out-of-range allowance get slashed.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_onlyNegligentCuratorsAreSlashed() public view {
        assertEq(handler.slashedWhileNotNegligent(), 0);
    }

    /// @notice Only the vault owner cancels proposals.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_onlyOwnerCancels() public view {
        assertEq(handler.nonOwnerCancels(), 0);
    }

    /// @notice A Collaborative curator's approval needs a range that contains the price at that moment.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_collaborativeApprovalsNeedLiveRange() public view {
        assertEq(handler.approvedOutOfRange(), 0);
    }

    /// @notice Each curator has at most one pending proposal, and it is their latest.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_onePendingProposalPerCurator() public view {
        for (uint256 i = handler.APPROVAL(); i <= handler.COLLABORATIVE(); ++i) {
            PactManager m = ms[i];
            uint256 n = m.proposalCount();
            address[] memory list = m.curatorList();
            for (uint256 j; j < list.length; ++j) {
                uint256 pending;
                for (uint256 id; id < n; ++id) {
                    PactManager.Proposal memory p = m.getProposal(id);
                    if (p.proposer != list[j] || p.status != PactManager.Status.Pending) continue;
                    ++pending;
                    assertEq(m.latestProposalOf(list[j]), id + 1, "pending proposal is not the latest");
                }
                assertLe(pending, 1);
            }
        }
    }

    // ---------------------------------------------------------------- deposits

    /// @notice Deposits are never open while an active curator is suspended, under-bonded (net of seat tax owed) or
    ///         slashable, while the last curator who left liable is still slashable, without curators, or once the
    ///         vault was pruned from the hook.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_depositsClosedWhenUnsafe() public view {
        for (uint256 i; i < ms.length; ++i) {
            PactManager m = ms[i];
            if (!m.depositsOpen()) continue;
            assertGt(m.activeCuratorCount(), 0, "open without curators");
            address liable = address(uint160(uint256(vm.load(address(m), bytes32(LIABLE_FORMER_SLOT)))));
            if (liable != address(0)) assertFalse(m.isSlashable(liable), "open while a former curator is liable");
            address[] memory list = m.curatorList();
            for (uint256 j; j < list.length; ++j) {
                PactManager.Curator memory c = m.curatorInfo(list[j]);
                if (!c.active) continue;
                assertFalse(c.suspended, "open with a suspended curator");
                assertFalse(m.isSlashable(list[j]), "open with a slashable curator");
                uint256 owed = list[j] == m.seatHolder() ? m.seatTaxOwed() : 0;
                assertGe(c.bond - owed, m.config().minBond, "open with an under-bonded curator");
            }
        }
        address[] memory pruned = handler.allPrunedVaults();
        for (uint256 i; i < pruned.length; ++i) {
            assertFalse(PactManager(PactVault(pruned[i]).manager()).depositsOpen(), "open after pruning");
        }
    }

    /// @notice minShares is honoured: a deposit asking for one share more than it would mint reverts.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_minSharesHonoured() public view {
        assertEq(handler.minSharesIgnored(), 0);
    }

    /// @notice A deposit into the seat-market vault leaves no seat tax accrued: it was paid in before pricing.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_depositsPaySeatTaxFirst() public view {
        assertEq(handler.depositBeforeSeatTax(), 0);
    }

    // ---------------------------------------------------------------- seat market

    /// @notice Seat tax owed never exceeds the holder's bond and is zero without LPs; prices stay within bounds; a
    ///         suspended holder's seat, and a seat left unbonded past the grace period, are free.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_seatMarket() public view {
        PactManager m = ms[handler.SEAT()];
        address holder = m.seatHolder();
        uint256 owed = m.seatTaxOwed();
        uint256 price = m.currentSeatPrice();
        assertLe(m.seatPrice(), m.MAX_SEAT_PRICE(), "seat price above max");
        assertEq(handler.seatPriceAboveMax(), 0, "seat priced above max");
        if (!vs[handler.SEAT()].hasLPs()) assertEq(owed, 0, "tax owed without LPs");
        if (holder == address(0)) {
            assertEq(owed, 0);
            assertEq(price, 0);
            return;
        }
        PactManager.Curator memory c = m.curatorInfo(holder);
        assertLe(owed, c.bond, "tax owed above the holder's bond");
        assertTrue(price == 0 || price == m.seatPrice(), "seat sells at another price");
        if (c.suspended) assertEq(price, 0, "suspended holder's seat not free");
        if (c.bond == 0 && vm.getBlockTimestamp() >= c.activatedAt + m.SEAT_BOND_GRACE()) {
            assertEq(price, 0, "unbonded seat not free after the grace period");
        }
    }

    // ---------------------------------------------------------------- LP funds

    /// @notice Every LP can always withdraw everything, whatever the manager's state, leaving only the dead shares.
    ///         Curators paid performance-fee shares are LPs too, and leave with them.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_everyLPCanExitFully() public {
        uint256 snap = vm.snapshotState();
        PactVault[] memory all = _allVaults();
        address[] memory holders = new address[](lps.length + cs.length);
        for (uint256 j; j < lps.length; ++j) {
            holders[j] = lps[j];
        }
        for (uint256 j; j < cs.length; ++j) {
            holders[lps.length + j] = cs[j];
        }
        for (uint256 i; i < all.length; ++i) {
            PactVault v = all[i];
            for (uint256 j; j < holders.length; ++j) {
                uint256 bal = v.balanceOf(holders[j]);
                if (bal == 0) continue;
                vm.prank(holders[j]);
                try v.withdraw(bal) {}
                catch {
                    assertTrue(false, "full withdrawal reverted");
                }
                assertEq(v.balanceOf(holders[j]), 0);
            }
            assertLe(v.totalSupply(), v.MIN_SHARES(), "LP shares left after a full exit");
            assertFalse(v.hasLPs());
            assertGe(_bal(currency0, address(v)), v.idle0());
            assertGe(_bal(currency1, address(v)), v.idle1());
        }
        vm.revertToStateAndDelete(snap);
    }

    /// @notice Withdrawals never revert, whatever the manager's state.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_withdrawAlwaysSucceeds() public view {
        assertFalse(handler.withdrawFailed());
    }

    /// @notice Per share, liquidity and idle balances never drop outside a rebalance: someone else's deposit or
    ///         withdrawal, fee collection, slashes and seat tax never cost the holders anything.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_shareValueNeverDropsFromOthers() public view {
        assertEq(handler.shareValueDrops(), 0, string.concat("action ", vm.toString(uint8(handler.lastDropAction()))));
    }

    /// @notice Shares are only held by the LPs, the curators (performance-fee shares) and the dead address, which
    ///         holds exactly MIN_SHARES once minted. A curator only holds shares of a fee vault.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_shareSupplyAccounting() public view {
        PactVault[] memory all = _allVaults();
        for (uint256 i; i < all.length; ++i) {
            PactVault v = all[i];
            uint256 sum = v.balanceOf(DEAD);
            for (uint256 j; j < lps.length; ++j) {
                sum += v.balanceOf(lps[j]);
            }
            bool feeVault = PactManager(v.manager()).config().performanceFeeBps > 0;
            for (uint256 j; j < cs.length; ++j) {
                uint256 b = v.balanceOf(cs[j]);
                if (!feeVault) assertEq(b, 0, "curator holds shares of a vault without a fee");
                sum += b;
            }
            assertEq(v.totalSupply(), sum);
            if (v.totalSupply() > 0) assertEq(v.balanceOf(DEAD), v.MIN_SHARES());
        }
    }

    /// @notice The vaults hold their idle balances.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_solvent() public view {
        PactVault[] memory all = _allVaults();
        for (uint256 i; i < all.length; ++i) {
            assertGe(_bal(currency0, address(all[i])), all[i].idle0());
            assertGe(_bal(currency1, address(all[i])), all[i].idle1());
        }
    }

    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_outsideLPsCantTouchVaultPosition() public view {
        assertEq(handler.vaultPositionTouched(), 0);
    }

    /// @notice Nothing done to the other vaults (deposits, withdrawals, rebalances, slashes, curator changes) changes
    ///         an untouched vault's position or idle balances in the same pool.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_vaultsAreIsolated() public view {
        assertEq(other.positionLiquidity(), otherLiquidity);
        assertEq(other.idle0(), otherIdle0);
        assertEq(other.idle1(), otherIdle1);
    }

    // ---------------------------------------------------------------- registry and hook

    /// @notice The registry's count of active vaults per curator matches the managers of every vault the factory ever
    ///         created, pruned ones included.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_registryTracksMemberships() public view {
        PactFactory.VaultRecord[] memory all = factory.allVaults();
        for (uint256 i; i < cs.length; ++i) {
            uint256 n;
            for (uint256 j; j < all.length; ++j) {
                if (PactManager(all[j].manager).curatorInfo(cs[i]).active) ++n;
            }
            assertEq(registry.stats(cs[i]).activeVaults, n, "registry membership out of sync");
        }
    }

    /// @notice The hook tracks at most MAX_VAULTS_PER_POOL vaults per pool, each registered for this pool, with the
    ///         vault's own range and a clock that runs exactly while the price is outside that range.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_hookTracksVaults() public view {
        address[] memory list = hook.vaultsOf(poolId);
        assertLe(list.length, hook.MAX_VAULTS_PER_POOL(), "too many vaults in the pool");
        int24 tick = _tick();
        for (uint256 i; i < list.length; ++i) {
            PactVault v = PactVault(list[i]);
            assertEq(PoolId.unwrap(hook.poolOfVault(list[i])), PoolId.unwrap(poolId));
            (bool registered, int24 lo, int24 hi,,,) = hook.vaultState(list[i]);
            assertTrue(registered);
            (int24 vlo, int24 vhi) = v.activeRange();
            assertEq(lo, vlo, "hook range out of sync");
            assertEq(hi, vhi, "hook range out of sync");
            bool inRange = tick >= lo && tick < hi;
            assertEq(hook.outOfRangeSince(list[i]) == 0, inRange, "out-of-range clock out of sync");
        }
    }

    /// @notice Every successful rebalance puts between the mandate's minimum and its cap of the vault's value to work,
    ///         and a rebalance's own swap never moves the price further than the mandate allows from the start of
    ///         the block, whoever moved it earlier in that block.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_rebalanceFundingRules() public view {
        assertEq(handler.deploymentBelowMin(), 0, "rebalance deployed less than the minimum");
        assertEq(handler.deploymentAboveCap(), 0, "rebalance deployed more than the cap");
        assertEq(handler.swapBeyondLimit(), 0, "rebalance swap moved the price beyond its limit");
    }

    /// @notice No vault moves its position while its price guard objects (pool price too far from the feed).
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_noRebalanceAgainstOracle() public view {
        assertEq(handler.movedAgainstOracle(), 0, "rebalanced while the price guard objected");
    }

    /// @notice A performance fee is only paid on a gain over holding, is at most the vault's fee share of that gain,
    ///         never takes the LPs below the high-water mark, and is never paid while the Chainlink guard objects.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_performanceFeeBounded() public view {
        assertEq(handler.feeWithoutGain(), 0, "fee paid without a gain over holding");
        assertEq(handler.feeAboveShare(), 0, "fee above its share of the gain");
        assertEq(handler.feeBelowMark(), 0, "fee took the LPs below the mark");
        assertEq(handler.feeAgainstOracle(), 0, "fee paid while the price guard objected");
    }

    /// @notice Whatever was proposed or approved, a vault's range always satisfies its mandate.
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 400
    function invariant_rangesFollowMandate() public view {
        for (uint256 i; i < vs.length; ++i) {
            (int24 lo, int24 hi) = vs[i].activeRange();
            assertEq(lo % SPACING, 0);
            assertEq(hi % SPACING, 0);
            assertGe(hi - lo, MIN_WIDTH);
            assertLe(hi - lo, MAX_WIDTH);
        }
    }

    // ---------------------------------------------------------------- helpers

    function _allVaults() internal view returns (PactVault[] memory all) {
        all = new PactVault[](vs.length + 1);
        for (uint256 i; i < vs.length; ++i) {
            all[i] = vs[i];
        }
        all[vs.length] = other;
    }

    function _allManagers() internal view returns (PactManager[] memory all) {
        all = new PactManager[](ms.length + 1);
        for (uint256 i; i < ms.length; ++i) {
            all[i] = ms[i];
        }
        all[ms.length] = otherManager;
    }
}
