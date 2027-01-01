// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IV1PoolFactory, V1Factory, V1ProjectToken} from "../src/V1Factory.sol";
import {V1Economics} from "../src/V1Economics.sol";
import {FounderModuleRegistry} from "../src/FounderModuleRegistry.sol";
import {IV1Pool, V1Market} from "../src/V1Market.sol";
import {MockWBNB, AgentIdFixture, VmV1} from "./V1Economics.t.sol";
import {TestPool} from "./V1Market.t.sol";

contract StableFixture is MockWBNB {}

interface VmFactory is VmV1 {
    function expectRevert(bytes4 selector) external;
    function warp(uint256 timestamp) external;
}

contract PoolFactoryFixture is IV1PoolFactory {
    function create(address, address, uint256) external returns (IV1Pool) {
        return new TestPool();
    }
}

contract V1FactoryTest {
    VmFactory private constant vm = VmFactory(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant OTHER = address(0xBEEF);
    bytes32 private constant AGENT = keccak256("agent");
    bytes32 private constant METADATA = keccak256("verified agent");
    MockWBNB private wbnb;
    AgentIdFixture private registry;
    V1Factory private factory;

    receive() external payable {}

    function setUp() public {
        wbnb = new MockWBNB();
        registry = new AgentIdFixture();
        factory = new V1Factory(
            IERC20Metadata(address(wbnb)),
            new PoolFactoryFixture(),
            registry,
            address(this),
            address(0xCAFE)
        );
        registry.setEligible(address(this), true);
    }

    function testApprovedLaunchPinsTargetAndAgentCredential() external {
        uint256 target = 3 ether;
        bytes32 digest = keccak256(abi.encode("Research Agent", "RAS", METADATA, target));
        factory.authorize(AGENT, address(this), address(0xB0B), digest, target, block.timestamp + 1 hours);
        V1Market market = factory.launch(AGENT, "Research Agent", "RAS", METADATA, target);
        require(market.graduationTargetWBNB() == target, "target pinned");
        require(address(factory.markets(AGENT)) == address(market), "market registered");
        V1ProjectToken token = V1ProjectToken(address(market.project()));
        require(token.totalSupply() == V1Economics.INITIAL_SUPPLY, "supply");
        vm.deal(address(this), 1 ether);
        (,, uint256 total) = market.quoteBuy(2e18);
        market.buy{value: total}(2e18, total, block.timestamp);
        vm.expectRevert(V1ProjectToken.CurveOnly.selector);
        token.transfer(address(market), 1);
        vm.expectRevert(V1ProjectToken.CurveOnly.selector);
        token.transfer(OTHER, 1);
    }

    function testReplacementKeepsExistingAgentUniquenessAndCurveExit() external {
        FounderModuleRegistry releases = new FounderModuleRegistry(address(this), OTHER);
        bytes32 lane = releases.LAUNCHPAD();
        factory.bindModuleRegistry(releases);
        releases.schedule(lane, address(factory), address(factory).codehash);
        vm.warp(block.timestamp + 7 days);
        releases.activate(lane);
        uint256 target = 3 ether;
        bytes32 digest = keccak256(abi.encode("Research Agent", "RAS", METADATA, target));
        factory.authorize(AGENT, address(this), address(0xB0B), digest, target, block.timestamp + 1 hours);
        V1Market market = factory.launch(AGENT, "Research Agent", "RAS", METADATA, target);
        require(releases.agentFactory(AGENT) == address(factory));

        V1Factory next = new V1Factory(
            IERC20Metadata(address(wbnb)), new PoolFactoryFixture(), registry, address(this), address(0xCAFE)
        );
        next.bindModuleRegistry(releases);
        releases.schedule(lane, address(next), address(next).codehash);
        vm.warp(block.timestamp + 7 days);
        releases.activate(lane);
        vm.expectRevert(V1Factory.AlreadyLaunched.selector);
        next.authorize(AGENT, address(this), address(0xB0B), digest, target, block.timestamp + 1 hours);
        vm.expectRevert(V1Factory.UnauthorizedLaunch.selector);
        factory.authorize(keccak256("another-agent"), address(this), address(0xB0B), digest, target, block.timestamp + 1 hours);
        require(address(factory.markets(AGENT)) == address(market));
        vm.deal(address(this), 1 ether);
        (,, uint256 total) = market.quoteBuy(2e18);
        market.buy{value: total}(2e18, total, block.timestamp);
        V1ProjectToken(address(market.project())).approve(address(market), 2e18);
        market.sell(2e18, 0, block.timestamp);
        require(V1ProjectToken(address(market.project())).balanceOf(address(this)) == 0);
    }

    function testInvalidTargetOrChangedTermsRejected() external {
        bytes32 digest = keccak256(abi.encode("Research Agent", "RAS", METADATA, 3 ether));
        vm.expectRevert(V1Factory.InvalidConfiguration.selector);
        factory.authorize(AGENT, address(this), address(0xB0B), digest, 2 ether, block.timestamp + 1 hours);
        factory.authorize(AGENT, address(this), address(0xB0B), digest, 3 ether, block.timestamp + 1 hours);
        vm.expectRevert(V1Factory.UnauthorizedLaunch.selector);
        factory.launch(AGENT, "Research Agent", "RAS", METADATA, 5 ether);
    }

    function testCreatorCanSelectEachApprovedTierBeforeIssuance() external {
        uint256[3] memory targets = [uint256(1 ether), uint256(3 ether), uint256(5 ether)];
        for (uint256 i; i < targets.length; ++i) {
            bytes32 agentId = keccak256(abi.encode("tier-agent", i));
            uint256 target = targets[i];
            string memory name = "Tier Agent";
            string memory symbol = i == 0 ? "T1" : i == 1 ? "T3" : "T5";
            bytes32 digest = keccak256(abi.encode(name, symbol, METADATA, target));
            factory.authorize(agentId, address(this), address(0xB0B), digest, target, block.timestamp + 1 hours);
            V1Market market = factory.launch(agentId, name, symbol, METADATA, target);
            require(market.graduationTargetWBNB() == target, "immutable tier");
        }
    }

    function testNonAgentCannotAuthorizeOrLaunch() external {
        vm.prank(OTHER);
        vm.expectRevert(V1Factory.UnauthorizedLaunch.selector);
        factory.authorize(AGENT, OTHER, OTHER, METADATA, 3 ether, block.timestamp + 1 hours);
        bytes32 digest = keccak256(abi.encode("Research Agent", "RAS", METADATA, 3 ether));
        factory.authorize(AGENT, address(this), address(0xB0B), digest, 3 ether, block.timestamp + 1 hours);
        registry.setEligible(address(this), false);
        vm.expectRevert(V1Factory.MissingAgentId.selector);
        factory.launch(AGENT, "Research Agent", "RAS", METADATA, 3 ether);
    }

    function testCreatorSelfPurchaseEligibilityIsSeparateFromLaunchApproval() external {
        bytes32 digest = keccak256(abi.encode("Research Agent", "RAS", METADATA, 1 ether));
        factory.authorize(AGENT, address(this), address(0xB0B), digest, 1 ether, block.timestamp + 1 hours);
        V1Market market = factory.launch(AGENT, "Research Agent", "RAS", METADATA, 1 ether);
        require(market.graduationTargetWBNB() == 1 ether, "light target");
        registry.setEligible(address(this), false);
        vm.deal(address(this), 1 ether);
        (,, uint256 total) = market.quoteBuy(1e18);
        vm.expectRevert(V1Market.MissingAgentId.selector);
        market.buy{value: total}(1e18, total, block.timestamp);
    }

    function testPlatformBindingDoesNotUseAgentCurveTerms() external {
        bytes32 digest = keccak256("parameterized-zero-fixture");
        address token = address(new MockWBNB());
        address publicMarket = address(new TestPool());
        factory.bindPlatformMarket(token, publicMarket, digest);
        require(factory.platformToken() == token, "token");
        require(factory.platformMarket() == publicMarket, "market");
        require(factory.platformProfileDigest() == digest, "profile");
        vm.expectRevert(V1Factory.AlreadyLaunched.selector);
        factory.bindPlatformMarket(token, publicMarket, digest);
    }

    /// The authorizer approves single launches. What holds for every later market belongs to governance.
    function testLastingDecisionsBelongToGovernanceOnceARegistryIsBound() external {
        bytes32 digest = keccak256("platform profile");
        address token = address(new MockWBNB());
        address publicMarket = address(new TestPool());
        factory.bindModuleRegistry(new FounderModuleRegistry(OTHER, address(0xD00D)));
        vm.expectRevert(V1Factory.UnauthorizedLaunch.selector);
        factory.bindPlatformMarket(token, publicMarket, digest);
        vm.prank(OTHER);
        factory.bindPlatformMarket(token, publicMarket, digest);
        require(factory.platformMarket() == publicMarket);
    }
}
