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
 * Application
 *
 * Stores on-chain job applications.
 * Security:
 *   - One application per (jobId, applicant) pair — enforced by hasApplied mapping.
 *   - Only the employer (verified live via JobBoard) can accept or reject.
 *   - Cannot apply to a closed or deleted job — verified live via JobBoard.
 */

interface IJobBoard {
    /// Returns the employer address for a given job.
    function getJobEmployer(uint256 jobId) external view returns (address);
    /// Returns true if the job is currently Open.
    function getJobOpen(uint256 jobId) external view returns (bool);
    function getJobEncryptionPublicKey(uint256 jobId) external view returns (string memory);
}

contract Application {
    enum AppStatus { Pending, Accepted, Rejected }

    struct App {
        uint256 id;
        uint256 jobId;
        address employer;   // cached at application time for efficient access control
        address applicant;
        string  encryptedCoverLetter;
        string  applicantPublicKey;
        string  employerPublicKey;
        AppStatus status;
        uint256 createdAt;
    }

    IJobBoard public immutable jobBoard;

    uint256 public appCount;
    mapping(uint256 => App) private _applications;

    /// jobId → applicant → true if already applied
    mapping(uint256 => mapping(address => bool)) public hasApplied;
    /// jobId → applicant → application id (0 if none)
    mapping(uint256 => mapping(address => uint256)) public applicationIdOf;

    event ApplicationSubmitted(uint256 indexed appId, uint256 indexed jobId, address indexed applicant);
    event ApplicationAccepted(uint256 indexed appId, uint256 indexed jobId, address indexed applicant);
    event ApplicationRejected(uint256 indexed appId, uint256 indexed jobId, address indexed applicant);

    constructor(address _jobBoard) {
        require(_jobBoard != address(0), "invalid job board");
        jobBoard = IJobBoard(_jobBoard);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Write
    // ─────────────────────────────────────────────────────────────────────────

    function applyToJob(
        uint256 jobId,
        string calldata encryptedCoverLetter,
        string calldata applicantPublicKey
    ) external returns (uint256) {
        require(!hasApplied[jobId][msg.sender],   "already applied");
        require(jobBoard.getJobOpen(jobId),       "job not open");

        address employer = jobBoard.getJobEmployer(jobId);
        require(employer != msg.sender, "employer cannot apply to own job");
        require(bytes(encryptedCoverLetter).length > 0, "encrypted cover letter required");
        require(bytes(applicantPublicKey).length > 0, "applicant key required");

        // Effects
        hasApplied[jobId][msg.sender] = true;
        appCount++;
        _applications[appCount] = App({
            id:          appCount,
            jobId:       jobId,
            employer:    employer,
            applicant:   msg.sender,
            encryptedCoverLetter: encryptedCoverLetter,
            applicantPublicKey: applicantPublicKey,
            employerPublicKey: jobBoard.getJobEncryptionPublicKey(jobId),
            status:      AppStatus.Pending,
            createdAt:   block.timestamp
        });
        applicationIdOf[jobId][msg.sender] = appCount;

        emit ApplicationSubmitted(appCount, jobId, msg.sender);
        return appCount;
    }

    function acceptApplication(uint256 appId) external {
        App storage app = _applications[appId];
        require(app.id > 0,                          "app not found");
        require(app.status == AppStatus.Pending,     "not pending");
        require(app.employer == msg.sender,          "not employer");

        app.status = AppStatus.Accepted;
        emit ApplicationAccepted(appId, app.jobId, app.applicant);
    }

    function rejectApplication(uint256 appId) external {
        App storage app = _applications[appId];
        require(app.id > 0,                          "app not found");
        require(app.status == AppStatus.Pending,     "not pending");
        require(app.employer == msg.sender,          "not employer");

        app.status = AppStatus.Rejected;
        emit ApplicationRejected(appId, app.jobId, app.applicant);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Read
    // ─────────────────────────────────────────────────────────────────────────

    function getApplication(uint256 appId) external view returns (App memory) {
        require(_applications[appId].id > 0, "app not found");
        return _applications[appId];
    }

    function getApplicationsByJob(uint256 jobId) external view returns (App[] memory) {
        uint256 count;
        for (uint256 i = 1; i <= appCount; i++) {
            if (_applications[i].jobId == jobId) count++;
        }
        App[] memory result = new App[](count);
        uint256 idx;
        for (uint256 i = 1; i <= appCount; i++) {
            if (_applications[i].jobId == jobId) result[idx++] = _applications[i];
        }
        return result;
    }

    function getApplicationsByBuilder(address builder) external view returns (App[] memory) {
        uint256 count;
        for (uint256 i = 1; i <= appCount; i++) {
            if (_applications[i].applicant == builder) count++;
        }
        App[] memory result = new App[](count);
        uint256 idx;
        for (uint256 i = 1; i <= appCount; i++) {
            if (_applications[i].applicant == builder) result[idx++] = _applications[i];
        }
        return result;
    }
}
