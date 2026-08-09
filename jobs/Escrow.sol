// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

/*

██████╗  ██████╗ ██████╗     ██████╗  ██████╗ ███╗   ███╗ █████╗ ██╗███╗   ██╗███████╗
██╔══██╗██╔═══██╗██╔══██╗    ██╔══██╗██╔═══██╗████╗ ████║██╔══██╗██║████╗  ██║██╔════╝
██████╔╝██║   ██║██████╔╝    ██║  ██║██║   ██║██╔████╔██║███████║██║██╔██╗ ██║███████╗
██╔══██╗██║   ██║██╔══██╗    ██║  ██║██║   ██║██║╚██╔╝██║██╔══██║██║██║╚██╗██║╚════██║
██║  ██║╚██████╔╝██████╔╝    ██████╔╝╚██████╔╝██║ ╚═╝ ██║██║  ██║██║██║ ╚████║███████║
╚═╝  ╚═╝ ╚═════╝ ╚═════╝     ╚═════╝  ╚═════╝ ╚═╝     ╚═╝╚═╝  ╚═╝╚═╝╚═╝  ╚═══╝╚══════╝

──────────────────────────────────────────────────────────────────────────────────────

Rob Domains Protocol
https://robdn.com

Official smart contracts powering the Rob Domains ecosystem.

──────────────────────────────────────────────────────────────────────────────────────

*/

/**
 * JobEscrow
 *
 * Secure payment escrow for the Web3 Job Market.
 *
 * Security measures:
 *   - Inline ReentrancyGuard (no external import needed)
 *   - Pull payment pattern — funds are never pushed; recipients call withdraw()
 *   - Checks-Effects-Interactions — all state changes precede any value transfer
 *   - No way for funds to get stuck: employer can always cancel an Active escrow
 *   - No self-escrow: builder != employer enforced at creation
 *   - Zero-value deposits rejected
 *   - Status machine prevents double-completion and double-refund
 *
 * Escrow lifecycle:
 *   Employer creates escrow with ETH deposit → Active
 *   Builder starts work (signals intent, emits event) → Active
 *   Builder submits delivery with URL(s) → Delivered
 *   Employer approves → Completed; builder's pendingWithdrawal += amount
 *   OR Employer cancels (Active or Delivered) → Cancelled; employer's pendingWithdrawal += amount
 *   Recipient calls withdraw() to claim their ETH
 */

abstract contract ReentrancyGuard {
    uint256 private constant _NOT_ENTERED = 1;
    uint256 private constant _ENTERED     = 2;
    uint256 private _status;

    constructor() {
        _status = _NOT_ENTERED;
    }

    modifier nonReentrant() {
        require(_status != _ENTERED, "ReentrancyGuard: reentrant call");
        _status = _ENTERED;
        _;
        _status = _NOT_ENTERED;
    }
}

interface IJobBoardEscrow {
    function getJobBudget(uint256 jobId) external view returns (uint256);
    function closeJobFromEscrow(uint256 jobId) external;
}

contract JobEscrow is ReentrancyGuard {
    enum EscrowStatus { Active, Delivered, Completed, Cancelled }

    struct EscrowItem {
        uint256       id;
        uint256       jobId;
        uint256       applicationId;
        address       employer;
        address       builder;
        uint256       amount;
        EscrowStatus  status;
        string        encryptedDeliveryNote;
        string        employerPublicKey;
        string        builderPublicKey;
        uint256       createdAt;
        uint256       updatedAt;
    }

    uint256 public escrowCount;
    mapping(uint256 => EscrowItem) private _escrows;

    /// Pull-payment ledger — tracks how much each address may withdraw.
    mapping(address => uint256) private _pendingWithdrawals;
    /// Per-recipient/job ledger used to identify which job releases are
    /// included in an aggregate withdraw() call.
    mapping(address => mapping(uint256 => uint256)) private _pendingReleasesByJob;
    mapping(uint256 => uint256) private _jobPendingReleaseAmount;
    mapping(uint256 => bool) private _jobHasReleasedEscrow;
    IJobBoardEscrow public immutable jobBoard;

    event EscrowCreated(uint256 indexed escrowId, uint256 indexed jobId, address employer, address builder, uint256 amount);
    event WorkStarted(uint256 indexed escrowId, address builder);
    event DeliverySubmitted(uint256 indexed escrowId, string encryptedDeliveryNote);
    event PaymentReleased(uint256 indexed escrowId, address indexed builder, uint256 amount);
    event EscrowCancelled(uint256 indexed escrowId, address indexed employer, uint256 refund);
    event Withdrawn(address indexed recipient, uint256 amount);

    constructor(address _jobBoard) {
        require(_jobBoard != address(0), "invalid job board");
        jobBoard = IJobBoardEscrow(_jobBoard);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Modifiers
    // ─────────────────────────────────────────────────────────────────────────

    modifier onlyEmployer(uint256 escrowId) {
        require(_escrows[escrowId].employer == msg.sender, "not employer");
        _;
    }

    modifier onlyBuilder(uint256 escrowId) {
        require(_escrows[escrowId].builder == msg.sender, "not builder");
        _;
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Write — employer
    // ─────────────────────────────────────────────────────────────────────────

    /**
     * Employer creates an escrow and deposits ETH in one transaction.
     * Status starts as Active immediately.
     */
    function createEscrow(
        uint256 jobId,
        uint256 applicationId,
        address builder,
        string calldata employerPublicKey,
        string calldata builderPublicKey
    ) external payable nonReentrant returns (uint256) {
        uint256 requiredAmount = jobBoard.getJobBudget(jobId);
        require(requiredAmount > 0,       "job budget required");
        require(msg.value == requiredAmount, "deposit must equal job budget");
        require(builder != address(0),    "invalid builder address");
        require(builder != msg.sender,    "cannot escrow to yourself");
        require(bytes(employerPublicKey).length > 0, "employer key required");
        require(bytes(builderPublicKey).length > 0, "builder key required");

        // Effects
        escrowCount++;
        _escrows[escrowCount] = EscrowItem({
            id:            escrowCount,
            jobId:         jobId,
            applicationId: applicationId,
            employer:      msg.sender,
            builder:       builder,
            amount:        msg.value,
            status:        EscrowStatus.Active,
            encryptedDeliveryNote: "",
            employerPublicKey: employerPublicKey,
            builderPublicKey: builderPublicKey,
            createdAt:     block.timestamp,
            updatedAt:     block.timestamp
        });

        emit EscrowCreated(escrowCount, jobId, msg.sender, builder, msg.value);
        return escrowCount;
    }

    /**
     * Employer approves delivery — credits builder's pending withdrawal.
     * Must be in Delivered status.
     */
    function approveDelivery(uint256 escrowId) external onlyEmployer(escrowId) nonReentrant {
        EscrowItem storage e = _escrows[escrowId];
        require(e.status == EscrowStatus.Delivered, "not in delivered status");

        // Checks-Effects-Interactions
        uint256 amount  = e.amount;
        address builder = e.builder;

        e.status    = EscrowStatus.Completed;
        e.amount    = 0;
        e.updatedAt = block.timestamp;

        _pendingWithdrawals[builder] += amount;
        _pendingReleasesByJob[builder][e.jobId] += amount;
        _jobPendingReleaseAmount[e.jobId] += amount;
        _jobHasReleasedEscrow[e.jobId] = true;

        emit PaymentReleased(escrowId, builder, amount);
    }

    /**
     * Employer cancels — refunds their deposit to their pending withdrawal.
     * Allowed in Active or Delivered status (if employer disputes the delivery).
     */
    function cancelEscrow(uint256 escrowId) external onlyEmployer(escrowId) nonReentrant {
        EscrowItem storage e = _escrows[escrowId];
        require(
            e.status == EscrowStatus.Active || e.status == EscrowStatus.Delivered,
            "cannot cancel in current status"
        );

        // Checks-Effects-Interactions
        uint256 amount   = e.amount;
        address employer = e.employer;

        e.status    = EscrowStatus.Cancelled;
        e.amount    = 0;
        e.updatedAt = block.timestamp;

        _pendingWithdrawals[employer] += amount;

        emit EscrowCancelled(escrowId, employer, amount);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Write — builder
    // ─────────────────────────────────────────────────────────────────────────

    /**
     * Builder signals they have started work. Emits an event for notifications.
     * Does not change status (already Active).
     */
    function startWork(uint256 escrowId) external onlyBuilder(escrowId) nonReentrant {
        EscrowItem storage e = _escrows[escrowId];
        require(e.status == EscrowStatus.Active, "escrow not active");
        require(e.amount == jobBoard.getJobBudget(e.jobId), "escrow not fully funded");
        e.updatedAt = block.timestamp;
        emit WorkStarted(escrowId, msg.sender);
    }

    /**
     * Builder submits their delivery as a string of URLs (comma-separated or newline-separated).
     * Transitions status from Active → Delivered.
     */
    function submitDelivery(uint256 escrowId, string calldata encryptedDeliveryNote)
        external
        onlyBuilder(escrowId)
        nonReentrant
    {
        EscrowItem storage e = _escrows[escrowId];
        require(e.status == EscrowStatus.Active,       "escrow not active");
        require(bytes(encryptedDeliveryNote).length > 0, "encrypted delivery required");

        // Effects before any external call
        e.status       = EscrowStatus.Delivered;
        e.encryptedDeliveryNote = encryptedDeliveryNote;
        e.updatedAt    = block.timestamp;

        emit DeliverySubmitted(escrowId, encryptedDeliveryNote);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Pull payment withdrawal — callable by anyone with a balance
    // ─────────────────────────────────────────────────────────────────────────

    function withdraw() external nonReentrant {
        uint256 amount = _pendingWithdrawals[msg.sender];
        require(amount > 0, "nothing to withdraw");

        // Checks-Effects-Interactions: zero balance before transfer
        _pendingWithdrawals[msg.sender] = 0;

        // A single withdrawal may contain releases from multiple jobs. Track
        // each affected job before the transfer so its close decision can be
        // made only after the transfer succeeds.
        uint256[] memory releasedJobIds = new uint256[](escrowCount);
        uint256 releasedJobCount;
        for (uint256 i = 1; i <= escrowCount; i++) {
            EscrowItem storage e = _escrows[i];
            if (e.builder != msg.sender) continue;

            uint256 jobAmount = _pendingReleasesByJob[msg.sender][e.jobId];
            if (jobAmount == 0) continue;

            _pendingReleasesByJob[msg.sender][e.jobId] = 0;
            _jobPendingReleaseAmount[e.jobId] -= jobAmount;
            releasedJobIds[releasedJobCount++] = e.jobId;
        }

        (bool success, ) = payable(msg.sender).call{value: amount}("");
        require(success, "ETH transfer failed");

        // The transfer has succeeded: close only jobs whose final released
        // funds were claimed and whose escrows are all terminal.
        for (uint256 i = 0; i < releasedJobCount; i++) {
            uint256 jobId = releasedJobIds[i];
            if (
                _jobHasReleasedEscrow[jobId] &&
                _jobPendingReleaseAmount[jobId] == 0 &&
                _allEscrowsResolved(jobId)
            ) {
                jobBoard.closeJobFromEscrow(jobId);
            }
        }

        emit Withdrawn(msg.sender, amount);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Read
    // ─────────────────────────────────────────────────────────────────────────

    function getEscrow(uint256 escrowId) external view returns (EscrowItem memory) {
        require(escrowId > 0 && escrowId <= escrowCount, "escrow not found");
        return _escrows[escrowId];
    }

    function pendingWithdrawal(address account) external view returns (uint256) {
        return _pendingWithdrawals[account];
    }

    function getEscrowsByEmployer(address employer) external view returns (EscrowItem[] memory) {
        uint256 count;
        for (uint256 i = 1; i <= escrowCount; i++) {
            if (_escrows[i].employer == employer) count++;
        }
        EscrowItem[] memory result = new EscrowItem[](count);
        uint256 idx;
        for (uint256 i = 1; i <= escrowCount; i++) {
            if (_escrows[i].employer == employer) result[idx++] = _escrows[i];
        }
        return result;
    }

    function getEscrowsByBuilder(address builder) external view returns (EscrowItem[] memory) {
        uint256 count;
        for (uint256 i = 1; i <= escrowCount; i++) {
            if (_escrows[i].builder == builder) count++;
        }
        EscrowItem[] memory result = new EscrowItem[](count);
        uint256 idx;
        for (uint256 i = 1; i <= escrowCount; i++) {
            if (_escrows[i].builder == builder) result[idx++] = _escrows[i];
        }
        return result;
    }

    function getEscrowsByJob(uint256 jobId) external view returns (EscrowItem[] memory) {
        uint256 count;
        for (uint256 i = 1; i <= escrowCount; i++) {
            if (_escrows[i].jobId == jobId) count++;
        }
        EscrowItem[] memory result = new EscrowItem[](count);
        uint256 idx;
        for (uint256 i = 1; i <= escrowCount; i++) {
            if (_escrows[i].jobId == jobId) result[idx++] = _escrows[i];
        }
        return result;
    }

    function _allEscrowsResolved(uint256 jobId) internal view returns (bool) {
        bool hasEscrow;
        for (uint256 i = 1; i <= escrowCount; i++) {
            if (_escrows[i].jobId != jobId) continue;
            hasEscrow = true;
            if (
                _escrows[i].status == EscrowStatus.Active ||
                _escrows[i].status == EscrowStatus.Delivered
            ) {
                return false;
            }
        }
        return hasEscrow;
    }
}
