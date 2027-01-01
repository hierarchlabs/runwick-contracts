// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice The part of Uniswap's Permit2 that Runwick uses.
interface IPermit2 {
    struct TokenPermissions { address token; uint256 amount; }
    struct PermitTransferFrom { TokenPermissions permitted; uint256 nonce; uint256 deadline; }
    struct SignatureTransferDetails { address to; uint256 requestedAmount; }

    function permitWitnessTransferFrom(PermitTransferFrom calldata permit, SignatureTransferDetails calldata details, address owner,
        bytes32 witness, string calldata witnessTypeString, bytes calldata signature) external;
}

/// @notice Exact payments in the two settlement assets, sent by the payer or by a relayer that pays the network fee.
///
/// USDT and USDC on BNB Chain have no signed approvals of their own. Permit2 has them for every token, and binds one signature
/// to one amount, one recipient and one witness: the hash of the thing that is bought. The relayer can change none of it.
abstract contract SignedPayments {
    using SafeERC20 for IERC20;

    error InvalidAsset();
    error TransferMismatch();

    string internal constant TOKEN_PERMISSIONS = "TokenPermissions(address token,uint256 amount)";

    struct Permit { uint256 nonce; uint256 deadline; bytes signature; }

    IPermit2 public immutable permit2;
    address public immutable assetA;
    address public immutable assetB;

    constructor(IPermit2 permit2_, address assetA_, address assetB_) {
        if (address(permit2_).code.length == 0 || assetA_.code.length == 0 || assetB_.code.length == 0 || assetA_ == assetB_) {
            revert InvalidAsset();
        }
        permit2 = permit2_;
        assetA = assetA_;
        assetB = assetB_;
    }

    function _requireAsset(address asset) internal view {
        if (asset != assetA && asset != assetB) revert InvalidAsset();
    }

    /// @dev The payer sent the transaction or gave a signature that the caller has checked.
    function _pull(address asset, address payer, uint256 amount) internal {
        uint256 before = IERC20(asset).balanceOf(address(this));
        IERC20(asset).safeTransferFrom(payer, address(this), amount);
        if (IERC20(asset).balanceOf(address(this)) != before + amount) revert TransferMismatch();
    }

    /// @dev Permit2 checks that the payer signed exactly this amount, this contract as recipient and this witness.
    function _pullPermitted(address asset, address payer, uint256 amount, bytes32 witness, string memory witnessType, Permit calldata permit)
        internal
    {
        uint256 before = IERC20(asset).balanceOf(address(this));
        permit2.permitWitnessTransferFrom(
            IPermit2.PermitTransferFrom(IPermit2.TokenPermissions(asset, amount), permit.nonce, permit.deadline),
            IPermit2.SignatureTransferDetails(address(this), amount), payer, witness, witnessType, permit.signature
        );
        if (IERC20(asset).balanceOf(address(this)) != before + amount) revert TransferMismatch();
    }

    function _push(address asset, address payee, uint256 amount) internal {
        uint256 before = IERC20(asset).balanceOf(address(this));
        IERC20(asset).safeTransfer(payee, amount);
        if (IERC20(asset).balanceOf(address(this)) + amount != before) revert TransferMismatch();
    }
}
