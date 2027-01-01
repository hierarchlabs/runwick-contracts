// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {V1Market, IV1Pool} from "./V1Market.sol";
import {V1Economics, IERC20V1, IWrappedNativeV1, IAgentIdRegistryV1} from "./V1Economics.sol";
import {FounderModuleRegistry} from "./FounderModuleRegistry.sol";

interface IV1PoolFactory {
    function create(address project, address quote, uint256 graduationTargetWBNB) external returns (IV1Pool);
}

contract V1ProjectToken is ERC20Burnable {
    error InvalidBinding();
    error CurveOnly();

    address private immutable factory;
    V1Market public market;

    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {
        factory = msg.sender;
    }

    function bind(V1Market market_) external {
        if (
            msg.sender != factory || address(market) != address(0)
                || address(market_.project()) != address(this)
        ) revert InvalidBinding();
        market = market_;
        _mint(address(market_), V1Economics.INITIAL_SUPPLY);
    }

    function _update(address owner, address recipient, uint256 amount) internal override {
        V1Market boundMarket = market;
        bool activeCurve = address(boundMarket) != address(0) && !boundMarket.migrated();
        // A market begins with locked curve inventory. Its one-way migrated flag
        // removes this guard permanently only after the full liquidity seed commits.
        if (activeCurve && owner != address(0)) {
            if (owner == address(boundMarket)) {
                // Market inventory can leave only during a purchase or atomic migration.
                if (msg.sender != address(boundMarket)) revert CurveOnly();
            } else if (owner == boundMarket.migrationFunding()) {
                // The funding adapter can pay the pinned settlement contracts during migration.
                // Transfers from holders stay locked until the seed succeeds.
            } else if (recipient == address(boundMarket)) {
                // Market is the only spender for a curve sale. Prevent free token
                // transfers from changing custody without changing netSold.
                if (msg.sender != address(boundMarket)) revert CurveOnly();
            } else {
                _checkPeerTransfer(recipient, amount);
            }
        }
        super._update(owner, recipient, amount);
    }

    function _checkPeerTransfer(address, uint256) internal view virtual {
        revert CurveOnly();
    }
}

contract V1Factory {
    error InvalidConfiguration();
    error UnauthorizedLaunch();
    error AlreadyLaunched();
    error MissingAgentId();
    error AgentIdRegistryUnavailable();

    bytes32 public constant PLATFORM_MARKET_ID = keccak256("agentzero.platform.market.v1");

    address public immutable authorizer;
    FounderModuleRegistry public moduleRegistry;
    event ModuleRegistryBound(address indexed registry);
    address public immutable platform;
    IWrappedNativeV1 public immutable wrappedNative;
    IAgentIdRegistryV1 public immutable agentIdRegistry;
    IV1PoolFactory public immutable poolFactory;

    struct Approval {
        address creator;
        address operations;
        bytes32 listingDigest;
        uint256 expiresAt;
        uint256 graduationTargetWBNB;
    }

    mapping(bytes32 => Approval) public approvals;
    mapping(bytes32 => V1Market) public markets;
    mapping(address => bool) public agentMarkets;
    bytes32 public platformProfileDigest;
    address public platformToken;
    address public platformMarket;

    event LaunchApproved(
        bytes32 indexed agentId,
        address indexed creator,
        address operations,
        bytes32 listingDigest,
        uint256 graduationTargetWBNB
    );
    event Launched(
        bytes32 indexed agentId,
        address indexed creator,
        address token,
        address market,
        bytes32 metadataHash,
        uint256 graduationTargetWBNB
    );
    event PlatformMarketBound(address indexed token, address indexed market, bytes32 indexed profileDigest);

    constructor(
        IERC20Metadata wrappedNative_,
        IV1PoolFactory poolFactory_,
        IAgentIdRegistryV1 agentIdRegistry_,
        address authorizer_,
        address platform_
    ) {
        if (
            address(wrappedNative_).code.length == 0 || address(poolFactory_).code.length == 0
                || address(agentIdRegistry_).code.length == 0 || authorizer_ == address(0)
                || platform_ == address(0) || wrappedNative_.decimals() != 18
        ) revert InvalidConfiguration();
        wrappedNative = IWrappedNativeV1(address(wrappedNative_));
        poolFactory = poolFactory_;
        agentIdRegistry = agentIdRegistry_;
        authorizer = authorizer_;
        platform = platform_;
    }

    function bindModuleRegistry(FounderModuleRegistry registry) external {
        _requireAuthorizer();
        if (address(moduleRegistry) != address(0) || address(registry).code.length == 0) revert InvalidConfiguration();
        moduleRegistry = registry;
        emit ModuleRegistryBound(address(registry));
    }

    /// @dev Decisions that hold for every later market belong to the owner of the bound module registry (governance). The
    /// authorizer, an operational key, approves single launches only. Before a registry is bound there is no other owner.
    function _requireGovernance() internal view {
        FounderModuleRegistry registry = moduleRegistry;
        if (msg.sender != (address(registry) == address(0) ? authorizer : registry.owner())) revert UnauthorizedLaunch();
    }

    function _requireAuthorizer() internal view virtual {
        if (msg.sender != authorizer) revert UnauthorizedLaunch();
    }

    function authorize(
        bytes32 agentId,
        address creator,
        address operations,
        bytes32 listingDigest,
        uint256 graduationTargetWBNB,
        uint256 expiresAt
    ) public virtual {
        _requireAuthorizer();
        _requireModuleAdmission();
        if (address(moduleRegistry) != address(0) && moduleRegistry.agentFactory(agentId) != address(0)) revert AlreadyLaunched();
        if (agentId == PLATFORM_MARKET_ID) revert InvalidConfiguration();
        if (!V1Economics.validGraduationTarget(graduationTargetWBNB)) revert InvalidConfiguration();
        _requireAgentId(creator);
        if (address(markets[agentId]) != address(0)) revert AlreadyLaunched();
        if (
            agentId == bytes32(0) || creator == address(0) || operations == address(0) || listingDigest == bytes32(0)
                || expiresAt <= block.timestamp
        ) revert InvalidConfiguration();
        approvals[agentId] = Approval(creator, operations, listingDigest, expiresAt, graduationTargetWBNB);
        emit LaunchApproved(agentId, creator, operations, listingDigest, graduationTargetWBNB);
    }

    /// @notice Bind the official direct-issued token and its public PancakeSwap market.
    /// ZERO economic terms are intentionally not embedded in this shared Agent factory.
    function bindPlatformMarket(address token, address publicMarket, bytes32 profileDigest) external {
        _requireGovernance();
        if (platformMarket != address(0)) revert AlreadyLaunched();
        if (
            token.code.length == 0 || publicMarket.code.length == 0 || profileDigest == bytes32(0)
                || agentMarkets[publicMarket]
        ) revert InvalidConfiguration();
        platformToken = token;
        platformMarket = publicMarket;
        platformProfileDigest = profileDigest;
        emit PlatformMarketBound(token, publicMarket, profileDigest);
    }

    function _requireModuleAdmission() private view {
        FounderModuleRegistry registry = moduleRegistry;
        if (address(registry) != address(0) && !registry.admits(keccak256("launchpad"), address(this))) {
            revert UnauthorizedLaunch();
        }
    }

    function _requireAgentId(address account) private view {
        (bool success, bytes memory result) =
            address(agentIdRegistry).staticcall(abi.encodeCall(IAgentIdRegistryV1.balanceOf, (account)));
        if (!success || result.length != 32) revert AgentIdRegistryUnavailable();
        if (abi.decode(result, (uint256)) == 0) revert MissingAgentId();
    }

    function launch(
        bytes32 agentId,
        string calldata name,
        string calldata symbol,
        bytes32 metadataHash,
        uint256 graduationTargetWBNB
    ) public virtual returns (V1Market market) {
        _requireModuleAdmission();
        if (agentId == PLATFORM_MARKET_ID) revert InvalidConfiguration();
        if (address(markets[agentId]) != address(0)) revert AlreadyLaunched();
        _requireAgentId(msg.sender);
        Approval memory approval = approvals[agentId];
        bytes32 termsDigest = _listingDigest(agentId, name, symbol, metadataHash, graduationTargetWBNB);
        if (
            approval.creator != msg.sender || block.timestamp >= approval.expiresAt
                || approval.listingDigest != termsDigest || approval.graduationTargetWBNB != graduationTargetWBNB
        ) revert UnauthorizedLaunch();

        delete approvals[agentId];
        if (address(moduleRegistry) != address(0)) moduleRegistry.recordAgentFactory(agentId);
        V1ProjectToken project = _createProject(agentId, name, symbol);
        IV1Pool pool = _createPool(project, graduationTargetWBNB, approval.operations);
        market = _createMarket(agentId, project, pool, graduationTargetWBNB, msg.sender, approval.operations);
        project.bind(market);
        _bindMarket(agentId, project, market, approval);
        markets[agentId] = market;
        agentMarkets[address(market)] = true;
        emit Launched(agentId, msg.sender, address(project), address(market), metadataHash, graduationTargetWBNB);
    }

    function _listingDigest(bytes32, string calldata name, string calldata symbol, bytes32 metadataHash, uint256 target)
        internal view virtual returns (bytes32)
    {
        return keccak256(abi.encode(name, symbol, metadataHash, target));
    }

    function _createProject(string calldata name, string calldata symbol) internal virtual returns (V1ProjectToken) {
        return new V1ProjectToken(name, symbol);
    }

    function _createProject(bytes32, string calldata name, string calldata symbol) internal virtual returns (V1ProjectToken) {
        return _createProject(name, symbol);
    }

    function _createPool(V1ProjectToken project, uint256 target, address) internal virtual returns (IV1Pool) {
        return poolFactory.create(address(project), address(wrappedNative), target);
    }

    function _bindMarket(bytes32, V1ProjectToken, V1Market, Approval memory) internal virtual {}

    function _createMarket(bytes32, V1ProjectToken project, IV1Pool pool, uint256 target, address creator, address operations)
        internal virtual returns (V1Market)
    {
        return new V1Market(
            wrappedNative,
            IERC20V1(address(project)),
            pool,
            agentIdRegistry,
            target,
            creator,
            operations,
            platform
        );
    }
}
