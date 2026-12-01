// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PactBase} from "./utils/PactBase.sol";
import {PactVault} from "../src/PactVault.sol";
import {PactManager} from "../src/PactManager.sol";

/// @notice Management modes: who can move the position, proposals, approvals, expiry, replay protection,
///         and the mandate being re-checked at execution whatever was approved.
contract ManagerModesTest is PactBase {
    PactVault av; // Approval mode: curator proposes, vault owner (this test contract) approves
    PactManager am;
    PactVault cv; // Collaborative 2-of-3: curator, curator2, curator3
    PactManager cm;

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

    // ---------------------------------------------------------------- mode boundaries

    function test_autonomous_cannotPropose() public {
        vm.prank(curator);
        vm.expectRevert(PactManager.WrongMode.selector);
        pact.propose(-240, 240);
    }

    function test_approvalAndCollaborative_cannotRebalanceDirectly() public {
        vm.prank(curator);
        vm.expectRevert(PactManager.WrongMode.selector);
        am.rebalance(-240, 240);
        vm.prank(curator);
        vm.expectRevert(PactManager.WrongMode.selector);
        cm.rebalance(-240, 240);
    }

    function test_nobodyButTheManagerCanMoveTheVault() public {
        vm.prank(address(this)); // the vault owner
        vm.expectRevert(PactVault.NotManager.selector);
        av.rebalance(-240, 240);
    }

    // ---------------------------------------------------------------- Approval mode

    function test_approval_ownerApproves_thenExecute() public {
        uint256 id = _propose(am, curator, -240, 240);
        vm.prank(curator);
        vm.expectRevert(PactManager.NotEnoughApprovals.selector);
        am.execute(id);

        vm.prank(alice); // an LP who is not the owner
        vm.expectRevert(PactManager.NotOwner.selector);
        am.approve(id);

        am.approve(id); // owner
        vm.prank(curator);
        am.execute(id);
        assertEq(av.tickLower(), -240);
        assertEq(av.tickUpper(), 240);
        assertEq(uint8(am.getProposal(id).status), uint8(PactManager.Status.Executed));

        vm.prank(curator);
        vm.expectRevert(PactManager.ProposalNotPending.selector);
        am.execute(id); // no double execution
    }

    function test_approval_ownerRejects() public {
        uint256 id = _propose(am, curator, -240, 240);
        am.cancel(id);
        vm.expectRevert(PactManager.ProposalNotPending.selector);
        am.approve(id);
    }

    function test_approval_proposalExpires() public {
        uint256 id = _propose(am, curator, -240, 240);
        vm.warp(vm.getBlockTimestamp() + TTL + 1);
        vm.expectRevert(PactManager.ProposalExpired.selector);
        am.approve(id);
    }

    function test_approval_expiredEvenIfApproved() public {
        uint256 id = _propose(am, curator, -240, 240);
        am.approve(id);
        vm.warp(vm.getBlockTimestamp() + TTL + 1);
        vm.prank(curator);
        vm.expectRevert(PactManager.ProposalExpired.selector);
        am.execute(id);
    }

    function test_proposal_mandateCheckedAtProposalTime() public {
        vm.prank(curator);
        vm.expectRevert(PactVault.InvalidRange.selector);
        am.propose(-1200, 1200); // too wide
        vm.prank(curator);
        vm.expectRevert(PactVault.RangeNotContainingPrice.selector);
        am.propose(600, 1200);
    }

    function test_proposal_mandateRecheckedAtExecution() public {
        uint256 id = _propose(am, curator, -240, 240);
        am.approve(id);
        _pushOutOfRangeDown(); // tick -600: the approved range no longer contains the price
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(curator);
        vm.expectRevert(PactVault.RangeNotContainingPrice.selector);
        am.execute(id);
    }

    function test_proposal_staleAfterAnotherExecutes() public {
        // Two curators in Approval mode would race; use one curator proposing twice across an execution instead.
        uint256 first = _propose(am, curator, -240, 240);
        am.approve(first);
        vm.prank(curator);
        am.execute(first);

        // A proposal created before the execution would be bound to the old epoch. Simulate with the collaborative
        // vault, where two curators can hold live proposals at once.
        uint256 a = _propose(cm, curator, -240, 240);
        uint256 b = _propose(cm, curator2, -180, 180);
        _approve(cm, curator2, a);
        _approve(cm, curator3, a);
        vm.prank(curator);
        cm.execute(a);

        vm.prank(curator);
        vm.expectRevert(PactManager.ProposalStale.selector);
        cm.approve(b);
    }

    function test_newProposalCancelsPrevious() public {
        uint256 first = _propose(am, curator, -240, 240);
        uint256 second = _propose(am, curator, -180, 180);
        assertEq(uint8(am.getProposal(first).status), uint8(PactManager.Status.Cancelled));
        assertEq(uint8(am.getProposal(second).status), uint8(PactManager.Status.Pending));
    }

    function test_ownerWhoIsCurator_cannotApproveOwnProposal() public {
        // The test contract owns the vault and is also one of its curators (Approval mode rejects that set).
        vm.prank(address(this));
        registry.register("Owner Curator", "");
        (, PactManager m) =
            _createVault(key, _config(PactManager.Mode.Collaborative, 1), _three(address(this), curator2, curator3));
        uint256 id = m.propose(-240, 240);
        vm.expectRevert(PactManager.SelfApproval.selector);
        m.approve(id);
    }

    function test_outsiderCanExecuteOnlyOnceApproved() public {
        uint256 id = _propose(am, curator, -240, 240);
        vm.prank(bob);
        vm.expectRevert(PactManager.NotEnoughApprovals.selector);
        am.execute(id);

        am.approve(id);
        vm.prank(bob);
        am.execute(id);
        assertEq(av.tickLower(), -240);
    }

    // ---------------------------------------------------------------- Collaborative mode

    function test_collaborative_2of3() public {
        uint256 id = _propose(cm, curator, -240, 240);

        vm.prank(curator);
        vm.expectRevert(PactManager.SelfApproval.selector);
        cm.approve(id);

        _approve(cm, curator2, id);
        (uint256 have, uint256 need) = cm.approvalStatus(id);
        assertEq(have, 1);
        assertEq(need, 2);
        vm.prank(curator);
        vm.expectRevert(PactManager.NotEnoughApprovals.selector);
        cm.execute(id);

        vm.prank(curator2);
        vm.expectRevert(PactManager.AlreadyApproved.selector);
        cm.approve(id);

        _approve(cm, curator3, id);
        vm.prank(curator2);
        cm.execute(id);
        assertEq(cv.tickLower(), -240);
    }

    function test_collaborative_outsiderCannotApprove() public {
        uint256 id = _propose(cm, curator, -240, 240);
        vm.prank(bob);
        vm.expectRevert(PactManager.NotCurator.selector);
        cm.approve(id);
    }

    function test_collaborative_removedCuratorsApprovalStopsCounting_andThresholdClamps() public {
        uint256 id = _propose(cm, curator, -240, 240);
        _approve(cm, curator2, id);

        uint256 change = cm.scheduleCuratorChange(curator2, false);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        cm.executeCuratorChange(change);

        // curator2's approval no longer counts. Only curator3 is left to approve, so the requirement is 1.
        (uint256 have, uint256 need) = cm.approvalStatus(id);
        assertEq(have, 0);
        assertEq(need, 1);
    }

    function test_collaborative_suspendedCuratorCannotAct() public {
        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        cm.slash(curator3);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(curator3);
        vm.expectRevert(PactManager.CuratorIsSuspended.selector);
        cm.propose(-900, -300);
    }

    // ---------------------------------------------------------------- config validation (factory)

    function test_invalidConfigs_revert() public {
        PactManager.Config memory cfg = _config(PactManager.Mode.Autonomous, 0);
        vm.expectRevert(PactManager.InvalidConfig.selector);
        factory.createVault(_params(key, cfg, _three(curator, curator2, curator3))); // autonomous needs exactly one

        cfg = _config(PactManager.Mode.Collaborative, 3);
        vm.expectRevert(PactManager.InvalidConfig.selector);
        factory.createVault(_params(key, cfg, _three(curator, curator2, curator3))); // 3 > n - 1

        cfg = _config(PactManager.Mode.Collaborative, 1);
        vm.expectRevert(PactManager.InvalidConfig.selector);
        factory.createVault(_params(key, cfg, _one(curator))); // collaboration needs two curators

        cfg = _config(PactManager.Mode.Approval, 0);
        cfg.proposalTtl = 60;
        vm.expectRevert(PactManager.InvalidConfig.selector);
        factory.createVault(_params(key, cfg, _one(curator))); // TTL below minimum

        cfg = _config(PactManager.Mode.Approval, 0);
        cfg.slashBps = 0;
        vm.expectRevert(PactManager.InvalidConfig.selector);
        factory.createVault(_params(key, cfg, _one(curator)));
    }

    function test_unregisteredCurator_rejected() public {
        vm.expectRevert(PactManager.CuratorNotRegistered.selector);
        factory.createVault(_params(key, _config(PactManager.Mode.Autonomous, 0), _one(bob)));
    }

    function test_managerCannotBeReinitialized() public {
        IERC20 token = am.bondToken();
        PactManager.Config memory cfg = _config(PactManager.Mode.Approval, 0);
        address[] memory list = _one(bob);
        vm.expectRevert(PactManager.AlreadyInitialized.selector);
        am.initialize(av, hook, registry, token, bob, cfg, list);

        PactManager impl = PactManager(factory.managerImplementation());
        vm.expectRevert(PactManager.AlreadyInitialized.selector);
        impl.initialize(av, hook, registry, token, bob, cfg, list);
    }
}
