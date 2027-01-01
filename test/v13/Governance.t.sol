// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {CommercialPolicy} from "../../src/v13/CommercialPolicy.sol";
import {OperationalAuthority} from "../../src/v13/OperationalAuthority.sol";
import {RunwickAgentFund} from "../../src/v13/RunwickAgentFund.sol";
import {RunwickSupport} from "../../src/v13/RunwickSupport.sol";
import {AgentOperatingFund} from "../../src/AgentOperatingFund.sol";
import {ModelCreditVault} from "../../src/ModelCreditVault.sol";
import {IPermit2, SignedPayments} from "../../src/v13/SignedPayments.sol";
import {V13Base, Dollar} from "./V13Base.sol";

contract GovernanceV13Test is V13Base {
    bytes32 private constant WHY = keccak256("notice");
    bytes32 private constant BILL = keccak256("runwick.billing");
    address private constant FAN = address(0xFA);

    function setUp() public { _deploy(); }

    // ---- CommercialPolicy

    function testPolicyKeepsNoticeOrderAndBounds() public {
        CommercialPolicy.Terms memory t = initialTerms();
        vm.prank(GUARDIAN);
        vm.expectRevert(CommercialPolicy.Unauthorized.selector);
        policy.schedule(t, uint64(block.timestamp + 7 days), 2, WHY);
        vm.startPrank(GOVERNANCE);
        vm.expectRevert(CommercialPolicy.InvalidTerms.selector);
        policy.schedule(t, uint64(block.timestamp + 7 days - 1), 2, WHY);
        t.tipFeeBps = 1_000;
        policy.schedule(t, uint64(block.timestamp + 7 days), 2, WHY);
        vm.expectRevert(CommercialPolicy.InvalidState.selector); // the same request again
        policy.schedule(t, uint64(block.timestamp + 7 days), 2, WHY);
        vm.expectRevert(CommercialPolicy.InvalidTerms.selector); // not before a version already announced
        policy.schedule(t, uint64(block.timestamp + 7 days), 3, WHY);
        (uint32 version,) = policy.current();
        eq(version, 1, "not yet");
        vm.warp(block.timestamp + 7 days);
        (version,) = policy.current();
        eq(version, 2, "in force");
        vm.expectRevert(CommercialPolicy.InvalidState.selector);
        policy.cancel(2);
        policy.schedule(t, uint64(block.timestamp + 8 days), 3, WHY);
        policy.cancel(3);
        vm.warp(block.timestamp + 9 days);
        (version,) = policy.current();
        eq(version, 2, "cancelled versions never start");
        vm.stopPrank();
    }

    function testFuzzNoVersionLeavesItsBounds(uint16[8] memory b, uint128 minimum) public {
        CommercialPolicy.Terms memory t = CommercialPolicy.Terms(b[0] % 3_000, b[1] % 1_200, b[2] % 1_200, b[3] % 250, b[4] % 250, 4_500 + b[5] % 2_000,
            800 + b[6] % 2_000, b[7] % 5_000, minimum % 120 ether, uint16(minimum % 1_200));
        if (b[7] % 2 == 0 && uint256(t.creatorBps) + t.operationsBps <= 10_000) t.platformBps = 10_000 - t.creatorBps - t.operationsBps;
        bool fine = t.marketplaceFeeBps <= 2_500 && t.supportFeeBps <= 1_000 && t.tipFeeBps <= 1_000 && t.buyFeeBps <= 200 && t.sellFeeBps <= 200
            && t.creatorBps >= 5_000 && t.operationsBps >= 1_000 && t.platformBps <= 4_000
            && uint256(t.creatorBps) + t.operationsBps + t.platformBps == 10_000 && t.minimumOrder >= 0.1 ether && t.minimumOrder <= 100 ether && t.closingFeeBps <= 1_000;
        vm.prank(GOVERNANCE);
        if (!fine) vm.expectRevert(CommercialPolicy.InvalidTerms.selector);
        policy.schedule(t, uint64(block.timestamp + 7 days), 2, WHY);
    }

    // ---- OperationalAuthority

    function testRotationNeedsTimeProofAndGovernance() public {
        uint256 key = 0x77;
        address next = vm.addr(key);
        bytes memory proof = _sign(key, authority.hashAcceptance(BILL, next, 2));
        vm.prank(GUARDIAN);
        vm.expectRevert(OperationalAuthority.Unauthorized.selector);
        authority.proposeRotation(BILL, next);
        vm.prank(GOVERNANCE);
        authority.proposeRotation(BILL, next);
        vm.expectRevert(OperationalAuthority.NotReady.selector);
        authority.completeRotation(BILL, proof);
        vm.prank(GUARDIAN);
        authority.suspend(BILL);
        vm.warp(block.timestamp + 1 days);
        bytes memory foreign = _sign(0x78, authority.hashAcceptance(BILL, next, 2));
        vm.expectRevert(OperationalAuthority.Unauthorized.selector);
        authority.completeRotation(BILL, foreign);
        authority.completeRotation(BILL, proof);
        (address account, uint32 epoch, bool active) = authority.signerOf(BILL);
        require(account == next && epoch == 2 && !active, "still suspended");
        vm.prank(GUARDIAN);
        vm.expectRevert(OperationalAuthority.Unauthorized.selector);
        authority.resume(BILL);
        vm.prank(GOVERNANCE);
        authority.resume(BILL);
        vm.expectRevert(OperationalAuthority.Unauthorized.selector);
        authority.check(BILL, BILLING);
        authority.check(BILL, next);
        vm.expectRevert(OperationalAuthority.InvalidRequest.selector);
        authority.completeRotation(BILL, proof);
    }

    function testLimitsFallAtOnceAndRiseSlowly() public {
        OperationalAuthority.Limits memory more = OperationalAuthority.Limits(2_000 ether, 9_000 ether);
        OperationalAuthority.Limits memory less = OperationalAuthority.Limits(10 ether, 20 ether);
        vm.prank(GUARDIAN);
        vm.expectRevert(OperationalAuthority.InvalidRequest.selector);
        authority.lowerLimits(BILL, more);
        vm.prank(GOVERNANCE);
        authority.proposeRaise(BILL, more);
        vm.warp(block.timestamp + 7 days - 1);
        vm.prank(GOVERNANCE);
        vm.expectRevert(OperationalAuthority.NotReady.selector);
        authority.completeRaise(BILL);
        vm.prank(GUARDIAN);
        authority.lowerLimits(BILL, less); // also drops the raise
        vm.warp(block.timestamp + 1);
        vm.prank(GOVERNANCE);
        vm.expectRevert(OperationalAuthority.InvalidRequest.selector);
        authority.completeRaise(BILL);
        eq(authority.limitsOf(BILL).perDay, 20 ether, "lowered");
        vm.expectRevert(OperationalAuthority.Unauthorized.selector); // nobody else uses up a limit
        authority.consume(BILL, BILLING, 1);
    }

    // ---- balances

    function _balance(uint256 amount, uint256 cap) private {
        usdt.mint(buyer, amount);
        vm.startPrank(buyer);
        usdt.approve(address(vault), amount);
        vault.deposit(address(usdt), amount);
        vault.open(address(usdt), SCOPE, cap, cap, cap);
        vm.stopPrank();
    }

    function testBalancesSurviveAReplacedBillingKey() public {
        _balance(10 ether, 4 ether);
        vm.prank(BILLING);
        vault.settle(buyer, address(usdt), 1, 1 ether, WHY);
        vm.prank(GUARDIAN);
        authority.suspend(BILL);
        vm.prank(BILLING);
        vm.expectRevert(OperationalAuthority.Suspended.selector);
        vault.settle(buyer, address(usdt), 1, 2 ether, WHY);
        // The owner needs no key of Runwick to leave.
        vm.startPrank(buyer);
        vault.withdraw(address(usdt), 6 ether);
        vault.revoke(address(usdt));
        vm.stopPrank();
        vm.warp(block.timestamp + 48 hours);
        vault.close(buyer, address(usdt));
        vm.prank(buyer);
        vault.withdraw(address(usdt), 3 ether);
        eq(usdt.balanceOf(buyer), 9 ether, "all but the one charge");
    }

    function testBillingCannotPassItsDay() public {
        _balance(6_000 ether, 6_000 ether);
        vm.startPrank(BILLING);
        for (uint256 i = 1; i < 6; ++i) vault.settle(buyer, address(usdt), 1, i * 1_000 ether, WHY);
        vm.expectRevert(OperationalAuthority.LimitReached.selector);
        vault.settle(buyer, address(usdt), 1, 5_001 ether, WHY);
        vm.warp(block.timestamp + 1 days);
        vault.settle(buyer, address(usdt), 1, 5_001 ether, WHY);
        vm.stopPrank();
    }

    // ---- support and tips

    uint256 private gifts;
    /// Every gift has an id of its own, as in the application. Two gifts of the same size are two gifts, not a repetition.
    function _gift(uint8 kind, uint256 amount, address giver) private returns (RunwickSupport.Gift memory) {
        return RunwickSupport.Gift(keccak256(abi.encode(++gifts)), giver, kind, AGENT, seller, address(usdt), amount, 1, 500, 0, uint64(block.timestamp + 1 hours));
    }
    function _give(uint8 kind, uint256 amount) private {
        usdt.mint(FAN, amount);
        vm.startPrank(FAN);
        usdt.approve(address(support), amount);
        support.give(_gift(kind, amount, FAN));
        vm.stopPrank();
    }

    /// CI #103: two equal gifts of one supporter. Both count when their ids differ; the same id never counts twice.
    function testEqualGiftsAreTwoGiftsAndARepeatedIdIsRefused() public {
        uint256 amount = 1 ether + 1;
        _give(0, amount);
        _give(0, amount);
        uint256 each = amount - amount / 20;
        eq(fundT.available(AGENT), 2 * each, "both gifts");
        RunwickSupport.Gift memory g = _gift(0, amount, FAN);
        usdt.mint(FAN, 2 * g.amount);
        vm.startPrank(FAN);
        usdt.approve(address(support), 2 * g.amount);
        support.give(g);
        vm.expectRevert(RunwickSupport.InvalidGift.selector);
        support.give(g);
        vm.stopPrank();
        eq(fundT.available(AGENT), 3 * each, "the repeated gift moved nothing");
        eq(usdt.balanceOf(FAN), g.amount, "and cost nothing");
    }
    /// The amounts of the failing run, kept as a fixed case.
    function testWhatIsLeftReturnsWithTwoEqualGifts() public {
        testFuzzWhatIsLeftReturnsToItsOwners([uint96(13), 1, 0xaa3b4dee467c3da1, 1], [uint96(0x9aee4a2470072e9f4f2c), 0, 1]);
    }

    function testSupportAndTipTakeFivePercent() public {
        _give(0, 100 ether);
        eq(fundT.available(AGENT), 95 ether, "restricted fund");
        eq(fundT.contributed(AGENT, AgentOperatingFund.Source.Sponsorship), 95 ether, "source");
        eq(support.claimable(TREASURY, address(usdt)), 5 ether, "fee");
        _give(1, 100 ether);
        eq(support.claimable(seller, address(usdt)), 95 ether, "creator can withdraw");
        eq(fundT.available(AGENT), 95 ether, "a tip never reaches the fund");
        support.claimFor(seller, address(usdt));
        eq(usdt.balanceOf(seller), 95 ether, "withdrawn by a stranger, to the creator");
        _solvent();
    }

    /// The strongest stop there is: all six keys suspended, every payment paused, and nobody at Runwick does anything any more.
    function testWithEverythingStoppedEverybodyStillTakesTheirMoneyOut() public {
        _balance(100 ether, 60 ether);
        _give(0, 100 ether);
        _give(1, 50 ether);
        _reserve(usdt, 7 ether);
        bytes32 order = _fund(_offer(usdt, 10 ether, 2 ether, 1 ether, 24 hours, 0));
        _start(order);
        vm.startPrank(GUARDIAN);
        string[6] memory roles = ["runwick.authorizer", "runwick.dispatcher", "runwick.verifier", "runwick.billing", "runwick.arbiter", "runwick.registrar"];
        for (uint256 i; i < 6; ++i) authority.suspend(keccak256(bytes(roles[i])));
        market.setPaused(address(usdt), true);
        market.setPaused(address(usdc), true);
        support.setPaused(true);
        registry.setPaused(keccak256("marketplace"), true);
        registry.setPaused(keccak256("model-credits"), true);
        vm.stopPrank();
        uint256 had = usdt.balanceOf(buyer);
        // The prepaid balance: what is free at once, what a grant committed after its 48 hours.
        vm.startPrank(buyer);
        vault.revoke(address(usdt));
        vm.stopPrank();
        vm.prank(seller);
        fundT.startClosing(AGENT, 1_000);
        support.claimFor(seller, address(usdt));
        eq(usdt.balanceOf(seller), 47.5 ether, "the tip");
        vm.warp(block.timestamp + 31 days);
        vault.close(buyer, address(usdt));
        uint256 free = vault.available(buyer, address(usdt));
        vm.prank(buyer);
        vault.withdraw(address(usdt), free);
        eq(usdt.balanceOf(buyer) - had, 100 ether, "the whole prepaid balance");
        // The order nobody delivered.
        market.finalize(order);
        market.claimFor(buyer, address(usdt));
        eq(usdt.balanceOf(buyer) - had, 110 ether, "the whole price");
        vm.prank(seller);
        market.withdrawReserve(address(usdt), 7 ether);
        eq(usdt.balanceOf(seller), 54.5 ether, "the whole reserve");
        // The supporter of an Agent its creator closed.
        fundT.finishClosing(AGENT);
        fundT.creditHolder(AGENT, FAN);
        fundT.refundTo(FAN);
        eq(usdt.balanceOf(FAN), 95 ether, "the whole support");
        eq(usdt.balanceOf(address(market)) + usdt.balanceOf(address(vault)) + usdt.balanceOf(address(fundT)), 0, "nothing is left behind");
        _solvent();
    }

    function testNoFeeOnTheCreatorsOwnMoneyAndNoWayAroundTheFeeForOthers() public {
        usdt.mint(seller, 10 ether);
        vm.startPrank(seller);
        usdt.approve(address(support), 10 ether);
        vm.expectRevert(RunwickSupport.InvalidGift.selector);
        support.give(_gift(0, 10 ether, seller));
        usdt.approve(address(fundT), 10 ether);
        fundT.deposit(AGENT, 10 ether, false);
        vm.stopPrank();
        eq(fundT.available(AGENT), 10 ether, "no fee");
        vm.prank(FAN);
        vm.expectRevert(AgentOperatingFund.Unauthorized.selector);
        fundT.deposit(AGENT, 1 ether, false);
    }

    function testAGiftIsExactlyWhatWasSigned() public {
        RunwickSupport.Gift memory g = _gift(1, 10 ether, buyer);
        g.creator = FAN;
        vm.prank(buyer);
        vm.expectRevert(RunwickSupport.InvalidGift.selector);
        support.give(g);
        g = _gift(1, 10 ether, buyer);
        g.feeBps = 400;
        vm.prank(buyer);
        vm.expectRevert(RunwickSupport.InvalidGift.selector);
        support.give(g);
        g = _gift(1, 10 ether, buyer);
        usdt.mint(buyer, 20 ether);
        vm.prank(buyer);
        usdt.approve(address(permit2), 20 ether);
        IPermit2.PermitTransferFrom memory t = IPermit2.PermitTransferFrom(IPermit2.TokenPermissions(address(usdt), 10 ether), 1, block.timestamp + 1 hours);
        string memory w = "Gift witness)Gift(bytes32 id,address giver,uint8 kind,bytes32 agentId,address creator,address asset,uint256 amount,uint32 policyVersion,uint16 feeBps,uint256 networkFee,uint64 until)TokenPermissions(address token,uint256 amount)";
        SignedPayments.Permit memory permit = SignedPayments.Permit(1, t.deadline, _sign(BUYER_KEY, permit2.digest(t, address(support), support.giftStructHash(g), w)));
        g.kind = 0; // the relayer turns a tip into support
        vm.expectRevert();
        support.givePermitted(g, permit);
        g.kind = 1;
        support.givePermitted(g, permit);
        eq(support.claimable(seller, address(usdt)), 9.5 ether, "tip");
        vm.expectRevert(RunwickSupport.InvalidGift.selector);
        support.givePermitted(g, permit);
    }

    // ---- an Agent that stops

    function testAClosedAgentReturnsMoneyToWhoPaidIn() public {
        usdt.mint(seller, 100 ether);
        vm.startPrank(seller);
        usdt.approve(address(fundT), 100 ether);
        fundT.deposit(AGENT, 100 ether, false);
        vm.stopPrank();
        _give(0, 100 ether); // 95 for the Agent
        usdt.mint(GRANTOR, 5 ether);
        vm.startPrank(GRANTOR);
        usdt.approve(address(fundT), 5 ether);
        fundT.deposit(AGENT, 5 ether, false);
        vm.stopPrank();
        // Half of it is used.
        vm.startPrank(seller);
        fundT.openCredits(AGENT, 100 ether, 100 ether, 100 ether);
        vm.stopPrank();
        address account = fundT.accountOf(AGENT);
        vm.prank(BILLING);
        vault.settle(account, address(usdt), 1, 100 ether, WHY);
        vm.prank(FAN);
        vm.expectRevert(RunwickAgentFund.NotReady.selector);
        fundT.startClosing(AGENT, 1_000);
        vm.prank(seller);
        fundT.startClosing(AGENT, 1_000);
        vm.warp(block.timestamp + 48 hours);
        fundT.recoverCredits(AGENT);
        vm.expectRevert(RunwickAgentFund.NotReady.selector);
        fundT.finishClosing(AGENT);
        vm.warp(block.timestamp + 30 days);
        fundT.finishClosing(AGENT);
        fundT.creditHolder(AGENT, FAN);
        vm.expectRevert(AgentOperatingFund.InvalidState.selector);
        fundT.creditHolder(AGENT, FAN);
        vm.expectRevert(AgentOperatingFund.InvalidState.selector);
        fundT.creditHolder(AGENT, address(0));
        fundT.refundTo(seller);
        fundT.refundTo(FAN);
        fundT.refundTo(GRANTOR);
        eq(usdt.balanceOf(seller), 45 ether, "creator, less the closing fee");
        eq(usdt.balanceOf(FAN), 47.5 ether, "supporter");
        eq(usdt.balanceOf(GRANTOR), 2.5 ether, "grant");
        fundT.refundTo(TREASURY);
        eq(usdt.balanceOf(TREASURY), 5 ether, "a tenth of the creator's part and of nobody else's");
        require(usdt.balanceOf(address(fundT)) <= 2, "nothing left over");
    }

    function _spend(uint256 amount, uint256 cumulative, bool first) private {
        vm.prank(seller);
        if (first) fundT.openCredits(AGENT, amount, 10_000 ether, 10_000 ether);
        else fundT.commitCredits(AGENT, amount);
        address account = fundT.accountOf(AGENT);
        vm.prank(BILLING);
        vault.settle(account, address(usdt), 1, cumulative, keccak256(abi.encode(cumulative)));
    }
    function _creatorPays(uint256 amount) private {
        usdt.mint(seller, amount);
        vm.startPrank(seller);
        usdt.approve(address(fundT), amount);
        fundT.deposit(AGENT, amount, false);
        vm.stopPrank();
    }
    function _finish() private {
        vm.prank(seller);
        fundT.startClosing(AGENT, 1_000);
        vm.warp(block.timestamp + 30 days);
        try fundT.recoverCredits(AGENT) {} catch {}
        fundT.finishClosing(AGENT);
    }

    /// The creator's own money was spent long before anybody supported the Agent. None of the support may go to the creator.
    function testACreatorNeverCollectsSupportForMoneyAlreadySpent() public {
        _creatorPays(1_000 ether);
        _spend(1_000 ether, 1_000 ether, true);
        _give(0, 100 ether);
        _finish();
        fundT.creditHolder(AGENT, FAN);
        eq(fundT.refundable(seller), 0, "creator");
        require(fundT.refundable(FAN) + 1 >= 95 ether, "supporter");
    }

    /// The same when a little of the old money is left, and when a stranger adds money to the pot without buying units.
    function testLaterSupportNeverPaysForEarlierSpending() public {
        _creatorPays(1_000 ether);
        _spend(1_000 ether, 990 ether, true);
        _give(0, 100 ether);
        _finish();
        fundT.creditHolder(AGENT, FAN);
        uint256 fee = fundT.refundable(TREASURY);
        uint256 own = fundT.refundable(seller) + fee;
        require(own <= 10 ether && own + 10 >= 10 ether, "creator, with the closing fee");
        eq(fee, own / 10, "a tenth of it");
        require(fundT.refundable(FAN) <= 95 ether && fundT.refundable(FAN) + 10 >= 95 ether, "supporter");
    }

    function testAnInflatedFirstPaymentTakesNothingFromASupporter() public {
        _creatorPays(1);
        usdt.mint(fundT.accountOf(AGENT), 1_000 ether);
        fundT.recoverCredits(AGENT);
        _give(0, 100 ether);
        _finish();
        fundT.creditHolder(AGENT, FAN);
        require(fundT.refundable(FAN) + 1e10 >= 95 ether, "supporter");
    }

    /// The pot was almost empty once and filled up again. A payment of the smallest unit must not take anybody's claim away.
    function testATinyPaymentNeverWipesTheClaimsOfOthers() public {
        _creatorPays(1_000 ether);
        _spend(1_000 ether, 1_000 ether - 1.1e12, true);
        _give(0, 1_000 ether); // 950 for the Agent
        _spend(950 ether, 1_100 ether, false);
        _creatorPays(1);
        _finish();
        fundT.creditHolder(AGENT, FAN);
        require(fundT.refundable(FAN) + 1e13 >= 850 ether, "supporter");
        require(fundT.refundable(seller) <= 1e13, "creator");
    }

    /// Emptied to a few units and filled again, many times: nothing overflows, and the last supporter keeps their money.
    function testManyDeepCyclesNeverLockOrMisplaceMoney() public {
        uint256 total;
        for (uint256 i; i < 40; ++i) {
            if (i % 2 == 0) _creatorPays(200 ether); else _give(0, 200 ether + i);
            uint256 available = fundT.available(AGENT);
            uint256 left = i % 5; // sometimes nothing at all
            total += available - left;
            _spend(available, total, i == 0);
            vm.warp(block.timestamp + 1 days);
        }
        _give(0, 100 ether);
        _finish();
        fundT.creditHolder(AGENT, FAN);
        require(fundT.refundable(FAN) + 10 >= 95 ether, "supporter");
        require(fundT.refundable(seller) <= 10, "creator");
    }
    /// Usage is charged some time after it happened. Support that arrives in between shares that one open charge by its part of the
    /// pot, and nothing more. The application settles an Agent's open usage before it passes support on.
    function testSupportSharesOnlyTheChargeThatWasStillOpen() public {
        _creatorPays(95 ether);
        _spend(95 ether, 40 ether, true);
        _give(0, 100 ether);                 // 55 of the creator, 95 of the supporter
        address account = fundT.accountOf(AGENT);
        vm.prank(BILLING);
        vault.settle(account, address(usdt), 1, 41 ether, keccak256("late")); // one dollar used before the support
        _finish();
        fundT.creditHolder(AGENT, FAN);
        require(fundT.refundable(FAN) + 0.64 ether >= 95 ether, "at most its part of the open charge");
    }

    function testFuzzWhatIsLeftReturnsToItsOwners(uint96[4] memory paid, uint96[3] memory used) public {
        uint256 mine; uint256 fans; uint256 total;
        for (uint256 i; i < 4; ++i) {
            uint256 value = 1 ether + uint256(paid[i]) % 900 ether;
            uint256 left = fundT.remaining(AGENT);
            if (i % 2 == 0) { _creatorPays(value); mine += value; } else { _give(0, value); value -= value / 20; fans += value; }
            left += value;
            if (i < 3) {
                uint256 available = fundT.available(AGENT);
                uint256 cost = 1 + uint256(used[i]) % available;
                total += cost;
                _spend(available, total, i == 0);
                left -= cost;
                // The share of everybody falls by the same part.
                mine = mine * left / (left + cost);
                fans = fans * left / (left + cost);
            }
        }
        _finish();
        if (fundT.units(AGENT, FAN) != 0) fundT.creditHolder(AGENT, FAN);
        uint256 fee = fundT.refundable(TREASURY);
        uint256 own = fundT.refundable(seller) + fee; // the creator's part before the closing fee
        eq(fee, own / 10, "a tenth of the creator's part");
        uint256 sum = own + fundT.refundable(FAN);
        require(sum <= fundT.pot(AGENT) && sum + 10 >= fundT.pot(AGENT), "all returned");
        uint256 slack = 1e13;
        require(fundT.refundable(FAN) + slack >= fans && fundT.refundable(FAN) <= fans + slack, "supporter share");
        require(own + slack >= mine && own <= mine + slack, "creator share");
    }

    function testTradingFeesOfAClosedAgentOnlyFundOtherAgents() public {
        bytes32 other = keccak256("agent-2");
        vm.prank(REGISTRAR);
        fundT.bind(other, FAN, FAN, keccak256("scope-2"));
        address source = address(new FeeSource());
        vm.prank(GOVERNANCE);
        fundT.setSource(source, AgentOperatingFund.Source.TradingFee, true);
        usdt.mint(source, 30 ether);
        FeeSource(source).pay(fundT, usdt, AGENT, 10 ether);
        vm.prank(seller);
        fundT.startClosing(AGENT, 1_000);
        FeeSource(source).pay(fundT, usdt, AGENT, 10 ether);
        vm.warp(block.timestamp + 30 days);
        fundT.finishClosing(AGENT);
        eq(fundT.continuity(), 20 ether, "pool");
        FeeSource(source).pay(fundT, usdt, AGENT, 10 ether); // the market still trades
        eq(fundT.continuity(), 30 ether, "later fees join it");
        eq(fundT.available(AGENT), 0, "closed");
        vm.prank(GRANTOR);
        fundT.grantContinuity(other, 30 ether);
        // Closing the second Agent does not turn the money into a refund for anybody.
        vm.prank(FAN);
        fundT.startClosing(other, 1_000);
        vm.warp(block.timestamp + 30 days);
        fundT.finishClosing(other);
        eq(fundT.continuity(), 30 ether, "back in the pool");
        eq(fundT.totalRefundable(), 0, "nobody is enriched");
    }

    function testAnInactiveAgentCanBeClosedByAnybodyAfterAYearAndSavedByItsCreator() public {
        vm.warp(block.timestamp + 365 days - 1);
        vm.prank(FAN);
        vm.expectRevert(RunwickAgentFund.NotReady.selector);
        fundT.startClosing(AGENT, 1_000);
        vm.warp(block.timestamp + 1);
        vm.prank(FAN);
        fundT.startClosing(AGENT, 1_000);
        vm.prank(seller);
        fundT.cancelClosing(AGENT);
        vm.prank(FAN);
        vm.expectRevert(RunwickAgentFund.NotReady.selector);
        fundT.startClosing(AGENT, 1_000);
    }
}

contract FeeSource {
    function pay(RunwickAgentFund fund, Dollar token, bytes32 agent, uint256 amount) external {
        token.approve(address(fund), amount);
        fund.contribute(agent, address(0), amount);
    }
}
