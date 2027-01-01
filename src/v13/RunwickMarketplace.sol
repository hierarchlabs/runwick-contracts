// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FounderModuleRegistry} from "../FounderModuleRegistry.sol";
import {AgentOperatingFund} from "../AgentOperatingFund.sol";
import {CommercialPolicy} from "./CommercialPolicy.sol";
import {OperationalAuthority} from "./OperationalAuthority.sol";
import {SignedPayments, IPermit2} from "./SignedPayments.sol";

/// @notice Runwick V1.3 marketplace. The customer pays one final price. The creator bears the operating costs of the service.
///
/// Who agrees to what, all checked here:
/// - The creator signs the offer: price, highest operating cost, highest cancellation charge, times, Agent and reinvestment.
/// - The customer signs or sends the purchase: price, seller, times, highest cancellation charge, commission.
/// - The authorizer approves the purchase. It cannot change a term of either side.
///
/// Where money can go, whatever a Runwick key does: back to the customer, to the creator or their Agent's fund, or to the fixed
/// treasury as commission and operating cost, never above the figures the two sides agreed to.
///
/// The creator's reserve backs the operating cost of a failure. Every order commits its cost ceiling from the reserve first. A
/// delivered order pays its cost from the creator's own allocation, a failure of the creator from the reserve, never both.
///
/// If Runwick disappears, each state ends by itself: an order that is not delivered in time returns to the customer, a delivery
/// that nobody disputes goes to the creator, a dispute that nobody decides returns to the customer, and a decision stands when
/// nobody answers an appeal against it.
contract RunwickMarketplace is SignedPayments, EIP712, ReentrancyGuard {
    using SafeERC20 for IERC20;

    error Unauthorized();
    error InvalidTerms();
    error InvalidState();
    error Deadline();
    error Paused();
    error ReserveTooLow();

    enum State { None, Funded, Started, Cancelling, Delivered, Disputed, Resolved, Appealed, Settled, Refunded }
    /// Who is responsible. Provider means the company that runs a model, and counts as Runwick's own risk.
    enum Fault { None, Customer, Creator, Platform, Provider }
    enum Act { Cancel, Accept, Dispute, Appeal }
    enum CostSource { Earnings, AgentFund }

    struct Offer {
        address seller;
        bytes32 offerId;
        uint32 version;
        bytes32 contentHash;     // the published description and settings
        address asset;
        uint256 price;
        uint256 costCeiling;     // most the platform may charge the creator for one order
        uint256 cancelCeiling;   // most a customer pays who cancels after the start
        uint8 costSource;
        bytes32 agentId;
        uint16 reinvestBps;      // share of the net earnings for the Agent's operating fund
        uint32 deliverySeconds;
        uint32 reviewSeconds;    // 0 when a machine can check the delivery, otherwise 24 to 72 hours
        uint64 validUntil;
        uint256 series;          // offers of an earlier series are withdrawn
    }

    struct Purchase {
        bytes32 id;
        address payer;
        address seller;
        address asset;
        uint256 price;
        uint256 cancelCeiling;
        uint32 deliverySeconds;
        uint32 reviewSeconds;
        bytes32 offerHash;
        bytes32 requestHash;
        uint32 policyVersion;
        uint16 feeBps;
        uint64 fundUntil;
    }

    struct Order {
        address payer;
        uint64 deadline;
        State state;
        uint8 costSource;
        uint16 feeBps;
        address seller;
        uint32 deliverySeconds;
        uint32 reviewSeconds;
        uint16 reinvestBps;
        address asset;
        Fault fault;
        uint128 price;
        uint128 costCeiling;
        uint128 cancelCeiling;
        uint128 costOwed;        // operating cost that is recorded and not yet paid
        uint128 disputed;        // part of the price in dispute, still held
        uint128 awarded;         // part of `disputed` that a decision returns to the customer
        bytes32 agentId;
        bytes32 artifact;
    }

    struct Reserve { uint128 available; uint128 committed; }

    struct Withdrawal {
        address owner;
        address asset;
        uint256 amount;
        uint256 fee;
        uint8 route;             // 0: earnings to the wallet, 1: free reserve to the wallet, 2: earnings into the reserve
        uint256 nonce;
        uint64 until;
    }

    bytes32 private constant OFFER_TYPEHASH = keccak256(
        "Offer(address seller,bytes32 offerId,uint32 version,bytes32 contentHash,address asset,uint256 price,uint256 costCeiling,uint256 cancelCeiling,uint8 costSource,bytes32 agentId,uint16 reinvestBps,uint32 deliverySeconds,uint32 reviewSeconds,uint64 validUntil,uint256 series)"
    );
    // Each hash is the one of the type inside its witness. Tests sign with both, written out again.
    bytes32 private constant PURCHASE_TYPEHASH = keccak256(
        "Purchase(bytes32 id,address payer,address seller,address asset,uint256 price,uint256 cancelCeiling,uint32 deliverySeconds,uint32 reviewSeconds,bytes32 offerHash,bytes32 requestHash,uint32 policyVersion,uint16 feeBps,uint64 fundUntil)"
    );
    string private constant PURCHASE_WITNESS =
        "Purchase witness)Purchase(bytes32 id,address payer,address seller,address asset,uint256 price,uint256 cancelCeiling,uint32 deliverySeconds,uint32 reviewSeconds,bytes32 offerHash,bytes32 requestHash,uint32 policyVersion,uint16 feeBps,uint64 fundUntil)TokenPermissions(address token,uint256 amount)";
    bytes32 private constant APPROVAL_TYPEHASH = keccak256("Approval(bytes32 purchase,uint32 epoch)");
    bytes32 private constant ACTION_TYPEHASH = keccak256("OrderAction(bytes32 id,uint8 act,uint256 amount,bytes32 evidence,uint64 until)");
    bytes32 private constant WITHDRAWAL_TYPEHASH =
        keccak256("Withdrawal(address owner,address asset,uint256 amount,uint256 fee,uint8 route,uint256 nonce,uint64 until)");

    bytes32 private constant RESERVE_TYPEHASH = keccak256("ReserveDeposit(address owner,address asset,uint256 amount,uint256 fee)");
    string private constant RESERVE_WITNESS =
        "ReserveDeposit witness)ReserveDeposit(address owner,address asset,uint256 amount,uint256 fee)TokenPermissions(address token,uint256 amount)";

    bytes32 public constant MODULE = keccak256("marketplace");
    // The same names as in OperationalAuthority. A test compares them.
    bytes32 private constant AUTHORIZER = keccak256("runwick.authorizer");
    bytes32 private constant DISPATCHER = keccak256("runwick.dispatcher");
    bytes32 private constant VERIFIER = keccak256("runwick.verifier");
    bytes32 private constant ARBITER = keccak256("runwick.arbiter");
    uint256 private constant BPS = 10_000;
    uint64 public constant START_WINDOW = 1 hours;
    uint64 public constant CANCEL_WINDOW = 24 hours;
    uint64 public constant DECISION_WINDOW = 14 days;
    uint64 public constant APPEAL_WINDOW = 48 hours;
    uint32 private constant MIN_REVIEW = 24 hours;
    uint32 private constant MAX_REVIEW = 72 hours;
    uint32 private constant MIN_DELIVERY = 10 minutes;
    uint32 private constant MAX_DELIVERY = 30 days;
    /// Nobody can sign more than this for the network, whatever a page shows. The same in the fund and in the support contract.
    uint256 private constant MAX_NETWORK_FEE = 0.5e18;

    CommercialPolicy public immutable policy;
    OperationalAuthority public immutable authority;
    FounderModuleRegistry public immutable registry;
    address public immutable platform;
    AgentOperatingFund public immutable fundA;
    AgentOperatingFund public immutable fundB;

    mapping(bytes32 => Order) private orders;
    mapping(address => mapping(address => Reserve)) public reserves;      // seller => asset
    mapping(address => mapping(address => uint256)) public claimable;     // owner => asset
    mapping(address => uint256) public held;                              // asset => prices in open orders
    mapping(address => uint256) public reserved;                          // asset => all creator reserves
    mapping(address => uint256) public owed;                              // asset => all claimable amounts
    mapping(address => uint256) public offerSeries;
    mapping(address => uint256) public withdrawalNonce;
    mapping(address => bool) public paused;                               // asset => no new orders

    event Funded(bytes32 indexed id, address indexed payer, address indexed seller, address asset, uint256 price, uint32 policyVersion, bytes32 offerHash);
    event OrderState(bytes32 indexed id, State state, uint64 deadline);
    event Delivered(bytes32 indexed id, bytes32 artifact, uint256 cost);
    event Failed(bytes32 indexed id, Fault fault, uint256 cost, bytes32 evidence);
    event Disputed(bytes32 indexed id, uint256 amount, bytes32 evidence);
    event EvidenceAdded(bytes32 indexed id, address indexed by, bytes32 evidence);
    event Decided(bytes32 indexed id, uint256 toCustomer, Fault fault, bytes32 evidence, bool last);
    event Allocated(bytes32 indexed id, address indexed asset, uint256 commission, uint256 cost, uint256 reinvested, uint256 earnings);
    event Returned(bytes32 indexed id, address indexed asset, uint256 toCustomer, uint256 cancelCharge);
    event ReserveCharged(bytes32 indexed id, address indexed seller, address indexed asset, uint256 amount);
    event CostWaived(bytes32 indexed id, uint256 amount);
    event ReinvestmentKept(bytes32 indexed id, uint256 amount);
    event ReserveChanged(address indexed seller, address indexed asset, uint256 available, uint256 committed);
    event Withdrawn(address indexed owner, address indexed asset, uint256 amount, uint256 fee);
    /// The signed fee of a payment into the reserve. The one of a withdrawal is in `Withdrawn`.
    event NetworkFee(address indexed owner, address indexed asset, uint256 amount);
    event OffersWithdrawn(address indexed seller, uint256 series);
    event FundingPaused(address indexed asset, bool paused);

    struct Addresses {
        IPermit2 permit2;
        address assetA;
        address assetB;
        CommercialPolicy policy;
        OperationalAuthority authority;
        FounderModuleRegistry registry;
        address platform;
        AgentOperatingFund fundA;
        AgentOperatingFund fundB;
    }

    constructor(Addresses memory a) SignedPayments(a.permit2, a.assetA, a.assetB) EIP712("Runwick Marketplace", "1") {
        if (
            address(a.policy).code.length == 0 || address(a.authority).code.length == 0 || address(a.registry).code.length == 0
                || a.platform == address(0) || a.platform == address(this)
                || address(a.fundA.asset()) != a.assetA || address(a.fundB.asset()) != a.assetB
                || IERC20Metadata(a.assetA).decimals() != 18 || IERC20Metadata(a.assetB).decimals() != 18
        ) revert InvalidTerms();
        policy = a.policy;
        authority = a.authority;
        registry = a.registry;
        platform = a.platform;
        fundA = a.fundA;
        fundB = a.fundB;
    }

    // ---- reading

    function getOrder(bytes32 id) external view returns (Order memory) { return orders[id]; }
    function hashOffer(Offer calldata offer) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(OFFER_TYPEHASH, offer)));
    }
    /// @dev Also the witness of a Permit2 payment.
    function purchaseStructHash(Purchase calldata purchase) public pure returns (bytes32) {
        return keccak256(abi.encode(PURCHASE_TYPEHASH, purchase));
    }
    function hashPurchase(Purchase calldata purchase) public view returns (bytes32) {
        return _hashTypedDataV4(purchaseStructHash(purchase));
    }
    function _hashApproval(bytes32 purchaseHash, uint32 epoch) private view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(APPROVAL_TYPEHASH, purchaseHash, epoch)));
    }
    function _hashAction(bytes32 id, Act act, uint256 amount, bytes32 evidence, uint64 until) private view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(ACTION_TYPEHASH, id, uint8(act), amount, evidence, until)));
    }

    // ---- creators

    /// @notice Withdraws every open offer of the caller. Funded orders keep their terms.
    function withdrawOffers() external {
        emit OffersWithdrawn(msg.sender, ++offerSeries[msg.sender]);
    }

    function depositReserve(address asset, uint256 amount) external nonReentrant {
        _requireAsset(asset);
        if (amount == 0) revert InvalidTerms();
        _pull(asset, msg.sender, amount);
        _addReserve(msg.sender, asset, amount);
    }

    /// @notice Anybody sends the transaction with one Permit2 signature of the creator, who signed the fee for it too.
    function depositReservePermitted(address owner, address asset, uint256 amount, uint256 fee, Permit calldata permit) external nonReentrant {
        _requireAsset(asset);
        _checkFee(fee, amount);
        _pullPermitted(asset, owner, amount, keccak256(abi.encode(RESERVE_TYPEHASH, owner, asset, amount, fee)),
            RESERVE_WITNESS, permit);
        _fillReserve(owner, asset, amount, fee);
    }

    /// @notice Moves earnings of the caller into their own reserve.
    function reserveFromEarnings(address asset, uint256 amount) external nonReentrant {
        _earningsToReserve(msg.sender, asset, amount, 0);
    }

    /// @notice Takes back what no order has committed.
    function withdrawReserve(address asset, uint256 amount) external nonReentrant {
        _releaseReserve(msg.sender, asset, amount);
        _withdraw(msg.sender, asset, amount, 0);
    }

    // ---- buying

    /// @notice The customer sends the transaction.
    function fund(Purchase calldata purchase, Offer calldata offer, bytes calldata offerSignature, bytes calldata approval) external nonReentrant {
        if (msg.sender != purchase.payer) revert Unauthorized();
        _open(purchase, offer, offerSignature, approval);
        _pull(purchase.asset, purchase.payer, purchase.price);
    }

    /// @notice Anybody sends the transaction. One Permit2 signature of the customer covers the payment and the purchase.
    function fundPermitted(Purchase calldata purchase, Offer calldata offer, bytes calldata offerSignature, bytes calldata approval,
        Permit calldata permit) external nonReentrant
    {
        _open(purchase, offer, offerSignature, approval);
        _pullPermitted(purchase.asset, purchase.payer, purchase.price, purchaseStructHash(purchase),
            PURCHASE_WITNESS, permit);
    }

    // ---- work

    function start(bytes32 id) external nonReentrant {
        authority.check(DISPATCHER, msg.sender);
        Order storage order = _in(id, State.Funded);
        if (block.timestamp >= order.deadline) revert Deadline();
        _move(id, order, State.Started, uint64(block.timestamp) + order.deliverySeconds);
    }

    /// @param cost What the creator owes for running this order: execution, tools and network service together. Zero when the
    /// Agent's operating fund paid for the run.
    function deliver(bytes32 id, bytes32 artifact, uint256 cost) external nonReentrant {
        Order storage order = _in(id, State.Started);
        authority.consume(VERIFIER, msg.sender, order.price);
        if (block.timestamp >= order.deadline) revert Deadline();
        if (artifact == bytes32(0) || cost > order.costCeiling || (cost != 0 && order.costSource != uint8(CostSource.Earnings))) revert InvalidTerms();
        order.artifact = artifact;
        order.costOwed = uint128(cost);
        emit Delivered(id, artifact, cost);
        if (order.reviewSeconds == 0) {
            _allocate(id, order, order.price);
            _finish(id, order, State.Settled, true);
        } else {
            _move(id, order, State.Delivered, uint64(block.timestamp) + order.reviewSeconds);
        }
    }

    /// @notice Records that the service was not delivered and why. The customer always gets the full price back. Only a failure
    /// of the creator costs somebody else than Runwick: the creator's reserve, up to the ceiling in the signed offer.
    function fail(bytes32 id, Fault fault, uint256 cost, bytes32 evidence) external nonReentrant {
        Order storage order = orders[id];
        if (order.state != State.Funded && order.state != State.Started && order.state != State.Cancelling) revert InvalidState();
        // Once finalize is available the verifier can no longer assign fault or consume the reserve.
        if (block.timestamp >= order.deadline) revert Deadline();
        if (
            evidence == bytes32(0) || (fault != Fault.Creator && fault != Fault.Platform && fault != Fault.Provider)
                || cost > order.costCeiling || (cost != 0 && (fault != Fault.Creator || order.state == State.Funded))
        ) revert InvalidTerms();
        authority.consume(VERIFIER, msg.sender, cost);
        order.fault = fault;
        order.costOwed = uint128(cost);
        emit Failed(id, fault, cost, evidence);
        _return(id, order, order.price, 0);
        _finish(id, order, State.Refunded, true);
    }

    /// @notice The creator declines an order that has not started.
    function decline(bytes32 id) external nonReentrant {
        Order storage order = _in(id, State.Funded);
        if (msg.sender != order.seller) revert Unauthorized();
        _return(id, order, order.price, 0);
        _finish(id, order, State.Refunded, false);
    }

    // ---- the customer's rights

    /// @notice Only a cancellation during delivery opens the one-day cost window. Before work starts
    /// or once it times out, the customer receives the full price immediately.
    function cancel(bytes32 id) external nonReentrant { _cancel(id, msg.sender); }
    /// @notice Pays the creator before the review time ends.
    function accept(bytes32 id) external nonReentrant { _accept(id, msg.sender); }
    /// @notice Disputes all or part of the price. The rest is settled now, the disputed part stays here until a decision.
    function dispute(bytes32 id, uint256 amount, bytes32 evidence) external nonReentrant { _dispute(id, msg.sender, amount, evidence); }
    /// @notice Either side can ask governance once to look at a decision again.
    function appeal(bytes32 id, bytes32 evidence) external nonReentrant { _appeal(id, msg.sender, evidence); }

    /// @notice The four actions above, sent by anybody with the signature of the person who takes them. Each can happen only
    /// once in the life of an order, so a signature has no second use.
    function actSigned(bytes32 id, Act act, uint256 amount, bytes32 evidence, uint64 until, address actor, bytes calldata signature)
        external nonReentrant
    {
        if (block.timestamp > until) revert Deadline();
        _requireSigned(actor, _hashAction(id, act, amount, evidence, until), signature);
        if (act == Act.Cancel) _cancel(id, actor);
        else if (act == Act.Accept) _accept(id, actor);
        else if (act == Act.Dispute) _dispute(id, actor, amount, evidence);
        else _appeal(id, actor, evidence);
    }

    /// @notice States what a run had cost when the customer cancelled it.
    function confirmCancel(bytes32 id, uint256 cost) external nonReentrant {
        Order storage order = _in(id, State.Cancelling);
        if (block.timestamp >= order.deadline) revert Deadline();
        if (cost > order.cancelCeiling) revert InvalidTerms();
        authority.consume(VERIFIER, msg.sender, cost);
        order.fault = Fault.Customer;
        _return(id, order, order.price - cost, cost);
        _finish(id, order, State.Refunded, false);
    }

    // ---- disputes

    /// @notice Either side adds the hash of what it wants to be considered.
    function addEvidence(bytes32 id, bytes32 evidence) external {
        Order storage order = orders[id];
        if (order.state != State.Disputed && order.state != State.Appealed) revert InvalidState();
        if (msg.sender != order.payer && msg.sender != order.seller) revert Unauthorized();
        emit EvidenceAdded(id, msg.sender, evidence);
    }

    /// @notice Divides the disputed amount between its two sides. It takes effect after two days without an appeal.
    function decide(bytes32 id, uint256 toCustomer, Fault fault, bytes32 evidence) external nonReentrant {
        Order storage order = _in(id, State.Disputed);
        authority.consume(ARBITER, msg.sender, order.disputed);
        if (block.timestamp >= order.deadline) revert Deadline();
        _decide(id, order, toCustomer, fault, evidence, false);
        _move(id, order, State.Resolved, uint64(block.timestamp) + APPEAL_WINDOW);
    }

    /// @notice The last decision, by governance. It takes effect at once.
    function decideAppeal(bytes32 id, uint256 toCustomer, Fault fault, bytes32 evidence) external nonReentrant {
        if (msg.sender != authority.governance()) revert Unauthorized();
        Order storage order = _in(id, State.Appealed);
        if (block.timestamp >= order.deadline) revert Deadline();
        _decide(id, order, toCustomer, fault, evidence, true);
        _execute(id, order);
    }

    // ---- what anybody may push along after its time

    function finalize(bytes32 id) external nonReentrant {
        Order storage order = orders[id];
        State state = order.state;
        if (state == State.None || state == State.Settled || state == State.Refunded) revert InvalidState();
        if (block.timestamp < order.deadline) revert Deadline();
        if (state == State.Delivered) {
            _allocate(id, order, order.price);
            _finish(id, order, State.Settled, true);
        } else if (state == State.Resolved || state == State.Appealed) {
            // An appeal nobody answered leaves the first decision as it is. Asking for one can never be a way to win.
            _execute(id, order);
        } else {
            // Not started, not delivered, not answered or not decided in time. The customer gets back what is still held, and
            // nobody is charged, because nobody established a responsibility.
            uint256 amount = state == State.Disputed ? order.disputed : order.price;
            _return(id, order, amount, 0);
            _finish(id, order, State.Refunded, false);
        }
    }

    // ---- withdrawing

    /// @notice Sends all claimable money of `owner` to `owner`. Anybody may pay the network fee for it.
    function claimFor(address owner, address asset) public nonReentrant {
        uint256 amount = claimable[owner][asset];
        if (amount == 0) revert InvalidState();
        _withdraw(owner, asset, amount, 0);
    }

    /// @notice Moves money of the owner for a network service fee the owner has signed. Somebody else sends it.
    function withdrawSigned(Withdrawal calldata w, bytes calldata signature) external nonReentrant {
        if (block.timestamp > w.until) revert Deadline();
        if (w.route > 2) revert InvalidTerms();
        _checkFee(w.fee, w.amount);
        if (w.nonce != withdrawalNonce[w.owner]++) revert Unauthorized();
        _requireSigned(w.owner, _hashTypedDataV4(keccak256(abi.encode(WITHDRAWAL_TYPEHASH, w))), signature);
        if (w.route == 2) return _earningsToReserve(w.owner, w.asset, w.amount, w.fee);
        if (w.route == 1) _releaseReserve(w.owner, w.asset, w.amount);
        _withdraw(w.owner, w.asset, w.amount, w.fee);
    }

    // ---- safety

    /// @notice Stops new orders in one asset. Deliveries, refunds, disputes and withdrawals go on.
    function setPaused(address asset, bool value) external {
        if (msg.sender != authority.governance() && (!value || msg.sender != authority.guardian())) revert Unauthorized();
        _requireAsset(asset);
        paused[asset] = value;
        emit FundingPaused(asset, value);
    }

    // ---- internals

    function _requireSigned(address signer, bytes32 digest, bytes calldata signature) private view {
        if (!SignatureChecker.isValidSignatureNow(signer, digest, signature)) revert Unauthorized();
    }

    function _checkFee(uint256 fee, uint256 amount) private pure {
        if (fee >= amount || fee > MAX_NETWORK_FEE) revert InvalidTerms();
    }

    function _open(Purchase calldata p, Offer calldata o, bytes calldata offerSignature, bytes calldata approval) private {
        if (paused[p.asset] || !registry.admits(MODULE, address(this))) revert Paused();
        if (block.timestamp >= p.fundUntil || block.timestamp >= o.validUntil) revert Deadline();
        if (orders[p.id].state != State.None) revert InvalidState();
        _checkOffer(o);
        _checkPurchase(p, o);
        _requireSigned(o.seller, p.offerHash, offerSignature);
        (address authorizer, uint32 epoch, bool active) = authority.signerOf(AUTHORIZER);
        if (!active) revert Unauthorized();
        _requireSigned(authorizer, _hashApproval(hashPurchase(p), epoch), approval);
        _commitReserve(o.seller, p.asset, o.costCeiling);
        held[p.asset] += p.price;
        _store(orders[p.id], p, o);
        emit Funded(p.id, p.payer, p.seller, p.asset, p.price, p.policyVersion, p.offerHash);
        _move(p.id, orders[p.id], State.Funded, uint64(block.timestamp) + START_WINDOW);
    }

    function _checkOffer(Offer calldata o) private view {
        _requireAsset(o.asset);
        if (
            o.seller == address(0) || o.seller == platform || o.offerId == bytes32(0) || o.price > type(uint128).max
                || o.costCeiling > o.price || o.cancelCeiling > o.costCeiling || o.costSource > uint8(CostSource.AgentFund)
                || o.reinvestBps > BPS || (o.reinvestBps != 0 && o.agentId == bytes32(0)) || o.series != offerSeries[o.seller]
                || o.deliverySeconds < MIN_DELIVERY || o.deliverySeconds > MAX_DELIVERY
                || (o.reviewSeconds != 0 && (o.reviewSeconds < MIN_REVIEW || o.reviewSeconds > MAX_REVIEW))
        ) revert InvalidTerms();
    }

    function _checkPurchase(Purchase calldata p, Offer calldata o) private view {
        (uint32 version, CommercialPolicy.Terms memory terms) = policy.current();
        if (
            p.id == bytes32(0) || p.payer == address(0) || p.payer == o.seller || p.seller != o.seller || p.asset != o.asset
                || p.price != o.price || p.price < terms.minimumOrder || p.cancelCeiling != o.cancelCeiling
                || p.deliverySeconds != o.deliverySeconds || p.reviewSeconds != o.reviewSeconds || p.offerHash != hashOffer(o)
                || p.requestHash == bytes32(0) || p.policyVersion != version || p.feeBps != terms.marketplaceFeeBps
        ) revert InvalidTerms();
    }

    function _store(Order storage order, Purchase calldata p, Offer calldata o) private {
        order.payer = p.payer;
        order.costSource = o.costSource;
        order.feeBps = p.feeBps;
        order.seller = o.seller;
        order.deliverySeconds = p.deliverySeconds;
        order.reviewSeconds = p.reviewSeconds;
        order.reinvestBps = o.reinvestBps;
        order.asset = p.asset;
        order.price = uint128(p.price);
        order.costCeiling = uint128(o.costCeiling);
        order.cancelCeiling = uint128(o.cancelCeiling);
        order.agentId = o.agentId;
    }

    function _cancel(bytes32 id, address actor) private {
        Order storage order = orders[id];
        if (actor != order.payer) revert Unauthorized();
        if (order.state != State.Funded && order.state != State.Started) revert InvalidState();
        if (block.timestamp < order.deadline) {
            if (order.state == State.Started) {
                _move(id, order, State.Cancelling, uint64(block.timestamp) + CANCEL_WINDOW);
                return;
            }
            order.fault = Fault.Customer;
        }
        _return(id, order, order.price, 0);
        _finish(id, order, State.Refunded, false);
    }

    function _accept(bytes32 id, address actor) private {
        Order storage order = _in(id, State.Delivered);
        if (actor != order.payer) revert Unauthorized();
        _allocate(id, order, order.price);
        _finish(id, order, State.Settled, true);
    }

    function _dispute(bytes32 id, address actor, uint256 amount, bytes32 evidence) private {
        Order storage order = _in(id, State.Delivered);
        if (actor != order.payer) revert Unauthorized();
        if (block.timestamp >= order.deadline) revert Deadline();
        if (amount == 0 || amount > order.price || evidence == bytes32(0)) revert InvalidTerms();
        order.disputed = uint128(amount);
        emit Disputed(id, amount, evidence);
        uint256 rest = order.price - amount;
        if (rest != 0) _allocate(id, order, rest);
        _move(id, order, State.Disputed, uint64(block.timestamp) + DECISION_WINDOW);
    }

    function _appeal(bytes32 id, address actor, bytes32 evidence) private {
        Order storage order = _in(id, State.Resolved);
        if (actor != order.payer && actor != order.seller) revert Unauthorized();
        if (block.timestamp >= order.deadline) revert Deadline();
        emit EvidenceAdded(id, actor, evidence);
        _move(id, order, State.Appealed, uint64(block.timestamp) + DECISION_WINDOW);
    }

    function _decide(bytes32 id, Order storage order, uint256 toCustomer, Fault fault, bytes32 evidence, bool last) private {
        if (toCustomer > order.disputed || evidence == bytes32(0) || (toCustomer == 0 && fault == Fault.Creator)) revert InvalidTerms();
        order.awarded = uint128(toCustomer);
        order.fault = fault;
        emit Decided(id, toCustomer, fault, evidence, last);
    }

    function _execute(bytes32 id, Order storage order) private {
        uint256 toCustomer = order.awarded;
        uint256 toSeller = order.disputed - toCustomer;
        if (toSeller != 0) _allocate(id, order, toSeller);
        if (toCustomer != 0) _return(id, order, toCustomer, 0);
        // Runwick bears the cost of its own failures and of the companies it buys from.
        _finish(id, order, State.Settled, order.fault != Fault.Platform && order.fault != Fault.Provider);
    }

    /// @dev Divides a part of the price that the creator has earned: commission, cost still owed, reinvestment, earnings.
    function _allocate(bytes32 id, Order storage order, uint256 amount) private {
        address asset = order.asset;
        uint256 commission = Math.mulDiv(amount, order.feeBps, BPS);
        uint256 rest = amount - commission;
        uint256 cost = Math.min(order.costOwed, rest);
        order.costOwed -= uint128(cost);
        rest -= cost;
        held[asset] -= amount;
        _credit(platform, asset, commission + cost);
        uint256 reinvested = _reinvest(id, order, Math.mulDiv(rest, order.reinvestBps, BPS));
        rest -= reinvested;
        _credit(order.seller, asset, rest);
        emit Allocated(id, asset, commission, cost, reinvested, rest);
    }

    /// @dev A fund that refuses never blocks a settlement: the share stays with the creator.
    function _reinvest(bytes32 id, Order storage order, uint256 amount) private returns (uint256) {
        if (amount == 0) return 0;
        IERC20 token = IERC20(order.asset);
        AgentOperatingFund target = order.asset == assetA ? fundA : fundB;
        uint256 before = token.balanceOf(address(this));
        token.forceApprove(address(target), amount);
        try target.contribute(order.agentId, order.seller, amount) {
            token.forceApprove(address(target), 0);
            if (token.balanceOf(address(this)) + amount != before) revert TransferMismatch();
            return amount;
        } catch {
            token.forceApprove(address(target), 0);
            emit ReinvestmentKept(id, amount);
            return 0;
        }
    }

    function _return(bytes32 id, Order storage order, uint256 toCustomer, uint256 charge) private {
        address asset = order.asset;
        held[asset] -= toCustomer + charge;
        _credit(order.payer, asset, toCustomer);
        _credit(platform, asset, charge);
        emit Returned(id, asset, toCustomer, charge);
    }

    /// @dev Ends an order and frees the reserve. A cost still owed is taken from it, or waived.
    function _finish(bytes32 id, Order storage order, State state, bool collect) private {
        uint256 cost = order.costOwed;
        uint256 charged;
        if (cost != 0) {
            order.costOwed = 0;
            if (collect) charged = cost;
            else emit CostWaived(id, cost);
        }
        Reserve storage reserve = reserves[order.seller][order.asset];
        reserve.committed -= order.costCeiling;
        reserve.available += uint128(order.costCeiling - charged);
        if (charged != 0) {
            reserved[order.asset] -= charged;
            _credit(platform, order.asset, charged);
            emit ReserveCharged(id, order.seller, order.asset, charged);
        }
        emit ReserveChanged(order.seller, order.asset, reserve.available, reserve.committed);
        _move(id, order, state, 0);
    }

    function _commitReserve(address seller, address asset, uint256 amount) private {
        Reserve storage reserve = reserves[seller][asset];
        if (amount > reserve.available) revert ReserveTooLow();
        reserve.available -= uint128(amount);
        reserve.committed += uint128(amount);
        emit ReserveChanged(seller, asset, reserve.available, reserve.committed);
    }

    function _addReserve(address seller, address asset, uint256 amount) private {
        if (amount > type(uint128).max) revert InvalidTerms();
        Reserve storage reserve = reserves[seller][asset];
        reserve.available += uint128(amount);
        reserved[asset] += amount;
        emit ReserveChanged(seller, asset, reserve.available, reserve.committed);
    }

    function _earningsToReserve(address owner, address asset, uint256 amount, uint256 fee) private {
        if (amount == 0 || amount > claimable[owner][asset]) revert InvalidTerms();
        claimable[owner][asset] -= amount;
        owed[asset] -= amount;
        _fillReserve(owner, asset, amount, fee);
    }

    function _fillReserve(address owner, address asset, uint256 amount, uint256 fee) private {
        if (fee != 0) {
            _credit(platform, asset, fee);
            emit NetworkFee(owner, asset, fee);
        }
        _addReserve(owner, asset, amount - fee);
    }

    /// @dev Turns what no order has committed into claimable money.
    function _releaseReserve(address owner, address asset, uint256 amount) private {
        Reserve storage reserve = reserves[owner][asset];
        if (amount == 0 || amount > reserve.available) revert ReserveTooLow();
        reserve.available -= uint128(amount);
        reserved[asset] -= amount;
        emit ReserveChanged(owner, asset, reserve.available, reserve.committed);
        _credit(owner, asset, amount);
    }

    function _credit(address owner, address asset, uint256 amount) private {
        if (amount == 0) return;
        claimable[owner][asset] += amount;
        owed[asset] += amount;
    }

    function _withdraw(address owner, address asset, uint256 amount, uint256 fee) private {
        if (amount > claimable[owner][asset]) revert InvalidTerms();
        claimable[owner][asset] -= amount;
        owed[asset] -= amount;
        _credit(platform, asset, fee);
        _push(asset, owner, amount - fee);
        emit Withdrawn(owner, asset, amount - fee, fee);
    }

    function _in(bytes32 id, State state) private view returns (Order storage order) {
        order = orders[id];
        if (order.state != state) revert InvalidState();
    }

    function _move(bytes32 id, Order storage order, State state, uint64 deadline) private {
        order.state = state;
        order.deadline = deadline;
        emit OrderState(id, state, deadline);
    }
}
