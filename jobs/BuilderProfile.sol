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
 * BuilderProfile
 *
 * Stores a fully on-chain professional CV for each wallet.
 * One profile per address. Only the owner can update their profile.
 * All media is URL-only — no file upload.
 */
contract BuilderProfile {
    struct Profile {
        string displayName;
        string headline;
        string about;
        string skills;        // comma-separated skill tags
        string experience;    // plain text experience summary
        string portfolioUrls; // comma-separated URLs
        string github;
        string twitter;
        string website;
        string contactMethod; // e.g. "email:alice@example.com"
        string avatarUrl;
        string languages;     // comma-separated
        string country;
        string availability;  // "full-time" | "part-time" | "unavailable"
        string hourlyRate;    // human-readable, e.g. "50 USD/hr"
        uint256 updatedAt;
        bool exists;
    }

    mapping(address => Profile) private _profiles;
    address[] private _builders;

    event ProfileUpdated(address indexed builder);

    // ─────────────────────────────────────────────────────────────────────────
    //  Write
    // ─────────────────────────────────────────────────────────────────────────

    function setProfile(
        string calldata displayName,
        string calldata headline,
        string calldata about,
        string calldata skills,
        string calldata experience,
        string calldata portfolioUrls,
        string calldata github,
        string calldata twitter,
        string calldata website,
        string calldata contactMethod,
        string calldata avatarUrl,
        string calldata languages,
        string calldata country,
        string calldata availability,
        string calldata hourlyRate
    ) external {
        require(bytes(displayName).length > 0, "display name required");

        if (!_profiles[msg.sender].exists) {
            _builders.push(msg.sender);
        }

        Profile storage p = _profiles[msg.sender];
        p.displayName    = displayName;
        p.headline       = headline;
        p.about          = about;
        p.skills         = skills;
        p.experience     = experience;
        p.portfolioUrls  = portfolioUrls;
        p.github         = github;
        p.twitter        = twitter;
        p.website        = website;
        p.contactMethod  = contactMethod;
        p.avatarUrl      = avatarUrl;
        p.languages      = languages;
        p.country        = country;
        p.availability   = availability;
        p.hourlyRate     = hourlyRate;
        p.updatedAt      = block.timestamp;
        p.exists         = true;

        emit ProfileUpdated(msg.sender);
    }

    // ─────────────────────────────────────────────────────────────────────────
    //  Read
    // ─────────────────────────────────────────────────────────────────────────

    function getProfile(address builder) external view returns (Profile memory) {
        return _profiles[builder];
    }

    function hasProfile(address builder) external view returns (bool) {
        return _profiles[builder].exists;
    }

    function getBuilderCount() external view returns (uint256) {
        return _builders.length;
    }

    function getAllBuilders() external view returns (address[] memory) {
        return _builders;
    }
}
