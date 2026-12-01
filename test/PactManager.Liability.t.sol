// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {PactBase} from "./utils/PactBase.sol";
import {PactVault} from "../src/PactVault.sol";
import {PactManager} from "../src/PactManager.sol";
import {CuratorRegistry} from "../src/CuratorRegistry.sol";

/// @notice Curator liability across tenures: a curator who leaves and comes back during an out-of-range episode keeps
///         the time they already spent in it, a slashed curator starts a new window when re-added, and the cost of
///         curator bookkeeping does not grow with the number of past seat holders or of vaults a curator has joined.
contract LiabilityTest is PactBase {
    /// @dev Above one cold storage read (warm or cold depends on how the suite is run), far below one extra holder.
    uint256 constant GAS_TOLERANCE = 5_000;

    PactVault sv;
    PactManager sm;
    uint16 constant TAX = 100; // 1% of the seat price per day
    uint256 constant BOND = 50e18;
    uint256 constant T0 = 10_000; // start of the out-of-range episode

    function setUp() public override {
        super.setUp();
        PactManager.Config memory cfg = _config(PactManager.Mode.Autonomous, 0);
        cfg.seatTaxBpsPerDay = TAX;
        (sv, sm) = _createVault(key, cfg, _one(curator));
        _postBond(sm, curator, BOND);
        vm.prank(alice);
        sv.deposit(100e18, 100e18);
    }

    function _buy(address who, uint256 newPrice, uint256 bond) internal {
        vm.prank(who);
        sm.buySeat(type(uint256).max, newPrice, bond);
    }

    /// @dev `curator` sells the seat to `curator2`, who prices it at 0, then buys it straight back.
    function _roundTrip() internal {
        _buy(curator2, 0, MIN_BOND);
        _buy(curator, 0, 0);
    }

    // ---------------------------------------------------------------- leaving and returning during an episode

    /// @notice A holder past the limit can't clear their liability by selling the seat to another address and buying
    ///         it back.
    function test_seatRoundTrip_afterLimit_keepsLiability() public {
        vm.warp(T0);
        _pushOutOfRangeDown();
        vm.warp(T0 + MAX_OOR + 10);
        assertTrue(sm.isSlashable(curator));

        _roundTrip();
        assertEq(sm.seatHolder(), curator);
        assertTrue(sm.isSlashable(curator), "liability survives the round trip");

        uint256 bondBefore = sm.curatorInfo(curator).bond;
        vm.prank(reporter);
        sm.slash(curator);
        assertEq(sm.curatorInfo(curator).bond, bondBefore - bondBefore * SLASH_BPS / 10_000);
        assertTrue(sm.curatorInfo(curator).suspended);
    }

    /// @notice Passing the seat away and back before the limit does not restart the holder's clock.
    function test_seatRoundTrip_beforeLimit_doesNotRestartClock() public {
        vm.warp(T0);
        _pushOutOfRangeDown();
        vm.warp(T0 + MAX_OOR - 100);
        _roundTrip();
        assertFalse(sm.isSlashable(curator));
        assertEq(sm.slashableIn(curator), 101, "the original deadline still applies");

        vm.warp(T0 + MAX_OOR + 1);
        assertTrue(sm.isSlashable(curator));
    }

    /// @notice The owner can't clear a curator's liability by removing and re-adding them during the episode.
    function test_ownerReAdd_duringEpisode_keepsLiability() public {
        (PactVault av, PactManager am) = _createVault(key, _config(PactManager.Mode.Approval, 0), _one(curator));
        _postBond(am, curator, 20e18);
        vm.prank(alice);
        av.deposit(100e18, 100e18);

        vm.warp(T0);
        _pushOutOfRangeDown();
        uint256 ch = am.scheduleCuratorChange(curator, false);
        vm.warp(T0 + CHANGE_DELAY); // CHANGE_DELAY (2 days) > MAX_OOR (1 day)
        am.executeCuratorChange(ch);
        assertTrue(am.isSlashable(curator));

        ch = am.scheduleCuratorChange(curator, true);
        vm.warp(T0 + 2 * CHANGE_DELAY);
        am.executeCuratorChange(ch);
        assertTrue(am.curatorInfo(curator).active);
        assertTrue(am.isSlashable(curator), "still liable after being re-added");
    }

    /// @notice A returning curator is charged only for their own time in the episode, not for the time someone else
    ///         held the seat.
    function test_returnDuringEpisode_onlyOwnTimeCounts() public {
        vm.warp(T0);
        _pushOutOfRangeDown();
        vm.warp(T0 + 1 hours);
        _buy(curator2, 0, MIN_BOND); // curator leaves an hour into the episode
        vm.warp(T0 + 1 hours + MAX_OOR + 1 hours);
        _buy(curator, 0, 0); // and comes back after curator2 has neglected it past the limit

        assertTrue(sm.isSlashable(curator2), "the holder in between is liable for their own tenure");
        assertFalse(sm.isSlashable(curator));
        assertEq(sm.slashableIn(curator), MAX_OOR - 1 hours + 1);
        vm.warp(vm.getBlockTimestamp() + MAX_OOR - 1 hours);
        assertFalse(sm.isSlashable(curator), "exactly at the limit");
        vm.warp(vm.getBlockTimestamp() + 1);
        assertTrue(sm.isSlashable(curator));
    }

    /// @notice A returning curator who first joined partway into the episode carries only the time since they joined.
    function test_returnDuringEpisode_joinedMidEpisode_carriesOnlyOwnTenure() public {
        vm.warp(T0);
        _pushOutOfRangeDown();
        vm.warp(T0 + 1 hours);
        _buy(curator2, 0, MIN_BOND); // joins an hour into the episode
        vm.warp(T0 + 3 hours);
        _buy(curator, 0, 0); // leaves two hours later
        vm.warp(T0 + 5 hours);
        _buy(curator2, 0, 0); // and comes back

        assertEq(sm.slashableIn(curator2), MAX_OOR - 2 hours + 1);
    }

    /// @notice A returning curator who acted during the episode carries only the time since their last action.
    function test_ownerReAdd_duringEpisode_carriesTimeSinceLastAction() public {
        (PactVault av, PactManager am) = _createVault(key, _config(PactManager.Mode.Approval, 0), _one(curator));
        _postBond(am, curator, 20e18);
        vm.prank(alice);
        av.deposit(100e18, 100e18);

        vm.warp(T0);
        uint256 ch = am.scheduleCuratorChange(curator, false);
        vm.warp(T0 + 36 hours);
        _pushOutOfRangeDown();
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(T0 + 42 hours);
        vm.prank(curator);
        am.propose(-900, -300);
        vm.warp(T0 + CHANGE_DELAY); // removed six hours after the proposal
        am.executeCuratorChange(ch);

        ch = am.scheduleCuratorChange(curator, true);
        vm.warp(T0 + 2 * CHANGE_DELAY);
        am.executeCuratorChange(ch);
        assertEq(am.slashableIn(curator), MAX_OOR - 6 hours + 1);
    }

    /// @notice A curator who returns after the episode ended starts a full window in the next one.
    function test_returnAfterEpisodeEnded_startsFresh() public {
        vm.warp(T0);
        _pushOutOfRangeDown();
        vm.warp(T0 + MAX_OOR - 100);
        _buy(curator2, 0, MIN_BOND);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(curator2);
        sm.rebalance(-900, -300); // ends the episode
        assertEq(hook.outOfRangeSince(address(sv)), 0);
        _buy(curator, 0, 0);

        uint256 t1 = vm.getBlockTimestamp() + 1 hours;
        vm.warp(t1);
        _swap(true, 1e30, -1200); // a new episode
        assertEq(sm.slashableIn(curator), MAX_OOR + 1);
        vm.warp(t1 + MAX_OOR);
        assertFalse(sm.isSlashable(curator));
        vm.warp(t1 + MAX_OOR + 1);
        assertTrue(sm.isSlashable(curator));
    }

    /// @notice A slashed curator who is re-added is no longer suspended and starts a new window: the slash already
    ///         covered the time they were liable for.
    function test_slashedCurator_returnsWithNewWindow() public {
        vm.warp(T0);
        _pushOutOfRangeDown();
        vm.warp(T0 + MAX_OOR + 10);
        sm.slash(curator);
        assertEq(sm.currentSeatPrice(), 0);

        _roundTrip();
        assertFalse(sm.curatorInfo(curator).suspended);
        assertFalse(sm.isSlashable(curator));
        assertEq(sm.slashableIn(curator), MAX_OOR + 1);
    }

    // ---------------------------------------------------------------- cost does not grow with past holders

    /// @dev Registers, funds and approves a fresh address, which then takes the seat at price 0. Returns the gas the
    ///      purchase used, with the manager's storage cold.
    function _newHolder(uint256 i) internal returns (uint256 used) {
        address h = makeAddr(string.concat("holder", vm.toString(i)));
        vm.prank(h);
        registry.register("Holder", "");
        MockERC20(Currency.unwrap(currency0)).transfer(h, MIN_BOND);
        vm.prank(h);
        MockERC20(Currency.unwrap(currency0)).approve(address(sm), MIN_BOND);
        vm.cool(address(sm));
        vm.prank(h);
        used = gasleft();
        sm.buySeat(0, 0, MIN_BOND);
        used -= gasleft();
    }

    /// @dev Gas of a call to the seat manager, with its storage cold.
    function _gas(bytes memory data) internal returns (uint256 used) {
        vm.cool(address(sm));
        used = gasleft();
        (bool ok,) = address(sm).call(data);
        used -= gasleft();
        assertTrue(ok);
    }

    function test_curatorChecks_costIndependentOfPastHolders() public {
        vm.prank(curator);
        sm.setSeatPrice(0);
        _newHolder(0);
        uint256 buyFew = _newHolder(1);
        uint256 holderFew = _gas(abi.encodeCall(sm.seatHolder, ()));
        uint256 countFew = _gas(abi.encodeCall(sm.activeCuratorCount, ()));
        uint256 openFew = _gas(abi.encodeCall(sm.depositsOpen, ()));

        for (uint256 i = 2; i < 41; ++i) {
            _newHolder(i);
        }
        uint256 buyMany = _newHolder(41);
        uint256 holderMany = _gas(abi.encodeCall(sm.seatHolder, ()));
        uint256 countMany = _gas(abi.encodeCall(sm.activeCuratorCount, ()));
        uint256 openMany = _gas(abi.encodeCall(sm.depositsOpen, ()));

        emit log_named_uint("buySeat, 3 past holders", buyFew);
        emit log_named_uint("buySeat, 43 past holders", buyMany);
        emit log_named_uint("seatHolder, 3 past holders", holderFew);
        emit log_named_uint("seatHolder, 43 past holders", holderMany);
        emit log_named_uint("activeCuratorCount, 3 past holders", countFew);
        emit log_named_uint("activeCuratorCount, 43 past holders", countMany);
        emit log_named_uint("depositsOpen, 3 past holders", openFew);
        emit log_named_uint("depositsOpen, 43 past holders", openMany);

        assertEq(sm.curatorList().length, 43, "the history keeps every holder");
        assertEq(sm.activeCuratorCount(), 1);
        assertApproxEqAbs(buyMany, buyFew, GAS_TOLERANCE, "buySeat");
        assertApproxEqAbs(holderMany, holderFew, GAS_TOLERANCE, "seatHolder");
        assertApproxEqAbs(countMany, countFew, GAS_TOLERANCE, "activeCuratorCount");
        assertApproxEqAbs(openMany, openFew, GAS_TOLERANCE, "depositsOpen");
    }

    /// @dev Gas of `m.approvalStatus(id)`, with `m`'s storage cold.
    function _statusGas(PactManager m, uint256 id) internal returns (uint256 used) {
        vm.cool(address(m));
        used = gasleft();
        m.approvalStatus(id);
        used -= gasleft();
    }

    function test_approvalStatus_costIndependentOfPastCurators() public {
        (, PactManager cm) =
            _createVault(key, _config(PactManager.Mode.Collaborative, 1), _three(curator, curator2, curator3));
        vm.prank(curator);
        uint256 id = cm.propose(-240, 240);
        uint256 few = _statusGas(cm, id);

        for (uint256 i; i < 40; ++i) {
            address past = makeAddr(string.concat("past", vm.toString(i)));
            vm.prank(past);
            registry.register("Past", "");
            uint256 ch = cm.scheduleCuratorChange(past, true);
            vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
            cm.executeCuratorChange(ch);
            ch = cm.scheduleCuratorChange(past, false);
            vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
            cm.executeCuratorChange(ch);
        }
        uint256 many = _statusGas(cm, id);

        emit log_named_uint("approvalStatus, 3 past curators", few);
        emit log_named_uint("approvalStatus, 43 past curators", many);
        assertEq(cm.curatorList().length, 43);
        assertApproxEqAbs(many, few, GAS_TOLERANCE);
    }

    /// @notice Approvals are counted over the remaining curators after the first one listed is removed.
    function test_approvalStatus_afterRemovingFirstCurator() public {
        (, PactManager cm) =
            _createVault(key, _config(PactManager.Mode.Collaborative, 2), _three(curator, curator2, curator3));
        uint256 ch = cm.scheduleCuratorChange(curator, false);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        cm.executeCuratorChange(ch);
        assertEq(cm.activeCuratorCount(), 2);

        vm.prank(curator2);
        uint256 id = cm.propose(-240, 240);
        vm.prank(curator3);
        cm.approve(id);
        (uint256 have, uint256 need) = cm.approvalStatus(id);
        assertEq(have, 1);
        assertEq(need, 1, "threshold clamps to the one remaining approver");
    }

    // ---------------------------------------------------------------- registry joins

    /// @dev Gas of recording that `curator3` joined `v`, with the registry's storage cold.
    function _recordJoinedGas(address v) internal returns (uint256 used) {
        vm.cool(address(registry));
        vm.prank(address(pact));
        used = gasleft();
        registry.recordJoined(curator3, v);
        used -= gasleft();
    }

    function test_recordJoined_costIndependentOfVaultCount() public {
        _recordJoinedGas(address(1000));
        uint256 early = _recordJoinedGas(address(1001));
        for (uint160 i = 1002; i < 1200; ++i) {
            vm.prank(address(pact));
            registry.recordJoined(curator3, address(i));
        }
        uint256 late = _recordJoinedGas(address(1200));

        emit log_named_uint("recordJoined, 2nd vault", early);
        emit log_named_uint("recordJoined, 201st vault", late);
        assertEq(registry.vaultsOf(curator3).length, 201);
        assertEq(registry.stats(curator3).vaultsJoined, 201);
        assertApproxEqAbs(late, early, GAS_TOLERANCE);
    }

    /// @notice Coming back to a vault counts it as active again but not as a new vault joined.
    function test_recordJoined_rejoinSameVault() public {
        CuratorRegistry.Stats memory before = registry.stats(curator);
        uint256 listed = registry.vaultsOf(curator).length;

        _buy(curator2, 0, MIN_BOND);
        assertEq(registry.stats(curator).activeVaults, before.activeVaults - 1);
        _buy(curator, 0, 0);

        CuratorRegistry.Stats memory s = registry.stats(curator);
        assertEq(s.vaultsJoined, before.vaultsJoined);
        assertEq(s.activeVaults, before.activeVaults);
        assertEq(registry.vaultsOf(curator).length, listed);
        assertEq(registry.stats(curator2).vaultsJoined, 1);
        assertEq(registry.stats(curator2).activeVaults, 0);
    }
}
