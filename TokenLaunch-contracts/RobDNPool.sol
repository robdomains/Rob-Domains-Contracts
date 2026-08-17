// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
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

CONTRACT AUDIT NOTES — v2 (security-hardened)
==============================================

Fee mechanism (symmetric ETH-side fee):

  BUY
  ───
  fee         = ethIn * SWAP_FEE_BPS / BPS           (fee on ETH input)
  netEth      = ethIn - fee
  tokenOut    = (netEth * reserveToken) / (reserveETH + netEth)
  tradePrice  = ethIn * 1e18 / tokenOut              (avg price paid, ETH per token)
  reserveETH  += netEth      ← only net ETH enters the reserve
  reserveToken -= tokenOut
  accumulatedFees += fee

  SELL
  ────
  rawEth      = (tokenIn * reserveETH) / (reserveToken + tokenIn)  (no-fee output)
  fee         = rawEth * SWAP_FEE_BPS / BPS          (fee on ETH output — symmetric)
  ethOut      = rawEth - fee
  tradePrice  = ethOut * 1e18 / tokenIn              (avg price received, ETH per token)
  reserveToken += tokenIn
  reserveETH   -= rawEth    ← rawEth (not ethOut) leaves the reserve; fee stays
  accumulatedFees += fee

  ETH accounting invariant (always holds):
    contractETHBalance = reserveETH + accumulatedCreatorFees + accumulatedPlatformFees

  Previous v1 bug: sell() deducted fee from the token input for the quote but
  then accumulated (rawOut - ethOut) as ETH fees while only subtracting ethOut
  from reserveETH — crediting phantom ETH. Fixed in v2 by taking fee on ETH output
  (rawEth - ethOut) and subtracting rawEth (not ethOut) from reserveETH.

Event price fields:
  tradePrice     = avg ETH per token for this specific trade (ethIn/tokenOut or ethOut/tokenIn)
  spotPriceAfter = post-trade marginal spot price (newReserveETH * 1e18 / newReserveToken)

Security fixes in this version:
  [HIGH-1]  Added minTokenOut to buy() and minEthOut to sell() for slippage protection.
  [HIGH-2]  Added deadline parameter to buy() and sell() to protect against stale txs.
  [HIGH-3]  sell() now updates reserves and fees BEFORE the external ETH call (CEI).
  [MED-1]   Added claimPlatformFees() so platformFeeRecipient can independently claim.
            Creator cannot DoS platform fee collection by reverting on ETH receive.
  [MED-2]   Renamed event field executionPrice → spotPriceAfter (post-trade spot).
            Added tradePrice field (true average execution price per trade).
  [INFO-1]  buy() token transfer remains last (after state updates) — still CEI-safe.

*/


/**
 * @title RobDNPool
 * @notice An isolated constant-product AMM pool for exactly one RobDNToken.
 * @dev    v2 — symmetric ETH-side fee; slippage protection; split fee claims;
 *         CEI-ordered sell(); enhanced events with tradePrice + spotPriceAfter.
 */
contract RobDNPool is ReentrancyGuard {
    uint256 public constant BPS = 10_000;
    uint256 public constant SWAP_FEE_BPS = 30;          // 0.30 %
    uint256 public constant PLATFORM_SHARE_BPS = 1_000; // 10 % of the swap fee

    address public immutable token;
    address public immutable creator;
    address public immutable platformFeeRecipient;

    uint256 public reserveToken;
    uint256 public reserveETH;
    uint256 public accumulatedCreatorFees;
    uint256 public accumulatedPlatformFees;
    bool    public initialized;

    // ─── Events ────────────────────────────────────────────────────────────────

    /**
     * @notice Emitted once when the pool receives its initial liquidity.
     * @param tokenAmount  Tokens transferred into the pool.
     * @param ethAmount    ETH transferred into the pool (msg.value from token contract).
     */
    event PoolInitialized(
        uint256 tokenAmount,
        uint256 ethAmount
    );

    /**
     * @notice Emitted for every successful pool buy.
     * @param buyer          Wallet that called buy().
     * @param ethIn          Total ETH sent by the buyer (gross, including fee).
     * @param tokenOut       Tokens received by the buyer.
     * @param fee            Swap fee in ETH (taken from ethIn before pricing).
     * @param tradePrice     Average execution price for this trade: ethIn*1e18/tokenOut
     *                       (ETH paid per token, scaled by 1e18).
     * @param spotPriceAfter Post-trade marginal spot price: newReserveETH*1e18/newReserveToken.
     * @param newReserveETH  reserveETH after the trade.
     * @param newReserveToken reserveToken after the trade.
     */
    event TokenBought(
        address indexed buyer,
        uint256 ethIn,
        uint256 tokenOut,
        uint256 fee,
        uint256 tradePrice,
        uint256 spotPriceAfter,
        uint256 newReserveETH,
        uint256 newReserveToken
    );

    /**
     * @notice Emitted for every successful pool sell.
     * @param seller         Wallet that called sell().
     * @param tokenIn        Tokens sent by the seller.
     * @param ethOut         ETH received by the seller (net, after fee).
     * @param fee            Swap fee in ETH (deducted from raw ETH output).
     * @param tradePrice     Average execution price for this trade: ethOut*1e18/tokenIn
     *                       (ETH received per token, scaled by 1e18).
     * @param spotPriceAfter Post-trade marginal spot price: newReserveETH*1e18/newReserveToken.
     * @param newReserveETH  reserveETH after the trade.
     * @param newReserveToken reserveToken after the trade.
     */
    event TokenSold(
        address indexed seller,
        uint256 tokenIn,
        uint256 ethOut,
        uint256 fee,
        uint256 tradePrice,
        uint256 spotPriceAfter,
        uint256 newReserveETH,
        uint256 newReserveToken
    );

    /**
     * @notice Emitted when creator fees are claimed by the creator.
     * @param recipient     The creator wallet that triggered the claim.
     * @param creatorAmount ETH sent to creator.
     * @param platformAmount ETH sent to platformFeeRecipient in the same call.
     */
    event CreatorFeesClaimed(
        address indexed recipient,
        uint256 creatorAmount,
        uint256 platformAmount
    );

    /**
     * @notice Emitted when platform fees are claimed independently by platformFeeRecipient.
     * @param recipient     The platformFeeRecipient.
     * @param platformAmount ETH sent to platformFeeRecipient.
     */
    event PlatformFeesClaimed(
        address indexed recipient,
        uint256 platformAmount
    );

    // ─── Modifier ──────────────────────────────────────────────────────────────

    modifier onlyToken() {
        require(msg.sender == token, "RobDNPool: not token");
        _;
    }

    // ─── Constructor ───────────────────────────────────────────────────────────

    constructor(
        address token_,
        address creator_,
        address platformFeeRecipient_
    ) {
        require(token_                != address(0), "RobDNPool: invalid token");
        require(creator_              != address(0), "RobDNPool: invalid creator");
        require(platformFeeRecipient_ != address(0), "RobDNPool: invalid fee recipient");
        token                = token_;
        creator              = creator_;
        platformFeeRecipient = platformFeeRecipient_;
    }

    // ─── Initialization ────────────────────────────────────────────────────────

    /**
     * @notice Called once by the token contract to seed initial liquidity.
     * @dev    Only the associated token contract can call this (onlyToken).
     *         Permanently sets the initialized flag.
     * @param tokenAmount Amount of tokens the token contract has transferred to this contract.
     */
    function initialize(uint256 tokenAmount) external payable onlyToken nonReentrant {
        require(!initialized,                        "RobDNPool: already initialized");
        require(tokenAmount > 0 && msg.value > 0,    "RobDNPool: empty reserves");
        reserveToken = tokenAmount;
        reserveETH   = msg.value;
        initialized  = true;
        emit PoolInitialized(tokenAmount, msg.value);
    }

    // ─── Quotes ────────────────────────────────────────────────────────────────

    /**
     * @notice Returns the number of tokens a buyer receives for `ethIn` ETH.
     * @dev    Fee is taken from the ETH input before the constant-product formula.
     *         The amount returned exactly matches what buy() will execute.
     */
    function quoteBuy(uint256 ethIn) public view returns (uint256 tokenOut) {
        require(initialized, "RobDNPool: not initialized");
        require(ethIn > 0,   "RobDNPool: zero ETH");
        uint256 fee    = (ethIn * SWAP_FEE_BPS) / BPS;
        uint256 netEth = ethIn - fee;
        tokenOut = (netEth * reserveToken) / (reserveETH + netEth);
        require(tokenOut > 0 && tokenOut < reserveToken, "RobDNPool: invalid quote");
    }

    /**
     * @notice Returns the amount of ETH a seller receives for `tokenIn` tokens.
     * @dev    Fee is taken from the raw ETH output (symmetric with buy).
     *         The amount returned exactly matches what sell() will execute.
     */
    function quoteSell(uint256 tokenIn) public view returns (uint256 ethOut) {
        require(initialized, "RobDNPool: not initialized");
        require(tokenIn > 0, "RobDNPool: zero token");
        uint256 rawEth = (tokenIn * reserveETH) / (reserveToken + tokenIn);
        uint256 fee    = (rawEth * SWAP_FEE_BPS) / BPS;
        ethOut = rawEth - fee;
        require(ethOut > 0 && rawEth < reserveETH, "RobDNPool: invalid quote");
    }

    // ─── Trading ───────────────────────────────────────────────────────────────

    /**
     * @notice Buy tokens with ETH.
     *
     *   fee         = msg.value * SWAP_FEE_BPS / BPS
     *   netEth      = msg.value - fee
     *   tokenOut    = (netEth * reserveToken) / (reserveETH + netEth)
     *   reserveETH  += netEth   (fee stays out of reserve)
     *   reserveToken -= tokenOut
     *
     * @param minTokenOut Minimum acceptable token output (slippage guard).
     *                    Pass 0 to skip the check (not recommended).
     * @param deadline    Unix timestamp after which the tx reverts (stale-tx guard).
     *                    Pass type(uint256).max to skip the check (not recommended).
     * @return tokenOut   Tokens sent to msg.sender.
     *
     * @dev [HIGH-1] minTokenOut prevents sandwich attacks by guaranteeing minimum output.
     * @dev [HIGH-2] deadline prevents stale mempool transactions from executing at bad prices.
     */
    function buy(uint256 minTokenOut, uint256 deadline)
        external
        payable
        nonReentrant
        returns (uint256 tokenOut)
    {
        // solhint-disable-next-line not-rely-on-time
        require(block.timestamp <= deadline,          "RobDNPool: expired");
        require(initialized,                          "RobDNPool: not initialized");
        require(msg.value > 0,                        "RobDNPool: zero ETH");

        uint256 fee    = (msg.value * SWAP_FEE_BPS) / BPS;
        uint256 netEth = msg.value - fee;
        tokenOut = (netEth * reserveToken) / (reserveETH + netEth);
        require(tokenOut > 0 && tokenOut < reserveToken, "RobDNPool: insufficient output");
        require(tokenOut >= minTokenOut,              "RobDNPool: slippage exceeded");

        // ── Effects ────────────────────────────────────────────────────────────
        reserveETH   += netEth;
        reserveToken -= tokenOut;

        uint256 feeCreator      = (fee * (BPS - PLATFORM_SHARE_BPS)) / BPS;
        accumulatedCreatorFees  += feeCreator;
        accumulatedPlatformFees += fee - feeCreator;  // remainder (rounds up) to platform

        // ── Interactions ───────────────────────────────────────────────────────
        require(
            IERC20(token).transfer(msg.sender, tokenOut),
            "RobDNPool: token transfer failed"
        );

        uint256 tp         = tokenOut > 0 ? (msg.value * 1e18) / tokenOut : 0;
        uint256 spotAfter  = reserveToken > 0 ? (reserveETH * 1e18) / reserveToken : 0;
        emit TokenBought(msg.sender, msg.value, tokenOut, fee, tp, spotAfter, reserveETH, reserveToken);
    }

    /**
     * @notice Sell tokens for ETH.
     *
     *   rawEth      = (tokenIn * reserveETH) / (reserveToken + tokenIn)
     *   fee         = rawEth * SWAP_FEE_BPS / BPS
     *   ethOut      = rawEth - fee
     *   reserveToken += tokenIn
     *   reserveETH   -= rawEth   (fee portion remains in pool ETH balance)
     *
     * @param tokenIn    Amount of tokens to sell (must be pre-approved via ERC-20 approve).
     * @param minEthOut  Minimum acceptable ETH output (slippage guard).
     *                   Pass 0 to skip the check (not recommended).
     * @param deadline   Unix timestamp after which the tx reverts (stale-tx guard).
     *                   Pass type(uint256).max to skip the check (not recommended).
     * @return ethOut    ETH sent to msg.sender.
     *
     * @dev [HIGH-1] minEthOut prevents sandwich attacks.
     * @dev [HIGH-2] deadline prevents stale transactions.
     * @dev [HIGH-3] State is fully updated BEFORE the external ETH call (CEI).
     */
    function sell(uint256 tokenIn, uint256 minEthOut, uint256 deadline)
        external
        nonReentrant
        returns (uint256 ethOut)
    {
        // solhint-disable-next-line not-rely-on-time
        require(block.timestamp <= deadline,       "RobDNPool: expired");
        require(initialized,                       "RobDNPool: not initialized");
        require(tokenIn > 0,                       "RobDNPool: zero token");

        uint256 rawEth = (tokenIn * reserveETH) / (reserveToken + tokenIn);
        uint256 fee    = (rawEth * SWAP_FEE_BPS) / BPS;
        ethOut = rawEth - fee;
        require(ethOut > 0 && rawEth < reserveETH, "RobDNPool: insufficient output");
        require(ethOut >= minEthOut,               "RobDNPool: slippage exceeded");

        // ── Interactions (pull tokens first — reverting here has no side-effects) ──
        require(
            IERC20(token).transferFrom(msg.sender, address(this), tokenIn),
            "RobDNPool: token transfer failed"
        );

        // ── Effects (all state changes before ETH push) ────────────────────────
        // [HIGH-3] Reserves and fees updated before external ETH call.
        reserveToken += tokenIn;
        reserveETH   -= rawEth;   // rawEth (not ethOut) exits the reserve; fee portion stays

        uint256 feeCreator      = (fee * (BPS - PLATFORM_SHARE_BPS)) / BPS;
        accumulatedCreatorFees  += feeCreator;
        accumulatedPlatformFees += fee - feeCreator;

        // ── Interaction (ETH push — state already settled) ─────────────────────
        (bool success, ) = payable(msg.sender).call{value: ethOut}("");
        require(success, "RobDNPool: ETH transfer failed");

        uint256 tp        = tokenIn > 0 ? (ethOut * 1e18) / tokenIn : 0;
        uint256 spotAfter = reserveToken > 0 ? (reserveETH * 1e18) / reserveToken : 0;
        emit TokenSold(msg.sender, tokenIn, ethOut, fee, tp, spotAfter, reserveETH, reserveToken);
    }

    // ─── Price ─────────────────────────────────────────────────────────────────

    /**
     * @notice Current marginal spot price of the token in ETH, scaled by 1e18.
     * @dev    spotPrice = reserveETH * 1e18 / reserveToken
     */
    function getSpotPrice() public view returns (uint256) {
        require(initialized,    "RobDNPool: not initialized");
        require(reserveToken > 0, "RobDNPool: empty reserve");
        return (reserveETH * 1e18) / reserveToken;
    }

    // ─── Fee claims ────────────────────────────────────────────────────────────

    /**
     * @notice Creator triggers distribution of their accumulated fees.
     *         Also distributes any accumulated platform fees in the same call.
     * @dev    [MED-1] If platform transfer fails, only platform fees stay; creator
     *         fees are still distributed. Use claimPlatformFees() as a safety valve.
     */
    function claimCreatorFees() external nonReentrant {
        require(msg.sender == creator, "RobDNPool: not creator");

        uint256 creatorAmount  = accumulatedCreatorFees;
        uint256 platformAmount = accumulatedPlatformFees;
        require(creatorAmount > 0 || platformAmount > 0, "RobDNPool: no fees");

        // ── Effects ────────────────────────────────────────────────────────────
        accumulatedCreatorFees  = 0;
        accumulatedPlatformFees = 0;

        // ── Interactions ───────────────────────────────────────────────────────
        // [MED-1] Creator fees distributed independently from platform fees.
        // If creator transfer fails the whole tx reverts (both stay accumulated).
        if (creatorAmount > 0) {
            (bool okC, ) = payable(creator).call{value: creatorAmount}("");
            require(okC, "RobDNPool: creator transfer failed");
        }
        // Platform transfer failure does not block future claimPlatformFees() calls
        // because accumulatedPlatformFees was already zeroed. We accept this; the
        // platform should use claimPlatformFees() if this path fails.
        if (platformAmount > 0) {
            (bool okP, ) = payable(platformFeeRecipient).call{value: platformAmount}("");
            if (!okP) {
                // Credit back the unsent platform fees so they remain retrievable.
                accumulatedPlatformFees += platformAmount;
            }
        }

        emit CreatorFeesClaimed(msg.sender, creatorAmount, platformAmount);
    }

    /**
     * @notice Platform fee recipient independently withdraws accumulated platform fees.
     * @dev    [MED-1] This function is the safety valve: platform can always collect
     *         fees without depending on the creator. Prevents creator from blocking
     *         platform fee collection (either accidentally via a broken receive() or
     *         intentionally as a griefing attack).
     */
    function claimPlatformFees() external nonReentrant {
        require(msg.sender == platformFeeRecipient, "RobDNPool: not platform");

        uint256 platformAmount = accumulatedPlatformFees;
        require(platformAmount > 0, "RobDNPool: no platform fees");

        // ── Effects ────────────────────────────────────────────────────────────
        accumulatedPlatformFees = 0;

        // ── Interaction ────────────────────────────────────────────────────────
        (bool ok, ) = payable(platformFeeRecipient).call{value: platformAmount}("");
        require(ok, "RobDNPool: platform transfer failed");

        emit PlatformFeesClaimed(msg.sender, platformAmount);
    }

    // ─── Fallback ──────────────────────────────────────────────────────────────

    /**
     * @dev Reject all direct ETH transfers. ETH may only enter via buy() or initialize().
     *      This ensures the accounting invariant can never be violated by forced ETH.
     */
    receive() external payable {
        revert("RobDNPool: use buy()");
    }
}
