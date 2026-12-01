// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PactBase} from "./utils/PactBase.sol";
import {PactVault} from "../src/PactVault.sol";
import {PactManager} from "../src/PactManager.sol";

/// @notice What restarts a curator's slashing window: only proposals and approvals that leave a range someone can
///         still execute, plus who may cancel and execute proposals, and which Approval-mode curator sets are valid.
contract ProposalWindowTest is PactBase {
    PactVault av; // Approval mode: curator proposes, vault owner (this test contract) approves
    PactManager am;
    PactVault cv; // Collaborative 2-of-3: curator, curator2, curator3
    PactManager cm;

    uint256 constant S = 10_000; // start of the out-of-range episode in the tests that need one

    function setUp() public override {
        super.setUp();
        (av, am) = _createVault(key, _config(PactManager.Mode.Approval, 0), _one(curator));
        _postBond(am, curator, MIN_BOND);
        vm.prank(alice);
        av.deposit(100e18, 100e18);

        (cv, cm) = _createVault(key, _config(PactManager.Mode.Collaborative, 2), _three(curator, curator2, curator3));
        _postBond(cm, curator, MIN_BOND);
        _postBond(cm, curator2, MIN_BOND);
        _postBond(cm, curator3, MIN_BOND);
        vm.prank(alice);
        cv.deposit(100e18, 100e18);
    }

    function _propose(PactManager m, address who, int24 lo, int24 hi) internal returns (uint256 id) {
        vm.prank(who);
        id = m.propose(lo, hi);
    }

    function _approve(PactManager m, address who, uint256 id) internal {
        vm.prank(who);
        m.approve(id);
    }

    function _status(PactManager m, uint256 id) internal view returns (uint8) {
        return uint8(m.getProposal(id).status);
    }

    /// @dev Every vault in the pool goes out of range at `S` (tick -600); [-900, -300) is a valid new range.
    function _startEpisode() internal {
        vm.warp(S);
        _pushOutOfRangeDown();
        vm.roll(vm.getBlockNumber() + 1);
    }

    // ---------------------------------------------------------------- propose, then cancel

    /// @notice A proposer cannot restart their window and then withdraw the proposal: every window they bought with a
    ///         proposal leaves that proposal live for the owner to approve.
    function test_approval_proposeThenCancel_leavesTheProposalLive() public {
        _startEpisode();
        uint256 id;
        for (uint256 i = 1; i <= 3; ++i) {
            vm.warp(S + i * (MAX_OOR - 1));
            id = _propose(am, curator, -900, -300);
            vm.prank(curator);
            (bool cancelled,) = address(am).call(abi.encodeCall(PactManager.cancel, (id)));
            cancelled;
        }
        assertFalse(am.isSlashable(curator), "the curator proposed within the window");
        assertEq(
            _status(am, id), uint8(PactManager.Status.Pending), "the proposal that restarted the window is still live"
        );

        am.approve(id);
        vm.prank(alice);
        am.execute(id);
        assertEq(hook.outOfRangeSince(address(av)), 0, "the vault is back in range");
    }

    function test_collaborative_proposerCannotCancel() public {
        uint256 id = _propose(cm, curator, -240, 240);
        vm.prank(curator);
        vm.expectRevert(PactManager.NotAuthorized.selector);
        cm.cancel(id);
        assertEq(_status(cm, id), uint8(PactManager.Status.Pending));
    }

    /// @notice The owner still rejects proposals, and a proposer still replaces theirs by proposing again.
    function test_cancel_ownerRejects_proposerReplaces() public {
        uint256 first = _propose(am, curator, -240, 240);
        vm.prank(bob);
        vm.expectRevert(PactManager.NotAuthorized.selector);
        am.cancel(first);

        uint256 second = _propose(am, curator, -180, 180);
        assertEq(_status(am, first), uint8(PactManager.Status.Cancelled));

        am.cancel(second); // the owner
        assertEq(_status(am, second), uint8(PactManager.Status.Cancelled));
        vm.expectRevert(PactManager.ProposalNotPending.selector);
        am.approve(second);
    }

    // ---------------------------------------------------------------- execute

    /// @notice A fully approved proposal does not depend on the curators to run it: anyone can execute it.
    function test_collaborative_approvedProposal_anyoneCanExecute() public {
        _startEpisode();
        vm.warp(S + 1 hours);
        uint256 id = _propose(cm, curator, -900, -300);
        _approve(cm, curator2, id);
        _approve(cm, curator3, id);

        vm.prank(alice); // an LP, not a curator or the owner
        cm.execute(id);
        assertEq(cv.tickLower(), -900);
        assertEq(cv.tickUpper(), -300);
        assertEq(_status(cm, id), uint8(PactManager.Status.Executed));
        assertEq(hook.outOfRangeSince(address(cv)), 0);
    }

    /// @notice Anyone can execute, but only an approved proposal, and the vault still checks the mandate.
    function test_execute_byAnyone_stillNeedsApprovalsAndMandate() public {
        uint256 id = _propose(am, curator, -240, 240);
        vm.prank(bob);
        vm.expectRevert(PactManager.NotEnoughApprovals.selector);
        am.execute(id);

        am.approve(id);
        _pushOutOfRangeDown(); // tick -600: the approved range no longer contains the price
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(bob);
        vm.expectRevert(PactVault.RangeNotContainingPrice.selector);
        am.execute(id);
    }

    /// @notice A slashed proposer's approved proposal can't be executed, even before the owner removes them.
    function test_approval_suspendedProposersProposal_cannotExecute() public {
        PactManager.Config memory cfg = _config(PactManager.Mode.Approval, 0);
        cfg.proposalTtl = 2 days; // outlives the out-of-range limit
        (PactVault v, PactManager m) = _createVault(key, cfg, _one(curator));
        _postBond(m, curator, MIN_BOND);
        vm.prank(alice);
        v.deposit(100e18, 100e18);

        _startEpisode();
        uint256 id = _propose(m, curator, -900, -300);
        m.approve(id);
        vm.warp(S + MAX_OOR + 1);
        m.slash(curator);
        assertTrue(m.curatorInfo(curator).active, "suspended, not yet removed");

        vm.prank(bob);
        vm.expectRevert(PactManager.ProposalStale.selector);
        m.execute(id);
    }

    // ---------------------------------------------------------------- approve

    /// @notice Approving a proposal that can never execute (its proposer was removed) neither counts nor restarts
    ///         the approver's window.
    function test_collaborative_approvingRemovedCuratorsProposal_reverts() public {
        _startEpisode();
        uint256 ch = cm.scheduleCuratorChange(curator, false);
        vm.warp(S + CHANGE_DELAY - 30 minutes);
        uint256 id = _propose(cm, curator, -900, -300);
        vm.warp(S + CHANGE_DELAY);
        cm.executeCuratorChange(ch);
        assertTrue(cm.isSlashable(curator2));

        vm.prank(curator2);
        vm.expectRevert(PactManager.ProposalStale.selector);
        cm.approve(id);
        assertTrue(cm.isSlashable(curator2), "a dead proposal does not restart the window");
    }

    /// @notice Approving a proposal whose range no longer contains the price does not restart the window. The
    ///         curator can still restart it with a proposal that can execute now.
    function test_collaborative_approvingOutOfRangeProposal_reverts() public {
        vm.warp(S - 30 minutes);
        uint256 id = _propose(cm, curator, -240, 240); // valid at tick 0, live until S + 30 minutes
        _startEpisode(); // tick -600: [-240, 240) can no longer execute

        vm.warp(S + 20 minutes);
        vm.prank(curator2);
        vm.expectRevert(PactVault.RangeNotContainingPrice.selector);
        cm.approve(id);

        vm.warp(S + MAX_OOR + 1);
        assertTrue(cm.isSlashable(curator2));
        uint256 next = _propose(cm, curator2, -900, -300);
        assertFalse(cm.isSlashable(curator2), "a proposal that can execute restarts the window");
        _approve(cm, curator3, next); // approving that proposal still works
        assertFalse(cm.isSlashable(curator3));
    }

    /// @notice Documents the current rule: every valid proposal restarts its proposer's window. Curators who each
    ///         keep proposing their own range and never approve each other's stay unslashable while the vault stays
    ///         out of range, because nothing in the contract makes any one of them approve.
    function test_collaborative_curatorsWhoOnlyPropose_stayUnslashable() public {
        _startEpisode();
        for (uint256 i = 1; i <= 3; ++i) {
            vm.warp(S + i * (MAX_OOR - 1));
            _propose(cm, curator, -900, -300);
            _propose(cm, curator2, -960, -360);
            _propose(cm, curator3, -840, -240);
        }
        vm.warp(S + 3 * (MAX_OOR - 1) + MAX_OOR - 1);
        assertFalse(cm.isSlashable(curator));
        assertFalse(cm.isSlashable(curator2));
        assertFalse(cm.isSlashable(curator3));
        assertEq(hook.outOfRangeSince(address(cv)), S, "still out of range since the episode began");
    }

    // ---------------------------------------------------------------- Approval-mode curator set

    /// @notice In Approval mode the owner approves, and nobody approves their own proposal, so the owner cannot also
    ///         be a curator: their proposals could never execute.
    function test_approval_ownerAsCurator_rejected() public {
        vm.prank(address(this));
        registry.register("Owner Curator", "");
        PactManager.Config memory cfg = _config(PactManager.Mode.Approval, 0);

        vm.expectRevert(PactManager.InvalidConfig.selector);
        factory.createVault(_params(key, cfg, _one(address(this))));

        vm.expectRevert(PactManager.InvalidConfig.selector);
        factory.createVault(_params(key, cfg, _three(curator, address(this), curator2)));

        vm.expectRevert(PactManager.InvalidConfig.selector);
        am.scheduleCuratorChange(address(this), true);
    }

    /// @notice The owner can still be a curator in Collaborative mode, where other curators approve.
    function test_collaborative_ownerAsCurator_allowed() public {
        vm.prank(address(this));
        registry.register("Owner Curator", "");
        (, PactManager m) =
            _createVault(key, _config(PactManager.Mode.Collaborative, 1), _three(address(this), curator2, curator3));
        uint256 id = m.propose(-240, 240);
        vm.expectRevert(PactManager.SelfApproval.selector);
        m.approve(id);
        _approve(m, curator2, id);
        (uint256 have, uint256 need) = m.approvalStatus(id);
        assertEq(have, 1);
        assertEq(need, 1);

        uint256 ch = am.scheduleCuratorChange(curator2, true); // Approval mode: other curators can still be added
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        am.executeCuratorChange(ch);
        assertTrue(am.curatorInfo(curator2).active);
    }
}
