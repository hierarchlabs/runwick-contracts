// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {
    IERC20V1,
    IWrappedNativeV1,
    IAgentIdRegistryV1,
    V1Economics,
    V1FeeClaims
} from "./V1Economics.sol";

interface IV1Pool {
    function prepare() external returns (address receiver);
    /// @dev Revert or return false unless both amounts entered locked liquidity at the pinned venue.
    function seed(address receiver, uint256 projectAmount, uint256 quoteAmount) external returns (bool);
}

/// @notice Persistent Agent curve with native BNB entry and WBNB reserve accounting.
/// Only exact-transfer WBNB and an independently reviewed pool adapter are supported.
contract V1Market is EIP712 {
    error InvalidConfiguration();
    error MissingAgentId();
    error AgentIdRegistryUnavailable();
    error TradingClosed();
    error DeadlinePassed();
    error QuoteOutsideLimit();
    error InsufficientReserve();
    error InvalidPool();
    error TransferMismatch();
    error ReentrantCall();
    error NativeTransferFailed();
    error InvalidBuyAuthorization();

    bytes32 public constant DELEGATED_BUY_TYPEHASH = keccak256(
        "DelegatedBuy(address buyer,address payer,address recipient,address caller,uint256 amount,uint256 maxPayment,uint256 nonce,uint256 deadline)"
    );

    struct DelegatedBuy {
        address buyer;
        address payer;
        address recipient;
        address caller;
        uint256 amount;
        uint256 maxPayment;
        uint256 nonce;
        uint256 deadline;
    }

    IWrappedNativeV1 public immutable quote;
    IERC20V1 public immutable project;
    IV1Pool public immutable pool;
    IAgentIdRegistryV1 public immutable agentIdRegistry;
    V1FeeClaims public immutable claims;
    uint256 public immutable graduationTargetWBNB;
    uint16 public immutable buyFeeBps;
    uint16 public immutable sellFeeBps;

    uint256 public netSold;
    uint256 public reserve;
    bool public migrated;
    address public migrationFunding;
    mapping(address => uint256) public delegatedBuyNonce;
    bool private entered;

    event Bought(address indexed buyer, address indexed recipient, uint256 tokens, uint256 principal, uint256 fee);
    event DelegatedPurchase(address indexed buyer, address indexed payer, uint256 nonce);
    event Sold(address indexed seller, uint256 tokens, uint256 gross, uint256 fee, bool paidInBNB);
    event Migrated(address indexed pair, uint256 projectAmount, uint256 wbnbAmount);

    constructor(
        IWrappedNativeV1 wrappedNative_,
        IERC20V1 project_,
        IV1Pool pool_,
        IAgentIdRegistryV1 agentIdRegistry_,
        uint256 graduationTargetWBNB_,
        address creator_,
        address operations_,
        address platform_
    ) EIP712("AGENT ZERO Market", "1") {
        if (
            address(wrappedNative_).code.length == 0 || address(project_).code.length == 0
                || address(wrappedNative_) == address(project_) || address(pool_).code.length == 0
                || address(agentIdRegistry_).code.length == 0 || creator_ == address(0) || operations_ == address(0)
                || platform_ == address(0) || !V1Economics.validGraduationTarget(graduationTargetWBNB_)
        ) revert InvalidConfiguration();
        quote = wrappedNative_;
        project = project_;
        pool = pool_;
        agentIdRegistry = agentIdRegistry_;
        graduationTargetWBNB = graduationTargetWBNB_;
        V1Economics.FeeTerms memory fees = _feeTerms();
        buyFeeBps = fees.buyFeeBps;
        sellFeeBps = fees.sellFeeBps;
        claims = new V1FeeClaims(wrappedNative_, address(this), creator_, operations_, platform_, fees.creatorBps, fees.operationsBps);
    }

    /// @dev Read once, by the constructor. V1.3 markets take the terms in force at their creation.
    function _feeTerms() internal view virtual returns (V1Economics.FeeTerms memory) { return V1Economics.initialFeeTerms(); }

    modifier nonReentrant() {
        if (entered) revert ReentrantCall();
        entered = true;
        _;
        entered = false;
    }

    receive() external payable {
        if (msg.sender != address(quote)) revert InvalidConfiguration();
    }

    function quoteBuy(uint256 amount) public view returns (uint256 principal, uint256 fee, uint256 total) {
        principal = V1Economics.buyPrincipal(netSold, amount, graduationTargetWBNB);
        fee = V1Economics.portion(principal, buyFeeBps);
        total = principal + fee;
    }

    function quoteSell(uint256 amount) public view returns (uint256 gross, uint256 fee, uint256 proceeds) {
        gross = V1Economics.sellGross(netSold, amount, graduationTargetWBNB);
        fee = V1Economics.portion(gross, sellFeeBps);
        proceeds = gross - fee;
    }

    /// @notice Buy tokens to the caller. msg.value is native BNB and is wrapped internally.
    function buy(uint256 amount, uint256 maxPayment, uint256 deadline) external payable nonReentrant {
        _buy(msg.sender, msg.sender, msg.sender, amount, maxPayment, deadline);
    }

    /// @notice Sponsored purchase. Buyer pays, and both buyer and recipient need Agent ID.
    /// This is deliberately a direct transaction with no standing allowance or relay.
    function buyFor(address recipient, uint256 amount, uint256 maxPayment, uint256 deadline)
        external
        payable
        nonReentrant
    {
        _buy(msg.sender, msg.sender, recipient, amount, maxPayment, deadline);
    }

    /// @notice The authorized caller supplies native BNB from this call and receives any excess.
    function buyDelegated(DelegatedBuy calldata order, bytes calldata signature) external payable nonReentrant {
        if (block.timestamp > order.deadline) revert DeadlinePassed();
        if (
            msg.sender != order.caller || order.payer == address(0) || order.buyer == address(0)
                || order.nonce != delegatedBuyNonce[order.buyer]
                || !SignatureChecker.isValidSignatureNow(order.buyer, hashDelegatedBuy(order), signature)
        ) revert InvalidBuyAuthorization();
        delegatedBuyNonce[order.buyer] = order.nonce + 1;
        _buy(order.buyer, order.payer, order.recipient, order.amount, order.maxPayment, order.deadline);
        emit DelegatedPurchase(order.buyer, msg.sender, order.nonce);
    }

    function hashDelegatedBuy(DelegatedBuy calldata order) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(
            DELEGATED_BUY_TYPEHASH, order.buyer, order.payer, order.recipient, order.caller,
            order.amount, order.maxPayment, order.nonce, order.deadline
        )));
    }

    /// @notice Sell and receive native BNB. Use sellToWBNB if native receipt is unsupported.
    function sell(uint256 amount, uint256 minProceeds, uint256 deadline) external nonReentrant {
        (uint256 gross, uint256 fee, uint256 proceeds) = _sellToReserve(amount, minProceeds, deadline);
        uint256 beforeBalance = address(this).balance;
        quote.withdraw(proceeds);
        if (address(this).balance != beforeBalance + proceeds) revert TransferMismatch();
        (bool sent,) = payable(msg.sender).call{value: proceeds}("");
        if (!sent) revert NativeTransferFailed();
        emit Sold(msg.sender, amount, gross, fee, true);
    }

    /// @notice Sell and receive WBNB. No identity lookup is performed on any sell path.
    function sellToWBNB(uint256 amount, uint256 minProceeds, uint256 deadline) external nonReentrant {
        (uint256 gross, uint256 fee, uint256 proceeds) = _sellToReserve(amount, minProceeds, deadline);
        if (proceeds != 0) _send(quote, msg.sender, proceeds);
        emit Sold(msg.sender, amount, gross, fee, false);
    }

    function graduationReady() public view returns (bool) {
        return !migrated
            && V1Economics.graduationReady(netSold, reserve, quote.balanceOf(address(this)), graduationTargetWBNB);
    }

    function migrate() external nonReentrant {
        if (!graduationReady()) revert V1Economics.GraduationNotReady();
        address receiver = pool.prepare();
        if (receiver.code.length == 0 || receiver == address(this)) revert InvalidPool();
        V1Economics.MigrationPlan memory plan =
            V1Economics.migrationPlan(netSold, reserve, quote.balanceOf(address(this)), graduationTargetWBNB);

        migrationFunding = receiver;
        _send(project, receiver, plan.tokenAmount);
        _send(quote, receiver, plan.quoteAmount);
        if (!pool.seed(receiver, plan.tokenAmount, plan.quoteAmount)) revert InvalidPool();
        delete migrationFunding;
        migrated = true;
        reserve = 0;
        emit Migrated(receiver, plan.tokenAmount, plan.quoteAmount);
    }

    function _buy(address buyer, address payer, address recipient, uint256 amount, uint256 maxPayment, uint256 deadline)
        internal
    {
        if (recipient == address(0)) revert InvalidConfiguration();
        if (migrated) revert TradingClosed();
        if (block.timestamp > deadline) revert DeadlinePassed();
        _validateBuyer(buyer, recipient);
        amount = _fillAmount(recipient, amount);
        (uint256 principal, uint256 fee, uint256 total) = quoteBuy(amount);
        if (principal == 0 || total > maxPayment || msg.value < total || msg.value > maxPayment) {
            revert QuoteOutsideLimit();
        }
        _requireBacked();
        if (project.balanceOf(address(this)) < V1Economics.INITIAL_SUPPLY - netSold) {
            revert InvalidConfiguration();
        }

        uint256 beforeBalance = quote.balanceOf(address(this));
        quote.deposit{value: total}();
        if (quote.balanceOf(address(this)) != beforeBalance + total) revert TransferMismatch();

        netSold += amount;
        reserve += principal;
        _creditFee(fee);
        _send(project, recipient, amount);

        uint256 excess = msg.value - total;
        if (excess != 0) {
            (bool refunded,) = payable(payer).call{value: excess}("");
            if (!refunded) revert NativeTransferFailed();
        }
        emit Bought(buyer, recipient, amount, principal, fee);
    }

    function _validateBuyer(address buyer, address recipient) internal view virtual {
        _requireAgentId(buyer);
        if (recipient != buyer) _requireAgentId(recipient);
    }

    function _fillAmount(address, uint256 requested) internal view virtual returns (uint256) {
        return requested;
    }

    function _sellToReserve(uint256 amount, uint256 minProceeds, uint256 deadline)
        private
        returns (uint256 gross, uint256 fee, uint256 proceeds)
    {
        if (migrated) revert TradingClosed();
        if (block.timestamp > deadline) revert DeadlinePassed();
        (gross, fee, proceeds) = quoteSell(amount);
        if (proceeds < minProceeds) revert QuoteOutsideLimit();
        _requireBacked();
        if (reserve < gross) revert InsufficientReserve();

        netSold -= amount;
        reserve -= gross;
        _receive(project, amount);
        _creditFee(fee);
    }

    function _requireAgentId(address account) internal view {
        (bool success, bytes memory result) =
            address(agentIdRegistry).staticcall(abi.encodeCall(IAgentIdRegistryV1.balanceOf, (account)));
        if (!success || result.length != 32) revert AgentIdRegistryUnavailable();
        if (abi.decode(result, (uint256)) == 0) revert MissingAgentId();
    }

    function _requireBacked() private view {
        if (quote.balanceOf(address(this)) < reserve) revert InsufficientReserve();
    }

    function _creditFee(uint256 fee) private {
        if (fee == 0) return;
        _send(quote, address(claims), fee);
        claims.creditFee(fee);
    }

    function _receive(IERC20V1 token, uint256 amount) private {
        uint256 beforeBalance = token.balanceOf(address(this));
        uint256 payerBalance = token.balanceOf(msg.sender);
        if (
            !token.transferFrom(msg.sender, address(this), amount)
                || token.balanceOf(address(this)) != beforeBalance + amount
                || token.balanceOf(msg.sender) != payerBalance - amount
        ) revert TransferMismatch();
    }

    function _send(IERC20V1 token, address payee, uint256 amount) private {
        uint256 marketBalance = token.balanceOf(address(this));
        uint256 payeeBalance = token.balanceOf(payee);
        if (
            !token.transfer(payee, amount) || token.balanceOf(address(this)) != marketBalance - amount
                || token.balanceOf(payee) != payeeBalance + amount
        ) revert TransferMismatch();
    }
}
