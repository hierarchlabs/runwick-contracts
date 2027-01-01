// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20V1, IWrappedNativeV1, IAgentIdRegistryV1, V1Economics, V1FeeClaims, MockWBNB, AgentIdFixture, VmV1}
    from "./V1Economics.t.sol";
import {IV1Pool, V1Market} from "../src/V1Market.sol";

interface VmMarket is VmV1 {
    function expectRevert(bytes calldata data) external;
    function warp(uint256 timestamp) external;
}

contract TestPool is IV1Pool {
    bool public fail;
    uint256 public tokenSeeded;
    uint256 public quoteSeeded;

    function setFail(bool fail_) external {
        fail = fail_;
    }

    function prepare() external view returns (address) {
        return address(this);
    }

    function seed(address pair, uint256 projectAmount, uint256 quoteAmount) external returns (bool) {
        require(pair == address(this));
        if (fail) return false;
        tokenSeeded = projectAmount;
        quoteSeeded = quoteAmount;
        return true;
    }
}

contract V1MarketTest {
    VmMarket private constant vm = VmMarket(address(uint160(uint256(keccak256("hevm cheat code")))));
    uint256 private constant CAP = V1Economics.CURVE_INVENTORY;
    uint256 private constant TARGET = 3 ether;
    address private constant CREATOR = address(0xA11CE);
    address private constant OPERATIONS = address(0xB0B);
    address private constant PLATFORM = address(0xCAFE);

    MockWBNB private wbnb;
    MockWBNB private project;
    AgentIdFixture private registry;
    TestPool private pool;
    V1Market private market;

    function setUp() public {
        wbnb = new MockWBNB();
        project = new MockWBNB();
        registry = new AgentIdFixture();
        pool = new TestPool();
        market = new V1Market(
            IWrappedNativeV1(address(wbnb)),
            IERC20V1(address(project)),
            pool,
            IAgentIdRegistryV1(address(registry)),
            TARGET,
            CREATOR,
            OPERATIONS,
            PLATFORM
        );
        project.mint(address(market), V1Economics.INITIAL_SUPPLY);
        registry.setEligible(address(this), true);
        registry.setEligible(address(0xD00D), true);
        vm.deal(address(this), 20 ether);
    }

    receive() external payable {}

    function testNativeBuyWrapsToWBNBAndGraduatesExactTier() external {
        (uint256 principal, uint256 fee, uint256 total) = market.quoteBuy(CAP);
        require(principal == TARGET && fee == 0.0125 ether * 3, "curve quote");
        uint256 before = address(this).balance;
        market.buy{value: total}(CAP, total, block.timestamp);
        require(address(this).balance == before - total, "native spent");
        require(wbnb.balanceOf(address(market)) == TARGET, "principal reserve");
        require(wbnb.balanceOf(address(market.claims())) == fee, "fee custody");
        require(market.graduationReady(), "ready");

        market.migrate();
        require(market.migrated() && market.reserve() == 0, "migrated");
        require(pool.quoteSeeded() == TARGET && wbnb.balanceOf(address(pool)) == TARGET, "exact WBNB seed");
        require(pool.tokenSeeded() == V1Economics.DEX_INVENTORY, "fixed inventory");
        require(wbnb.balanceOf(address(market.claims())) == fee, "claims segregated");
    }

    function testBuyForRequiresBothBuyerAndRecipientAgentIds() external {
        registry.setEligible(address(0xBAD), false);
        (,, uint256 total) = market.quoteBuy(1e18);
        vm.deal(address(this), 1 ether);
        (bool recipientOk,) = address(market).call{value: total}(
            abi.encodeCall(V1Market.buyFor, (address(0xBAD), 1e18, total, block.timestamp))
        );
        require(!recipientOk, "recipient bypass");

        vm.prank(address(0xBAD));
        (bool buyerOk,) = address(market).call{value: total}(
            abi.encodeCall(V1Market.buyFor, (address(this), 1e18, total, block.timestamp))
        );
        require(!buyerOk, "buyer bypass");
    }

    function testRegistryOutageBlocksBuyButNotSellOrClaim() external {
        uint256 amount = 10_000_000e18;
        (,, uint256 total) = market.quoteBuy(amount);
        market.buy{value: total}(amount, total, block.timestamp);
        registry.setRevertReads(true);
        (,, uint256 sellProceeds) = market.quoteSell(amount);
        project.approve(address(market), amount);
        market.sellToWBNB(amount, sellProceeds, block.timestamp);
        require(wbnb.balanceOf(address(this)) == sellProceeds, "sell without id query");

        (,, total) = market.quoteBuy(amount);
        vm.expectRevert(V1Market.AgentIdRegistryUnavailable.selector);
        market.buy{value: total}(amount, total, block.timestamp);

        V1FeeClaims claims = market.claims();
        uint256 creatorFees = claims.accrued(CREATOR);
        require(creatorFees > 0, "claims remain available");
        vm.prank(CREATOR);
        claims.claim();
        require(wbnb.balanceOf(CREATOR) == creatorFees, "claim without registry read");
    }

    function testOversubscriptionRefundsNativeExcess() external {
        uint256 amount = 1_000_000e18;
        (,, uint256 total) = market.quoteBuy(amount);
        uint256 before = address(this).balance;
        market.buy{value: total + 0.05 ether}(amount, total + 0.05 ether, block.timestamp);
        require(address(this).balance == before - total, "excess refunded");
    }

    function testMigrationFailureKeepsWBNBReserveAndSellExit() external {
        (,, uint256 total) = market.quoteBuy(CAP);
        market.buy{value: total}(CAP, total, block.timestamp);
        pool.setFail(true);
        vm.expectRevert(V1Market.InvalidPool.selector);
        market.migrate();
        require(!market.migrated() && market.reserve() == TARGET, "rolled back");
        uint256 amount = CAP / 6;
        (uint256 gross,, uint256 proceeds) = market.quoteSell(amount);
        project.approve(address(market), amount);
        market.sellToWBNB(amount, proceeds, block.timestamp);
        require(market.reserve() == TARGET - gross, "sell reserve");
        require(wbnb.balanceOf(address(this)) == proceeds, "sell paid");
    }

    function testReadySellReopensCurveAndDonationCannotGraduate() external {
        (,, uint256 total) = market.quoteBuy(CAP);
        market.buy{value: total}(CAP, total, block.timestamp);
        uint256 portion = CAP / 10;
        (,, uint256 proceeds) = market.quoteSell(portion);
        project.approve(address(market), portion);
        market.sellToWBNB(portion, proceeds, block.timestamp);
        require(!market.graduationReady() && market.netSold() == CAP - portion, "ready reversed");
        wbnb.mint(address(market), TARGET);
        require(!market.graduationReady(), "donations excluded");
    }

    function testCredentialLostDoesNotPreventMarketExit() external {
        (,, uint256 total) = market.quoteBuy(2e18);
        market.buy{value: total}(2e18, total, block.timestamp);
        registry.setEligible(address(this), false);
        (,, uint256 proceeds) = market.quoteSell(2e18);
        project.approve(address(market), 2e18);
        market.sellToWBNB(2e18, proceeds, block.timestamp);
        require(wbnb.balanceOf(address(this)) == proceeds, "sold without credential");
    }

    function testNativeSellPaysBNBAndPreservesClaimSeparation() external {
        uint256 amount = 2e18;
        (,, uint256 buyTotal) = market.quoteBuy(amount);
        market.buy{value: buyTotal}(amount, buyTotal, block.timestamp);
        (uint256 gross, uint256 fee, uint256 proceeds) = market.quoteSell(amount);
        project.approve(address(market), amount);
        uint256 nativeBefore = address(this).balance;
        market.sell(amount, proceeds, block.timestamp);
        require(address(this).balance == nativeBefore + proceeds, "native proceeds");
        require(wbnb.balanceOf(address(market.claims())) == buyTotal - gross + fee, "claim vault separate");
    }

    function testNoCalendarExpiry() external {
        vm.warp(block.timestamp + 5 * 365 days);
        (,, uint256 total) = market.quoteBuy(CAP);
        market.buy{value: total}(CAP, total, block.timestamp);
        require(market.graduationReady(), "persistent");
    }

    function testFuzzReserveDeltas(uint96 rawSold, uint96 rawAmount, uint8 targetChoice) external pure {
        uint256 sold = uint256(rawSold) % CAP;
        uint256 amount = 1 + uint256(rawAmount) % (CAP - sold);
        uint256 target = targetChoice % 3 == 0 ? 1 ether : targetChoice % 3 == 1 ? 3 ether : 5 ether;
        uint256 principal = V1Economics.buyPrincipal(sold, amount, target);
        uint256 gross = V1Economics.sellGross(sold + amount, amount, target);
        require(principal == gross, "delta reconciliation");
        require(V1Economics.reserveAt(CAP, target) == target, "target exact");
    }
}
