// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @notice Holds prepaid model credits. The billing role attests actual usage off chain.
contract ModelCreditVault is ReentrancyGuard {
    using SafeERC20 for IERC20;

    error InvalidTerms();
    error InvalidState();
    error Unauthorized();
    error InsufficientBalance();
    error TransferMismatch();

    uint256 public constant CLOSE_DELAY = 48 hours;

    struct Grant {
        uint256 nonce;
        bytes32 scope;
        uint256 cap;
        uint256 maxCommitted;
        uint256 committed;
        uint256 charged;
        uint256 closeAt;
    }

    address public immutable assetA;
    address public immutable assetB;
    address public immutable billing;
    address public immutable beneficiary;

    mapping(address => mapping(address => uint256)) public available;
    mapping(address => mapping(address => Grant)) public grants;
    mapping(address => uint256) public accrued;
    mapping(address => uint256) public creditLiability;

    event Deposited(address indexed owner, address indexed asset, uint256 amount);
    event GrantOpened(address indexed owner, address indexed asset, uint256 indexed nonce, bytes32 scope, uint256 cap, uint256 maxCommitted);
    event Committed(address indexed owner, address indexed asset, uint256 indexed nonce, uint256 amount);
    event UsageSettled(address indexed owner, address indexed asset, uint256 indexed nonce, uint256 cumulative, uint256 delta, bytes32 receiptRoot);
    event Revoked(address indexed owner, address indexed asset, uint256 indexed nonce, uint256 closeAt);
    event Closed(address indexed owner, address indexed asset, uint256 indexed nonce, uint256 released);
    event Withdrawn(address indexed owner, address indexed asset, uint256 amount);
    event Claimed(address indexed asset, uint256 amount);

    constructor(address assetA_, address assetB_, address billing_, address beneficiary_) {
        if (
            assetA_.code.length == 0 || assetB_.code.length == 0 || assetA_ == assetB_
                || billing_ == address(0) || beneficiary_ == address(0) || beneficiary_ == address(this)
        ) revert InvalidTerms();
        assetA = assetA_;
        assetB = assetB_;
        billing = billing_;
        beneficiary = beneficiary_;
    }

    function deposit(address asset, uint256 amount) external nonReentrant {
        if ((asset != assetA && asset != assetB) || amount == 0) revert InvalidTerms();
        available[msg.sender][asset] += amount;
        creditLiability[asset] += amount;
        IERC20 token = IERC20(asset);
        uint256 beforeVault = token.balanceOf(address(this));
        uint256 beforeSender = token.balanceOf(msg.sender);
        token.safeTransferFrom(msg.sender, address(this), amount);
        if (token.balanceOf(address(this)) != beforeVault + amount || token.balanceOf(msg.sender) + amount != beforeSender) {
            revert TransferMismatch();
        }
        emit Deposited(msg.sender, asset, amount);
    }

    function open(address asset, bytes32 scope, uint256 cap, uint256 maxCommitted, uint256 amount) external nonReentrant {
        Grant storage grant = grants[msg.sender][asset];
        if (grant.scope != bytes32(0)) revert InvalidState();
        if (
            (asset != assetA && asset != assetB) || scope == bytes32(0) || maxCommitted == 0
                || cap < maxCommitted
        ) revert InvalidTerms();
        grant.nonce++;
        grant.scope = scope;
        grant.cap = cap;
        grant.maxCommitted = maxCommitted;
        emit GrantOpened(msg.sender, asset, grant.nonce, scope, cap, maxCommitted);
        _commit(asset, grant, amount);
    }

    function commit(address asset, uint256 amount) external nonReentrant {
        _commit(asset, grants[msg.sender][asset], amount);
    }

    function settle(address owner, address asset, uint256 nonce, uint256 cumulative, bytes32 receiptRoot)
        external
        nonReentrant
    {
        Grant storage grant = grants[owner][asset];
        if (
            grant.scope == bytes32(0) || nonce != grant.nonce
                || (grant.closeAt != 0 && block.timestamp >= grant.closeAt)
        ) revert InvalidState();
        if (receiptRoot == bytes32(0) || cumulative <= grant.charged || cumulative > grant.cap) revert InvalidTerms();
        uint256 delta = cumulative - grant.charged;
        _checkBilling(delta);
        if (delta > grant.committed) revert InsufficientBalance();
        grant.charged = cumulative;
        grant.committed -= delta;
        creditLiability[asset] -= delta;
        accrued[asset] += delta;
        emit UsageSettled(owner, asset, nonce, cumulative, delta, receiptRoot);
    }

    /// @dev Who may charge, and how much. V1.3 asks the operational authority.
    function _checkBilling(uint256) internal virtual {
        if (msg.sender != billing) revert Unauthorized();
    }

    function revoke(address asset) external nonReentrant {
        Grant storage grant = grants[msg.sender][asset];
        if (grant.scope == bytes32(0) || grant.closeAt != 0) revert InvalidState();
        grant.closeAt = block.timestamp + CLOSE_DELAY;
        emit Revoked(msg.sender, asset, grant.nonce, grant.closeAt);
    }

    function close(address owner, address asset) external nonReentrant {
        Grant storage grant = grants[owner][asset];
        if (grant.closeAt == 0 || block.timestamp < grant.closeAt) revert InvalidState();
        uint256 nonce = grant.nonce;
        uint256 released = grant.committed;
        delete grants[owner][asset];
        grants[owner][asset].nonce = nonce;
        available[owner][asset] += released;
        emit Closed(owner, asset, nonce, released);
    }

    function withdraw(address asset, uint256 amount) external nonReentrant {
        if (amount == 0 || amount > available[msg.sender][asset]) revert InsufficientBalance();
        available[msg.sender][asset] -= amount;
        creditLiability[asset] -= amount;
        _send(asset, msg.sender, amount);
        emit Withdrawn(msg.sender, asset, amount);
    }

    function claim(address asset) external nonReentrant {
        if (msg.sender != beneficiary) revert Unauthorized();
        uint256 amount = accrued[asset];
        if (amount == 0) revert InsufficientBalance();
        accrued[asset] = 0;
        _send(asset, beneficiary, amount);
        emit Claimed(asset, amount);
    }

    function _commit(address asset, Grant storage grant, uint256 amount) private {
        if (grant.scope == bytes32(0) || grant.closeAt != 0) revert InvalidState();
        if (
            amount == 0 || amount > available[msg.sender][asset] || amount > grant.maxCommitted - grant.committed
                || amount > grant.cap - grant.charged - grant.committed
        ) revert InsufficientBalance();
        available[msg.sender][asset] -= amount;
        grant.committed += amount;
        emit Committed(msg.sender, asset, grant.nonce, amount);
    }

    function _send(address asset, address payee, uint256 amount) private {
        IERC20 token = IERC20(asset);
        uint256 beforeVault = token.balanceOf(address(this));
        uint256 beforePayee = token.balanceOf(payee);
        token.safeTransfer(payee, amount);
        if (token.balanceOf(address(this)) + amount != beforeVault || token.balanceOf(payee) != beforePayee + amount) {
            revert TransferMismatch();
        }
    }
}
