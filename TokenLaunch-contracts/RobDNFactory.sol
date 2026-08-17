// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import "./RobDNPool.sol";
import "./RobDNToken.sol";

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

Security notes — v2 (hardened):

  [AUD-1]  tokenById[id] and idByToken[token] are set atomically in a single
           transaction and never mutated after creation. Their consistency is
           guaranteed by construction.

  [AUD-2]  creator field in TokenInfo is set once at creation from msg.sender and
           never has a setter. No privileged role can silently replace it.

  [AUD-3]  createPool() requires that BOTH totalPrimaryRaised == fundingTarget AND
           totalPrimarySold == saleTokenCap. Either condition alone is insufficient
           because primary pricing enforces their equivalence, but we check both for
           defense-in-depth against any future token implementation drift.

  [AUD-4]  The pool is deployed freshly (new RobDNPool(...)) and then bound to the
           token via token.initializePool(poolAddress). The factory cannot substitute
           an arbitrary malicious pool because initializePool() is onlyFactory and
           the factory always deploys a canonical RobDNPool.

  [AUD-5]  POOL_CREATION_FEE is forwarded to platformOperator before token creation.
           If the transfer fails, the entire createToken() transaction reverts and no
           token is created, keeping all mappings consistent.

  [AUD-6]  domainContract.balanceOf(msg.sender) > 0 is checked only at the time of
           createToken(). If the caller subsequently sells or transfers all domains,
           the creator association for the token is NOT revoked. This is intentional:
           the creator identity is determined at launch time.

*/

/**
 * @title RobDNFactory
 * @notice The only manually deployed contract in Token Launch.
 *         Deploys and registers RobDNToken and RobDNPool instances.
 */
contract RobDNFactory is ReentrancyGuard {
    uint256 public constant POOL_CREATION_FEE = 0.0002 ether;

    IERC721 public immutable domainContract;
    address public immutable platformFeeRecipient;
    address public immutable platformOperator;
    uint256 private _tokenIds;

    /// @notice Maps token ID → token address. Consistent with idByToken.
    mapping(uint256 => address) public tokenById;
    /// @notice Maps token address → token ID. Consistent with tokenById.
    mapping(address => uint256) public idByToken;

    struct TokenInfo {
        uint256 id;
        address token;
        address creator;
        address pool;
        uint256 primaryPrice;
        uint256 fundingTarget;
        uint256 saleStartTime;
        uint256 saleEndTime;
        uint256 createdAt;
        bool poolCreated;
    }

    mapping(uint256 => TokenInfo) public tokenInfo;

    event TokenCreated(
        uint256 indexed tokenId,
        address indexed token,
        address indexed creator,
        uint256 primaryPrice,
        uint256 fundingTarget
    );
    event PoolCreated(
        uint256 indexed tokenId,
        address indexed token,
        address indexed pool
    );

    /**
     * @notice Caller must hold at least one Rob Domain NFT to create a token.
     * @dev    Ownership is checked only at token creation time (see [AUD-6]).
     */
    modifier onlyDomainOwner() {
        require(
            domainContract.balanceOf(msg.sender) > 0,
            "RobDNFactory: must own domain"
        );
        _;
    }

    constructor(
        address domainContract_,
        address platformFeeRecipient_,
        address platformOperator_
    ) {
        require(domainContract_        != address(0), "RobDNFactory: invalid domain");
        require(platformFeeRecipient_  != address(0), "RobDNFactory: invalid platform");
        require(platformOperator_      != address(0), "RobDNFactory: invalid operator");
        domainContract       = IERC721(domainContract_);
        platformFeeRecipient = platformFeeRecipient_;
        platformOperator     = platformOperator_;
    }

    // ─── Token creation ────────────────────────────────────────────────────────

    /**
     * @notice Create a new token launch. Requires domain ownership and the pool
     *         creation fee paid in ETH.
     *
     * @dev    tokenById and idByToken are populated atomically in the same call
     *         and are never modified after creation [AUD-1].
     *
     * @return tokenId      Sequential token ID (1-indexed).
     * @return tokenAddress Address of the newly deployed RobDNToken contract.
     */
    function createToken(
        string calldata name_,
        string calldata symbol_,
        string calldata logoUrl_,
        string calldata description_,
        uint256 primaryPrice_,
        uint256 fundingTarget_,
        uint256 saleStartTime_,
        uint256 saleEndTime_
    )
        external
        payable
        nonReentrant
        onlyDomainOwner
        returns (uint256 tokenId, address tokenAddress)
    {
        require(msg.value == POOL_CREATION_FEE,          "RobDNFactory: incorrect pool fee");
        require(saleEndTime_ > saleStartTime_,           "RobDNFactory: invalid sale window");
        require(saleStartTime_ >= block.timestamp,       "RobDNFactory: sale already started");

        // [AUD-5] Fee forwarded first; if transfer fails, nothing is created.
        (bool feeSent, ) = payable(platformOperator).call{value: msg.value}("");
        require(feeSent, "RobDNFactory: operator fee transfer failed");

        _tokenIds += 1;
        tokenId = _tokenIds;

        RobDNToken token = new RobDNToken(
            tokenId,
            name_,
            symbol_,
            logoUrl_,
            description_,
            msg.sender,
            address(this),
            platformFeeRecipient,
            primaryPrice_,
            fundingTarget_,
            saleStartTime_,
            saleEndTime_
        );
        tokenAddress = address(token);

        // [AUD-1] Both mappings set atomically in this single transaction.
        tokenById[tokenId]     = tokenAddress;
        idByToken[tokenAddress] = tokenId;

        // [AUD-2] creator set from msg.sender; no setter exists on TokenInfo.
        tokenInfo[tokenId] = TokenInfo({
            id:           tokenId,
            token:        tokenAddress,
            creator:      msg.sender,
            pool:         address(0),
            primaryPrice: primaryPrice_,
            fundingTarget: fundingTarget_,
            saleStartTime: saleStartTime_,
            saleEndTime:   saleEndTime_,
            createdAt:     block.timestamp,
            poolCreated:   false
        });

        emit TokenCreated(tokenId, tokenAddress, msg.sender, primaryPrice_, fundingTarget_);
    }

    // ─── Pool creation ─────────────────────────────────────────────────────────

    /**
     * @notice Deploy a new RobDNPool for the given token and initialize it with
     *         the token's accumulated primary-sale funds.
     *
     * @dev    Only the platformOperator may trigger this [AUD-4].
     *         Requires the token to have reached both its funding target AND its
     *         sale token cap [AUD-3].
     *         The pool address is a freshly deployed canonical RobDNPool; the
     *         factory cannot substitute a malicious implementation [AUD-4].
     *
     * @param tokenId  The ID of the token whose pool should be created.
     * @return poolAddress Address of the newly deployed RobDNPool.
     */
    function createPool(uint256 tokenId)
        external
        nonReentrant
        returns (address poolAddress)
    {
        require(msg.sender == platformOperator, "RobDNFactory: not operator");

        TokenInfo storage info = tokenInfo[tokenId];
        require(info.token != address(0),  "RobDNFactory: invalid token id");
        require(!info.poolCreated,         "RobDNFactory: pool already created");

        RobDNToken token = RobDNToken(payable(info.token));

        // [AUD-3] Defense-in-depth: verify both conditions independently.
        require(
            token.totalPrimaryRaised() == token.fundingTarget(),
            "RobDNFactory: funding target not reached"
        );
        require(
            token.totalPrimarySold() == token.saleTokenCap(),
            "RobDNFactory: sale cap not reached"
        );

        // [AUD-4] Pool is always a freshly deployed canonical RobDNPool.
        RobDNPool pool = new RobDNPool(
            info.token,
            info.creator,
            platformFeeRecipient
        );
        poolAddress = address(pool);

        // Pool creation updates factory state before the token.initializePool()
        // external call. If initializePool() reverts, the entire tx reverts
        // (including these assignments), leaving the factory in its prior state.
        info.pool        = poolAddress;
        info.poolCreated = true;

        // initializePool() is onlyFactory; the pool is also the correct recipient.
        token.initializePool(poolAddress);

        emit PoolCreated(tokenId, info.token, poolAddress);
    }

    // ─── Views ─────────────────────────────────────────────────────────────────

    function getToken(uint256 tokenId) external view returns (TokenInfo memory) {
        require(tokenId > 0 && tokenId <= _tokenIds, "RobDNFactory: invalid id");
        return tokenInfo[tokenId];
    }

    function getAllTokens() external view returns (TokenInfo[] memory tokens) {
        tokens = new TokenInfo[](_tokenIds);
        for (uint256 i = 0; i < _tokenIds; i++) {
            tokens[i] = tokenInfo[i + 1];
        }
    }

    function getTokensByCreator(address creator_)
        external
        view
        returns (TokenInfo[] memory tokens)
    {
        uint256 count;
        for (uint256 i = 1; i <= _tokenIds; i++) {
            if (tokenInfo[i].creator == creator_) count++;
        }
        tokens = new TokenInfo[](count);
        uint256 index;
        for (uint256 i = 1; i <= _tokenIds; i++) {
            if (tokenInfo[i].creator == creator_) {
                tokens[index++] = tokenInfo[i];
            }
        }
    }

    function totalTokens() external view returns (uint256) {
        return _tokenIds;
    }
}
