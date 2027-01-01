// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AgentOperatingFund} from "../AgentOperatingFund.sol";
import {CommercialPolicy} from "./CommercialPolicy.sol";
import {OperationalAuthority} from "./OperationalAuthority.sol";
import {SignedPayments, IPermit2} from "./SignedPayments.sol";

/// @notice Two different gifts. Support goes to the operating fund of an Agent and can only pay for its runs. A tip goes to the
/// creator, who can withdraw it. Neither buys a share, a profit or a token.
///
/// The giver signs or sends the exact amount, fees and recipient. The fees go to the fixed treasury, the rest to the recipient.
/// `networkFee` repays the transaction Runwick sends. Who sends the own transaction leaves it at zero.
contract RunwickSupport is SignedPayments, EIP712, ReentrancyGuard {
    using SafeERC20 for IERC20;

    error Unauthorized();
    error InvalidGift();
    error Expired();
    error Paused();

    enum Kind { Support, Tip }

    struct Gift {
        bytes32 id;
        address giver;
        uint8 kind;
        bytes32 agentId;
        address creator;
        address asset;
        uint256 amount;
        uint32 policyVersion;
        uint16 feeBps;
        uint256 networkFee;
        uint64 until;
    }

    string private constant GIFT_TYPE =
        "Gift(bytes32 id,address giver,uint8 kind,bytes32 agentId,address creator,address asset,uint256 amount,uint32 policyVersion,uint16 feeBps,uint256 networkFee,uint64 until)";
    bytes32 public constant GIFT_TYPEHASH = keccak256(bytes(GIFT_TYPE));

    bytes32 public constant WITHDRAWAL_TYPEHASH =
        keccak256("Withdrawal(address owner,address asset,uint256 amount,uint256 fee,uint256 nonce,uint64 until)");
    /// Nobody can sign more than this for the network, whatever a page shows.
    uint256 public constant MAX_NETWORK_FEE = 0.5e18;

    CommercialPolicy public immutable policy;
    OperationalAuthority public immutable authority;
    address public immutable platform;
    AgentOperatingFund public immutable fundA;
    AgentOperatingFund public immutable fundB;

    mapping(bytes32 => bool) public used;
    mapping(address => mapping(address => uint256)) public claimable; // owner => asset
    mapping(address => uint256) public owed;                          // asset
    mapping(address => uint256) public withdrawalNonce;
    bool public paused;

    event Supported(bytes32 indexed id, bytes32 indexed agentId, address indexed giver, address asset, uint256 amount, uint256 fee, uint256 networkFee);
    event Tipped(bytes32 indexed id, address indexed creator, address indexed giver, bytes32 agentId, address asset, uint256 amount, uint256 fee, uint256 networkFee);
    event Withdrawn(address indexed owner, address indexed asset, uint256 amount, uint256 fee);
    event GiftsPaused(bool paused);

    constructor(IPermit2 permit2_, address assetA_, address assetB_, CommercialPolicy policy_, OperationalAuthority authority_,
        address platform_, AgentOperatingFund fundA_, AgentOperatingFund fundB_)
        SignedPayments(permit2_, assetA_, assetB_) EIP712("Runwick Support", "1")
    {
        if (address(policy_).code.length == 0 || address(authority_).code.length == 0 || platform_ == address(0)
            || address(fundA_.asset()) != assetA_ || address(fundB_.asset()) != assetB_) revert InvalidGift();
        policy = policy_;
        authority = authority_;
        platform = platform_;
        fundA = fundA_;
        fundB = fundB_;
    }

    function giftStructHash(Gift calldata gift) public pure returns (bytes32) { return keccak256(abi.encode(GIFT_TYPEHASH, gift)); }

    /// @notice The giver sends the transaction.
    function give(Gift calldata gift) external nonReentrant {
        if (msg.sender != gift.giver) revert Unauthorized();
        if (gift.networkFee != 0) revert InvalidGift();
        _check(gift);
        _pull(gift.asset, gift.giver, gift.amount);
        _divide(gift);
    }

    /// @notice Anybody sends the transaction with one Permit2 signature of the giver.
    function givePermitted(Gift calldata gift, Permit calldata permit) external nonReentrant {
        _check(gift);
        _pullPermitted(gift.asset, gift.giver, gift.amount, giftStructHash(gift), string.concat("Gift witness)", GIFT_TYPE, TOKEN_PERMISSIONS), permit);
        _divide(gift);
    }

    /// @notice Sends everything `owner` can claim, to `owner`. Anybody may pay the network fee for it.
    function claimFor(address owner, address asset) external nonReentrant {
        uint256 amount = claimable[owner][asset];
        if (amount == 0) revert InvalidGift();
        _withdraw(owner, asset, amount, 0);
    }

    /// @notice A withdrawal somebody else sends, for a network service fee the owner has signed.
    function withdrawSigned(address owner, address asset, uint256 amount, uint256 fee, uint64 until, bytes calldata signature) external nonReentrant {
        if (block.timestamp > until) revert Expired();
        if (fee >= amount || fee > MAX_NETWORK_FEE || amount > claimable[owner][asset]) revert InvalidGift();
        bytes32 digest = _hashTypedDataV4(keccak256(abi.encode(WITHDRAWAL_TYPEHASH, owner, asset, amount, fee, withdrawalNonce[owner]++, until)));
        if (!SignatureChecker.isValidSignatureNow(owner, digest, signature)) revert Unauthorized();
        _withdraw(owner, asset, amount, fee);
    }

    function _withdraw(address owner, address asset, uint256 amount, uint256 fee) private {
        claimable[owner][asset] -= amount;
        owed[asset] -= amount;
        _credit(platform, asset, fee);
        _push(asset, owner, amount - fee);
        emit Withdrawn(owner, asset, amount - fee, fee);
    }

    function setPaused(bool value) external {
        if (msg.sender != authority.governance() && (!value || msg.sender != authority.guardian())) revert Unauthorized();
        paused = value;
        emit GiftsPaused(value);
    }

    function _check(Gift calldata gift) private {
        if (paused) revert Paused();
        if (block.timestamp > gift.until) revert Expired();
        _requireAsset(gift.asset);
        (uint32 version, CommercialPolicy.Terms memory terms) = policy.current();
        (address creator,,,) = _fund(gift.asset).agents(gift.agentId);
        if (
            gift.id == bytes32(0) || used[gift.id] || gift.kind > uint8(Kind.Tip) || gift.amount == 0 || creator == address(0)
                || gift.creator != creator || gift.policyVersion != version
                || gift.feeBps != (gift.kind == uint8(Kind.Support) ? terms.supportFeeBps : terms.tipFeeBps)
                // A creator pays into the own Agent's fund directly, without a fee.
                || gift.giver == creator || gift.networkFee > MAX_NETWORK_FEE
        ) revert InvalidGift();
        used[gift.id] = true;
    }

    function _divide(Gift calldata gift) private {
        uint256 fee = Math.mulDiv(gift.amount, gift.feeBps, 10_000);
        if (gift.networkFee >= gift.amount - fee) revert InvalidGift();
        uint256 rest = gift.amount - fee - gift.networkFee;
        _credit(platform, gift.asset, fee + gift.networkFee);
        if (gift.kind == uint8(Kind.Tip)) {
            _credit(gift.creator, gift.asset, rest);
            emit Tipped(gift.id, gift.creator, gift.giver, gift.agentId, gift.asset, rest, fee, gift.networkFee);
            return;
        }
        AgentOperatingFund target = _fund(gift.asset);
        IERC20 token = IERC20(gift.asset);
        uint256 before = token.balanceOf(address(this));
        token.forceApprove(address(target), rest);
        target.contribute(gift.agentId, gift.giver, rest);
        token.forceApprove(address(target), 0);
        if (token.balanceOf(address(this)) + rest != before) revert TransferMismatch();
        emit Supported(gift.id, gift.agentId, gift.giver, gift.asset, rest, fee, gift.networkFee);
    }

    function _credit(address owner, address asset, uint256 amount) private {
        claimable[owner][asset] += amount;
        owed[asset] += amount;
    }

    function _fund(address asset) private view returns (AgentOperatingFund) { return asset == assetA ? fundA : fundB; }
}
