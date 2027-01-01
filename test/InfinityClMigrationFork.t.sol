// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IV1PoolFactory, V1Factory, V1ProjectToken} from "../src/V1Factory.sol";
import {IV1Pool, V1Market} from "../src/V1Market.sol";
import {IAgentIdRegistryV1, IWrappedNativeV1, V1Economics, V1FeeClaims} from "../src/V1Economics.sol";
import {InfinityClPoolKey} from "../src/InfinityClInitializeHook.sol";
import {InfinityClPoolAdapter, InfinityClFeePoolAdapter, InfinityClPoolAdapterFactory, IInfinityClMigrationManager, IInfinityClMigrationPositions, IInfinityClPermit2} from "../src/InfinityClPoolAdapter.sol";
import {InfinityFeeCustody} from "../src/InfinityFeeCustody.sol";
import {FounderModuleRegistry} from "../src/FounderModuleRegistry.sol";
import {AgentOperatingFund, RestrictedModelFund} from "../src/RestrictedFunds.sol";
import {InfinityClOperatingPoolFactory, V1OperatingMarketFactory} from "../src/V1OperatingMarketFactory.sol";
import {V2ModelFundConverter, IV2CreditRouter} from "../src/V2ModelFundConverter.sol";
import {IV2Factory, IV2Pair} from "../src/V2PoolAdapter.sol";
import {FounderModuleRegistry} from "../src/FounderModuleRegistry.sol";
import {AgentOperatingFund as AgentFund, IOperatingCreditVault} from "../src/AgentOperatingFund.sol";
import {AgentTradingFeeFundV12} from "../src/AgentTradingFeeFundV12.sol";
import {CommercialPolicy} from "../src/v13/CommercialPolicy.sol";
import {IPermit2} from "../src/v13/SignedPayments.sol";
import {OperationalAuthority} from "../src/v13/OperationalAuthority.sol";
import {RunwickAgentFund} from "../src/v13/RunwickAgentFund.sol";
import {RunwickBalanceVault} from "../src/v13/RunwickBalanceVault.sol";
import {SourceBook} from "./v13/SourceBook.sol";
import {RunwickMarketFactory} from "../src/v13/RunwickMarketFactory.sol";

interface VmInfinityMigration {
    function addr(uint256 key) external returns (address);
    function sign(uint256 key, bytes32 digest) external returns (uint8 v, bytes32 r, bytes32 s);
    function chainId(uint256 id) external;
    function expectRevert(bytes4 selector) external;
    function deal(address account, uint256 value) external;
    function prank(address caller) external;
    function skip(bool skipTest) external;
    function warp(uint256 time) external;
    function mockCallRevert(address target, bytes calldata data, bytes calldata revertData) external;
    function clearMockedCalls() external;
    function getNonce(address account) external view returns (uint64);
    function computeCreateAddress(address deployer, uint256 nonce) external pure returns (address);
    function roll(uint256 number) external;
    function setBlockhash(uint256 number, bytes32 hash) external;
}

interface IInfinityUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

struct CLExactInput {
    InfinityClPoolKey key;
    bool zeroForOne;
    uint128 amountIn;
    uint128 minimumOut;
    bytes hookData;
}

contract FeeCollectingForkFactory is IV1PoolFactory {
    IInfinityClMigrationPositions private immutable positions;
    address private immutable recipient;
    constructor(IInfinityClMigrationPositions positions_, address recipient_) {
        positions = positions_;
        recipient = recipient_;
    }

    function create(address token, address quote, uint256 target) external returns (IV1Pool) {
        return new InfinityClFeePoolAdapter(positions, token, quote, target, recipient, false);
    }
}

contract InfinityClMigrationForkTest {
    VmInfinityMigration private constant vm =
        VmInfinityMigration(address(uint160(uint256(keccak256("hevm cheat code")))));
    IERC20Metadata private constant WBNB = IERC20Metadata(0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c);
    IInfinityClMigrationPositions private constant POSITIONS =
        IInfinityClMigrationPositions(0x55f4c8abA71A1e923edC303eb4fEfF14608cC226);
    IAgentIdRegistryV1 private constant REGISTRY =
        IAgentIdRegistryV1(0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F);
    IInfinityUniversalRouter private constant ROUTER =
        IInfinityUniversalRouter(0xd9C500DfF816a1Da21A48A732d3498Bf09dc9AEB);
    address private constant CREATOR = 0xFAc0A475a2c5c9184274bea4785422aFa418F483;
    address private constant OPERATIONS = address(0xB0B);
    address private constant PLATFORM = address(0xCAFE);
    address private constant TRADER = address(0x1234);
    address private constant CUSTOMER = address(0xB012);
    uint256 private constant Q96 = 1 << 96;
    bytes32 private constant METADATA = keccak256("local curve-to-Infinity fixture");

    event GraduationEvidence(uint256 indexed target, bytes32 indexed poolId, uint256 migrationGas, uint160 openingPrice,
        uint256 firstPosition, uint256 positionCount);
    event ForkDeploymentEvidence(bytes32 wrappedNative, bytes32 registry, bytes32 manager, bytes32 positions,
        bytes32 vault, bytes32 permit2, bytes32 router);
    event RouterEvidence(uint256 indexed target, bool indexed nativeBnb, uint256 quoteIn, uint256 projectOut,
        uint256 quoteRecovered);

    function testForkMigratesCurveToOfficialInfinityAtEveryTier() external {
        _requireFork();
        V1Factory factory = _factory();
        uint256[3] memory targets = [uint256(1 ether), uint256(3 ether), uint256(5 ether)];
        for (uint256 i; i < targets.length; ++i) {
            V1Market market = _launchAndFill(factory, targets[i]);
            InfinityClPoolAdapter adapter = InfinityClPoolAdapter(address(market.pool()));
            _assertUninitializedAndProtected(adapter);
            _migrateAndVerify(market, adapter, targets[i]);
            _verifyClaimsAndOpenTransfers(market, targets[i]);
        }
    }

    /// The custom range is open to every founder of an Agent token. A target whose pool could not be seeded would strand a
    /// full market, so its edges and uneven values migrate here too, with the token on either side of the pair.
    function testForkMigratesCustomTargetsOnBothSidesOfThePair() external {
        _requireFork();
        V1Factory factory = _factory();
        uint256[12] memory targets = [uint256(5.01 ether), 5.02 ether, 7.77 ether, 13.37 ether, 41.93 ether, 99.99 ether,
            137.51 ether, 333.33 ether, 512.49 ether, 777.77 ether, 999.99 ether, 1_000 ether];
        uint256 first;
        for (uint256 i; i < targets.length; ++i) {
            V1Market market = _launchAndFill(factory, targets[i]);
            if (address(market.project()) < address(WBNB)) ++first;
            _migrateAndVerify(market, InfinityClPoolAdapter(address(market.pool())), targets[i]);
            _verifyClaimsAndOpenTransfers(market, targets[i]);
        }
        require(first != 0 && first != targets.length, "both token orders exercised");
    }

    function testForkFailedInfinitySeedPreservesHolderExitAndCanRetry() external {
        _requireFork();
        V1Market market = _launchAndFill(_factory(), 3 ether);
        InfinityClPoolAdapter adapter = InfinityClPoolAdapter(address(market.pool()));
        uint256 firstPosition = POSITIONS.nextTokenId();
        vm.mockCallRevert(
            address(POSITIONS), abi.encodeWithSelector(POSITIONS.modifyLiquidities.selector), bytes("fixture failure")
        );
        (bool migrated,) = address(market).call(abi.encodeCall(V1Market.migrate, ()));
        require(!migrated, "forced seed failure");
        vm.clearMockedCalls();
        require(market.graduationReady() && market.reserve() == 3 ether && !market.migrated(), "curve intact");
        require(market.migrationFunding() == address(0) && POSITIONS.nextTokenId() == firstPosition, "seed rolled back");
        (uint160 price,,,) = adapter.manager().getSlot0(adapter.poolId());
        require(price == 0, "initialization rolled back");

        uint256 exitTokens = 10_000_000 ether;
        (uint256 gross,, uint256 proceeds) = market.quoteSell(exitTokens);
        uint256 before = WBNB.balanceOf(CREATOR);
        V1ProjectToken token = V1ProjectToken(address(market.project()));
        vm.prank(CREATOR);
        require(token.approve(address(market), exitTokens), "exit allowance");
        vm.prank(CREATOR);
        market.sellToWBNB(exitTokens, proceeds, block.timestamp);
        require(WBNB.balanceOf(CREATOR) == before + proceeds, "exact holder proceeds");
        require(market.reserve() == 3 ether - gross && !market.graduationReady(), "buying reopened");
        _buy(market, exitTokens);
        require(market.graduationReady(), "ready again");
        market.migrate();
        require(market.migrated(), "fresh migration succeeds");
    }

    function testForkUniversalRouterTradesBothDirectionsAtEveryTier() external {
        _requireFork();
        V1Factory factory = _factory();
        uint256[3] memory targets = [uint256(1 ether), uint256(3 ether), uint256(5 ether)];
        for (uint256 i; i < targets.length; ++i) {
            V1Market market = _launchAndFill(factory, targets[i]);
            market.migrate();
            _verifyRouterTrades(InfinityClPoolAdapter(address(market.pool())), targets[i]);
        }
    }

    function testForkFeeCollectionPreservesPositionAndPaysFixedRecipient() external {
        _requireFork();
        address recipient = address(0xFEE1);
        V1Factory factory = new V1Factory(WBNB, new FeeCollectingForkFactory(POSITIONS, recipient),
            REGISTRY, address(this), PLATFORM);
        V1Market market = _launchAndFill(factory, 3 ether);
        uint256 positionId = POSITIONS.nextTokenId();
        market.migrate();
        InfinityClPoolAdapter adapter = InfinityClPoolAdapter(address(market.pool()));
        InfinityFeeCustody custody = InfinityFeeCustody(adapter.custody());
        _verifyRouterTrades(adapter, 3 ether);

        uint128 principal = POSITIONS.getPositionLiquidity(positionId);
        bytes[] memory steps = new bytes[](1);
        steps[0] = abi.encode(positionId, uint256(1), uint128(0), uint128(0), bytes(""));
        (bool decreased,) = address(POSITIONS).call(
            abi.encodeCall(POSITIONS.modifyLiquidities, (abi.encode(hex"01", steps), block.timestamp))
        );
        require(!decreased, "caller cannot remove principal");
        (bool transferred,) = address(POSITIONS).call(
            abi.encodeWithSignature("transferFrom(address,address,uint256)", address(custody), address(this), positionId)
        );
        require(!transferred, "caller cannot transfer position");
        (bool approved,) = address(custody).call(abi.encodeWithSignature("approve(address,uint256)", address(this), positionId));
        require(!approved, "custody does not forward approvals");

        (uint256 fee0, uint256 fee1) = custody.collect(positionId);
        require(fee0 > 0 && fee1 > 0, "actual two-sided fees");
        require(IERC20Metadata(custody.currency0()).balanceOf(recipient) == fee0);
        require(IERC20Metadata(custody.currency1()).balanceOf(recipient) == fee1);
        require(POSITIONS.getPositionLiquidity(positionId) == principal && POSITIONS.ownerOf(positionId) == address(custody));
        (fee0, fee1) = custody.collect(positionId);
        require(fee0 == 0 && fee1 == 0, "collection cannot repeat");
    }

    struct V13 { FounderModuleRegistry registry; CommercialPolicy policy; OperationalAuthority authority; RunwickBalanceVault vault;
        RunwickAgentFund agents; RunwickMarketFactory factory; AgentTradingFeeFundV12 fees; }

    function _v13Source(V13 memory v, IERC20 stable, bytes32 id) private {
        RunwickAgentFund secondary = new RunwickAgentFund(IERC20(v.vault.assetB()), IOperatingCreditVault(address(v.vault)),
            v.authority, address(this), v.policy, address(this), v.agents.permit2());
        bytes32 scope = keccak256("v13-scope");
        v.agents.bind(id, CREATOR, CREATOR, scope);
        secondary.bind(id, CREATOR, CREATOR, scope);
        V2ModelFundConverter route = new V2ModelFundConverter(WBNB, stable, v.factory.conversionRouter(), v.factory.conversionFactory());
        v.fees = new AgentTradingFeeFundV12(WBNB, stable, v.vault, route,
            RestrictedModelFund.Configuration(CREATOR, address(v.factory), scope, 100 ether, 100 ether), v.agents, id);
        v.agents.setSource(address(v.fees), AgentFund.Source.TradingFee, true);
        SourceBook sources = new SourceBook(v.factory, v.agents, secondary, address(route));
        sources.record(id, address(v.fees));
        v.factory.bindTradingSources(sources);
    }

    function _v13(IERC20 stable, IV2CreditRouter router, IV2Factory dex) private returns (V13 memory v) {
        bytes32[] memory roles = new bytes32[](2);
        address[] memory accounts = new address[](2);
        OperationalAuthority.Limits[] memory limits = new OperationalAuthority.Limits[](2);
        (roles[0], roles[1]) = (keccak256("runwick.registrar"), keccak256("runwick.billing"));
        (accounts[0], accounts[1]) = (address(this), address(this));
        limits[0] = limits[1] = OperationalAuthority.Limits(1_000 ether, 1_000 ether);
        v.registry = new FounderModuleRegistry(address(this), address(this));
        v.policy = new CommercialPolicy(address(this), CommercialPolicy.Terms(2_000, 500, 500, 125, 125, 5_000, 2_000, 3_000, 1 ether, 1_000), keccak256("launch"));
        v.authority = new OperationalAuthority(address(this), address(this), roles, accounts, limits);
        v.vault = new RunwickBalanceVault(address(stable), 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d, v.authority, PLATFORM);
        v.authority.addConsumer(address(v.vault));
        v.agents = new RunwickAgentFund(stable, IOperatingCreditVault(address(v.vault)), v.authority, address(this), v.policy, address(this), IPermit2(0x000000000022D473030F116dDEE9F6B43aC78BA3));
        v.factory = new RunwickMarketFactory(WBNB, new InfinityClOperatingPoolFactory(POSITIONS), REGISTRY, v.authority, PLATFORM, router, dex, v.policy, v.registry);
        bytes32 module = keccak256("launchpad");
        v.registry.schedule(module, address(v.factory), address(v.factory).codehash);
        v.registry.activate(module);
    }

    /// The whole V1.3 way: curve, fees, graduation, PancakeSwap trading, permanent liquidity, conversion into the Agent's fund.
    function testForkRunwickV13MarketFundsItsAgentBeforeAndAfterGraduation() external {
        _requireFork();
        IERC20 stable = IERC20(0x55d398326f99059fF775485246999027B3197955);
        IV2CreditRouter router = IV2CreditRouter(0x10ED43C718714eb63d5aA57B78B54704E256024E);
        IV2Factory dex = IV2Factory(0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73);
        V13 memory v = _v13(stable, router, dex);
        bytes32 agent = keccak256(abi.encode(uint256(1 ether))); // same ID as _launchAndFill
        _v13Source(v, stable, agent);
        AgentTradingFeeFundV12 fees = v.fees;
        uint256 projectOutput;
        {
            V1Market market = _launchAuthorized(v.factory, 1 ether, address(fees));
            _fillWithoutCredential(market);
            require(v.factory.markets(agent) == market && fees.agentId() == agent && market.claims().operations() == address(fees), "Agent identity");
            require(market.buyFeeBps() == 125 && market.sellFeeBps() == 125, "terms of the policy");
            fees.collectCurveFees();
            uint256 fromCurve = fees.pendingWrapped();
            require(fromCurve == 0.0025 ether, "20% of 1.25%");
            InfinityClPoolAdapter adapter = InfinityClPoolAdapter(address(market.pool()));
            uint256 position = POSITIONS.nextTokenId();
            _migrateAndVerify(market, adapter, 1 ether);
            _verifyRouterTrades(adapter, 1 ether);
            _verifyOperatingCollection(fees, adapter, position, fromCurve);
            _provideSeedTokens(fees.project());
            projectOutput = _convertCollectedAgentTokens(V1OperatingMarketFactory(address(v.factory)), fees, router, dex);
        }
        uint256 amountIn = fees.pendingWrapped();
        (uint256 amountOut,) = fees.converter().quote(amountIn);
        vm.prank(CREATOR);
        fees.convertToCredits(amountIn, amountOut, block.timestamp);
        require(v.agents.available(agent) == amountOut + projectOutput && fees.pendingWrapped() == 0, "Agent fund");
        require(v.agents.contributed(agent, AgentFund.Source.TradingFee) == amountOut + projectOutput, "source");
    }

    /// An approval ends with the key that gave it, and works for nobody while that key is suspended.
    function testForkRunwickV13LaunchApprovalEndsWithItsKey() external {
        _requireFork();
        V13 memory v = _v13(IERC20(0x55d398326f99059fF775485246999027B3197955), IV2CreditRouter(0x10ED43C718714eb63d5aA57B78B54704E256024E),
            IV2Factory(0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73));
        bytes32 role = keccak256("runwick.registrar");
        bytes32 id = keccak256("stale");
        _v13Source(v, v.agents.asset(), id);
        bytes32 terms = keccak256(abi.encode("Fork Agent", "FAG", METADATA, uint256(1 ether)));
        vm.expectRevert(V1Factory.InvalidConfiguration.selector);
        v.factory.authorize(id, CREATOR, address(v.fees), terms, 1 ether, block.timestamp + 7 days + 1);
        v.factory.authorize(id, CREATOR, address(v.fees), terms, 1 ether, block.timestamp + 7 days);
        v.authority.suspend(role);
        vm.prank(CREATOR);
        vm.expectRevert(V1Factory.UnauthorizedLaunch.selector);
        v.factory.launch(id, "Fork Agent", "FAG", METADATA, 1 ether);
        uint256 key = uint256(keccak256("runwick v1.3 next registrar"));
        address next = vm.addr(key);
        v.authority.proposeRotation(role, next);
        vm.warp(block.timestamp + 1 days);
        (uint8 vv, bytes32 r, bytes32 s) = vm.sign(key, v.authority.hashAcceptance(role, next, 2));
        v.authority.completeRotation(role, abi.encodePacked(r, s, vv));
        v.authority.resume(role);
        vm.prank(CREATOR);
        vm.expectRevert(V1Factory.UnauthorizedLaunch.selector);
        v.factory.launch(id, "Fork Agent", "FAG", METADATA, 1 ether);
    }

    // The ordinary holder, not the issuer, acquired the curve inventory. Move only the seed for the conversion pair.
    function _provideSeedTokens(IERC20 token) private {
        uint256 seed = 10_000_000 ether;
        uint256 held = token.balanceOf(CUSTOMER);
        uint256 beforeSeed = token.balanceOf(CREATOR);
        vm.prank(CUSTOMER);
        require(token.transfer(CREATOR, seed), "holder transfer");
        require(token.balanceOf(CUSTOMER) == held - seed && token.balanceOf(CREATOR) == beforeSeed + seed, "seed received");
    }

    function _convertCollectedAgentTokens(V1OperatingMarketFactory factory, AgentOperatingFund fund,
        IV2CreditRouter router, IV2Factory dex) private returns (uint256 amountOut)
    {
        IERC20 project = fund.project();
        IERC20 stable = fund.stable();
        bytes32 id = keccak256(abi.encode(uint256(1 ether)));
        (bool withoutPair,) = address(factory).call(abi.encodeCall(factory.bindProjectConversion, (id)));
        require(!withoutPair && address(fund.projectConverter()) == address(0));
        // Seed a disposable Agent/stable pair with assets acquired on the fork.
        V2ModelFundConverter wrappedRoute = V2ModelFundConverter(address(fund.converter()));
        vm.deal(CREATOR, 1 ether);
        vm.prank(CREATOR);
        IWrappedNativeV1(address(WBNB)).deposit{value: 1 ether}();
        vm.prank(CREATOR);
        WBNB.approve(address(wrappedRoute), 1 ether);
        (uint256 stableOut,) = wrappedRoute.quote(1 ether);
        vm.prank(CREATOR);
        wrappedRoute.convert(1 ether, stableOut, block.timestamp);
        address pair = dex.createPair(address(project), address(stable));
        vm.prank(CREATOR);
        require(project.transfer(pair, 10_000_000 ether));
        vm.prank(CREATOR);
        require(stable.transfer(pair, stableOut));
        IV2Pair(pair).mint(CREATOR);
        vm.prank(CREATOR);
        (bool creatorBound,) = address(factory).call(abi.encodeCall(factory.bindProjectConversion, (id)));
        require(!creatorBound);
        factory.bindProjectConversion(id);
        require(V2ModelFundConverter(address(fund.projectConverter())).router() == router);
        uint256 projectIn = fund.pendingProject();
        V2ModelFundConverter projectRoute = V2ModelFundConverter(address(fund.projectConverter()));
        (amountOut,) = projectRoute.quote(projectIn);
        factory.approveProjectConversion(id, projectIn, amountOut, block.timestamp);
        vm.prank(CREATOR);
        fund.convertProjectToCredits(projectIn, amountOut, block.timestamp);
        require(amountOut > 0 && fund.pendingProject() == 0);
    }

    function _verifyOperatingCollection(AgentOperatingFund fund, InfinityClPoolAdapter adapter, uint256 position,
        uint256 fromCurve) private
    {
        InfinityFeeCustody lock = fund.custody();
        require(address(lock) == adapter.custody() && POSITIONS.ownerOf(position) == address(lock));
        uint128 liquidity = POSITIONS.getPositionLiquidity(position);
        uint256 supply = fund.project().totalSupply();
        (uint256 first, uint256 second) = lock.collect(position);
        (uint256 wrappedFee, uint256 projectFee) = lock.currency0() == address(WBNB) ? (first, second) : (second, first);
        require(wrappedFee != 0 && projectFee != 0);
        require(fund.pendingWrapped() == fromCurve + wrappedFee / 5 && fund.pendingProject() == projectFee / 5);
        require(fund.project().totalSupply() == supply - V1Economics.feeShares(projectFee).platform);
        require(POSITIONS.getPositionLiquidity(position) == liquidity);
    }

    function _verifyRouterTrades(InfinityClPoolAdapter adapter, uint256 target) private {
        address project = adapter.project();
        vm.deal(TRADER, target);
        vm.prank(TRADER);
        IWrappedNativeV1(address(WBNB)).deposit{value: target / 2}();
        _approveRouter(adapter, IERC20Metadata(address(WBNB)), target / 2);
        _approveRouter(adapter, IERC20Metadata(project), V1Economics.DEX_INVENTORY);

        InfinityClPoolKey memory key = adapter.hook().poolKey();
        uint256 size = target / 1_000;
        _assertInvalidQuoteReverts(key, size);
        _wrappedRoundTrip(key, project, size / 4, target);
        _wrappedRoundTrip(key, project, size, target);
        _wrappedRoundTrip(key, project, size * 4, target);
        _nativeRoundTrip(key, project, size, target);
        require(IERC20Metadata(project).balanceOf(TRADER) == 0, "no unsold fixture inventory");
    }

    function _approveRouter(InfinityClPoolAdapter adapter, IERC20Metadata asset, uint256 amount) private {
        IInfinityClPermit2 permit2 = adapter.permit2();
        vm.prank(TRADER);
        require(asset.approve(address(permit2), amount), "Permit2 token approval");
        vm.prank(TRADER);
        permit2.approve(address(asset), address(ROUTER), uint160(amount), uint48(block.timestamp));
    }

    function _assertInvalidQuoteReverts(InfinityClPoolKey memory key, uint256 amount) private {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _wrappedSwap(key, address(WBNB), amount, V1Economics.DEX_INVENTORY);
        vm.prank(TRADER);
        (bool success,) = address(ROUTER).call(abi.encodeCall(ROUTER.execute, (hex"10", inputs, block.timestamp)));
        require(!success, "minimum output enforced");
        inputs[0] = _wrappedSwap(key, address(WBNB), amount, 1);
        vm.prank(TRADER);
        (success,) = address(ROUTER).call(abi.encodeCall(ROUTER.execute, (hex"10", inputs, block.timestamp - 1)));
        require(!success, "stale deadline rejected");
    }

    function _wrappedRoundTrip(InfinityClPoolKey memory key, address project, uint256 amount, uint256 target) private {
        bytes[] memory inputs = new bytes[](1);
        uint256 wbnbBefore = WBNB.balanceOf(TRADER);
        inputs[0] = _wrappedSwap(key, address(WBNB), amount, 1);
        vm.prank(TRADER);
        ROUTER.execute(hex"10", inputs, block.timestamp);
        uint256 tokens = IERC20Metadata(project).balanceOf(TRADER);
        require(WBNB.balanceOf(TRADER) == wbnbBefore - amount && tokens > 0, "wrapped buy");
        inputs[0] = _wrappedSwap(key, project, tokens, 1);
        vm.prank(TRADER);
        ROUTER.execute(hex"10", inputs, block.timestamp);
        _roundTripEvidence(target, false, amount, tokens, WBNB.balanceOf(TRADER) + amount - wbnbBefore);
    }

    function _nativeRoundTrip(InfinityClPoolKey memory key, address project, uint256 amount, uint256 target) private {
        bytes[] memory inputs = new bytes[](2);
        uint256 bnbBefore = TRADER.balance;
        inputs[0] = abi.encode(address(2), amount); // WRAP_ETH to the router.
        bytes[] memory steps = new bytes[](3);
        steps[0] = _swapStep(key, address(WBNB), amount, 1);
        steps[1] = abi.encode(address(WBNB), amount, false); // SETTLE with router WBNB.
        steps[2] = abi.encode(project, uint256(1));
        inputs[1] = abi.encode(hex"060b0f", steps);
        vm.prank(TRADER);
        ROUTER.execute{value: amount}(hex"0b10", inputs, block.timestamp);
        uint256 tokens = IERC20Metadata(project).balanceOf(TRADER);
        require(TRADER.balance == bnbBefore - amount && tokens > 0, "native buy");

        steps[0] = _swapStep(key, project, tokens, 1);
        steps[1] = abi.encode(project, tokens); // SETTLE_ALL from the trader.
        steps[2] = abi.encode(address(WBNB), address(2), uint256(0)); // TAKE open credit into the router.
        inputs[0] = abi.encode(hex"060c0e", steps);
        inputs[1] = abi.encode(TRADER, uint256(1)); // UNWRAP_WETH into native BNB.
        vm.prank(TRADER);
        ROUTER.execute(hex"100c", inputs, block.timestamp);
        _roundTripEvidence(target, true, amount, tokens, TRADER.balance + amount - bnbBefore);
    }

    function _wrappedSwap(InfinityClPoolKey memory key, address currencyIn, uint256 amount, uint256 minimumOut)
        private pure returns (bytes memory)
    {
        bytes[] memory steps = new bytes[](3);
        steps[0] = _swapStep(key, currencyIn, amount, minimumOut);
        steps[1] = abi.encode(currencyIn, amount);
        steps[2] = abi.encode(currencyIn == key.currency0 ? key.currency1 : key.currency0, minimumOut);
        return abi.encode(hex"060c0f", steps); // CL_SWAP_EXACT_IN_SINGLE, SETTLE_ALL, TAKE_ALL.
    }

    function _swapStep(InfinityClPoolKey memory key, address currencyIn, uint256 amount, uint256 minimumOut)
        private pure returns (bytes memory)
    {
        return abi.encode(CLExactInput(key, currencyIn == key.currency0, uint128(amount), uint128(minimumOut), ""));
    }

    function _roundTripEvidence(uint256 target, bool nativeBnb, uint256 amount, uint256 tokens, uint256 recovered) private {
        require(recovered < amount && recovered > amount * 99 / 100, "round-trip cost within 1 percent");
        emit RouterEvidence(target, nativeBnb, amount, tokens, recovered);
    }

    function _requireFork() private {
        vm.skip(block.chainid != 56);
        require(block.number == 135660387, "pin BNB fork block");
    }

    function _factory() private returns (V1Factory) {
        emit ForkDeploymentEvidence(address(WBNB).codehash, address(REGISTRY).codehash,
            address(POSITIONS.clPoolManager()).codehash, address(POSITIONS).codehash,
            address(POSITIONS.vault()).codehash, address(POSITIONS.permit2()).codehash, address(ROUTER).codehash);
        require(REGISTRY.balanceOf(CREATOR) == 1 && REGISTRY.balanceOf(TRADER) == 0, "known holder and negative control");
        return new V1Factory(WBNB, new InfinityClPoolAdapterFactory(address(WBNB), POSITIONS),
            REGISTRY, address(this), PLATFORM);
    }

    function _launchAndFill(V1Factory factory, uint256 target) private returns (V1Market market) {
        return _launchAndFill(factory, target, OPERATIONS);
    }

    function _launchAndFill(V1Factory factory, uint256 target, address operations) private returns (V1Market market) {
        market = _launchAuthorized(factory, target, operations);
        // The pre-Runwick factories retain their historical curve rules.
        (,, uint256 total) = market.quoteBuy(1 ether);
        vm.deal(TRADER, total);
        vm.prank(TRADER);
        vm.expectRevert(V1Market.MissingAgentId.selector);
        market.buy{value: total}(1 ether, total, block.timestamp);
        _buy(market, V1Economics.CURVE_INVENTORY);
        require(market.graduationReady(), "exact funded reserve");
    }

    function _launchAuthorized(V1Factory factory, uint256 target, address operations) private returns (V1Market market) {
        bytes32 id = keccak256(abi.encode(target));
        bytes32 terms = keccak256(abi.encode("Fork Agent", "FAG", METADATA, target));
        (bool ineligible,) = address(factory).call(
            abi.encodeCall(V1Factory.authorize, (id, TRADER, operations, terms, target, block.timestamp + 1))
        );
        require(!ineligible, "issuance protected by registry");
        factory.authorize(id, CREATOR, operations, terms, target, block.timestamp + 1);
        vm.prank(TRADER);
        (bool ineligibleLaunch,) =
            address(factory).call(abi.encodeCall(V1Factory.launch, (id, "Fork Agent", "FAG", METADATA, target)));
        require(!ineligibleLaunch, "launch checks registry");
        vm.prank(CREATOR);
        market = factory.launch(id, "Fork Agent", "FAG", METADATA, target);
        require(address(market.agentIdRegistry()) == address(REGISTRY) && market.graduationTargetWBNB() == target,
            "pinned market");
    }

    function _fillWithoutCredential(V1Market market) private {
        require(REGISTRY.balanceOf(CREATOR) != 0 && REGISTRY.balanceOf(CUSTOMER) == 0 && REGISTRY.balanceOf(TRADER) == 0,
            "registered issuer and ordinary traders");
        (,, uint256 total) = market.quoteBuy(V1Economics.CURVE_INVENTORY);
        vm.deal(CUSTOMER, total);
        vm.prank(CUSTOMER);
        market.buy{value: total}(V1Economics.CURVE_INVENTORY, total, block.timestamp);
        require(market.project().balanceOf(CUSTOMER) == V1Economics.CURVE_INVENTORY, "full curve fill");
        require(market.graduationReady(), "exact funded reserve");
    }

    function _buy(V1Market market, uint256 tokens) private {
        (,, uint256 total) = market.quoteBuy(tokens);
        vm.deal(CREATOR, total);
        vm.prank(CREATOR);
        market.buy{value: total}(tokens, total, block.timestamp);
    }

    function _assertUninitializedAndProtected(InfinityClPoolAdapter adapter) private {
        InfinityClPoolKey memory key = adapter.hook().poolKey();
        address manager = address(adapter.manager());
        uint160 price = adapter.hook().openingSqrtPriceX96();
        vm.prank(TRADER);
        (bool initialized,) = manager.call(abi.encodeCall(IInfinityClMigrationManager.initialize, (key, price)));
        require(!initialized, "canonical pool initialization protected");
        (bool prepared,) = address(adapter).call(abi.encodeCall(adapter.prepare, ()));
        require(!prepared, "adapter bound to market");
    }

    function _migrateAndVerify(V1Market market, InfinityClPoolAdapter adapter, uint256 target) private {
        address project = address(market.project());
        uint256 vaultWbnb = WBNB.balanceOf(address(adapter.vault()));
        uint256 firstPosition = POSITIONS.nextTokenId();
        uint256 startGas = gasleft();
        vm.prank(TRADER);
        market.migrate();
        uint256 migrationGas = startGas - gasleft();
        require(migrationGas < block.gaslimit / 2, "migration gas ceiling");
        require(market.migrated() && market.reserve() == 0 && market.migrationFunding() == address(0), "market migrated");
        require(WBNB.balanceOf(address(market)) == 0 && market.project().balanceOf(address(market)) == 0,
            "market seed balances exhausted");
        require(WBNB.balanceOf(address(adapter)) == 0 && market.project().balanceOf(address(adapter)) == 0,
            "adapter has zero residue");
        require(WBNB.balanceOf(address(adapter.vault())) == vaultWbnb + target, "vault WBNB delta");
        require(market.project().balanceOf(address(adapter.vault())) == V1Economics.DEX_INVENTORY,
            "vault project delta");
        require(WBNB.allowance(address(adapter), address(adapter.permit2())) == 0
            && V1ProjectToken(project).allowance(address(adapter), address(adapter.permit2())) == 0, "allowances revoked");
        uint256 positionCount = POSITIONS.nextTokenId() - firstPosition;
        require(positionCount >= 1 && positionCount <= 3, "wide position and at most two residuals");
        for (uint256 i; i < positionCount; ++i) {
            require(POSITIONS.ownerOf(firstPosition + i) == adapter.custody(), "permanent position custody");
            require(POSITIONS.getPositionLiquidity(firstPosition + i) > 0, "position backs inventory");
        }
        (uint160 price,,,) = adapter.manager().getSlot0(adapter.poolId());
        _verifyContinuity(project, target, price);
        (bool repeated,) = address(market).call(abi.encodeCall(V1Market.migrate, ()));
        require(!repeated, "single migration");
        emit GraduationEvidence(target, adapter.poolId(), migrationGas, price, firstPosition, positionCount);
    }

    function _verifyContinuity(address project, uint256 target, uint160 price) private pure {
        uint256 projectAmount = 1_000_000 ether;
        uint256 poolQuote = project < address(WBNB)
            ? Math.mulDiv(Math.mulDiv(projectAmount, price, Q96), price, Q96)
            : Math.mulDiv(Math.mulDiv(projectAmount, Q96, price), Q96, price);
        uint256 terminalMarginal = Math.mulDiv(projectAmount, target, V1Economics.DEX_INVENTORY);
        uint256 rounding = terminalMarginal >= poolQuote ? terminalMarginal - poolQuote : poolQuote - terminalMarginal;
        require(rounding <= 100_000, "opening price matches terminal curve marginal");
        uint256 finalCurveQuote = V1Economics.sellGross(V1Economics.CURVE_INVENTORY, projectAmount, target);
        require(poolQuote >= finalCurveQuote && poolQuote - finalCurveQuote < poolQuote / 100, "near-terminal price");
    }

    function _verifyClaimsAndOpenTransfers(V1Market market, uint256 target) private {
        V1FeeClaims claims = market.claims();
        uint256 fee = V1Economics.buyFee(target);
        V1Economics.FeeShares memory shares = V1Economics.feeShares(fee);
        require(WBNB.balanceOf(address(claims)) == fee, "fees separate from seed");
        _claim(claims, CREATOR, shares.creator);
        _claim(claims, OPERATIONS, shares.operations);
        _claim(claims, PLATFORM, shares.platform);
        require(WBNB.balanceOf(address(claims)) == 0, "all fee balances claimed");
        V1ProjectToken token = V1ProjectToken(address(market.project()));
        vm.prank(CREATOR);
        require(token.transfer(TRADER, 1 ether), "public transfer unlocked");
    }

    function _claim(V1FeeClaims claims, address account, uint256 amount) private {
        require(claims.accrued(account) == amount, "fee split");
        uint256 before = WBNB.balanceOf(account);
        vm.prank(account);
        claims.claim();
        require(WBNB.balanceOf(account) == before + amount, "exact fee payout");
    }
}
