// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {AgentOperatingFund, IOperatingCreditVault} from "../AgentOperatingFund.sol";
import {CommercialPolicy} from "./CommercialPolicy.sol";
import {OperationalAuthority} from "./OperationalAuthority.sol";
import {IPermit2, SignedPayments} from "./SignedPayments.sol";

/// @notice Operating funds of Agents, V1.3. Money in here pays for the runs of one Agent and nothing else.
///
/// New compared with V1.2:
/// - Support from other people comes through RunwickSupport, which takes the published fee and names the supporter. Deposits of
///   the creator, reinvested earnings, trading fees and grants carry no fee.
/// - An Agent can stop for good. What is left then returns to the people whose money it still is: the creator, the supporters and
///   the grant giver. The part from trading fees goes to a pool that can only fund other Agents.
/// - A creator who stops an Agent of their own accord pays a closing fee, on their own part of what is left and on nothing else.
///   The creator agrees to the rate when the closing starts. It can fall until the closing ends and can never rise. There is no fee
///   when governance stops the Agent, when somebody else stops one that was idle for a year, or when governance waives it.
///
/// A deposit, a refund and the start of a closing can also be signed. Then somebody else sends the transaction, and the signed
/// network fee repays it.
///
/// Whose money is left is counted in units, like shares of a pot. A payment buys units at what the pot is worth at that moment,
/// spending lowers the worth of the units that exist then. So support does not pay for what was charged before it.
///
/// Known limit: usage is charged in batches. What was used but not yet charged when a payment arrives is shared by all units of
/// that moment, the new ones included. The billing service settles an Agent's open usage before it passes support on.
contract RunwickAgentFund is AgentOperatingFund, EIP712 {
    using SafeERC20 for IERC20;

    error Closing();
    error NotReady();
    error Expired();
    error FeeTooHigh();

    enum Status { Active, Closing, Closed }

    uint64 public constant CLOSE_NOTICE = 30 days;
    uint64 public constant INACTIVE_AFTER = 365 days;
    uint64 public constant INACTIVE_NOTICE = 90 days;
    bytes32 private constant REGISTRAR = keccak256("runwick.registrar");

    /// @param feeBps The closing fee the creator agreed to. Zero for a closing nobody pays for.
    /// @param byPlatform Governance stopped the Agent, so only governance can take it back.
    struct Life { uint64 lastActive; uint64 closesAt; Status status; uint16 feeBps; bool byPlatform; }

    uint256 private constant BPS = 10_000;
    /// Nobody can sign more than this for the network, whatever a page shows.
    uint256 public constant MAX_NETWORK_FEE = 0.5e18;
    // The first is the hash of the type inside the second. A test signs with both, written out again.
    bytes32 private constant DEPOSIT_TYPEHASH =
        keccak256("FundDeposit(bytes32 agentId,address creator,uint256 amount,uint256 networkFee,bool reinvestment)");
    string private constant DEPOSIT_WITNESS =
        "FundDeposit witness)FundDeposit(bytes32 agentId,address creator,uint256 amount,uint256 networkFee,bool reinvestment)TokenPermissions(address token,uint256 amount)";
    bytes32 private constant REFUND_TYPEHASH = keccak256("Refund(address owner,uint256 amount,uint256 fee,uint256 nonce,uint64 until)");
    bytes32 private constant CLOSING_TYPEHASH = keccak256("Closing(bytes32 agentId,bool start,uint16 maxFeeBps,uint256 nonce,uint64 until)");

    OperationalAuthority public immutable authority;
    CommercialPolicy public immutable policy;
    IPermit2 public immutable permit2;
    address public immutable platform;

    mapping(bytes32 => Life) public lives;
    /// Units bought by the first payment into an empty pot, per unit of the asset. Large, so that rounding is never worth anything.
    uint256 private constant FIRST_UNITS = 1e12;
    /// Spending makes units cheap. Above this many units per unit of the asset all of them are divided by RESCALE, so that no number
    /// overflows. Everybody's units are divided alike, so everybody's part of the pot stays what it was.
    uint256 private constant MOST_UNITS = 1e30;
    uint256 private constant RESCALE = 1e18;

    /// `round` counts the divisions. Units from before `first` belong to a pot that was spent to the last unit.
    struct Book { uint208 total; uint24 round; uint24 first; }
    struct Share { uint208 units; uint24 round; }

    mapping(bytes32 => Book) public books;
    /// Address zero holds the units from trading fees. Read them through `units`, which applies the divisions since.
    mapping(bytes32 => mapping(address => Share)) private shares;
    mapping(bytes32 => uint256) public pot;                                                 // what a closed Agent had left
    /// What an owner gets back. For the platform: closing fees and network fees.
    mapping(address => uint256) public refundable;
    uint256 public continuity;                                         // from trading fees of closed Agents
    uint256 public totalRefundable;
    mapping(address => uint256) public nonces;

    event ClosingStarted(bytes32 indexed agentId, address indexed by, uint64 closesAt, uint16 feeBps);
    event ClosingCancelled(bytes32 indexed agentId);
    event ClosingFeeWaived(bytes32 indexed agentId, bytes32 reason);
    event ClosingFeeTaken(bytes32 indexed agentId, uint256 creatorPart, uint256 fee);
    event AgentClosed(bytes32 indexed agentId, uint256 left, uint256 toContinuity);
    event Credited(bytes32 indexed agentId, address indexed holder, uint256 amount);
    event Refunded(address indexed owner, uint256 amount, uint256 fee);
    /// The signed fee of a deposit. The one of a refund is in `Refunded`.
    event NetworkFee(bytes32 indexed agentId, uint256 amount);
    event ContinuityGranted(bytes32 indexed agentId, uint256 amount);

    constructor(IERC20 asset_, IOperatingCreditVault vault_, OperationalAuthority authority_, address grantor_, CommercialPolicy policy_,
        address platform_, IPermit2 permit2_)
        AgentOperatingFund(asset_, vault_, address(authority_), grantor_) EIP712("Runwick Agent Fund", "1")
    {
        if (address(authority_).code.length == 0 || address(policy_).code.length == 0 || address(permit2_).code.length == 0
            || platform_ == address(0)) revert InvalidAgent();
        authority = authority_;
        policy = policy_;
        platform = platform_;
        permit2 = permit2_;
    }

    // ---- paying in

    /// @notice For the creator of the Agent and for the grant giver. Everybody else supports through RunwickSupport.
    function deposit(bytes32 agentId, uint256 amount, bool reinvestment) external override nonReentrant {
        address creator = _open(agentId);
        if (msg.sender != creator && msg.sender != grantor) revert Unauthorized();
        _pull(agentId, msg.sender, msg.sender != creator ? Source.EcosystemGrant
            : reinvestment ? Source.ServiceReinvestment : Source.CreatorDeposit, amount);
        _book(agentId, msg.sender, amount);
    }

    /// @notice Anybody sends the creator's own deposit with one Permit2 signature. It covers the amount, the Agent and the network fee.
    function depositPermitted(bytes32 agentId, uint256 amount, uint256 networkFee, bool reinvestment, SignedPayments.Permit calldata permit)
        external nonReentrant
    {
        address creator = _open(agentId);
        if (networkFee >= amount || networkFee > MAX_NETWORK_FEE) revert InvalidAmount();
        uint256 before = _balance();
        permit2.permitWitnessTransferFrom(
            IPermit2.PermitTransferFrom(IPermit2.TokenPermissions(address(asset), amount), permit.nonce, permit.deadline),
            IPermit2.SignatureTransferDetails(address(this), amount), creator,
            keccak256(abi.encode(DEPOSIT_TYPEHASH, agentId, creator, amount, networkFee, reinvestment)),
            DEPOSIT_WITNESS, permit.signature
        );
        if (_balance() != before + amount) revert InvalidAmount();
        if (networkFee != 0) {
            _owe(platform, networkFee);
            emit NetworkFee(agentId, networkFee);
        }
        _record(agentId, creator, reinvestment ? Source.ServiceReinvestment : Source.CreatorDeposit, amount - networkFee);
        _book(agentId, creator, amount - networkFee);
    }

    /// @notice Gives money of the continuity pool to an active Agent. It counts as trading fees, so it can only ever return here.
    function grantContinuity(bytes32 agentId, uint256 amount) external nonReentrant {
        if (msg.sender != grantor) revert Unauthorized();
        _open(agentId);
        if (amount == 0 || amount > continuity) revert InvalidAmount();
        continuity -= amount;
        available[agentId] += amount;
        contributed[agentId][Source.TradingFee] += amount;
        _book(agentId, address(0), amount);
        emit ContinuityGranted(agentId, amount);
    }

    // ---- stopping for good

    /// @notice Stops the Agent for good after a notice. The creator can always do it, governance too, and after a year without a run
    /// anybody. From here on no money comes in and no run starts.
    /// @param maxFeeBps The highest closing fee the creator accepts. Counts only for the creator.
    function startClosing(bytes32 agentId, uint16 maxFeeBps) external nonReentrant { _startClosing(agentId, msg.sender, maxFeeBps); }

    /// @notice Who started a closing can take it back before it ends, and nothing is charged. A creator can also save an idle Agent.
    function cancelClosing(bytes32 agentId) external { _cancelClosing(agentId, msg.sender); }

    /// @notice Both, sent by anybody with the signature of the creator.
    function closingSigned(bytes32 agentId, bool start, uint16 maxFeeBps, uint64 until, bytes calldata signature) external nonReentrant {
        address creator = agents[agentId].creator;
        if (block.timestamp > until) revert Expired();
        _checkSigned(creator, keccak256(abi.encode(CLOSING_TYPEHASH, agentId, start, maxFeeBps, nonces[creator]++, until)), signature);
        if (start) _startClosing(agentId, creator, maxFeeBps);
        else _cancelClosing(agentId, creator);
    }

    /// @notice Governance waives the fee of one closing, because Runwick caused it. Nobody can bring the fee back.
    function waiveClosingFee(bytes32 agentId, bytes32 reason) external {
        if (msg.sender != authority.governance()) revert Unauthorized();
        if (lives[agentId].status != Status.Closing || reason == bytes32(0)) revert InvalidState();
        lives[agentId].feeBps = 0;
        emit ClosingFeeWaived(agentId, reason);
    }

    function _startClosing(bytes32 agentId, address by, uint16 maxFeeBps) private {
        Life storage life = lives[agentId];
        Agent memory agent = agents[agentId];
        if (agent.creator == address(0) || life.status != Status.Active) revert InvalidState();
        uint64 notice = CLOSE_NOTICE;
        if (by == agent.creator) {
            life.feeBps = _closingFeeBps();
            if (life.feeBps > maxFeeBps) revert FeeTooHigh();
        } else if (by == authority.governance()) {
            life.byPlatform = true;
        } else {
            if (block.timestamp < life.lastActive + INACTIVE_AFTER) revert NotReady();
            notice = INACTIVE_NOTICE;
        }
        life.status = Status.Closing;
        life.closesAt = uint64(block.timestamp) + notice;
        (bytes32 scope,, uint256 closeAt) = _grant(address(agent.account));
        if (scope != bytes32(0) && closeAt == 0) agent.account.revoke();
        emit ClosingStarted(agentId, by, life.closesAt, life.feeBps);
    }

    function _cancelClosing(bytes32 agentId, address by) private {
        Life storage life = lives[agentId];
        if (by != (life.byPlatform ? authority.governance() : agents[agentId].creator)) revert Unauthorized();
        if (life.status != Status.Closing) revert InvalidState();
        lives[agentId] = Life(uint64(block.timestamp), 0, Status.Active, 0, false);
        emit ClosingCancelled(agentId);
    }

    function _closingFeeBps() private view returns (uint16) {
        (, CommercialPolicy.Terms memory terms) = policy.current();
        return terms.closingFeeBps;
    }

    /// @notice Divides what is left. Anybody may call it after the notice, once recoverCredits has returned the open grant.
    function finishClosing(bytes32 agentId) external nonReentrant {
        Life storage life = lives[agentId];
        Agent memory agent = agents[agentId];
        if (life.status != Status.Closing) revert InvalidState();
        if (block.timestamp < life.closesAt) revert NotReady();
        (bytes32 scope,,) = _grant(address(agent.account));
        if (scope != bytes32(0) || vault.available(address(agent.account), address(asset)) != 0) revert InvalidState();
        life.status = Status.Closed;
        uint256 left = available[agentId];
        available[agentId] = 0;
        pot[agentId] = left;
        uint256 total = books[agentId].total;
        uint256 rest = total == 0 ? left : Math.mulDiv(left, units(agentId, address(0)), total);
        continuity += rest;
        totalRefundable += left - rest;
        emit AgentClosed(agentId, left, rest);
        uint256 mine = _credit(agentId, agent.creator);
        // The lower of what the creator agreed to and what is in force now. Rounded down, in favour of the creator.
        uint256 fee = life.feeBps == 0 ? 0 : Math.mulDiv(mine, Math.min(life.feeBps, _closingFeeBps()), BPS);
        if (fee != 0) {
            refundable[agent.creator] -= fee;
            refundable[platform] += fee;
            emit ClosingFeeTaken(agentId, mine, fee);
        }
        _credit(agentId, grantor);
    }

    /// @notice Credits somebody who paid into a closed Agent with what is left of their money. Anybody may call it for them.
    function creditHolder(bytes32 agentId, address holder) external {
        if (lives[agentId].status != Status.Closed || holder == address(0) || _credit(agentId, holder) == 0) revert InvalidState();
    }

    function _credit(bytes32 agentId, address holder) private returns (uint256 amount) {
        uint256 mine = units(agentId, holder);
        if (mine == 0) return 0;
        delete shares[agentId][holder];
        amount = Math.mulDiv(pot[agentId], mine, books[agentId].total);
        refundable[holder] += amount;
        emit Credited(agentId, holder, amount);
    }

    /// @notice What the Agent still owns: here, committed to its grant in the vault, or released there and not yet collected.
    function remaining(bytes32 agentId) public view returns (uint256) {
        address account = address(agents[agentId].account);
        (, uint256 committed,) = _grant(account);
        return available[agentId] + committed + vault.available(account, address(asset));
    }

    /// @notice Units of the creator, a supporter, the grant giver, or address zero for trading fees. The part of the pot that is
    /// theirs is units / books(agentId).total.
    function units(bytes32 agentId, address holder) public view returns (uint256) {
        Share memory share = shares[agentId][holder];
        Book memory book = books[agentId];
        uint256 behind = book.round - share.round;
        // Four divisions leave nothing of the largest number of units.
        return share.round < book.first || behind > 3 ? 0 : share.units / RESCALE ** behind;
    }

    /// @dev Gives `holder` units for `amount`, which is already in the books.
    function _book(bytes32 agentId, address holder, uint256 amount) private {
        Book memory book = books[agentId];
        uint256 total = book.total;
        uint256 before = remaining(agentId) - amount;
        uint256 bought;
        if (total == 0 || before == 0) {
            // Nothing is left that older units could be a part of.
            if (total != 0) book.first = ++book.round;
            total = 0;
            bought = amount * FIRST_UNITS;
        } else {
            while (total > before * MOST_UNITS) {
                total /= RESCALE;
                ++book.round;
            }
            bought = Math.mulDiv(amount, total, before);
        }
        book.total = SafeCast.toUint208(total + bought);
        books[agentId] = book;
        shares[agentId][holder] = Share(SafeCast.toUint208(units(agentId, holder) + bought), book.round);
    }

    /// @notice Sends what `owner` gets back, to `owner`. Anybody may pay the network fee for it.
    function refundTo(address owner) external nonReentrant {
        uint256 amount = refundable[owner];
        if (amount == 0) revert InvalidAmount();
        _refund(owner, amount, 0);
    }

    /// @notice A refund somebody else sends, for a network fee the owner has signed.
    function refundSigned(address owner, uint256 amount, uint256 fee, uint64 until, bytes calldata signature) external nonReentrant {
        if (block.timestamp > until) revert Expired();
        if (fee >= amount || fee > MAX_NETWORK_FEE || amount > refundable[owner]) revert InvalidAmount();
        _checkSigned(owner, keccak256(abi.encode(REFUND_TYPEHASH, owner, amount, fee, nonces[owner]++, until)), signature);
        _refund(owner, amount, fee);
    }

    function _refund(address owner, uint256 amount, uint256 fee) private {
        refundable[owner] -= amount;
        totalRefundable -= amount;
        _owe(platform, fee);
        asset.safeTransfer(owner, amount - fee);
        emit Refunded(owner, amount - fee, fee);
    }

    function _owe(address owner, uint256 amount) private {
        if (amount == 0) return;
        refundable[owner] += amount;
        totalRefundable += amount;
    }

    function _checkSigned(address signer, bytes32 structHash, bytes calldata signature) private view {
        if (signer == address(0) || !SignatureChecker.isValidSignatureNow(signer, _hashTypedDataV4(structHash), signature)) revert Unauthorized();
    }

    // ---- rules

    function _open(bytes32 agentId) private view returns (address creator) {
        creator = agents[agentId].creator;
        if (creator == address(0)) revert InvalidAgent();
        if (lives[agentId].status != Status.Active) revert Closing();
    }

    function _requireRegistrar() internal view override { authority.check(REGISTRAR, msg.sender); }

    /// @dev Which contracts may pay in for others is a decision of governance.
    function _requireSourceAdmin() internal view override {
        if (msg.sender != authority.governance()) revert Unauthorized();
    }

    function _allowedSource(Source kind) internal pure override returns (bool) {
        return kind == Source.ServiceReinvestment || kind == Source.TradingFee || kind == Source.Sponsorship;
    }

    function _bound(bytes32 agentId) internal override { lives[agentId].lastActive = uint64(block.timestamp); }

    function _beforeSpending(bytes32 agentId) internal override {
        _open(agentId);
        lives[agentId].lastActive = uint64(block.timestamp);
    }

    function _contributed(bytes32 agentId, address contributor, Source source, uint256 amount) internal override {
        Status status = lives[agentId].status;
        if (source == Source.TradingFee) {
            // A market goes on trading after its Agent stopped. Its fees must not get stuck and must not enrich anybody.
            if (status == Status.Closed) {
                available[agentId] -= amount;
                continuity += amount;
            } else {
                _book(agentId, address(0), amount);
            }
            return;
        }
        if (status != Status.Active) revert Closing();
        if (contributor == address(0)) revert Unauthorized();
        _book(agentId, contributor, amount);
    }
}
