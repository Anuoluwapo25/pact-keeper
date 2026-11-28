// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {IPactVault} from "./interfaces/IPactVault.sol";
import {IPactHook} from "./interfaces/IPactHook.sol";
import {IPactManager} from "./interfaces/IPactManager.sol";
import {ICuratorRegistry} from "./interfaces/ICuratorRegistry.sol";

/// @title PactManager
/// @notice Decides *who* may move one PactVault's position, and holds its curators' bonds.
///         The vault decides *whether* a move is allowed (the mandate), at execution time.
///
///         Three management modes, fixed when the vault is created:
///         - Autonomous:    one curator rebalances directly.
///         - Approval:      a curator proposes, the vault owner approves, then it can be executed.
///         - Collaborative: a curator proposes, `threshold` *other* curators approve, then it can be executed.
///
///         Each curator posts a bond in one of the pool's tokens. A curator is slashable when the vault has been out
///         of range for longer than the mandate allows *and* that curator did nothing about it in that window:
///         every valid proposal or approval (or direct rebalance) restarts the curator's personal window. So a
///         curator who proposed a fix that others did not approve is not punished for their inaction.
///
///         The vault owner (whoever created the vault) can add and remove curators after `changeDelay`, which gives
///         LPs who disagree time to withdraw. Withdrawals never depend on this contract.
/// @dev Deployed as an EIP-1167 clone per vault by PactFactory, then initialized once in the same transaction.
contract PactManager is IPactManager, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ------------------------------------------------------------------
    // Types and constants
    // ------------------------------------------------------------------

    enum Mode {
        Autonomous,
        Approval,
        Collaborative
    }

    enum Status {
        None,
        Pending,
        Executed,
        Cancelled
    }

    /// @notice Settings chosen by the vault creator. Fixed after initialization.
    struct Config {
        Mode mode;
        uint8 threshold; // Collaborative: approvals required from curators other than the proposer
        uint32 proposalTtl; // seconds a proposal stays executable (Approval / Collaborative)
        uint32 changeDelay; // seconds before a scheduled curator addition or removal takes effect
        uint256 minBond; // per curator, in the bond token
        uint16 slashBps; // share of a curator's bond slashed per offense
        uint16 reporterBountyBps; // share of the slash paid to the reporter
        bool bondIsCurrency0; // bond token: the pool's currency0 or currency1
        uint16 seatTaxBpsPerDay; // Autonomous only: Harberger seat tax per day on the seat price (0 = no seat market)
    }

    struct Curator {
        bool listed; // ever added to this vault
        bool active; // currently a curator of this vault
        bool suspended; // slashed: can no longer act; deposits close until the owner removes them
        uint64 activatedAt;
        uint64 removedAt;
        uint64 lastActionAt; // last valid proposal, approval or direct rebalance
        uint64 bondUnlockAt;
        uint256 bond;
        uint256 pendingBondWithdrawal;
    }

    struct Proposal {
        address proposer;
        int24 tickLower;
        int24 tickUpper;
        uint64 epoch; // vault.rebalanceCount() at creation; any executed rebalance makes the proposal stale
        uint64 createdAt;
        uint64 deadline;
        Status status;
    }

    struct CuratorChange {
        address curator;
        bool add;
        uint64 eta;
        bool done; // executed or cancelled
    }

    uint256 internal constant BPS = 10_000;
    uint256 public constant MAX_CURATORS = 5;
    uint256 public constant BOND_WITHDRAWAL_DELAY = 7 days;
    uint32 public constant MIN_PROPOSAL_TTL = 10 minutes;
    uint32 public constant MAX_PROPOSAL_TTL = 30 days;
    uint16 public constant MAX_SEAT_TAX_BPS_PER_DAY = 1000; // 10% of the price per day
    uint256 public constant INITIAL_SEAT_PRICE_MULTIPLE = 20; // a new seat starts at 20 × minBond

    // ------------------------------------------------------------------
    // State
    // ------------------------------------------------------------------

    bool public initialized;
    IPactVault public vault;
    IPactHook public hook;
    ICuratorRegistry public registry;
    IERC20 public bondToken;
    /// @notice The LP who created the vault. Approves proposals in Approval mode and manages the curator set.
    address public owner;
    Config internal _config;

    address[] internal _curatorList;
    mapping(address => Curator) internal _curators;

    Proposal[] internal _proposals;
    mapping(uint256 => mapping(address => bool)) public hasApproved;
    /// @notice The proposer's latest proposal id + 1 (0 = none). Creating a new one cancels the previous one.
    mapping(address => uint256) public latestProposalOf;

    CuratorChange[] internal _changes;

    /// @notice Harberger seat (Autonomous vaults with `seatTaxBpsPerDay > 0`): the curator's self-assessed price for
    ///         the right to manage this vault. Anyone can buy the seat at this price; the holder pays a daily tax on
    ///         it from their bond, to the LPs.
    uint256 public seatPrice;
    /// @notice Seat tax is settled up to this time.
    uint64 public taxPaidUntil;
    /// @notice All seat tax ever paid to LPs, in the bond token.
    uint256 public totalTaxPaid;
    /// @notice Times the seat changed hands through `buySeat`.
    uint32 public seatSales;

    // ------------------------------------------------------------------
    // Errors and events
    // ------------------------------------------------------------------

    error AlreadyInitialized();
    error InvalidConfig();
    error NotOwner();
    error NotCurator();
    error CuratorIsSuspended();
    error WrongMode();
    error ZeroAmount();
    error InsufficientBond();
    error NoPendingWithdrawal();
    error WithdrawalLocked();
    error BondBelowMinimum();
    error UnknownProposal();
    error ProposalNotPending();
    error ProposalExpired();
    error ProposalStale();
    error SelfApproval();
    error AlreadyApproved();
    error NotEnoughApprovals();
    error NotAuthorized();
    error NotNegligent();
    error UnknownChange();
    error ChangeNotReady();
    error CuratorNotRegistered();
    error CuratorAlreadyActive();
    error TooManyCurators();
    error NoSeatMarket();
    error NotSeatHolder();
    error AlreadySeatHolder();
    error SeatPriceAboveMax();

    event Initialized(address indexed vault, address indexed owner, Mode mode, uint8 threshold);
    event CuratorAdded(address indexed curator);
    event CuratorRemoved(address indexed curator);
    event CuratorChangeScheduled(uint256 indexed changeId, address indexed curator, bool add, uint64 eta);
    event CuratorChangeCancelled(uint256 indexed changeId);
    event BondPosted(address indexed curator, uint256 amount, uint256 totalBond);
    event BondWithdrawalRequested(address indexed curator, uint256 amount, uint256 unlockAt);
    event BondWithdrawn(address indexed curator, uint256 amount, uint256 remainingBond);
    event Rebalanced(address indexed curator, uint256 indexed proposalId, int24 tickLower, int24 tickUpper);
    event ProposalCreated(
        uint256 indexed proposalId, address indexed proposer, int24 tickLower, int24 tickUpper, uint64 deadline
    );
    event ProposalApproved(uint256 indexed proposalId, address indexed approver);
    event ProposalCancelled(uint256 indexed proposalId, address indexed by);
    event Slashed(address indexed curator, address indexed reporter, uint256 slashAmount, uint256 bounty);
    event SeatPriceSet(address indexed holder, uint256 price);
    event SeatBought(address indexed from, address indexed to, uint256 pricePaid, uint256 newPrice);
    event SeatTaxPaid(address indexed holder, uint256 amount);

    /// @dev The implementation contract can never be initialized; only clones are.
    constructor() {
        initialized = true;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ------------------------------------------------------------------
    // Initialization (factory, once)
    // ------------------------------------------------------------------

    /// @notice One-time setup, called by the factory in the vault's creation transaction.
    /// @param bondToken_ One of the pool's two tokens (the factory resolves `cfg.bondIsCurrency0`).
    function initialize(
        IPactVault vault_,
        IPactHook hook_,
        ICuratorRegistry registry_,
        IERC20 bondToken_,
        address owner_,
        Config calldata cfg,
        address[] calldata curators
    ) external {
        if (initialized) revert AlreadyInitialized();
        initialized = true;
        _validateConfig(cfg, curators.length);
        if (owner_ == address(0)) revert InvalidConfig();

        vault = vault_;
        hook = hook_;
        registry = registry_;
        bondToken = bondToken_;
        owner = owner_;
        _config = cfg;

        for (uint256 i; i < curators.length; ++i) {
            _addCurator(curators[i]);
        }
        if (cfg.seatTaxBpsPerDay > 0) {
            seatPrice = cfg.minBond * INITIAL_SEAT_PRICE_MULTIPLE;
            taxPaidUntil = uint64(block.timestamp);
        }
        emit Initialized(address(vault_), owner_, cfg.mode, cfg.threshold);
    }

    function _validateConfig(Config calldata cfg, uint256 curatorCount) internal pure {
        if (curatorCount == 0 || curatorCount > MAX_CURATORS) revert InvalidConfig();
        if (cfg.minBond == 0 || cfg.slashBps == 0 || cfg.slashBps > BPS || cfg.reporterBountyBps > BPS) {
            revert InvalidConfig();
        }
        if (cfg.seatTaxBpsPerDay > MAX_SEAT_TAX_BPS_PER_DAY) revert InvalidConfig();
        if (cfg.mode == Mode.Autonomous) {
            if (curatorCount != 1 || cfg.threshold != 0) revert InvalidConfig();
        } else {
            if (cfg.seatTaxBpsPerDay != 0) revert InvalidConfig(); // the seat market is for single-curator vaults
            if (cfg.proposalTtl < MIN_PROPOSAL_TTL || cfg.proposalTtl > MAX_PROPOSAL_TTL) revert InvalidConfig();
            if (cfg.mode == Mode.Approval) {
                if (cfg.threshold != 0) revert InvalidConfig();
            } else {
                // Collaborative: at least one other curator must be able to approve.
                if (curatorCount < 2 || cfg.threshold == 0 || cfg.threshold > curatorCount - 1) revert InvalidConfig();
            }
        }
    }

    // ------------------------------------------------------------------
    // Bonds (curators)
    // ------------------------------------------------------------------

    /// @notice Adds `amount` of the bond token to the caller's bond. Callable by any listed curator.
    function postBond(uint256 amount) external nonReentrant {
        _settleSeatTax();
        Curator storage c = _curators[msg.sender];
        if (!c.active) revert NotCurator();
        if (amount == 0) revert ZeroAmount();
        bondToken.safeTransferFrom(msg.sender, address(this), amount);
        c.bond += amount;
        emit BondPosted(msg.sender, amount, c.bond);
    }

    /// @notice Starts the withdrawal delay for `amount` of the caller's bond. Replaces any earlier request.
    /// @dev The amount stays in the bond (and slashable) until executed.
    function requestBondWithdrawal(uint256 amount) external {
        Curator storage c = _curators[msg.sender];
        if (!c.listed) revert NotCurator();
        if (amount == 0) revert ZeroAmount();
        if (amount > c.bond) revert InsufficientBond();
        c.pendingBondWithdrawal = amount;
        c.bondUnlockAt = uint64(block.timestamp + BOND_WITHDRAWAL_DELAY);
        emit BondWithdrawalRequested(msg.sender, amount, c.bondUnlockAt);
    }

    /// @notice Pays out a requested bond withdrawal after the delay.
    /// @dev An active, unsuspended curator can't go below `minBond` while LPs are in the vault.
    function executeBondWithdrawal() external nonReentrant {
        _settleSeatTax();
        Curator storage c = _curators[msg.sender];
        uint256 amount = c.pendingBondWithdrawal;
        if (amount == 0) revert NoPendingWithdrawal();
        if (block.timestamp < c.bondUnlockAt) revert WithdrawalLocked();
        if (amount > c.bond) amount = c.bond;
        uint256 remaining = c.bond - amount;
        if (c.active && !c.suspended && vault.hasLPs() && remaining < _config.minBond) revert BondBelowMinimum();

        c.pendingBondWithdrawal = 0;
        c.bondUnlockAt = 0;
        c.bond = remaining;
        bondToken.safeTransfer(msg.sender, amount);
        emit BondWithdrawn(msg.sender, amount, remaining);
    }

    // ------------------------------------------------------------------
    // Autonomous mode
    // ------------------------------------------------------------------

    /// @notice Autonomous mode: the curator moves the position directly. The vault checks the mandate.
    function rebalance(int24 tickLower, int24 tickUpper) external nonReentrant {
        if (_config.mode != Mode.Autonomous) revert WrongMode();
        _requireActingCurator(msg.sender);
        _curators[msg.sender].lastActionAt = uint64(block.timestamp);
        vault.rebalance(tickLower, tickUpper);
        registry.recordRebalance(msg.sender);
        emit Rebalanced(msg.sender, type(uint256).max, tickLower, tickUpper);
    }

    // ------------------------------------------------------------------
    // Proposals (Approval and Collaborative modes)
    // ------------------------------------------------------------------

    /// @notice Proposes moving the position to [tickLower, tickUpper). The range must be mandate-compliant and
    ///         contain the current price now; it is checked again in full at execution.
    /// @dev Cancels the caller's previous pending proposal, so each curator has at most one live proposal.
    function propose(int24 tickLower, int24 tickUpper) external returns (uint256 id) {
        if (_config.mode == Mode.Autonomous) revert WrongMode();
        _requireActingCurator(msg.sender);
        vault.checkRange(tickLower, tickUpper);

        uint256 prev = latestProposalOf[msg.sender];
        if (prev != 0 && _proposals[prev - 1].status == Status.Pending) {
            _proposals[prev - 1].status = Status.Cancelled;
            emit ProposalCancelled(prev - 1, msg.sender);
        }

        id = _proposals.length;
        uint64 deadline = uint64(block.timestamp) + _config.proposalTtl;
        _proposals.push(
            Proposal({
                proposer: msg.sender,
                tickLower: tickLower,
                tickUpper: tickUpper,
                epoch: vault.rebalanceCount(),
                createdAt: uint64(block.timestamp),
                deadline: deadline,
                status: Status.Pending
            })
        );
        latestProposalOf[msg.sender] = id + 1;
        _curators[msg.sender].lastActionAt = uint64(block.timestamp);
        registry.recordProposal(msg.sender);
        emit ProposalCreated(id, msg.sender, tickLower, tickUpper, deadline);
    }

    /// @notice Approves a live proposal. Approval mode: the vault owner. Collaborative mode: an active curator
    ///         other than the proposer (the owner may also approve; that only counts once no other curator is left
    ///         to approve, see `approvalStatus`).
    function approve(uint256 id) external {
        Proposal storage p = _live(id);
        if (msg.sender == p.proposer) revert SelfApproval();
        if (_config.mode == Mode.Approval) {
            if (msg.sender != owner) revert NotOwner();
        } else if (_curators[msg.sender].active) {
            _requireActingCurator(msg.sender);
            _curators[msg.sender].lastActionAt = uint64(block.timestamp);
            registry.recordApproval(msg.sender);
        } else if (msg.sender != owner) {
            revert NotCurator();
        }
        if (hasApproved[id][msg.sender]) revert AlreadyApproved();
        hasApproved[id][msg.sender] = true;
        emit ProposalApproved(id, msg.sender);
    }

    /// @notice Withdraws a pending proposal. The proposer or the vault owner (who uses this to reject).
    function cancel(uint256 id) external {
        if (id >= _proposals.length) revert UnknownProposal();
        Proposal storage p = _proposals[id];
        if (p.status != Status.Pending) revert ProposalNotPending();
        if (msg.sender != p.proposer && msg.sender != owner) revert NotAuthorized();
        p.status = Status.Cancelled;
        emit ProposalCancelled(id, msg.sender);
    }

    /// @notice Executes an approved proposal. Callable by the proposer, any active curator or the owner.
    /// @dev Marked executed before the external call; the vault re-checks every mandate rule.
    function execute(uint256 id) external nonReentrant {
        Proposal storage p = _live(id);
        if (msg.sender != owner && !_curators[msg.sender].active) revert NotAuthorized();
        Curator storage proposer = _curators[p.proposer];
        if (!proposer.active || proposer.suspended) revert ProposalStale();
        (uint256 have, uint256 need) = approvalStatus(id);
        if (have < need) revert NotEnoughApprovals();

        p.status = Status.Executed;
        vault.rebalance(p.tickLower, p.tickUpper);
        registry.recordRebalance(p.proposer);
        emit Rebalanced(p.proposer, id, p.tickLower, p.tickUpper);
    }

    /// @notice Approvals that currently count toward `id`, and how many are needed.
    /// @dev Counted at call time over the current curator set, so approvals from curators who were removed or
    ///      suspended since no longer count. In Collaborative mode, if fewer eligible approvers remain than the
    ///      threshold, the requirement drops to the eligible count; if none remain, the owner must approve.
    function approvalStatus(uint256 id) public view returns (uint256 have, uint256 need) {
        if (id >= _proposals.length) revert UnknownProposal();
        address proposer = _proposals[id].proposer;
        if (_config.mode == Mode.Approval) {
            return (hasApproved[id][owner] ? 1 : 0, 1);
        }
        uint256 eligible;
        for (uint256 i; i < _curatorList.length; ++i) {
            address c = _curatorList[i];
            Curator storage s = _curators[c];
            if (c == proposer || !s.active || s.suspended) continue;
            ++eligible;
            if (hasApproved[id][c]) ++have;
        }
        if (eligible == 0) return (hasApproved[id][owner] && owner != proposer ? 1 : 0, 1);
        need = _config.threshold < eligible ? _config.threshold : eligible;
    }

    function _live(uint256 id) internal view returns (Proposal storage p) {
        if (id >= _proposals.length) revert UnknownProposal();
        p = _proposals[id];
        if (p.status != Status.Pending) revert ProposalNotPending();
        if (block.timestamp > p.deadline) revert ProposalExpired();
        if (p.epoch != vault.rebalanceCount()) revert ProposalStale();
    }

    // ------------------------------------------------------------------
    // Slashing (anyone)
    // ------------------------------------------------------------------

    /// @notice Slashes `curator` if the vault has been out of range longer than the mandate allows and the curator
    ///         took no valid action (proposal, approval, rebalance) within that window. The reporter gets
    ///         `reporterBountyBps` of the slash; the rest goes to the vault's LPs. The curator is suspended.
    function slash(address curator) external nonReentrant {
        _settleSeatTax();
        if (!isSlashable(curator)) revert NotNegligent();
        Curator storage c = _curators[curator];
        uint256 slashAmount = c.bond * _config.slashBps / BPS;
        uint256 bounty = slashAmount * _config.reporterBountyBps / BPS;
        uint256 toVault = slashAmount - bounty;

        c.bond -= slashAmount;
        c.suspended = true;
        registry.recordSlash(curator, slashAmount);

        if (toVault > 0) {
            bondToken.forceApprove(address(vault), toVault);
            vault.receiveSlash(toVault, _config.bondIsCurrency0);
        }
        if (bounty > 0) bondToken.safeTransfer(msg.sender, bounty);
        emit Slashed(curator, msg.sender, slashAmount, bounty);
    }

    /// @notice Whether `curator` can be slashed right now.
    /// @dev The curator's window starts at the latest of: when the vault went out of range, when they became a
    ///      curator, and their last valid action. It ends now, or when they were removed.
    function isSlashable(address curator) public view returns (bool) {
        Curator storage c = _curators[curator];
        if (!c.listed || c.suspended || c.bond == 0) return false;
        uint256 since = hook.outOfRangeSince(address(vault));
        if (since == 0) return false;
        uint256 start = _max(_max(since, c.activatedAt), c.lastActionAt);
        uint256 end = c.active ? block.timestamp : c.removedAt;
        return end > start && end - start > vault.maxOutOfRangeDuration();
    }

    /// @notice Seconds until `curator` becomes slashable if nothing changes (0 if slashable now or not at risk).
    function slashableIn(address curator) external view returns (uint256) {
        Curator storage c = _curators[curator];
        uint256 since = hook.outOfRangeSince(address(vault));
        if (!c.active || c.suspended || since == 0 || isSlashable(curator)) return 0;
        uint256 start = _max(_max(since, c.activatedAt), c.lastActionAt);
        uint256 deadline = start + vault.maxOutOfRangeDuration() + 1;
        return deadline > block.timestamp ? deadline - block.timestamp : 0;
    }

    // ------------------------------------------------------------------
    // Harberger seat market (Autonomous vaults with a seat tax)
    // ------------------------------------------------------------------

    /// @notice Buys the right to manage this vault from the current holder, at the holder's own price.
    ///         The price goes to the outgoing holder (their bond stays theirs, behind the usual withdrawal delay).
    ///         A suspended (slashed) or foreclosed holder's seat is free.
    /// @param maxPrice Reverts if the price is above this, so the holder can't raise it under the buyer.
    /// @param newPrice The buyer's own price for the seat, taxed daily from their bond.
    /// @param bondAmount Bond the buyer posts now; with any bond they already have here it must reach `minBond`.
    function buySeat(uint256 maxPrice, uint256 newPrice, uint256 bondAmount) external nonReentrant {
        if (_config.seatTaxBpsPerDay == 0) revert NoSeatMarket();
        _settleSeatTax();
        address holder = seatHolder();
        if (holder == msg.sender) revert AlreadySeatHolder();
        uint256 price = currentSeatPrice();
        if (price > maxPrice) revert SeatPriceAboveMax();

        if (holder != address(0)) {
            if (price > 0) bondToken.safeTransferFrom(msg.sender, holder, price);
            _removeCurator(holder);
        }
        _addCurator(msg.sender); // requires registration
        Curator storage c = _curators[msg.sender];
        if (bondAmount > 0) {
            bondToken.safeTransferFrom(msg.sender, address(this), bondAmount);
            c.bond += bondAmount;
            emit BondPosted(msg.sender, bondAmount, c.bond);
        }
        if (c.bond < _config.minBond) revert InsufficientBond();

        seatPrice = newPrice;
        taxPaidUntil = uint64(block.timestamp);
        ++seatSales;
        emit SeatBought(holder, msg.sender, price, newPrice);
        emit SeatPriceSet(msg.sender, newPrice);
    }

    /// @notice The holder re-prices their seat. A higher price costs more tax; a lower one invites a buyout.
    function setSeatPrice(uint256 newPrice) external nonReentrant {
        if (_config.seatTaxBpsPerDay == 0) revert NoSeatMarket();
        if (msg.sender != seatHolder()) revert NotSeatHolder();
        _settleSeatTax();
        seatPrice = newPrice;
        emit SeatPriceSet(msg.sender, newPrice);
    }

    /// @notice Pays the seat tax accrued so far from the holder's bond to the LPs. Anyone can call it.
    function settleSeatTax() external nonReentrant {
        _settleSeatTax();
    }

    /// @notice The active curator of a seat-market vault (address(0) if none).
    function seatHolder() public view returns (address) {
        for (uint256 i; i < _curatorList.length; ++i) {
            if (_curators[_curatorList[i]].active) return _curatorList[i];
        }
        return address(0);
    }

    /// @notice What buying the seat costs right now: the holder's price, or 0 if there is no holder or the holder
    ///         is suspended or has run out of bond.
    function currentSeatPrice() public view returns (uint256) {
        address holder = seatHolder();
        if (holder == address(0)) return 0;
        Curator storage c = _curators[holder];
        if (c.suspended || c.bond <= seatTaxOwed()) return 0;
        return seatPrice;
    }

    /// @notice Seat tax accrued since the last settlement, capped at the holder's bond.
    function seatTaxOwed() public view returns (uint256) {
        if (_config.seatTaxBpsPerDay == 0) return 0;
        address holder = seatHolder();
        if (holder == address(0) || _curators[holder].suspended) return 0;
        uint256 owed = seatPrice * _config.seatTaxBpsPerDay * (block.timestamp - taxPaidUntil) / (BPS * 1 days);
        uint256 bond = _curators[holder].bond;
        return owed > bond ? bond : owed;
    }

    /// @dev Moves accrued tax from the holder's bond to the vault's LPs. If the bond runs out, the seat is
    ///      foreclosed: its price drops to 0 and anyone can take it.
    function _settleSeatTax() internal {
        if (_config.seatTaxBpsPerDay == 0) return;
        uint256 owed = seatTaxOwed();
        taxPaidUntil = uint64(block.timestamp);
        if (owed == 0) return;
        address holder = seatHolder();
        Curator storage c = _curators[holder];
        c.bond -= owed;
        totalTaxPaid += owed;
        if (c.bond == 0) {
            seatPrice = 0;
            emit SeatPriceSet(holder, 0);
        }
        bondToken.forceApprove(address(vault), owed);
        vault.receiveSlash(owed, _config.bondIsCurrency0);
        emit SeatTaxPaid(holder, owed);
    }

    // ------------------------------------------------------------------
    // Curator set (vault owner, time-locked)
    // ------------------------------------------------------------------

    /// @notice Schedules adding (`add` = true) or removing a curator. Takes effect after `changeDelay`.
    function scheduleCuratorChange(address curator, bool add) external onlyOwner returns (uint256 changeId) {
        if (add) {
            if (_curators[curator].active) revert CuratorAlreadyActive();
            if (!registry.isRegistered(curator)) revert CuratorNotRegistered();
        } else if (!_curators[curator].active) {
            revert NotCurator();
        }
        changeId = _changes.length;
        uint64 eta = uint64(block.timestamp) + _config.changeDelay;
        _changes.push(CuratorChange(curator, add, eta, false));
        emit CuratorChangeScheduled(changeId, curator, add, eta);
    }

    /// @notice Applies a scheduled change once its delay has passed. Anyone can call it.
    function executeCuratorChange(uint256 changeId) external {
        if (changeId >= _changes.length) revert UnknownChange();
        CuratorChange storage ch = _changes[changeId];
        if (ch.done) revert UnknownChange();
        if (block.timestamp < ch.eta) revert ChangeNotReady();
        ch.done = true;
        if (ch.add) _addCurator(ch.curator);
        else _removeCurator(ch.curator);
    }

    /// @notice Cancels a scheduled change. Owner only.
    function cancelCuratorChange(uint256 changeId) external onlyOwner {
        if (changeId >= _changes.length || _changes[changeId].done) revert UnknownChange();
        _changes[changeId].done = true;
        emit CuratorChangeCancelled(changeId);
    }

    /// @notice Removes a suspended (slashed) curator immediately, so deposits can reopen.
    function removeSuspendedCurator(address curator) external onlyOwner {
        Curator storage c = _curators[curator];
        if (!c.active || !c.suspended) revert NotAuthorized();
        _removeCurator(curator);
    }

    function _addCurator(address curator) internal {
        if (curator == address(0) || !registry.isRegistered(curator)) revert CuratorNotRegistered();
        Curator storage c = _curators[curator];
        if (c.active) revert CuratorAlreadyActive();
        if (activeCuratorCount() >= MAX_CURATORS) revert TooManyCurators();
        if (_config.mode == Mode.Autonomous && activeCuratorCount() != 0) revert TooManyCurators();
        if (!c.listed) {
            c.listed = true;
            _curatorList.push(curator);
        }
        c.active = true;
        c.suspended = false;
        c.activatedAt = uint64(block.timestamp);
        c.removedAt = 0;
        c.lastActionAt = 0;
        registry.recordJoined(curator, address(vault));
        emit CuratorAdded(curator);
    }

    function _removeCurator(address curator) internal {
        Curator storage c = _curators[curator];
        c.active = false;
        c.removedAt = uint64(block.timestamp);
        registry.recordLeft(curator, address(vault));
        emit CuratorRemoved(curator);
    }

    function _requireActingCurator(address who) internal view {
        Curator storage c = _curators[who];
        if (!c.active) revert NotCurator();
        if (c.suspended) revert CuratorIsSuspended();
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    /// @inheritdoc IPactManager
    function depositsOpen() external view returns (bool) {
        uint256 active;
        address holder = _config.seatTaxBpsPerDay > 0 ? seatHolder() : address(0);
        uint256 owed = seatTaxOwed();
        for (uint256 i; i < _curatorList.length; ++i) {
            address a = _curatorList[i];
            Curator storage c = _curators[a];
            if (!c.active) continue;
            uint256 bond = a == holder ? c.bond - owed : c.bond;
            if (c.suspended || bond < _config.minBond) return false;
            ++active;
        }
        return active != 0;
    }

    function config() external view returns (Config memory) {
        return _config;
    }

    function mode() external view returns (Mode) {
        return _config.mode;
    }

    /// @notice Every address that was ever a curator of this vault (active or not).
    function curatorList() external view returns (address[] memory) {
        return _curatorList;
    }

    function curatorInfo(address curator) external view returns (Curator memory) {
        return _curators[curator];
    }

    function activeCuratorCount() public view returns (uint256 n) {
        for (uint256 i; i < _curatorList.length; ++i) {
            if (_curators[_curatorList[i]].active) ++n;
        }
    }

    function proposalCount() external view returns (uint256) {
        return _proposals.length;
    }

    function getProposal(uint256 id) external view returns (Proposal memory) {
        if (id >= _proposals.length) revert UnknownProposal();
        return _proposals[id];
    }

    function changeCount() external view returns (uint256) {
        return _changes.length;
    }

    function getChange(uint256 changeId) external view returns (CuratorChange memory) {
        if (changeId >= _changes.length) revert UnknownChange();
        return _changes[changeId];
    }

    function _max(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a : b;
    }
}
