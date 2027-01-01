// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {V1Factory, IV1PoolFactory, V1ProjectToken} from "./V1Factory.sol";
import {V1Market, IV1Pool} from "./V1Market.sol";
import {IAgentIdRegistryV1, IERC20V1, IWrappedNativeV1} from "./V1Economics.sol";
import {InfinityClFeePoolAdapter, IInfinityClMigrationPositions} from "./InfinityClPoolAdapter.sol";
import {InfinityFeeCustody} from "./InfinityFeeCustody.sol";
import {AgentOperatingFund} from "./RestrictedFunds.sol";
import {IV2CreditRouter, V2ModelFundConverter} from "./V2ModelFundConverter.sol";
import {IV2Factory} from "./V2PoolAdapter.sol";
import {PriorityMarketFixture, PriorityProjectFixture} from "./PriorityMarketFixture.sol";

contract InfinityClOperatingPoolFactory is IV1PoolFactory {
    error InvalidConfiguration();

    IInfinityClMigrationPositions public immutable positionManager;

    constructor(IInfinityClMigrationPositions positions_) {
        if (address(positions_).code.length == 0) revert InvalidConfiguration();
        positionManager = positions_;
    }

    function create(address, address, uint256) external pure returns (IV1Pool) {
        revert InvalidConfiguration();
    }

    function createOperating(address project, address quote, uint256 target, address fund) external returns (IV1Pool) {
        return new InfinityClFeePoolAdapter(positionManager, project, quote, target, fund, true);
    }
}
// Keep the market creation bytecode outside the operating factory runtime.
contract OperatingMarketDeployer {
    error UnauthorizedFactory();

    address private immutable factory = msg.sender;

    function create(IWrappedNativeV1 wrapped, IERC20V1 project, IV1Pool pool, IAgentIdRegistryV1 registry,
        uint256 target, address creator, address operations, address platform) external returns (V1Market)
    {
        if (msg.sender != factory) revert UnauthorizedFactory();
        return new V1Market(wrapped, project, pool, registry, target, creator, operations, platform);
    }
}

contract OperatingPriorityMarketDeployer {
    function create(IWrappedNativeV1 wrapped, IERC20V1 project, IV1Pool pool, IAgentIdRegistryV1 registry,
        PriorityMarketFixture.Terms calldata terms) external returns (V1Market)
    {
        return new PriorityMarketFixture(wrapped, project, pool, registry, terms);
    }
}

/// @notice Issuance path for markets with fee-only custody and a dedicated operating grant.
contract V1OperatingMarketFactory is V1Factory {
    IV2CreditRouter public immutable conversionRouter;
    IV2Factory public immutable conversionFactory;
    OperatingMarketDeployer private immutable marketDeployer;
    OperatingPriorityMarketDeployer public localPriorityDeployer;
    mapping(bytes32 => uint16) public localPriorityPolicy;
    bytes32 public priorityPolicyApproval;

    event PriorityPolicyApproved(address indexed deployer, bytes32 indexed approval);

    constructor(IERC20Metadata wrapped, InfinityClOperatingPoolFactory pools, IAgentIdRegistryV1 registry, address authorizer_,
        address platform_, IV2CreditRouter router, IV2Factory dex)
        V1Factory(wrapped, pools, registry, authorizer_, platform_)
    {
        if (address(router).code.length == 0 || address(dex).code.length == 0 || router.factory() != address(dex)) {
            revert InvalidConfiguration();
        }
        conversionRouter = router;
        conversionFactory = dex;
        marketDeployer = new OperatingMarketDeployer();
    }

    function bindLocalPriorityDeployer(OperatingPriorityMarketDeployer deployer) external {
        if (msg.sender != authorizer) revert UnauthorizedLaunch();
        if (block.chainid != 31337 || address(localPriorityDeployer) != address(0) || address(deployer).code.length == 0) {
            revert InvalidConfiguration();
        }
        localPriorityDeployer = deployer;
    }

    /// @notice Bind the approved market implementation and the published founder and wallet-exit evidence.
    function bindApprovedPriorityDeployer(OperatingPriorityMarketDeployer deployer, bytes32 approval) external {
        _requireGovernance();
        if (block.chainid != 56 || priorityPolicyApproval != bytes32(0) || address(localPriorityDeployer) != address(0)
            || address(deployer).code.length == 0 || approval == bytes32(0)) revert InvalidConfiguration();
        priorityPolicyApproval = approval;
        localPriorityDeployer = deployer;
        emit PriorityPolicyApproved(address(deployer), approval);
    }

    function authorize(
        bytes32 agentId, address creator, address operations, bytes32 listingDigest, uint256 target, uint256 expiry
    ) public override {
        if (priorityPolicyApproval != bytes32(0)) revert InvalidConfiguration();
        super.authorize(agentId, creator, operations, listingDigest, target, expiry);
        delete localPriorityPolicy[agentId];
    }

    function authorizeLocalWindow(
        bytes32 agentId, address creator, address operations, bytes32 listingDigest, uint256 target, uint256 expiry,
        uint16 window
    ) external {
        if (block.chainid != 31337) revert InvalidConfiguration();
        _authorizeWindow(agentId, creator, operations, listingDigest, target, expiry, window);
    }

    function authorizeApprovedWindow(
        bytes32 agentId, address creator, address operations, bytes32 listingDigest, uint256 target, uint256 expiry,
        uint16 window
    ) external {
        if (block.chainid != 56 || priorityPolicyApproval == bytes32(0)) revert InvalidConfiguration();
        _authorizeWindow(agentId, creator, operations, listingDigest, target, expiry, window);
    }

    function _authorizeWindow(
        bytes32 agentId, address creator, address operations, bytes32 listingDigest, uint256 target, uint256 expiry,
        uint16 window
    ) private {
        if (address(localPriorityDeployer) == address(0) || (window != 0 && window != 900 && window != 1800 && window != 3600)) {
            revert InvalidConfiguration();
        }
        super.authorize(agentId, creator, operations, listingDigest, target, expiry);
        // Zero denotes the legacy policy. One denotes the explicitly approved zero-minute window.
        localPriorityPolicy[agentId] = window + 1;
    }

    function launch(bytes32 agentId, string calldata name, string calldata symbol, bytes32 metadataHash, uint256 target)
        public override returns (V1Market)
    {
        if (priorityPolicyApproval != bytes32(0) || localPriorityPolicy[agentId] != 0) revert UnauthorizedLaunch();
        return super.launch(agentId, name, symbol, metadataHash, target);
    }

    function launchWithLocalWindow(bytes32 agentId, string calldata name, string calldata symbol, bytes32 metadataHash,
        uint256 target, uint16 window) external returns (V1Market)
    {
        if (block.chainid != 31337 || localPriorityPolicy[agentId] != uint256(window) + 1) revert UnauthorizedLaunch();
        return super.launch(agentId, name, symbol, metadataHash, target);
    }

    function launchWithApprovedWindow(bytes32 agentId, string calldata name, string calldata symbol, bytes32 metadataHash,
        uint256 target, uint16 window) external returns (V1Market)
    {
        if (block.chainid != 56 || priorityPolicyApproval == bytes32(0) || localPriorityPolicy[agentId] != uint256(window) + 1) {
            revert UnauthorizedLaunch();
        }
        return super.launch(agentId, name, symbol, metadataHash, target);
    }

    function _listingDigest(bytes32 agentId, string calldata name, string calldata symbol, bytes32 metadataHash, uint256 target)
        internal view override returns (bytes32)
    {
        uint16 policy = localPriorityPolicy[agentId];
        if (policy == 0) return super._listingDigest(agentId, name, symbol, metadataHash, target);
        return keccak256(abi.encode(name, symbol, metadataHash, target, policy - 1));
    }

    function _createMarket(bytes32 agentId, V1ProjectToken project, IV1Pool pool, uint256 target, address creator, address operations)
        internal override returns (V1Market)
    {
        uint16 policy = localPriorityPolicy[agentId];
        if (policy != 0) {
            return localPriorityDeployer.create(wrappedNative, IERC20V1(address(project)), pool, agentIdRegistry,
                PriorityMarketFixture.Terms(target, creator, operations, platform, policy - 1));
        }
        return marketDeployer.create(wrappedNative, IERC20V1(address(project)), pool, agentIdRegistry,
            target, creator, operations, platform);
    }

    function _createProject(bytes32 agentId, string calldata name, string calldata symbol)
        internal override returns (V1ProjectToken)
    {
        if (localPriorityPolicy[agentId] == 0) return super._createProject(agentId, name, symbol);
        return new PriorityProjectFixture(name, symbol);
    }

    function _createPool(V1ProjectToken project, uint256 target, address operations) internal override returns (IV1Pool) {
        AgentOperatingFund fund = AgentOperatingFund(operations);
        if (operations.code.length == 0 || fund.initializer() != address(this) || fund.conversionOperator() != msg.sender
            || address(fund.wrapped()) != address(wrappedNative)) revert InvalidConfiguration();
        V2ModelFundConverter route = V2ModelFundConverter(address(fund.converter()));
        if (route.router() != conversionRouter || address(route.input()) != address(wrappedNative) || route.output() != fund.stable()) {
            revert InvalidConfiguration();
        }
        return InfinityClOperatingPoolFactory(address(poolFactory)).createOperating(
            address(project), address(wrappedNative), target, operations
        );
    }

    function _bindMarket(bytes32, V1ProjectToken project, V1Market market, Approval memory approval) internal override {
        AgentOperatingFund fund = AgentOperatingFund(approval.operations);
        InfinityClFeePoolAdapter adapter = InfinityClFeePoolAdapter(address(market.pool()));
        fund.bindFeeSource(address(market.claims()));
        fund.bindInfinityCustody(InfinityFeeCustody(adapter.custody()), project, adapter.poolId(), approval.creator, platform);
    }

    /// @notice Pin the project/stable pair once there is a venue for the Agent token.
    function bindProjectConversion(bytes32 agentId) external {
        if (msg.sender != authorizer) revert UnauthorizedLaunch();
        V1Market market = markets[agentId];
        if (address(market) == address(0) || !market.migrated()) revert InvalidConfiguration();
        AgentOperatingFund fund = AgentOperatingFund(market.claims().operations());
        fund.bindProjectConverter(new V2ModelFundConverter(fund.project(), fund.stable(), conversionRouter, conversionFactory));
    }

    function approveProjectConversion(bytes32 agentId, uint256 amount, uint256 minimumOut, uint256 deadline) external {
        if (msg.sender != authorizer) revert UnauthorizedLaunch();
        V1Market market = markets[agentId];
        if (address(market) == address(0)) revert InvalidConfiguration();
        AgentOperatingFund(market.claims().operations()).approveProjectConversion(amount, minimumOut, deadline);
    }
}
