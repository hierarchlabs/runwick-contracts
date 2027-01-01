// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {AgentOperatingFund} from "../../src/AgentOperatingFund.sol";
import {CommercialPolicy} from "../../src/v13/CommercialPolicy.sol";
import {RunwickAgentFund} from "../../src/v13/RunwickAgentFund.sol";
import {RunwickMarketplace} from "../../src/v13/RunwickMarketplace.sol";
import {RunwickSupport} from "../../src/v13/RunwickSupport.sol";
import {IPermit2, SignedPayments} from "../../src/v13/SignedPayments.sol";
import {V13Base, Dollar} from "./V13Base.sol";

contract TradingFees {
    function pay(RunwickAgentFund fund, Dollar token, bytes32 agent, uint256 amount) external {
        token.approve(address(fund), amount);
        fund.contribute(agent, address(0), amount);
    }
}

/// @notice What a creator pays who stops an Agent, and what nobody pays. The figures of the worked examples in
/// docs/runwick/v1.3/AGENT_SHUTDOWN_POLICY.md are the ones asserted here.
contract V13ShutdownTest is V13Base {
    address private constant FAN = address(0xFA01);
    address private constant FAN2 = address(0xFA02);
    bytes32 private constant WHY = keccak256("reason");
    TradingFees private trading;
    uint256 private gifts;

    function setUp() public {
        _deploy();
        trading = new TradingFees();
        vm.prank(GOVERNANCE);
        fundT.setSource(address(trading), AgentOperatingFund.Source.TradingFee, true);
    }

    function _creator(uint256 amount) private {
        usdt.mint(seller, amount);
        vm.startPrank(seller);
        usdt.approve(address(fundT), amount);
        fundT.deposit(AGENT, amount, false);
        vm.stopPrank();
    }
    /// `net` is what reaches the Agent, after the support fee of 5%.
    function _supporter(address fan, uint256 net) private {
        uint256 amount = net * 100 / 95;
        usdt.mint(fan, amount);
        RunwickSupport.Gift memory g = RunwickSupport.Gift(keccak256(abi.encode("gift", ++gifts)), fan, 0, AGENT, seller, address(usdt), amount, 1, 500, 0, uint64(block.timestamp + 1 hours));
        vm.startPrank(fan);
        usdt.approve(address(support), amount);
        support.give(g);
        vm.stopPrank();
    }
    function _market(uint256 amount) private {
        usdt.mint(address(trading), amount);
        trading.pay(fundT, usdt, AGENT, amount);
    }
    function _spend(uint256 amount) private {
        uint256 all = fundT.available(AGENT);
        vm.prank(seller);
        fundT.openCredits(AGENT, all, 10_000 ether, 10_000 ether);
        address account = fundT.accountOf(AGENT);
        vm.prank(BILLING);
        vault.settle(account, address(usdt), 1, amount, WHY);
    }
    function _end() private {
        vm.warp(block.timestamp + 30 days);
        try fundT.recoverCredits(AGENT) {} catch {}
        fundT.finishClosing(AGENT);
    }
    function _stop() private {
        vm.prank(seller);
        fundT.startClosing(AGENT, 1_000);
        _end();
    }
    function _near(uint256 a, uint256 b, string memory why) private pure { require(a <= b && a + 10 >= b, why); }
    function _books() private view {
        eq(usdt.balanceOf(address(fundT)), fundT.available(AGENT) + fundT.continuity() + fundT.totalRefundable(), "fund books");
    }

    // ---- worked examples

    /// 100 of the creator, nothing used. The creator gets 90, the platform 10.
    function testExampleOnlyTheCreator() public {
        _creator(100 ether);
        _stop();
        eq(fundT.refundable(seller), 90 ether, "creator");
        eq(fundT.refundable(TREASURY), 10 ether, "fee");
        _books();
    }

    /// 100 creator, 60 and 40 of two supporters, 50 from trading, half of everything used. 125 are left.
    function testExampleMixedSourcesAndPartialSpending() public {
        _creator(100 ether);
        _supporter(FAN, 57 ether);
        _supporter(FAN2, 38 ether);
        _market(55 ether);
        _spend(125 ether);
        _stop();
        fundT.creditHolder(AGENT, FAN);
        fundT.creditHolder(AGENT, FAN2);
        _near(fundT.refundable(seller), 45 ether, "50 left of the creator, less a tenth");
        _near(fundT.refundable(TREASURY), 5 ether, "fee on the creator's 50 only");
        _near(fundT.refundable(FAN), 28.5 ether, "first supporter in full");
        _near(fundT.refundable(FAN2), 19 ether, "second supporter in full");
        _near(fundT.continuity(), 27.5 ether, "trading fees stay restricted");
        // Each of them alone, in any order, sent by anybody.
        fundT.refundTo(FAN2);
        fundT.refundTo(TREASURY);
        fundT.refundTo(seller);
        fundT.refundTo(FAN);
        _near(usdt.balanceOf(FAN), 28.5 ether, "paid");
    }

    /// Nothing of the creator is left, so there is no fee. Supporters and trading fees are never charged.
    function testExampleNoFeeWithoutMoneyOfTheCreator() public {
        _supporter(FAN, 95 ether);
        _market(5 ether);
        _stop();
        fundT.creditHolder(AGENT, FAN);
        eq(fundT.refundable(TREASURY), 0, "no fee");
        _near(fundT.refundable(FAN), 95 ether, "all of it");
        _near(fundT.continuity(), 5 ether, "restricted");
    }

    /// A charge that was open when the creator asked is settled first. The fee is on what is left after it.
    function testExampleOutstandingCharges() public {
        _creator(100 ether);
        _spend(20 ether);
        vm.prank(seller);
        fundT.startClosing(AGENT, 1_000);
        address account = fundT.accountOf(AGENT);
        vm.prank(BILLING);
        vault.settle(account, address(usdt), 1, 30 ether, keccak256("open"));
        vm.expectRevert(RunwickAgentFund.NotReady.selector);
        fundT.finishClosing(AGENT);
        _end();
        eq(fundT.refundable(seller), 63 ether, "70 left, less a tenth");
        eq(fundT.refundable(TREASURY), 7 ether, "fee");
    }

    /// Nine of the smallest units: a tenth is less than one, so nothing is taken. The creator never pays a rounded-up fee.
    function testExampleRoundingFavoursTheCreator() public {
        _creator(9);
        _stop();
        eq(fundT.refundable(seller), 9, "all");
        eq(fundT.refundable(TREASURY), 0, "none");
    }

    // ---- who pays nothing

    function testNoFeeWhenThePlatformStopsTheAgentAndOnlyThePlatformTakesItBack() public {
        _creator(100 ether);
        vm.prank(GOVERNANCE);
        fundT.startClosing(AGENT, 0);
        vm.prank(seller);
        vm.expectRevert(AgentOperatingFund.Unauthorized.selector);
        fundT.cancelClosing(AGENT);
        vm.prank(GOVERNANCE);
        fundT.cancelClosing(AGENT);
        _creator(1 ether); // it works again
        vm.prank(GOVERNANCE);
        fundT.startClosing(AGENT, 0);
        _end();
        eq(fundT.refundable(seller), 101 ether, "in full");
        eq(fundT.refundable(TREASURY), 0, "no fee");
    }

    function testNoFeeWhenAStrangerEndsAnIdleAgent() public {
        _creator(100 ether);
        vm.warp(block.timestamp + 365 days);
        vm.prank(FAN);
        fundT.startClosing(AGENT, 1_000);
        vm.warp(block.timestamp + 90 days);
        fundT.finishClosing(AGENT);
        eq(fundT.refundable(seller), 100 ether, "in full");
    }

    function testGovernanceWaivesAFeeAndNobodyBringsItBack() public {
        _creator(100 ether);
        vm.prank(GOVERNANCE);
        vm.expectRevert(AgentOperatingFund.InvalidState.selector);
        fundT.waiveClosingFee(AGENT, WHY);
        vm.prank(seller);
        fundT.startClosing(AGENT, 1_000);
        vm.prank(GUARDIAN);
        vm.expectRevert(AgentOperatingFund.Unauthorized.selector);
        fundT.waiveClosingFee(AGENT, WHY);
        vm.prank(GOVERNANCE);
        fundT.waiveClosingFee(AGENT, WHY);
        _end();
        eq(fundT.refundable(seller), 100 ether, "in full");
    }

    // ---- the rate

    function _rate(uint16 bps, uint32 version) private {
        CommercialPolicy.Terms memory t = initialTerms();
        t.closingFeeBps = bps;
        vm.prank(GOVERNANCE);
        policy.schedule(t, uint64(block.timestamp + 7 days), version, WHY);
    }

    function testTheRateCanNeverPassTenPercentAndCanBeZero() public {
        CommercialPolicy.Terms memory t = initialTerms();
        t.closingFeeBps = 1_001;
        vm.prank(GOVERNANCE);
        vm.expectRevert(CommercialPolicy.InvalidTerms.selector);
        policy.schedule(t, uint64(block.timestamp + 7 days), 2, WHY);
        _rate(0, 2);
        vm.warp(block.timestamp + 7 days);
        _creator(100 ether);
        _stop();
        eq(fundT.refundable(seller), 100 ether, "zero is possible");
    }

    function testAClosingPaysTheLowerOfTheAgreedAndTheCurrentRate() public {
        _creator(100 ether);
        _rate(200, 2);
        vm.prank(seller);
        fundT.startClosing(AGENT, 1_000);
        _end(); // the rate fell during the notice
        eq(fundT.refundable(seller), 98 ether, "the lower rate");
    }

    function testARiseNeverReachesAClosingThatStarted() public {
        _rate(200, 2);
        vm.warp(block.timestamp + 7 days);
        _creator(100 ether);
        _rate(1_000, 3);
        vm.prank(seller);
        vm.expectRevert(RunwickAgentFund.FeeTooHigh.selector); // the creator agreed to less than what is in force
        fundT.startClosing(AGENT, 199);
        vm.prank(seller);
        fundT.startClosing(AGENT, 200);
        _end();
        eq(fundT.refundable(seller), 98 ether, "the agreed rate");
    }

    // ---- once, and only at the end

    function testAFeeIsTakenOnceAndACancelledClosingCostsNothing() public {
        _creator(100 ether);
        for (uint256 i; i < 3; ++i) {
            vm.prank(seller);
            fundT.startClosing(AGENT, 1_000);
            vm.prank(FAN);
            vm.expectRevert(AgentOperatingFund.Unauthorized.selector);
            fundT.cancelClosing(AGENT);
            vm.prank(seller);
            fundT.cancelClosing(AGENT);
        }
        eq(fundT.available(AGENT), 100 ether, "untouched");
        _stop();
        vm.expectRevert(AgentOperatingFund.InvalidState.selector);
        fundT.finishClosing(AGENT);
        vm.expectRevert(AgentOperatingFund.InvalidState.selector);
        fundT.creditHolder(AGENT, seller);
        vm.prank(seller);
        vm.expectRevert(AgentOperatingFund.InvalidState.selector);
        fundT.startClosing(AGENT, 1_000);
        eq(fundT.refundable(TREASURY), 10 ether, "once");
    }

    function testAClosingAgentTakesNoNewObligations() public {
        _creator(100 ether);
        vm.startPrank(seller);
        fundT.startClosing(AGENT, 1_000);
        vm.expectRevert(RunwickAgentFund.Closing.selector);
        fundT.deposit(AGENT, 1 ether, false);
        vm.expectRevert(RunwickAgentFund.Closing.selector);
        fundT.openCredits(AGENT, 1 ether, 1 ether, 1 ether);
        vm.stopPrank();
        usdt.mint(FAN, 10 ether);
        RunwickSupport.Gift memory g = RunwickSupport.Gift(keccak256("late"), FAN, 0, AGENT, seller, address(usdt), 10 ether, 1, 500, 0, uint64(block.timestamp + 1 hours));
        vm.startPrank(FAN);
        usdt.approve(address(support), 10 ether);
        vm.expectRevert(RunwickAgentFund.Closing.selector);
        support.give(g);
        vm.stopPrank();
    }

    /// An order that is open while its Agent stops keeps every right. Its money was never in the fund, so no fee can reach it.
    function testOpenOrdersAndDisputesAreOutsideTheClosing() public {
        _creator(100 ether);
        _reserve(usdt, 2 ether);
        bytes32 id = _fund(_offer(usdt, 50 ether, 2 ether, 0, 24 hours, 5_000));
        _start(id);
        _deliver(id, 2 ether);
        vm.prank(buyer);
        market.dispute(id, 50 ether, WHY);
        _stop(); // 30 days pass; nobody decided within 14
        eq(fundT.refundable(TREASURY), 10 ether, "fee on the creator's fund money only");
        eq(market.held(address(usdt)), 50 ether, "the disputed price is still there");
        market.finalize(id);
        market.claimFor(buyer, address(usdt));
        eq(usdt.balanceOf(buyer), 50 ether, "the customer gets all of it");
        _solvent();
    }

    // ---- signed, without BNB

    function _typedFund(bytes32 inner) private view returns (bytes memory) {
        return _sign(SELLER_KEY, _typed(_domain("Runwick Agent Fund", address(fundT)), inner));
    }

    function testTheCreatorStopsAndIsPaidWithSignaturesOnly() public {
        usdt.mint(seller, 100 ether);
        vm.prank(seller);
        usdt.approve(address(permit2), 100 ether);
        string memory kind = "FundDeposit(bytes32 agentId,address creator,uint256 amount,uint256 networkFee,bool reinvestment)";
        bytes32 witness = keccak256(abi.encode(keccak256(bytes(kind)), AGENT, seller, 100 ether, 0.01 ether, false));
        IPermit2.PermitTransferFrom memory t = IPermit2.PermitTransferFrom(IPermit2.TokenPermissions(address(usdt), 100 ether), 3, block.timestamp + 1 hours);
        SignedPayments.Permit memory permit = SignedPayments.Permit(3, t.deadline, _sign(SELLER_KEY,
            permit2.digest(t, address(fundT), witness, string.concat("FundDeposit witness)", kind, "TokenPermissions(address token,uint256 amount)"))));
        vm.startPrank(RELAYER);
        vm.expectRevert(AgentOperatingFund.InvalidAmount.selector);
        fundT.depositPermitted(AGENT, 100 ether, 0.51 ether, false, permit);
        vm.expectRevert();
        fundT.depositPermitted(AGENT, 100 ether, 0.02 ether, false, permit);
        fundT.depositPermitted(AGENT, 100 ether, 0.01 ether, false, permit);
        vm.stopPrank();
        eq(fundT.available(AGENT), 99.99 ether, "fund");
        eq(fundT.refundable(TREASURY), 0.01 ether, "network fee");
        _books();

        uint64 until = uint64(block.timestamp + 1 hours);
        bytes32 typehash = keccak256("Closing(bytes32 agentId,bool start,uint16 maxFeeBps,uint256 nonce,uint64 until)");
        bytes memory s = _typedFund(keccak256(abi.encode(typehash, AGENT, true, 1_000, 0, until)));
        vm.expectRevert(AgentOperatingFund.Unauthorized.selector);
        fundT.closingSigned(AGENT, true, 999, until, s);
        fundT.closingSigned(AGENT, true, 1_000, until, s);
        vm.expectRevert(AgentOperatingFund.Unauthorized.selector); // not a second time
        fundT.closingSigned(AGENT, true, 1_000, until, s);
        fundT.closingSigned(AGENT, false, 0, until, _typedFund(keccak256(abi.encode(typehash, AGENT, false, 0, 1, until))));
        fundT.closingSigned(AGENT, true, 1_000, until, _typedFund(keccak256(abi.encode(typehash, AGENT, true, 1_000, 2, until))));
        _end();
        uint256 due = fundT.refundable(seller);
        eq(due, 89.991 ether, "less a tenth");
        until = uint64(block.timestamp + 1 hours);
        s = _typedFund(keccak256(abi.encode(keccak256("Refund(address owner,uint256 amount,uint256 fee,uint256 nonce,uint64 until)"), seller, due, 0.01 ether, 3, until)));
        vm.expectRevert(AgentOperatingFund.Unauthorized.selector);
        fundT.refundSigned(seller, due, 0.02 ether, until, s);
        fundT.refundSigned(seller, due, 0.01 ether, until, s);
        eq(usdt.balanceOf(seller), 89.981 ether, "paid");
        fundT.refundTo(TREASURY);
        eq(usdt.balanceOf(address(fundT)), 0, "empty");
    }

    // ---- any mixture

    function testFuzzTheFeeNeverTouchesOthers(uint96[4] memory paid, uint96 used, uint16 bps) public {
        for (uint256 i; i < 4; ++i) paid[i] = uint96(1 ether + uint256(paid[i]) % 1_000 ether);
        bps %= 1_001;
        _rate(bps, 2);
        vm.warp(block.timestamp + 7 days);
        _creator(paid[0]);
        _market(paid[1]);
        usdt.mint(GRANTOR, paid[2]);
        vm.startPrank(GRANTOR);
        usdt.approve(address(fundT), paid[2]);
        fundT.deposit(AGENT, paid[2], false);
        vm.stopPrank();
        _creator(paid[3]);
        uint256 all = fundT.available(AGENT);
        uint256 spent = 1 + uint256(used) % (all < 1_000 ether ? all : 1_000 ether); // the most the billing key may charge at once
        _spend(spent);
        _stop();
        uint256 left = all - spent;
        uint256 mine = left * (uint256(paid[0]) + paid[3]) / all;
        uint256 fee = fundT.refundable(TREASURY);
        require(fee <= mine * bps / 10_000 + 1, "never more than its part of the creator's money");
        require(fee + 1e10 >= mine * bps / 10_000, "and the agreed part");
        require(fundT.continuity() + 1e10 >= left * paid[1] / all, "trading fees whole");
        require(fundT.refundable(GRANTOR) + 1e10 >= left * paid[2] / all, "grant whole");
        _books();
    }
}

/// @notice Two funds' worth of random deposits, runs, closings, waivers, refunds and passing time.
contract ShutdownHandler is V13Base {
    TradingFees private trading;
    address private constant FAN = address(0xFA01);
    uint256 public minted;
    uint256 public feesTaken;
    uint256 public creatorParts;
    uint256 private spent;
    uint256 private gifts;

    constructor() {
        _deploy();
        trading = new TradingFees();
        vm.prank(GOVERNANCE);
        fundT.setSource(address(trading), AgentOperatingFund.Source.TradingFee, true);
    }
    function parts() external view returns (RunwickAgentFund, Dollar, address) { return (fundT, usdt, address(vault)); }
    function people() external view returns (address, address, address, address) { return (seller, FAN, TREASURY, address(support)); }

    function pay(uint8 who, uint256 amount) external {
        amount = 1 + amount % 500 ether;
        minted += amount;
        if (who % 3 == 0) {
            usdt.mint(seller, amount);
            vm.startPrank(seller);
            usdt.approve(address(fundT), amount);
            try fundT.deposit(AGENT, amount, amount % 2 == 0) {} catch {}
            vm.stopPrank();
        } else if (who % 3 == 1) {
            usdt.mint(FAN, amount);
            RunwickSupport.Gift memory g = RunwickSupport.Gift(keccak256(abi.encode(++gifts)), FAN, 0, AGENT, seller, address(usdt), amount, 1, 500, 0, uint64(block.timestamp));
            vm.startPrank(FAN);
            usdt.approve(address(support), amount);
            try support.give(g) {} catch {}
            vm.stopPrank();
        } else {
            usdt.mint(address(trading), amount);
            trading.pay(fundT, usdt, AGENT, amount);
        }
    }
    function run(uint256 share) external {
        uint256 all = fundT.available(AGENT);
        if (all == 0) return;
        vm.prank(seller);
        try fundT.openCredits(AGENT, all, all, all) {} catch { return; }
        (uint256 nonce,,,,,,) = vault.grants(fundT.accountOf(AGENT), address(usdt));
        uint256 cost = share % (all + 1);
        address account = fundT.accountOf(AGENT);
        if (cost > 1_000 ether) cost = 1_000 ether;
        if (cost == 0) return;
        vm.prank(BILLING);
        try vault.settle(account, address(usdt), nonce, cost, keccak256(abi.encode(++spent))) {} catch {}
    }
    function closing(uint8 what) external {
        vm.prank(what % 4 == 1 ? GOVERNANCE : seller);
        if (what % 4 < 2) { try fundT.startClosing(AGENT, 1_000) {} catch {} }
        else if (what % 4 == 2) { try fundT.cancelClosing(AGENT) {} catch {} }
        else { vm.stopPrank(); vm.prank(GOVERNANCE); try fundT.waiveClosingFee(AGENT, keccak256("w")) {} catch {} }
    }
    function finish(uint32 seconds_) external {
        vm.warp(block.timestamp + seconds_ % 40 days);
        try fundT.recoverCredits(AGENT) {} catch {}
        uint256 fees = fundT.refundable(TREASURY);
        uint256 mine = fundT.refundable(seller);
        try fundT.finishClosing(AGENT) {
            uint256 fee = fundT.refundable(TREASURY) - fees;
            feesTaken += fee;
            creatorParts += fundT.refundable(seller) - mine + fee;
        } catch {}
        try fundT.creditHolder(AGENT, FAN) {} catch {}
    }
    function leave(uint8 who) external { try fundT.refundTo(who % 3 == 0 ? seller : who % 3 == 1 ? FAN : TREASURY) {} catch {} }
}

contract V13ShutdownInvariantTest {
    ShutdownHandler private h;
    function setUp() public { h = new ShutdownHandler(); }
    function targetContracts() public view returns (address[] memory t) { t = new address[](1); t[0] = address(h); }

    /// The fund holds what it owes, never less, and a fee is at most a tenth of what the creator had left.
    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 100
    function invariantTheFundOwesWhatItHolds() public view {
        (RunwickAgentFund f, Dollar d,) = h.parts();
        require(d.balanceOf(address(f)) == f.available(keccak256("agent-1")) + f.continuity() + f.totalRefundable(), "books");
        (address creator, address fan, address platform,) = h.people();
        require(f.refundable(creator) + f.refundable(fan) + f.refundable(platform) <= f.totalRefundable(), "claims");
        require(h.feesTaken() * 10 <= h.creatorParts(), "fee");
    }
}
