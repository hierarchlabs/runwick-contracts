// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {AgentCreditAccount, AgentOperatingFund} from "../AgentOperatingFund.sol";
import {AgentTradingFeeFundV12} from "../AgentTradingFeeFundV12.sol";
import {RunwickAgentFund} from "./RunwickAgentFund.sol";
import {FounderModuleRegistry} from "../FounderModuleRegistry.sol";
import {InfinityClFeePoolAdapter} from "../InfinityClPoolAdapter.sol";
import {InfinityFeeCustody} from "../InfinityFeeCustody.sol";
import {AgentOperatingFund as MarketFund} from "../RestrictedFunds.sol";
import {IAgentIdRegistryV1, IERC20V1, IWrappedNativeV1, V1Economics} from "../V1Economics.sol";
import {V1Factory, V1ProjectToken} from "../V1Factory.sol";
import {V1Market, IV1Pool} from "../V1Market.sol";
import {InfinityClOperatingPoolFactory} from "../V1OperatingMarketFactory.sol";
import {IV2CreditRouter, V2ModelFundConverter} from "../V2ModelFundConverter.sol";
import {IV2Factory} from "../V2PoolAdapter.sol";
import {CommercialPolicy} from "./CommercialPolicy.sol";
import {OperationalAuthority} from "./OperationalAuthority.sol";

/// @dev The registered source is created by the one module approved by governance for this factory.
interface ITradingSources {
    function GOVERNANCE() external view returns (address);
    function FACTORY() external view returns (address);
    function AUTHORITY() external view returns (OperationalAuthority);
    function REGISTRY() external view returns (FounderModuleRegistry);
    function FUND() external view returns (RunwickAgentFund);
    function SECOND_FUND() external view returns (RunwickAgentFund);
    function VAULT() external view returns (address);
    function CONVERTER() external view returns (address);
    function sourceFor(bytes32 agentId) external view returns (address);
}

interface IMarketTerms {
    function marketTerms() external view returns (V1Economics.FeeTerms memory);
}

/// @notice A market with the trading terms that were in force when it was created. Nothing changes them later.
contract RunwickMarket is V1Market {
    constructor(IWrappedNativeV1 wrapped, IERC20V1 project_, IV1Pool pool_, IAgentIdRegistryV1 registry, uint256 target,
        address creator, address operations, address platform)
        V1Market(wrapped, project_, pool_, registry, target, creator, operations, platform) {}

    /// @dev Runs inside the constructor, where the sender is the deployer below.
    function _feeTerms() internal view override returns (V1Economics.FeeTerms memory) { return IMarketTerms(msg.sender).marketTerms(); }

    /// @dev Agent ID qualifies the issuer in V1Factory.authorize and launch. It is never
    /// required of a buyer, payer or recipient in a direct, sponsored or delegated trade.
    function _validateBuyer(address, address) internal pure override {}
}

/// @dev Holds the creation code of a market, which would not fit into the factory.
contract RunwickMarketDeployer is IMarketTerms {
    error UnauthorizedFactory();

    address private immutable factory = msg.sender;
    CommercialPolicy private immutable policy;

    constructor(CommercialPolicy policy_) { policy = policy_; }

    function marketTerms() external view returns (V1Economics.FeeTerms memory) {
        (, CommercialPolicy.Terms memory terms) = policy.current();
        return V1Economics.FeeTerms(terms.buyFeeBps, terms.sellFeeBps, terms.creatorBps, terms.operationsBps);
    }

    function create(IWrappedNativeV1 wrapped, IERC20V1 project, IV1Pool pool, IAgentIdRegistryV1 registry, uint256 target,
        address creator, address operations, address platform) external returns (V1Market)
    {
        if (msg.sender != factory) revert UnauthorizedFactory();
        return new RunwickMarket(wrapped, project, pool, registry, target, creator, operations, platform);
    }
}

/// @notice Creates Agent tokens and their markets, V1.3. Supply, curve, graduation and permanent liquidity are those of V1.2.
/// New: the trading terms come from CommercialPolicy at creation, and the signer that approves a launch can be replaced.
/// The early-access windows of the V1.2 factory were never approved and are not here.
contract RunwickMarketFactory is V1Factory {
    bytes32 private constant REGISTRAR = keccak256("runwick.registrar");

    OperationalAuthority public immutable authority;
    CommercialPolicy public immutable policy;
    IV2CreditRouter public immutable conversionRouter;
    IV2Factory public immutable conversionFactory;
    RunwickMarketDeployer private immutable marketDeployer;
    uint256 public constant APPROVAL_TIME = 7 days;
    /// @notice The key generation that approved a launch. An approval of a replaced key is worthless.
    mapping(bytes32 => uint32) public approvalEpoch;
    ITradingSources public tradingSources;
    event TradingSourcesBound(address indexed module);

    constructor(IERC20Metadata wrapped, InfinityClOperatingPoolFactory pools, IAgentIdRegistryV1 agentIds, OperationalAuthority authority_,
        address platform_, IV2CreditRouter router, IV2Factory dex, CommercialPolicy policy_, FounderModuleRegistry registry)
        V1Factory(wrapped, pools, agentIds, address(authority_), platform_)
    {
        if (address(router).code.length == 0 || address(dex).code.length == 0 || router.factory() != address(dex)
            || address(authority_).code.length == 0 || address(policy_).code.length == 0 || address(registry).code.length == 0) {
            revert InvalidConfiguration();
        }
        authority = authority_;
        policy = policy_;
        conversionRouter = router;
        conversionFactory = dex;
        moduleRegistry = registry;
        marketDeployer = new RunwickMarketDeployer(policy_);
        emit ModuleRegistryBound(address(registry));
    }

    /// @notice Governance binds the matching registration module once, before the first issuance.
    /// A Registrar can register sources through the module, but cannot select another module or destination.
    function bindTradingSources(ITradingSources sources) external {
        _requireGovernance();
        if (address(tradingSources) != address(0) || address(sources).code.length == 0 || sources.FACTORY() != address(this)
            || sources.AUTHORITY() != authority || sources.REGISTRY() != moduleRegistry
            || sources.GOVERNANCE() != moduleRegistry.owner() || sources.GOVERNANCE() != authority.governance()) {
            revert InvalidConfiguration();
        }
        RunwickAgentFund primary = sources.FUND();
        RunwickAgentFund secondary = sources.SECOND_FUND();
        if (primary == secondary || primary.authority() != authority || secondary.authority() != authority
            || address(primary.vault()) != sources.VAULT() || address(secondary.vault()) != sources.VAULT()
            || sources.CONVERTER().code.length == 0) revert InvalidConfiguration();
        tradingSources = sources;
        emit TradingSourcesBound(address(sources));
    }

    function _requireSource(bytes32 id, address creator, address operations) private view {
        ITradingSources sources = tradingSources;
        if (address(sources) == address(0) || operations.code.length == 0 || sources.sourceFor(id) != operations) {
            revert InvalidConfiguration();
        }
        AgentTradingFeeFundV12 fees = AgentTradingFeeFundV12(operations);
        RunwickAgentFund primary = sources.FUND();
        if (fees.agentId() != id || fees.conversionOperator() != creator || fees.initializer() != address(this)
            || fees.feeSource() != address(0) || address(fees.custody()) != address(0)
            || fees.operatingFund() != primary || fees.stable() != primary.asset()
            || address(fees.credits()) != sources.VAULT() || address(fees.converter()) != sources.CONVERTER()
            || !primary.authorizedSource(operations) || primary.sourceOf(operations) != AgentOperatingFund.Source.TradingFee) {
            revert InvalidConfiguration();
        }
        bytes32 scope = fees.scope();
        _requireBinding(primary, id, creator, scope);
        _requireBinding(sources.SECOND_FUND(), id, creator, scope);
    }

    function _requireBinding(RunwickAgentFund fund, bytes32 id, address creator, bytes32 scope) private view {
        (address owner,, bytes32 binding, AgentCreditAccount account) = fund.agents(id);
        (,, RunwickAgentFund.Status status,,) = fund.lives(id);
        if (owner != creator || binding != scope || address(account).code.length == 0 || status != RunwickAgentFund.Status.Active) {
            revert InvalidConfiguration();
        }
    }

    function authorize(bytes32 agentId, address creator, address operations, bytes32 listingDigest, uint256 target, uint256 expiresAt)
        public override
    {
        super.authorize(agentId, creator, operations, listingDigest, target, expiresAt);
        if (expiresAt > block.timestamp + APPROVAL_TIME) revert InvalidConfiguration();
        _requireSource(agentId, creator, operations);
        (, approvalEpoch[agentId],) = authority.signerOf(REGISTRAR);
    }

    /// @dev While the registrar is suspended no launch goes through, also none that it approved before.
    function launch(bytes32 agentId, string calldata name, string calldata symbol, bytes32 metadataHash, uint256 target)
        public override returns (V1Market)
    {
        (, uint32 epoch, bool active) = authority.signerOf(REGISTRAR);
        if (!active || approvalEpoch[agentId] != epoch) revert UnauthorizedLaunch();
        return super.launch(agentId, name, symbol, metadataHash, target);
    }

    /// @notice Pins the pair that turns collected Agent tokens into the stable asset, once there is one.
    function bindProjectConversion(bytes32 agentId) external {
        _requireAuthorizer();
        V1Market market = markets[agentId];
        if (address(market) == address(0) || !market.migrated()) revert InvalidConfiguration();
        MarketFund fund = MarketFund(market.claims().operations());
        fund.bindProjectConverter(new V2ModelFundConverter(fund.project(), fund.stable(), conversionRouter, conversionFactory));
    }

    function approveProjectConversion(bytes32 agentId, uint256 amount, uint256 minimumOut, uint256 deadline) external {
        _requireAuthorizer();
        V1Market market = markets[agentId];
        if (address(market) == address(0)) revert InvalidConfiguration();
        MarketFund(market.claims().operations()).approveProjectConversion(amount, minimumOut, deadline);
    }

    function _requireAuthorizer() internal view override { authority.check(REGISTRAR, msg.sender); }

    function _createMarket(bytes32, V1ProjectToken project, IV1Pool pool, uint256 target, address creator, address operations)
        internal override returns (V1Market)
    {
        return marketDeployer.create(wrappedNative, IERC20V1(address(project)), pool, agentIdRegistry, target, creator, operations, platform);
    }

    function _createPool(V1ProjectToken project, uint256 target, address operations) internal override returns (IV1Pool) {
        MarketFund fund = MarketFund(operations);
        if (operations.code.length == 0 || fund.initializer() != address(this) || fund.conversionOperator() != msg.sender
            || address(fund.wrapped()) != address(wrappedNative)) revert InvalidConfiguration();
        V2ModelFundConverter route = V2ModelFundConverter(address(fund.converter()));
        if (route.router() != conversionRouter || address(route.input()) != address(wrappedNative) || route.output() != fund.stable()) {
            revert InvalidConfiguration();
        }
        return InfinityClOperatingPoolFactory(address(poolFactory)).createOperating(address(project), address(wrappedNative), target, operations);
    }

    function _bindMarket(bytes32 agentId, V1ProjectToken project, V1Market market, Approval memory approval) internal override {
        // Recheck just before binding. Revocation or a changed Agent status voids the whole launch atomically.
        _requireSource(agentId, approval.creator, approval.operations);
        MarketFund fund = MarketFund(approval.operations);
        InfinityClFeePoolAdapter adapter = InfinityClFeePoolAdapter(address(market.pool()));
        fund.bindFeeSource(address(market.claims()));
        fund.bindInfinityCustody(InfinityFeeCustody(adapter.custody()), project, adapter.poolId(), approval.creator, platform);
    }
}
