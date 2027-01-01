// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @notice The subset of ModelCreditVault used by operating funds. Matches the real vault exactly.
interface IOperatingCreditVault {
    function deposit(address asset, uint256 amount) external;
    function open(address asset, bytes32 scope, uint256 cap, uint256 maxCommitted, uint256 amount) external;
    function commit(address asset, uint256 amount) external;
    function revoke(address asset) external;
    function close(address owner, address asset) external;
    function withdraw(address asset, uint256 amount) external;
    function available(address owner, address asset) external view returns (uint256);
    function grants(address owner, address asset) external view returns (
        uint256 nonce, bytes32 scope, uint256 cap, uint256 maxCommitted, uint256 committed, uint256 charged, uint256 closeAt);
}

/// @notice One vault owner per agent. ModelCreditVault keeps a single grant per (owner, asset), so the operating fund
/// gives every agent its own account and therefore its own grant slot, nonce, cap and settlement history. The account
/// is callable only by the fund that created it, and any value it recovers from the vault returns to that fund.
contract AgentCreditAccount {
    using SafeERC20 for IERC20;

    error Unauthorized();

    address public immutable fund;
    IERC20 public immutable asset;
    IOperatingCreditVault public immutable vault;
    bytes32 public immutable agentId;

    constructor(IERC20 asset_, IOperatingCreditVault vault_, bytes32 agentId_) {
        fund = msg.sender;
        asset = asset_;
        vault = vault_;
        agentId = agentId_;
    }

    modifier onlyFund() {
        if (msg.sender != fund) revert Unauthorized();
        _;
    }

    function depositAndOpen(bytes32 scope, uint256 cap, uint256 maxCommitted, uint256 amount) external onlyFund {
        asset.forceApprove(address(vault), amount);
        vault.deposit(address(asset), amount);
        vault.open(address(asset), scope, cap, maxCommitted, amount);
    }

    function depositAndCommit(uint256 amount) external onlyFund {
        asset.forceApprove(address(vault), amount);
        vault.deposit(address(asset), amount);
        vault.commit(address(asset), amount);
    }

    function revoke() external onlyFund {
        vault.revoke(address(asset));
    }

    /// @notice Withdraws everything the vault released to this account and returns it to the fund.
    function returnReleased() external onlyFund returns (uint256 amount) {
        amount = vault.available(address(this), address(asset));
        if (amount != 0) vault.withdraw(address(asset), amount);
        uint256 balance = asset.balanceOf(address(this));
        if (balance != 0) asset.safeTransfer(fund, balance);
        return balance;
    }
}

/// @notice Commercial V1.2 restricted operating funds for agents. Non-upgradeable and without any withdrawal path:
/// deposits (creator deposits, opt-in service reinvestment, trading-fee contributions, direct sponsorship and
/// authorized ecosystem grants) can only leave as model credits committed to the agent's own operating scope in the
/// credit vault, through the agent's dedicated AgentCreditAccount. Unused or released credits return to the same
/// agent's restricted balance. No commission is taken on any deposit. Contributions are recorded per source.
contract AgentOperatingFund is ReentrancyGuard {
    using SafeERC20 for IERC20;

    error InvalidAgent();
    error Unauthorized();
    error InvalidAmount();
    error InvalidState();

    enum Source { CreatorDeposit, ServiceReinvestment, Sponsorship, EcosystemGrant, TradingFee }

    struct Agent { address creator; address operator; bytes32 scope; AgentCreditAccount account; }

    struct CreditPosition {
        uint256 available;       // restricted balance held by this fund for the agent
        uint256 sentToVault;     // lifetime value committed to the vault through the agent's account
        uint256 recovered;       // lifetime value returned from the vault (unused or released credits)
        uint256 grantNonce;
        uint256 grantCap;
        uint256 grantMaxCommitted;
        uint256 grantCommitted;  // currently committed, not yet charged
        uint256 grantCharged;    // charged under the current grant
        uint256 grantCloseAt;
        uint256 releasedInVault; // released by a closed grant, not yet returned to the fund
        uint256 lifetimeSpent;   // sentToVault - recovered - grantCommitted - releasedInVault
    }

    IERC20 public immutable asset;
    IOperatingCreditVault public immutable vault;
    address public immutable registrar; // binds agents and authorizes contribution sources; cannot move funds
    address public immutable grantor;   // the only address allowed to record ecosystem grants

    mapping(bytes32 => Agent) public agents;
    mapping(bytes32 => uint256) public available;
    mapping(bytes32 => uint256) public sentToVault;
    mapping(bytes32 => uint256) public recovered;
    mapping(bytes32 => mapping(Source => uint256)) public contributed;
    /// @notice Contracts allowed to contribute on behalf of an agent, and the only source they may record.
    mapping(address => Source) public sourceOf;
    mapping(address => bool) public authorizedSource;

    event AgentBound(bytes32 indexed agentId, address creator, address operator, bytes32 scope, address account);
    event OperatorRotated(bytes32 indexed agentId, address indexed previous, address indexed next);
    event SourceAuthorized(address indexed source, Source kind, bool authorized);
    event Deposited(bytes32 indexed agentId, address indexed from, Source source, uint256 amount);
    event CreditsOpened(bytes32 indexed agentId, uint256 amount, uint256 cap, uint256 maxCommitted);
    event CreditsCommitted(bytes32 indexed agentId, uint256 amount);
    event CreditsRevoked(bytes32 indexed agentId, address indexed by);
    event CreditsRecovered(bytes32 indexed agentId, uint256 amount);

    constructor(IERC20 asset_, IOperatingCreditVault vault_, address registrar_, address grantor_) {
        if (address(asset_) == address(0) || address(vault_) == address(0) || registrar_ == address(0) || grantor_ == address(0)) revert InvalidAgent();
        asset = asset_; vault = vault_; registrar = registrar_; grantor = grantor_;
    }

    /// @notice Binds an agent once and deploys its dedicated credit account. Creator and scope are immutable.
    function bind(bytes32 agentId, address creator, address operator, bytes32 scope) external returns (address account) {
        _requireRegistrar();
        if (agentId == bytes32(0) || creator == address(0) || operator == address(0) || scope == bytes32(0)
            || agents[agentId].creator != address(0)) revert InvalidAgent();
        AgentCreditAccount created = new AgentCreditAccount{salt: agentId}(asset, vault, agentId);
        agents[agentId] = Agent(creator, operator, scope, created);
        emit AgentBound(agentId, creator, operator, scope, address(created));
        _bound(agentId);
        return address(created);
    }

    /// @notice The address of an agent's credit account (also the vault owner that billing settles against).
    function accountOf(bytes32 agentId) external view returns (address) {
        return address(agents[agentId].account);
    }

    /// @notice The creator may rotate the operator. The operator can only commit to the agent's own scope.
    function rotateOperator(bytes32 agentId, address next) external {
        Agent storage agent = agents[agentId];
        if (agent.creator == address(0)) revert InvalidAgent();
        if (msg.sender != agent.creator) revert Unauthorized();
        if (next == address(0)) revert InvalidAgent();
        address previous = agent.operator;
        agent.operator = next;
        emit OperatorRotated(agentId, previous, next);
    }

    /// @notice Authorizes a settlement or fee-conversion contract to contribute as ServiceReinvestment or TradingFee.
    function setSource(address source, Source kind, bool allowed) external {
        _requireSourceAdmin();
        if (source.code.length == 0 || !_allowedSource(kind)) revert InvalidAgent();
        authorizedSource[source] = allowed;
        sourceOf[source] = kind;
        emit SourceAuthorized(source, kind, allowed);
    }

    /// @notice Anyone may fund an agent. The source is derived from the caller, never asserted freely:
    /// the creator records deposits or reinvestment, the grantor records grants, everyone else is a sponsor.
    function deposit(bytes32 agentId, uint256 amount, bool reinvestment) external virtual nonReentrant {
        Agent memory agent = _agent(agentId);
        Source source = msg.sender == agent.creator ? (reinvestment ? Source.ServiceReinvestment : Source.CreatorDeposit)
            : msg.sender == grantor ? Source.EcosystemGrant : Source.Sponsorship;
        _pull(agentId, msg.sender, source, amount);
    }

    /// @notice An authorized contract contributes for an agent. Service reinvestment must name the agent's own creator,
    /// which prevents one creator's earnings from being attributed to (or deducted for) another creator's agent.
    function contribute(bytes32 agentId, address creator, uint256 amount) external nonReentrant {
        Agent memory agent = _agent(agentId);
        if (!authorizedSource[msg.sender]) revert Unauthorized();
        Source source = sourceOf[msg.sender];
        if (source == Source.ServiceReinvestment && creator != agent.creator) revert Unauthorized();
        _pull(agentId, msg.sender, source, amount);
        _contributed(agentId, creator, source, amount);
    }

    /// @notice Opens a new credit grant for the agent's own scope. Requires that no grant is currently open.
    function openCredits(bytes32 agentId, uint256 amount, uint256 cap, uint256 maxCommitted) external nonReentrant {
        _beforeSpending(agentId);
        Agent memory agent = _operated(agentId);
        (bytes32 scope,,) = _grant(address(agent.account));
        if (scope != bytes32(0)) revert InvalidState();
        _send(agentId, agent, amount);
        agent.account.depositAndOpen(agent.scope, cap, maxCommitted, amount);
        emit CreditsOpened(agentId, amount, cap, maxCommitted);
    }

    /// @notice Replenishes the agent's open grant within its committed and lifetime caps.
    function commitCredits(bytes32 agentId, uint256 amount) external nonReentrant {
        _beforeSpending(agentId);
        Agent memory agent = _operated(agentId);
        _send(agentId, agent, amount);
        agent.account.depositAndCommit(amount);
        emit CreditsCommitted(agentId, amount);
    }

    /// @notice Starts the vault's 48-hour close of the current grant (for an exhausted cap, rotation or recovery).
    function revokeCredits(bytes32 agentId) external nonReentrant {
        Agent memory agent = _agent(agentId);
        if (msg.sender != agent.operator && msg.sender != agent.creator) revert Unauthorized();
        agent.account.revoke();
        emit CreditsRevoked(agentId, msg.sender);
    }

    /// @notice Permissionless: closes a grant whose close delay has passed and returns unused credits to the agent's
    /// restricted balance. Value never leaves the agent's restricted accounting.
    function recoverCredits(bytes32 agentId) external nonReentrant returns (uint256 amount) {
        Agent memory agent = _agent(agentId);
        (bytes32 scope,, uint256 closeAt) = _grant(address(agent.account));
        bool closed = scope != bytes32(0) && closeAt != 0 && block.timestamp >= closeAt;
        if (closed) vault.close(address(agent.account), address(asset));
        uint256 beforeBalance = _balance();
        agent.account.returnReleased();
        amount = _balance() - beforeBalance;
        // A fully charged grant closes with nothing to return; that close is still useful (it frees the grant slot).
        if (amount == 0 && !closed) revert InvalidAmount();
        available[agentId] += amount;
        recovered[agentId] += amount;
        emit CreditsRecovered(agentId, amount);
    }

    function creditPosition(bytes32 agentId) external view returns (CreditPosition memory p) {
        Agent memory agent = agents[agentId];
        if (agent.creator == address(0)) return p;
        p.available = available[agentId];
        p.sentToVault = sentToVault[agentId];
        p.recovered = recovered[agentId];
        (p.grantNonce,, p.grantCap, p.grantMaxCommitted, p.grantCommitted, p.grantCharged, p.grantCloseAt) =
            vault.grants(address(agent.account), address(asset));
        p.releasedInVault = vault.available(address(agent.account), address(asset));
        p.lifetimeSpent = p.sentToVault - p.recovered - p.grantCommitted - p.releasedInVault;
    }

    function _requireRegistrar() internal view virtual {
        if (msg.sender != registrar) revert Unauthorized();
    }

    function _requireSourceAdmin() internal view virtual { _requireRegistrar(); }
    function _allowedSource(Source kind) internal pure virtual returns (bool) {
        return kind == Source.ServiceReinvestment || kind == Source.TradingFee;
    }
    function _bound(bytes32 agentId) internal virtual {}
    function _beforeSpending(bytes32 agentId) internal virtual {}
    /// @dev `contributor` is what the calling contract named: the creator of a service, or the sponsor.
    function _contributed(bytes32 agentId, address contributor, Source source, uint256 amount) internal virtual {}

    function _agent(bytes32 agentId) internal view returns (Agent memory agent) {
        agent = agents[agentId];
        if (agent.creator == address(0)) revert InvalidAgent();
    }

    /// @dev The open grant of an account. A scope of zero means that there is none.
    function _grant(address account) internal view returns (bytes32 scope, uint256 committed, uint256 closeAt) {
        (, scope,,, committed,, closeAt) = vault.grants(account, address(asset));
    }

    function _balance() internal view returns (uint256) { return asset.balanceOf(address(this)); }

    function _operated(bytes32 agentId) private view returns (Agent memory agent) {
        agent = _agent(agentId);
        if (msg.sender != agent.operator) revert Unauthorized();
    }

    function _pull(bytes32 agentId, address from, Source source, uint256 amount) internal {
        if (amount == 0) revert InvalidAmount();
        uint256 beforeBalance = _balance();
        asset.safeTransferFrom(from, address(this), amount);
        if (_balance() != beforeBalance + amount) revert InvalidAmount();
        _record(agentId, from, source, amount);
    }

    /// @dev Books an amount this contract has already received.
    function _record(bytes32 agentId, address from, Source source, uint256 amount) internal {
        available[agentId] += amount;
        contributed[agentId][source] += amount;
        emit Deposited(agentId, from, source, amount);
    }

    function _send(bytes32 agentId, Agent memory agent, uint256 amount) private {
        if (amount == 0 || amount > available[agentId]) revert InvalidAmount();
        available[agentId] -= amount;
        sentToVault[agentId] += amount;
        asset.safeTransfer(address(agent.account), amount);
    }
}
