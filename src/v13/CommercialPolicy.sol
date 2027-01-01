// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Runwick V1.3 commercial terms. Append-only versions inside bounds nobody can widen. The first version starts with
/// the deployment, because nothing exists before it. Every later one is public for at least seven days before it starts.
///
/// A version decides only about orders and markets made while it is in force. Each order and each market keeps a copy of its
/// own terms, so no version can reach back. This contract holds no money.
contract CommercialPolicy {
    error Unauthorized();
    error InvalidTerms();
    error InvalidState();

    uint256 public constant BPS = 10_000;
    uint64 public constant NOTICE = 7 days;
    uint16 public constant MAX_MARKETPLACE_FEE_BPS = 2_500;
    uint16 public constant MAX_SUPPORT_FEE_BPS = 1_000;
    uint16 public constant MAX_TIP_FEE_BPS = 1_000;
    uint16 public constant MAX_TRADE_FEE_BPS = 200;
    uint16 public constant MIN_CREATOR_BPS = 5_000;
    uint16 public constant MIN_OPERATIONS_BPS = 1_000;
    uint16 public constant MAX_PLATFORM_BPS = 4_000;
    /// The most a creator can be charged who stops an Agent for good, as a part of the creator's own money that is left in it.
    uint16 public constant MAX_CLOSING_FEE_BPS = 1_000;
    /// @dev USDT and USDC have 18 decimals on BNB Chain. The marketplace refuses an asset that has not.
    uint128 public constant LOWEST_MINIMUM_ORDER = 0.1e18;
    uint128 public constant HIGHEST_MINIMUM_ORDER = 100e18;

    struct Terms {
        uint16 marketplaceFeeBps;
        uint16 supportFeeBps;
        uint16 tipFeeBps;
        uint16 buyFeeBps;
        uint16 sellFeeBps;
        uint16 creatorBps;
        uint16 operationsBps;
        uint16 platformBps;
        uint128 minimumOrder;
        uint16 closingFeeBps;
    }

    struct Version {
        Terms terms;
        uint64 activeFrom;
        bool cancelled;
        /// Hash of the public notice that explains the change.
        bytes32 notice;
    }

    address public immutable governance;
    Version[] private versions;

    event PolicyScheduled(uint32 indexed version, Terms terms, uint64 activeFrom, bytes32 notice);
    event PolicyCancelled(uint32 indexed version);

    constructor(address governance_, Terms memory initial, bytes32 notice) {
        if (governance_ == address(0)) revert InvalidTerms();
        governance = governance_;
        _add(initial, uint64(block.timestamp), notice);
    }

    modifier onlyGovernance() {
        if (msg.sender != governance) revert Unauthorized();
        _;
    }

    /// @param expected The number this version will get. A request that is executed twice or late fails on it.
    function schedule(Terms calldata terms, uint64 activeFrom, uint32 expected, bytes32 notice) external onlyGovernance {
        if (expected != versions.length + 1) revert InvalidState();
        if (activeFrom < block.timestamp + NOTICE) revert InvalidTerms();
        for (uint256 i = versions.length; i > 0; --i) {
            if (versions[i - 1].cancelled) continue;
            if (activeFrom <= versions[i - 1].activeFrom) revert InvalidTerms();
            break;
        }
        _add(terms, activeFrom, notice);
    }

    /// @notice Takes back a version that has not started.
    function cancel(uint32 version) external onlyGovernance {
        Version storage entry = _at(version);
        if (entry.cancelled || entry.activeFrom <= block.timestamp) revert InvalidState();
        entry.cancelled = true;
        emit PolicyCancelled(version);
    }

    /// @notice The version in force now. There always is one.
    function current() external view returns (uint32 version, Terms memory terms) {
        for (uint256 i = versions.length; i > 0; --i) {
            Version storage entry = versions[i - 1];
            if (!entry.cancelled && entry.activeFrom <= block.timestamp) return (uint32(i), entry.terms);
        }
        revert InvalidState();
    }

    function count() external view returns (uint32) { return uint32(versions.length); }
    function at(uint32 version) external view returns (Version memory) { return _at(version); }

    function _at(uint32 version) private view returns (Version storage) {
        if (version == 0 || version > versions.length) revert InvalidState();
        return versions[version - 1];
    }

    function _add(Terms memory terms, uint64 activeFrom, bytes32 notice) private {
        if (
            terms.marketplaceFeeBps > MAX_MARKETPLACE_FEE_BPS || terms.supportFeeBps > MAX_SUPPORT_FEE_BPS
                || terms.tipFeeBps > MAX_TIP_FEE_BPS || terms.buyFeeBps > MAX_TRADE_FEE_BPS
                || terms.sellFeeBps > MAX_TRADE_FEE_BPS || terms.creatorBps < MIN_CREATOR_BPS
                || terms.operationsBps < MIN_OPERATIONS_BPS || terms.platformBps > MAX_PLATFORM_BPS
                || uint256(terms.creatorBps) + terms.operationsBps + terms.platformBps != BPS
                || terms.minimumOrder < LOWEST_MINIMUM_ORDER || terms.minimumOrder > HIGHEST_MINIMUM_ORDER
                || terms.closingFeeBps > MAX_CLOSING_FEE_BPS || notice == bytes32(0)
        ) revert InvalidTerms();
        Version storage entry = versions.push();
        entry.terms = terms;
        entry.activeFrom = activeFrom;
        entry.notice = notice;
        emit PolicyScheduled(uint32(versions.length), terms, activeFrom, notice);
    }
}
