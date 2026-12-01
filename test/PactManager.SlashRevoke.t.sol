// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PactBase} from "./utils/PactBase.sol";
import {PactVault} from "../src/PactVault.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactFactory} from "../src/PactFactory.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {CuratorRegistry} from "../src/CuratorRegistry.sol";

/// @notice Mode-aware slashing (only curators who did nothing are punished), curator revocation with a delay,
///         the curator registry's on-chain record, and factory pruning.
contract SlashRevokeTest is PactBase {
    PactVault av;
    PactManager am;
    PactVault cv;
    PactManager cm;

    function setUp() public override {
        super.setUp();
        (av, am) = _createVault(key, _config(PactManager.Mode.Approval, 0), _one(curator));
        _postBond(am, curator, 20e18);
        vm.prank(alice);
        av.deposit(100e18, 100e18);

        (cv, cm) = _createVault(key, _config(PactManager.Mode.Collaborative, 2), _three(curator, curator2, curator3));
        _postBond(cm, curator, 20e18);
        _postBond(cm, curator2, 20e18);
        _postBond(cm, curator3, 20e18);
        vm.prank(alice);
        cv.deposit(100e18, 100e18);
    }

    // ---------------------------------------------------------------- mode-aware slashing

    /// @notice Approval mode: a curator who proposed a fix that the owner never approved is not slashed for it.
    function test_approval_curatorWhoProposedIsProtected() public {
        vm.warp(10_000);
        _pushOutOfRangeDown(); // episode starts at 10_000
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(10_000 + 3600);
        vm.prank(curator);
        am.propose(-900, -300); // valid fix; the owner ignores it

        vm.warp(10_000 + MAX_OOR + 1); // past the limit measured from the episode start
        assertFalse(am.isSlashable(curator), "proposed within the window");
        vm.expectRevert(PactManager.NotNegligent.selector);
        am.slash(curator);

        // The protection lasts one window from the action, not forever.
        vm.warp(10_000 + 3600 + MAX_OOR + 1);
        assertTrue(am.isSlashable(curator));
    }

    /// @notice Collaborative mode: the proposer and the approver are protected; the curator who did nothing is slashed.
    function test_collaborative_onlyInactiveCuratorSlashed() public {
        vm.warp(10_000);
        _pushOutOfRangeDown();
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(10_000 + 3600); // an hour into the episode
        vm.prank(curator);
        uint256 id = cm.propose(-900, -300);
        vm.prank(curator2);
        cm.approve(id); // 1 of 2: not enough, curator3 never responds

        vm.warp(10_000 + MAX_OOR + 1);
        assertFalse(cm.isSlashable(curator));
        assertFalse(cm.isSlashable(curator2));
        assertTrue(cm.isSlashable(curator3));

        uint256 idleBefore = cv.idle0();
        uint256 repBefore = _bal(currency0, reporter);
        vm.prank(reporter);
        cm.slash(curator3);

        uint256 slashed = uint256(20e18) * SLASH_BPS / 10_000;
        uint256 bounty = slashed * BOUNTY_BPS / 10_000;
        assertEq(_bal(currency0, reporter) - repBefore, bounty);
        assertEq(cv.idle0() - idleBefore, slashed - bounty, "rest goes to this vault's LPs");
        assertTrue(cm.curatorInfo(curator3).suspended);
        assertEq(registry.stats(curator3).slashes, 1);

        // With curator3 suspended, curator2 alone is enough (threshold clamps to the eligible approvers).
        (uint256 have, uint256 need) = cm.approvalStatus(id);
        assertEq(have, 1);
        assertEq(need, 1);
    }

    function test_slashOnlyAffectsItsOwnVault() public {
        _pushOutOfRangeDown(); // every vault in the pool is out of range
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        uint256 otherBond = am.curatorInfo(curator).bond;
        cm.slash(curator3);
        assertEq(am.curatorInfo(curator).bond, otherBond);
        assertFalse(am.curatorInfo(curator).suspended);
    }

    function test_unbondedCurator_notSlashable() public {
        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        (PactVault v, PactManager m) = _createVault(key, _config(PactManager.Mode.Autonomous, 0), _one(curator2));
        v; // never bonded, never received deposits
        assertFalse(m.isSlashable(curator2));
    }

    function test_slashableIn_countsDown() public {
        vm.warp(10_000);
        _pushOutOfRangeDown();
        assertEq(cm.slashableIn(curator3), MAX_OOR + 1);
        vm.warp(10_000 + 100);
        assertEq(cm.slashableIn(curator3), MAX_OOR + 1 - 100);
    }

    // ---------------------------------------------------------------- deposits after a slash

    function test_afterSlash_depositsCloseUntilOwnerReplacesCurator() public {
        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        am.slash(curator);
        assertFalse(am.depositsOpen());

        // LPs can always leave.
        uint256 shares = av.balanceOf(alice);
        vm.prank(alice);
        av.withdraw(shares);

        // The owner removes the suspended curator at once, then adds a replacement after the delay.
        am.removeSuspendedCurator(curator);
        uint256 ch = am.scheduleCuratorChange(curator2, true);
        vm.expectRevert(PactManager.ChangeNotReady.selector);
        am.executeCuratorChange(ch);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        am.executeCuratorChange(ch);
        assertFalse(am.depositsOpen(), "new curator not bonded yet");
        _postBond(am, curator2, MIN_BOND);
        assertTrue(am.depositsOpen());
    }

    // ---------------------------------------------------------------- revocation

    function test_curatorChanges_onlyOwner_delayed_cancellable() public {
        vm.prank(alice);
        vm.expectRevert(PactManager.NotOwner.selector);
        cm.scheduleCuratorChange(curator3, false);

        uint256 ch = cm.scheduleCuratorChange(curator3, false);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY - 1);
        vm.expectRevert(PactManager.ChangeNotReady.selector);
        cm.executeCuratorChange(ch);

        cm.cancelCuratorChange(ch);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.expectRevert(PactManager.UnknownChange.selector);
        cm.executeCuratorChange(ch);
        assertTrue(cm.curatorInfo(curator3).active);
    }

    function test_addingCurator_requiresRegistration() public {
        vm.expectRevert(PactManager.CuratorNotRegistered.selector);
        cm.scheduleCuratorChange(bob, true);
    }

    function test_autonomous_cannotHaveTwoCurators() public {
        uint256 ch = pact.scheduleCuratorChange(curator2, true);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        vm.expectRevert(PactManager.TooManyCurators.selector);
        pact.executeCuratorChange(ch);
    }

    function test_removedCurator_proposalsCannotExecute() public {
        uint256 id;
        vm.prank(curator);
        id = cm.propose(-240, 240);
        vm.prank(curator2);
        cm.approve(id);
        vm.prank(curator3);
        cm.approve(id);

        uint256 ch = cm.scheduleCuratorChange(curator, false);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        cm.executeCuratorChange(ch);

        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(curator2);
        vm.expectRevert(PactManager.ProposalExpired.selector); // TTL (1h) < delay (2 days)
        cm.execute(id);
    }

    /// @notice A removed curator stays slashable for an episode that ran during their tenure, until they withdraw.
    function test_removedCurator_slashableForEpisodeDuringTenure() public {
        vm.warp(10_000);
        _pushOutOfRangeDown();
        // Owner removes curator3 after it has been negligent for longer than the limit.
        uint256 ch = cm.scheduleCuratorChange(curator3, false);
        vm.warp(10_000 + CHANGE_DELAY); // CHANGE_DELAY (2 days) > MAX_OOR (1 day)
        cm.executeCuratorChange(ch);
        assertTrue(cm.isSlashable(curator3));
    }

    function test_removedCurator_notSlashableForLaterEpisode() public {
        uint256 ch = cm.scheduleCuratorChange(curator3, false);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        cm.executeCuratorChange(ch); // removed while in range

        _pushOutOfRangeDown(); // the episode starts after the removal
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        assertFalse(cm.isSlashable(curator3));
        assertTrue(cm.isSlashable(curator2), "still-active curators who did nothing are");
    }

    function test_removedCurator_canWithdrawWholeBondAfterDelay() public {
        uint256 ch = cm.scheduleCuratorChange(curator3, false);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        cm.executeCuratorChange(ch);

        vm.startPrank(curator3);
        cm.requestBondWithdrawal(20e18);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        uint256 before = _bal(currency0, curator3);
        cm.executeBondWithdrawal();
        vm.stopPrank();
        assertEq(_bal(currency0, curator3) - before, 20e18);
    }

    // ---------------------------------------------------------------- registry

    function test_registry_recordsVerifiableActions() public {
        vm.prank(curator);
        uint256 id = cm.propose(-240, 240);
        vm.prank(curator2);
        cm.approve(id);
        vm.prank(curator3);
        cm.approve(id);
        vm.prank(curator);
        cm.execute(id);

        CuratorRegistry.Stats memory s1 = registry.stats(curator);
        assertEq(s1.proposals, 1);
        assertEq(s1.rebalances, 1);
        assertEq(s1.vaultsJoined, 3); // base autonomous vault, approval vault, collaborative vault
        assertEq(registry.stats(curator2).approvals, 1);
        assertEq(registry.vaultsOf(curator).length, 3);
    }

    function test_registry_onlyFactoryManagersCanWrite() public {
        vm.expectRevert(CuratorRegistry.NotManager.selector);
        registry.recordRebalance(curator);
        vm.expectRevert(CuratorRegistry.NotFactory.selector);
        registry.authorizeManager(address(this));
    }

    function test_registry_selfReportedProfile() public {
        vm.prank(curator);
        vm.expectRevert(CuratorRegistry.AlreadyRegistered.selector);
        registry.register("again", "");

        vm.prank(curator);
        registry.updateProfile("Renamed", "ipfs://new");
        assertEq(registry.profile(curator).name, "Renamed");

        vm.prank(bob);
        vm.expectRevert(CuratorRegistry.EmptyName.selector);
        registry.register("", "");
    }

    // ---------------------------------------------------------------- factory

    function test_factory_prunesOnlyEmptyOldVaults() public {
        (PactVault empty,) = _createVault(key, _config(PactManager.Mode.Autonomous, 0), _one(curator2));
        vm.expectRevert(PactFactory.CannotPrune.selector);
        factory.pruneVault(address(empty)); // too young

        vm.expectRevert(PactFactory.CannotPrune.selector);
        factory.pruneVault(address(av)); // has deposits

        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 before = hook.vaultsOf(poolId).length;
        factory.pruneVault(address(empty));
        assertEq(hook.vaultsOf(poolId).length, before - 1);
    }

    function test_factory_onlyItsHook() public {
        PactFactory.CreateParams memory p = _params(key, _config(PactManager.Mode.Autonomous, 0), _one(curator));
        p.key.hooks = IHooks(address(0xBEEF));
        vm.expectRevert(PactFactory.WrongHook.selector);
        factory.createVault(p);
    }
}
