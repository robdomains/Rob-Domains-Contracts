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
 * @title BadgesMarketplace
 * @notice Non-custodial marketplace for ERC-721 collections deployed by the
 *         configured CollectionFactory.
 *
 * The factory in this repository predates an inverse `isFactoryCollection`
 * method. Provenance is therefore checked on-chain by walking the factory's
 * canonical collection registry for every listing. This is intentionally
 * conservative: a collection is never accepted based on frontend filtering,
 * deployer claims, or collection metadata.
 *
 * Listings are approval-based. The NFT remains with the seller until a sale.
 * Direct buys pay the current seller in the same transaction. Offers use a
 * short-lived escrow balance in this contract and expose pull refunds so a
 * rejecting or cancelling user can always reclaim their funds.
 */

interface IBadgesCollectionFactory {
    struct CollectionInfo {
        uint256 id;
        address owner;
        address collection;
        uint256 createdAt;
    }

    function getCollectionCount() external view returns (uint256);
    function getCollection(uint256 id) external view returns (CollectionInfo memory);
}

interface IBadgesERC721 {
    function ownerOf(uint256 tokenId) external view returns (address);
    function getApproved(uint256 tokenId) external view returns (address);
    function isApprovedForAll(address owner, address operator) external view returns (bool);
    function safeTransferFrom(address from, address to, uint256 tokenId) external;
}

contract BadgesMarketplace {
    IBadgesCollectionFactory public immutable collectionFactory;

    uint256 private _reentrancyStatus = 1;
    modifier nonReentrant() {
        require(_reentrancyStatus == 1, "BadgesMarketplace: reentrant call");
        _reentrancyStatus = 2;
        _;
        _reentrancyStatus = 1;
    }

    struct Listing {
        address seller;
        uint256 price;
        bool active;
        uint256 createdAt;
    }

    struct Offer {
        address buyer;
        uint256 amount;
        bool active;
        uint256 expiration;
        uint256 listingCreatedAt;
    }

    struct ListingView {
        address collection;
        uint256 tokenId;
        address seller;
        uint256 price;
        bool active;
        uint256 createdAt;
    }

    struct OfferView {
        uint256 offerIndex;
        address buyer;
        uint256 amount;
        bool active;
        uint256 expiration;
        uint256 listingCreatedAt;
    }

    struct ListingKey {
        address collection;
        uint256 tokenId;
    }

    mapping(bytes32 => Listing) private _listings;
    mapping(bytes32 => Offer[]) private _offers;
    ListingKey[] private _activeListingKeys;
    mapping(bytes32 => uint256) private _activeListingIndex;
    mapping(address => uint256) public pendingRefunds;

    event ListingCreated(
        bytes32 indexed listingId,
        address indexed collection,
        uint256 indexed tokenId,
        address seller,
        uint256 price
    );
    event ListingCancelled(
        bytes32 indexed listingId,
        address indexed collection,
        uint256 indexed tokenId,
        address seller
    );
    event NFTSold(
        bytes32 indexed listingId,
        address indexed collection,
        uint256 indexed tokenId,
        address seller,
        address buyer,
        uint256 price
    );
    event OfferCreated(
        bytes32 indexed listingId,
        address indexed buyer,
        uint256 offerIndex,
        uint256 amount,
        uint256 expiration
    );
    event OfferCancelled(
        bytes32 indexed listingId,
        address indexed buyer,
        uint256 offerIndex,
        uint256 amount
    );
    event OfferAccepted(
        bytes32 indexed listingId,
        address indexed seller,
        address indexed buyer,
        uint256 amount
    );
    event RefundClaimed(address indexed recipient, uint256 amount);

    error InvalidFactory();
    error NotFactoryCollection();
    error InvalidListing();
    error InvalidPrice();
    error NotSeller();
    error NotOwner();
    error ApprovalMissing();
    error IncorrectPayment();
    error InvalidOffer();
    error OfferExpired();
    error SelfTrade();
    error TransferFailed();
    error RefundFailed();

    constructor(address factoryAddress) {
        if (factoryAddress == address(0)) revert InvalidFactory();
        collectionFactory = IBadgesCollectionFactory(factoryAddress);
    }

    function listingId(address collection, uint256 tokenId) public pure returns (bytes32) {
        return keccak256(abi.encode(collection, tokenId));
    }

    /**
     * @notice Check provenance against the Factory's canonical registry.
     *         This loop is bounded by the number of collections in the Factory.
     */
    function isFactoryCollection(address collection) public view returns (bool) {
        uint256 count = collectionFactory.getCollectionCount();
        for (uint256 id = 1; id <= count; id++) {
            if (collectionFactory.getCollection(id).collection == collection) {
                return true;
            }
        }
        return false;
    }

    function getListing(address collection, uint256 tokenId)
        external
        view
        returns (Listing memory)
    {
        return _listings[listingId(collection, tokenId)];
    }

    function getActiveListings() external view returns (ListingView[] memory result) {
        result = new ListingView[](_activeListingKeys.length);
        for (uint256 i = 0; i < _activeListingKeys.length; i++) {
            ListingKey memory listingKey = _activeListingKeys[i];
            bytes32 key = listingId(listingKey.collection, listingKey.tokenId);
            Listing memory listing = _listings[key];
            result[i] = ListingView(
                listingKey.collection,
                listingKey.tokenId,
                listing.seller,
                listing.price,
                listing.active,
                listing.createdAt
            );
        }
    }

    function getListingsBySeller(address seller)
        external
        view
        returns (ListingView[] memory result)
    {
        uint256 matches;
        for (uint256 i = 0; i < _activeListingKeys.length; i++) {
            ListingKey memory listingKey = _activeListingKeys[i];
            if (_listings[listingId(listingKey.collection, listingKey.tokenId)].seller == seller) {
                matches++;
            }
        }

        result = new ListingView[](matches);
        uint256 cursor;
        for (uint256 i = 0; i < _activeListingKeys.length; i++) {
            ListingKey memory listingKey = _activeListingKeys[i];
            bytes32 key = listingId(listingKey.collection, listingKey.tokenId);
            Listing memory listing = _listings[key];
            if (listing.seller != seller) continue;
            result[cursor++] = ListingView(
                listingKey.collection,
                listingKey.tokenId,
                listing.seller,
                listing.price,
                listing.active,
                listing.createdAt
            );
        }
    }

    function getOffersForListing(address collection, uint256 tokenId)
        external
        view
        returns (OfferView[] memory result)
    {
        bytes32 key = listingId(collection, tokenId);
        Offer[] storage offers = _offers[key];
        result = new OfferView[](offers.length);
        for (uint256 i = 0; i < offers.length; i++) {
            Offer memory offer = offers[i];
            result[i] = OfferView(
                i,
                offer.buyer,
                offer.amount,
                offer.active,
                offer.expiration,
                offer.listingCreatedAt
            );
        }
    }

    /**
     * @notice Create an approval-based listing. The seller keeps the NFT.
     *         The UI deliberately calls approve/setApprovalForAll first.
     */
    function listForSale(address collection, uint256 tokenId, uint256 price) external {
        if (!isFactoryCollection(collection)) revert NotFactoryCollection();
        if (price == 0) revert InvalidPrice();

        IBadgesERC721 nft = IBadgesERC721(collection);
        if (nft.ownerOf(tokenId) != msg.sender) revert NotOwner();
        if (!_isApproved(nft, msg.sender, tokenId)) revert ApprovalMissing();

        bytes32 key = listingId(collection, tokenId);
        Listing storage existing = _listings[key];
        if (existing.active) revert InvalidListing();

        _listings[key] = Listing(msg.sender, price, true, block.timestamp);
        _activeListingIndex[key] = _activeListingKeys.length;
        _activeListingKeys.push(ListingKey(collection, tokenId));
        emit ListingCreated(key, collection, tokenId, msg.sender, price);
    }

    function cancelListing(address collection, uint256 tokenId) external {
        bytes32 key = listingId(collection, tokenId);
        Listing memory listing = _listings[key];
        if (!listing.active) revert InvalidListing();
        if (listing.seller != msg.sender) revert NotSeller();

        _removeListing(key);
        emit ListingCancelled(key, collection, tokenId, msg.sender);
    }

    function buy(address collection, uint256 tokenId) external payable nonReentrant {
        bytes32 key = listingId(collection, tokenId);
        Listing memory listing = _listings[key];
        if (!listing.active) revert InvalidListing();
        if (msg.value != listing.price) revert IncorrectPayment();
        if (msg.sender == listing.seller) revert SelfTrade();

        IBadgesERC721 nft = IBadgesERC721(collection);
        if (nft.ownerOf(tokenId) != listing.seller) revert NotOwner();
        if (!_isApproved(nft, listing.seller, tokenId)) revert ApprovalMissing();

        _removeListing(key);
        nft.safeTransferFrom(listing.seller, msg.sender, tokenId);
        _pay(listing.seller, listing.price);
        emit NFTSold(key, collection, tokenId, listing.seller, msg.sender, listing.price);
    }

    function makeOffer(address collection, uint256 tokenId, uint256 duration)
        external
        payable
        returns (uint256 offerIndex)
    {
        bytes32 key = listingId(collection, tokenId);
        Listing memory listing = _listings[key];
        if (!listing.active) revert InvalidListing();
        if (msg.value == 0) revert InvalidPrice();

        IBadgesERC721 nft = IBadgesERC721(collection);
        address currentOwner = nft.ownerOf(tokenId);
        if (currentOwner != listing.seller) revert NotOwner();
        if (msg.sender == currentOwner) revert SelfTrade();

        uint256 expiration = duration == 0 ? 0 : block.timestamp + duration;
        Offer[] storage offers = _offers[key];
        for (uint256 i = 0; i < offers.length; i++) {
            if (offers[i].active && offers[i].buyer == msg.sender) {
                offers[i].active = false;
                pendingRefunds[msg.sender] += offers[i].amount;
            }
        }

        offerIndex = offers.length;
        offers.push(Offer(msg.sender, msg.value, true, expiration, _listings[key].createdAt));
        emit OfferCreated(key, msg.sender, offerIndex, msg.value, expiration);
    }

    function cancelOffer(address collection, uint256 tokenId, uint256 offerIndex)
        external
    {
        bytes32 key = listingId(collection, tokenId);
        Offer storage offer = _offerAt(key, offerIndex);
        if (!offer.active || offer.buyer != msg.sender) revert InvalidOffer();

        offer.active = false;
        pendingRefunds[msg.sender] += offer.amount;
        emit OfferCancelled(key, msg.sender, offerIndex, offer.amount);
    }

    function rejectOffer(address collection, uint256 tokenId, uint256 offerIndex)
        external
    {
        bytes32 key = listingId(collection, tokenId);
        Listing memory listing = _listings[key];
        if (listing.seller != msg.sender) revert NotSeller();
        Offer storage offer = _offerAt(key, offerIndex);
        if (!offer.active) revert InvalidOffer();

        offer.active = false;
        pendingRefunds[offer.buyer] += offer.amount;
        emit OfferCancelled(key, offer.buyer, offerIndex, offer.amount);
    }

    function acceptOffer(address collection, uint256 tokenId, uint256 offerIndex)
        external
        nonReentrant
    {
        bytes32 key = listingId(collection, tokenId);
        Listing memory listing = _listings[key];
        if (!listing.active || listing.seller != msg.sender) revert NotSeller();

        Offer storage offer = _offerAt(key, offerIndex);
        if (!offer.active) revert InvalidOffer();
        if (offer.listingCreatedAt != listing.createdAt) revert InvalidOffer();
        if (offer.expiration != 0 && block.timestamp > offer.expiration) {
            revert OfferExpired();
        }

        IBadgesERC721 nft = IBadgesERC721(collection);
        if (nft.ownerOf(tokenId) != listing.seller) revert NotOwner();
        if (!_isApproved(nft, listing.seller, tokenId)) revert ApprovalMissing();

        address buyer = offer.buyer;
        uint256 amount = offer.amount;
        offer.active = false;
        _removeListing(key);
        nft.safeTransferFrom(listing.seller, buyer, tokenId);
        _pay(listing.seller, amount);
        emit OfferAccepted(key, listing.seller, buyer, amount);
        emit NFTSold(key, collection, tokenId, listing.seller, buyer, amount);
    }

    function claimRefund() external nonReentrant {
        uint256 amount = pendingRefunds[msg.sender];
        if (amount == 0) revert InvalidOffer();
        pendingRefunds[msg.sender] = 0;
        (bool success, ) = payable(msg.sender).call{value: amount}("");
        if (!success) {
            pendingRefunds[msg.sender] = amount;
            revert RefundFailed();
        }
        emit RefundClaimed(msg.sender, amount);
    }

    function _offerAt(bytes32 key, uint256 offerIndex)
        internal
        view
        returns (Offer storage)
    {
        if (offerIndex >= _offers[key].length) revert InvalidOffer();
        return _offers[key][offerIndex];
    }

    function _isApproved(IBadgesERC721 nft, address owner, uint256 tokenId)
        internal
        view
        returns (bool)
    {
        return
            nft.getApproved(tokenId) == address(this) ||
            nft.isApprovedForAll(owner, address(this));
    }

    function _removeListing(bytes32 key) internal {
        _listings[key].active = false;
        uint256 index = _activeListingIndex[key];
        uint256 lastIndex = _activeListingKeys.length - 1;
        if (index != lastIndex) {
            ListingKey memory lastListingKey = _activeListingKeys[lastIndex];
            bytes32 lastKey = listingId(lastListingKey.collection, lastListingKey.tokenId);
            _activeListingKeys[index] = lastListingKey;
            _activeListingIndex[lastKey] = index;
        }
        _activeListingKeys.pop();
        delete _activeListingIndex[key];
    }

    function _pay(address recipient, uint256 amount) internal {
        (bool success, ) = payable(recipient).call{value: amount}("");
        if (!success) revert TransferFailed();
    }

}