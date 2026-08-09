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
 * JobBoard
 *
 * Manages job postings. Jobs are numbered sequentially starting at 1.
 * Only the employer who created a job may edit, close, reopen, or delete it.
 * Deleted jobs are hidden from views but their data is retained on-chain.
 */
contract JobBoard {
    enum JobStatus { Open, Closed, Deleted }

    struct Job {
        uint256 id;
        address employer;
        string title;
        string category;
        string description;
        string requirements;
        string encryptionPublicKey;
        uint256 budget;       // wei — 0 means "negotiable"
        string budgetDisplay; // human-readable, e.g. "0.5 ETH" or "Negotiable"
        JobStatus status;
        uint256 deadline;     // unix timestamp, 0 = no deadline
        uint256 createdAt;
        uint256 updatedAt;
    }

    uint256 public jobCount;
    mapping(uint256 => Job) private _jobs;
    address public owner;
    address public escrowContract;

    event JobCreated(uint256 indexed jobId, address indexed employer, string category);
    event JobUpdated(uint256 indexed jobId);
    event JobClosed(uint256 indexed jobId);
    event JobReopened(uint256 indexed jobId);
    event JobDeleted(uint256 indexed jobId);
    event EscrowContractUpdated(address indexed escrowContract);

    constructor() {
        owner = msg.sender;
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Modifiers
    // ─────────────────────────────────────────────────────────────────────────

    modifier onlyEmployer(uint256 jobId) {
        require(_jobs[jobId].employer == msg.sender, "not employer");
        _;
    }

    modifier jobExists(uint256 jobId) {
        require(jobId > 0 && jobId <= jobCount, "job not found");
        require(_jobs[jobId].status != JobStatus.Deleted, "job deleted");
        _;
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    modifier onlyEscrow() {
        require(msg.sender == escrowContract, "not escrow");
        _;
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Write
    // ─────────────────────────────────────────────────────────────────────────

    /// Sets the JobEscrow contract that may close jobs after final release.
    function setEscrowContract(address escrow) external onlyOwner {
        require(escrow != address(0), "invalid escrow");
        escrowContract = escrow;
        emit EscrowContractUpdated(escrow);
    }

    function createJob(
        string calldata title,
        string calldata category,
        string calldata description,
        string calldata requirements,
        string calldata encryptionPublicKey,
        uint256 budget,
        string calldata budgetDisplay,
        uint256 deadline
    ) external returns (uint256) {
        require(bytes(title).length > 0,    "title required");
        require(bytes(category).length > 0, "category required");
        require(bytes(encryptionPublicKey).length > 0, "encryption key required");

        jobCount++;
        _jobs[jobCount] = Job({
            id:            jobCount,
            employer:      msg.sender,
            title:         title,
            category:      category,
            description:   description,
            requirements:  requirements,
            encryptionPublicKey: encryptionPublicKey,
            budget:        budget,
            budgetDisplay: budgetDisplay,
            status:        JobStatus.Open,
            deadline:      deadline,
            createdAt:     block.timestamp,
            updatedAt:     block.timestamp
        });

        emit JobCreated(jobCount, msg.sender, category);
        return jobCount;
    }

    function editJob(
        uint256 jobId,
        string calldata title,
        string calldata category,
        string calldata description,
        string calldata requirements,
        string calldata encryptionPublicKey,
        uint256 budget,
        string calldata budgetDisplay,
        uint256 deadline
    ) external onlyEmployer(jobId) jobExists(jobId) {
        require(_jobs[jobId].status == JobStatus.Open, "only open jobs can be edited");
        require(bytes(title).length > 0,    "title required");
        require(bytes(category).length > 0, "category required");
        require(bytes(encryptionPublicKey).length > 0, "encryption key required");

        Job storage j = _jobs[jobId];
        j.title         = title;
        j.category      = category;
        j.description   = description;
        j.requirements  = requirements;
        j.encryptionPublicKey = encryptionPublicKey;
        j.budget        = budget;
        j.budgetDisplay = budgetDisplay;
        j.deadline      = deadline;
        j.updatedAt     = block.timestamp;

        emit JobUpdated(jobId);
    }

    function closeJob(uint256 jobId) external onlyEmployer(jobId) jobExists(jobId) {
        require(_jobs[jobId].status == JobStatus.Open, "already closed");
        _jobs[jobId].status    = JobStatus.Closed;
        _jobs[jobId].updatedAt = block.timestamp;
        emit JobClosed(jobId);
    }

    /// Called by JobEscrow after the final escrow for a job is resolved.
    /// Closing an already-closed job is intentionally a no-op so an employer
    /// can still close a job manually without blocking escrow settlement.
    function closeJobFromEscrow(uint256 jobId) external onlyEscrow {
        require(jobId > 0 && jobId <= jobCount, "job not found");
        if (_jobs[jobId].status != JobStatus.Open) return;

        _jobs[jobId].status    = JobStatus.Closed;
        _jobs[jobId].updatedAt = block.timestamp;
        emit JobClosed(jobId);
    }

    function reopenJob(uint256 jobId) external onlyEmployer(jobId) jobExists(jobId) {
        require(_jobs[jobId].status == JobStatus.Closed, "not closed");
        _jobs[jobId].status    = JobStatus.Open;
        _jobs[jobId].updatedAt = block.timestamp;
        emit JobReopened(jobId);
    }

    function deleteJob(uint256 jobId) external onlyEmployer(jobId) jobExists(jobId) {
        _jobs[jobId].status    = JobStatus.Deleted;
        _jobs[jobId].updatedAt = block.timestamp;
        emit JobDeleted(jobId);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Read
    // ─────────────────────────────────────────────────────────────────────────

    function getJob(uint256 jobId) external view returns (Job memory) {
        require(jobId > 0 && jobId <= jobCount, "job not found");
        return _jobs[jobId];
    }

    /// Returns employer address — used by Application contract for access control.
    function getJobEmployer(uint256 jobId) external view returns (address) {
        require(jobId > 0 && jobId <= jobCount, "job not found");
        return _jobs[jobId].employer;
    }

    /// Returns the agreed budget in wei for escrow funding.
    function getJobBudget(uint256 jobId) external view returns (uint256) {
        require(jobId > 0 && jobId <= jobCount, "job not found");
        return _jobs[jobId].budget;
    }

    /// Returns true if the job exists and is currently Open.
    function getJobOpen(uint256 jobId) external view returns (bool) {
        if (jobId == 0 || jobId > jobCount) return false;
        return _jobs[jobId].status == JobStatus.Open;
    }

    function getJobEncryptionPublicKey(uint256 jobId) external view returns (string memory) {
        require(jobId > 0 && jobId <= jobCount, "job not found");
        return _jobs[jobId].encryptionPublicKey;
    }


    /// All non-deleted jobs (for server-side batch read).
    function getAllJobs() external view returns (Job[] memory) {
        uint256 count;
        for (uint256 i = 1; i <= jobCount; i++) {
            if (_jobs[i].status != JobStatus.Deleted) count++;
        }
        Job[] memory result = new Job[](count);
        uint256 idx;
        for (uint256 i = 1; i <= jobCount; i++) {
            if (_jobs[i].status != JobStatus.Deleted) result[idx++] = _jobs[i];
        }
        return result;
    }

    /// All non-deleted jobs belonging to a specific employer.
    function getJobsByEmployer(address employer) external view returns (Job[] memory) {
        uint256 count;
        for (uint256 i = 1; i <= jobCount; i++) {
            if (_jobs[i].employer == employer && _jobs[i].status != JobStatus.Deleted) count++;
        }
        Job[] memory result = new Job[](count);
        uint256 idx;
        for (uint256 i = 1; i <= jobCount; i++) {
            if (_jobs[i].employer == employer && _jobs[i].status != JobStatus.Deleted) {
                result[idx++] = _jobs[i];
            }
        }
        return result;
    }
}
