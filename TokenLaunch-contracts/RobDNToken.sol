// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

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

  [FIX-1]  refund() — Checks-Effects-Interactions (CEI) strictly enforced.
           saleActive / refundActive flags are reset BEFORE the external ETH call.
           Although nonReentrant already guards against reentrancy, following CEI
           removes any theoretical risk even if the guard were somehow bypassed.

  [FIX-2]  initializePool() — Liquidity tokens are minted directly to the pool
           address (not to address(this) then transferred). This removes the
           intermediate state where the token contract temporarily holds tokens
           it is about to hand off, eliminating a phantom-balance window.

  [FIX-3]  initializePool() — Token transfer to the pool is executed before the
           ETH call to pool.initialize(). If initialize() reverts, the token
           _transfer has already been rolled back atomically by the EVM. State
           never becomes inconsistent between the token and pool contracts.

  [FIX-4]  buyPrimary() — Redundant !poolCreated check removed (isSaleOpen()
           already includes !poolCreated). Keeping it was not harmful, but the
           redundancy was misleading.

  [AUDIT]  refund() deliberately uses the caller's current balance, not purchase
           history. This is an intentional design decision (see protocol spec).
           The accounting invariants are proven in the test suite.

*/


interface IRobDNPool {
    function initialize(uint256 tokenAmount) external payable;
}

/**
 * @title RobDNToken
 * @notice One isolated ERC-20 token launch with an on-chain primary sale.
 *
 * Primary-sale tokens are minted only when ETH is received. Refunds use the
 * caller's current balance, not a historical purchase record, so transferred
 * tokens remain refundable before pool creation.
 *
 * Supply invariant (always holds):
 *   totalSupply == totalPrimarySold   (before pool creation)
 *   After pool creation, an additional liquidityTokenAmount is permanently held
 *   by the pool contract and never re-enters the token contract.
 *
 * ETH invariant (always holds before pool creation):
 *   address(this).balance == totalPrimaryRaised
 */
contract RobDNToken is ERC20, ReentrancyGuard {
    uint256 public constant UNIT = 1e18;

    address public immutable creator;
    address public immutable factory;
    address public immutable platformFeeRecipient;
    uint256 public immutable tokenId;
    uint256 public immutable primaryPrice;
    uint256 public immutable fundingTarget;
    uint256 public immutable saleTokenCap;
    uint256 public immutable liquidityTokenAmount;
    uint256 public immutable saleStartTime;
    uint256 public immutable saleEndTime;

    uint256 public totalPrimarySold;
    uint256 public totalPrimaryRaised;
    uint256 public createdAt;
    uint256 public poolCreatedAt;

    bool public saleActive;
    bool public refundActive;
    bool public poolCreated;
    address public pool;

    string public tokenImageUrl;
    string public tokenDescription;

    event PrimaryPurchase(
        address indexed buyer,
        uint256 tokenAmount,
        uint256 ethAmount
    );
    event Refunded(
        address indexed holder,
        uint256 tokenAmount,
        uint256 ethAmount
    );
    event PoolCreated(
        address indexed pool,
        uint256 ethAmount,
        uint256 tokenAmount
    );

    modifier onlyFactory() {
        require(msg.sender == factory, "RobDNToken: not factory");
        _;
    }

    constructor(
        uint256 tokenId_,
        string memory name_,
        string memory symbol_,
        string memory logoUrl_,
        string memory description_,
        address creator_,
        address factory_,
        address platformFeeRecipient_,
        uint256 primaryPrice_,
        uint256 fundingTarget_,
        uint256 saleStartTime_,
        uint256 saleEndTime_
    ) ERC20(name_, symbol_) {
        require(bytes(name_).length > 0,        "RobDNToken: empty name");
        require(bytes(symbol_).length > 0,      "RobDNToken: empty symbol");
        require(bytes(logoUrl_).length > 0,     "RobDNToken: empty logo");
        require(bytes(description_).length > 0, "RobDNToken: empty description");
        require(creator_              != address(0), "RobDNToken: invalid creator");
        require(factory_              != address(0), "RobDNToken: invalid factory");
        require(platformFeeRecipient_ != address(0), "RobDNToken: invalid fee recipient");
        require(primaryPrice_ > 0,   "RobDNToken: invalid price");
        require(fundingTarget_ > 0,  "RobDNToken: invalid target");
        require(saleEndTime_ > saleStartTime_, "RobDNToken: invalid sale window");
        require(saleStartTime_ >= block.timestamp, "RobDNToken: sale already started");

        // Enforce an exact, reachable sale. The frontend may preview this,
        // but the contract is the authority and rejects unaligned parameters.
        uint256 cap = (fundingTarget_ * UNIT) / primaryPrice_;
        require(cap > 0, "RobDNToken: sale cap is zero");
        require(
            cap * primaryPrice_ / UNIT == fundingTarget_,
            "RobDNToken: target not divisible by price"
        );

        tokenId               = tokenId_;
        creator               = creator_;
        factory               = factory_;
        platformFeeRecipient  = platformFeeRecipient_;
        primaryPrice          = primaryPrice_;
        fundingTarget         = fundingTarget_;
        saleTokenCap          = cap;
        saleStartTime         = saleStartTime_;
        saleEndTime           = saleEndTime_;
        // Equal token and ETH allocations preserve the launch price at pool
        // initialization while keeping the model deterministic.
        liquidityTokenAmount  = cap;
        tokenImageUrl         = logoUrl_;
        tokenDescription      = description_;
        createdAt             = block.timestamp;
        saleActive            = block.timestamp >= saleStartTime_ &&
                                block.timestamp < saleEndTime_;
        refundActive          = true;
    }

    // ─── Primary sale helpers ───────────────────────────────────────────────────

    /**
     * @notice Returns the ETH cost for `tokenAmount` tokens at the primary price.
     */
    function primaryCost(uint256 tokenAmount) public view returns (uint256) {
        require(tokenAmount > 0, "RobDNToken: zero amount");
        uint256 cost = (tokenAmount * primaryPrice) / UNIT;
        require(cost > 0, "RobDNToken: cost rounds to zero");
        return cost;
    }

    function _closePrimarySale() internal {
        saleActive   = false;
        refundActive = false;
    }

    /**
     * @notice Returns true when the primary sale window is open and the pool
     *         has not been created yet.
     */
    function isSaleOpen() public view returns (bool) {
        return
            !poolCreated &&
            block.timestamp >= saleStartTime &&
            block.timestamp < saleEndTime;
    }

    // ─── Primary sale ───────────────────────────────────────────────────────────

    /**
     * @notice Purchase `tokenAmount` tokens at the fixed primary price.
     * @dev    Reverts if:
     *         - sale window is closed or pool already created
     *         - refundActive is false (sale fully completed)
     *         - tokenAmount exceeds remaining cap
     *         - msg.value does not exactly match the cost
     *         - purchase would push totalPrimaryRaised above fundingTarget
     */
    function buyPrimary(uint256 tokenAmount) external payable nonReentrant {
        require(isSaleOpen() && refundActive, "RobDNToken: sale closed");
        require(tokenAmount > 0, "RobDNToken: zero amount");
        require(
            tokenAmount <= saleTokenCap - totalPrimarySold,
            "RobDNToken: exceeds sale cap"
        );

        uint256 cost = primaryCost(tokenAmount);
        require(msg.value == cost, "RobDNToken: incorrect ETH");
        require(
            totalPrimaryRaised + cost <= fundingTarget,
            "RobDNToken: exceeds funding target"
        );

        totalPrimarySold  += tokenAmount;
        totalPrimaryRaised += cost;
        _mint(msg.sender, tokenAmount);

        emit PrimaryPurchase(msg.sender, tokenAmount, cost);

        if (
            totalPrimarySold  == saleTokenCap &&
            totalPrimaryRaised == fundingTarget
        ) {
            _closePrimarySale();
        }
    }

    // ─── Refund ────────────────────────────────────────────────────────────────

    /**
     * @notice Burns tokens currently held by the caller and returns their
     *         primary-sale value in ETH.
     *
     * @dev    Design note: this deliberately does not consult purchase history.
     *         Anyone holding tokens can refund before pool creation, regardless
     *         of how they acquired the tokens. This is the intended protocol
     *         behaviour.
     *
     *         CEI ordering [FIX-1]:
     *           1. Checks  — balance, refund guard, ETH sufficiency
     *           2. Effects — accounting update, burn (state fully settled)
     *           3. Interactions — ETH push to caller
     *
     *         Even though nonReentrant already protects against reentrancy, CEI
     *         is followed strictly so the contract is safe regardless of guard.
     */
    function refund(uint256 tokenAmount) external nonReentrant {
        require(refundActive && !poolCreated, "RobDNToken: refunds closed");
        require(tokenAmount > 0,              "RobDNToken: zero amount");
        require(
            balanceOf(msg.sender) >= tokenAmount,
            "RobDNToken: insufficient balance"
        );

        uint256 ethAmount = primaryCost(tokenAmount);
        require(
            address(this).balance >= ethAmount,
            "RobDNToken: insufficient ETH"
        );

        // ── Effects (all state changes before external call) ───────────────────
        totalPrimarySold  -= tokenAmount;
        totalPrimaryRaised -= ethAmount;
        _burn(msg.sender, tokenAmount);

        // Re-evaluate sale state flags BEFORE the external ETH transfer [FIX-1].
        saleActive   = block.timestamp >= saleStartTime &&
                       block.timestamp < saleEndTime;
        refundActive = true;

        // ── Interaction ────────────────────────────────────────────────────────
        (bool success, ) = payable(msg.sender).call{value: ethAmount}("");
        require(success, "RobDNToken: refund transfer failed");

        emit Refunded(msg.sender, tokenAmount, ethAmount);
    }

    // ─── Pool initialization ────────────────────────────────────────────────────

    /**
     * @notice Factory-only one-way transition. Initializes the pool with this
     *         token's ETH and reserved liquidity tokens, then permanently closes
     *         the primary sale and refund paths.
     *
     * @dev    CEI / atomicity [FIX-2, FIX-3]:
     *         Liquidity tokens are minted directly to `pool_` (not via address(this))
     *         to eliminate the intermediate phantom-balance window. The ETH call to
     *         pool.initialize() happens after the token state is fully settled.
     *
     *         If pool.initialize() reverts, the entire transaction is rolled back by
     *         the EVM — including the mint and the state changes — so the token
     *         contract can never be left in a permanently stuck state.
     *
     * @param pool_ Address of the newly deployed RobDNPool.
     */
    function initializePool(address pool_) external onlyFactory nonReentrant {
        require(pool_ != address(0), "RobDNToken: invalid pool");
        require(!poolCreated,        "RobDNToken: pool already created");
        require(
            totalPrimarySold  == saleTokenCap &&
            totalPrimaryRaised == fundingTarget,
            "RobDNToken: target not reached"
        );

        // ── Effects ────────────────────────────────────────────────────────────
        pool         = pool_;
        poolCreated  = true;
        saleActive   = false;
        refundActive = false;
        poolCreatedAt = block.timestamp;

        // Mint liquidity tokens directly to the pool [FIX-2] — no intermediate
        // address(this) storage; the pool is the only recipient.
        _mint(pool_, liquidityTokenAmount);

        uint256 ethToSend = address(this).balance; // == fundingTarget (receive() reverts)

        emit PoolCreated(pool_, ethToSend, liquidityTokenAmount);

        // ── Interaction ────────────────────────────────────────────────────────
        // [FIX-3] ETH call is the last operation. If it reverts the EVM rolls back
        // the entire transaction including the _mint above, so the contract cannot
        // get stuck with poolCreated=true but an uninitialised pool.
        IRobDNPool(pool_).initialize{value: ethToSend}(liquidityTokenAmount);
    }

    // ─── Views ─────────────────────────────────────────────────────────────────

    /**
     * @notice Total token supply currently outstanding.
     * @dev    Before pool creation: equals totalPrimarySold (minus refunded tokens).
     *         After pool creation: adds liquidityTokenAmount permanently held by pool.
     */
    function circulatingSupply() external view returns (uint256) {
        return totalSupply();
    }

    /**
     * @dev Retained as a read-only compatibility stub. Purchase history is not
     *      tracked on-chain; refund authorization uses current balance instead.
     */
    function getPrimaryPurchase(
        address
    ) external pure returns (uint256 tokenAmount, uint256 ethPaid, bool refunded) {
        return (0, 0, false);
    }

    // ─── Fallback ──────────────────────────────────────────────────────────────

    /**
     * @dev Reject all direct ETH transfers except through buyPrimary().
     *      This ensures address(this).balance == totalPrimaryRaised at all times
     *      before pool creation (the ETH accounting invariant).
     */
    receive() external payable {
        revert("RobDNToken: use buyPrimary");
    }
}
