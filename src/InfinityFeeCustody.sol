// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {InfinityClPoolKey} from "./InfinityClInitializeHook.sol";

interface IInfinityFeePositions {
    function modifyLiquidities(bytes calldata payload, uint256 deadline) external payable;
    function getPositionLiquidity(uint256 tokenId) external view returns (uint128);
    function ownerOf(uint256 tokenId) external view returns (address);
    function getPoolAndPositionInfo(uint256 tokenId) external view returns (InfinityClPoolKey memory key, bytes32 info);
}

interface IInfinityFeeRecipient {
    function onFeesCollected(uint256 amount0, uint256 amount1) external;
}

/// @notice Receives positions for one immutable Infinity pool and collects fees to its fixed recipient.
contract InfinityFeeCustody is ReentrancyGuard {
    error InvalidPool();
    error InvalidPosition();
    error PrincipalChanged();

    IInfinityFeePositions public immutable positionManager;
    address public immutable currency0;
    address public immutable currency1;
    address public immutable recipient;
    bool public immutable notifyRecipient;
    bytes32 public immutable poolId;
    bytes32 public immutable managerCodeHash;

    event FeesCollected(uint256 indexed positionId, address indexed recipient, uint256 amount0, uint256 amount1);

    constructor(IInfinityFeePositions positionManager_, InfinityClPoolKey memory key, address recipient_, bool notifyRecipient_) {
        if (address(positionManager_).code.length == 0 || key.currency0.code.length == 0 || key.currency1.code.length == 0
            || key.currency0 >= key.currency1 || recipient_ == address(0) || recipient_ == address(1)
            || recipient_ == address(2) || recipient_ == address(this)
            || (notifyRecipient_ && recipient_.code.length == 0)) revert InvalidPool();
        positionManager = positionManager_;
        managerCodeHash = address(positionManager_).codehash;
        currency0 = key.currency0;
        currency1 = key.currency1;
        poolId = keccak256(abi.encode(key));
        recipient = recipient_;
        notifyRecipient = notifyRecipient_;
    }

    function collect(uint256 positionId) external nonReentrant returns (uint256 amount0, uint256 amount1) {
        if (address(positionManager).codehash != managerCodeHash || positionManager.ownerOf(positionId) != address(this)) {
            revert InvalidPosition();
        }
        (InfinityClPoolKey memory key,) = positionManager.getPoolAndPositionInfo(positionId);
        uint128 liquidity = positionManager.getPositionLiquidity(positionId);
        if (liquidity == 0 || keccak256(abi.encode(key)) != poolId) revert InvalidPosition();
        uint256 before0 = IERC20(currency0).balanceOf(recipient);
        uint256 before1 = IERC20(currency1).balanceOf(recipient);
        bytes[] memory actions = new bytes[](2);
        actions[0] = abi.encode(positionId, uint256(0), uint128(0), uint128(0), bytes(""));
        actions[1] = abi.encode(currency0, currency1, recipient);
        // CL_DECREASE_LIQUIDITY with zero delta, followed by TAKE_PAIR.
        positionManager.modifyLiquidities(abi.encode(hex"0111", actions), block.timestamp);
        if (positionManager.ownerOf(positionId) != address(this) || positionManager.getPositionLiquidity(positionId) != liquidity) {
            revert PrincipalChanged();
        }
        amount0 = IERC20(currency0).balanceOf(recipient) - before0;
        amount1 = IERC20(currency1).balanceOf(recipient) - before1;
        if (notifyRecipient && (amount0 != 0 || amount1 != 0)) {
            IInfinityFeeRecipient(recipient).onFeesCollected(amount0, amount1);
        }
        emit FeesCollected(positionId, recipient, amount0, amount1);
    }
}
