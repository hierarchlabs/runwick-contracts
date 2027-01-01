// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {CommercialPolicy} from "../../src/v13/CommercialPolicy.sol";
import {OperationalAuthority} from "../../src/v13/OperationalAuthority.sol";
import {RunwickMarketplace} from "../../src/v13/RunwickMarketplace.sol";
import {AgentOperatingFund} from "../../src/AgentOperatingFund.sol";
import {IPermit2, SignedPayments} from "../../src/v13/SignedPayments.sol";
import {V13Base, Dollar} from "./V13Base.sol";

contract MarketplaceV13Test is V13Base {
    bytes32 private constant WHY = keccak256("evidence");

    function setUp() public { _deploy(); }

    function _claim(address who, Dollar a) private view returns (uint256) { return market.claimable(who, address(a)); }
    function _reserves(Dollar a) private view returns (uint256 available, uint256 committed) { return market.reserves(seller, address(a)); }

    // The example of the assignment: 10.00, commission 2.00, costs 0.61, creator 7.39.
    function testCustomerPaysOnePriceAndCreatorBearsTheCost() public {
        for (uint256 i; i < 2; ++i) {
            Dollar a = i == 0 ? usdt : usdc;
            _reserve(a, 1 ether);
            bytes32 id = _fund(_offer(a, 10 ether, 1 ether, 0.5 ether, 0, 0));
            eq(a.balanceOf(buyer), 0, "exactly the price left the wallet");
            _start(id);
            _deliver(id, 0.61 ether);
            eq(_claim(seller, a), 7.39 ether, "net earnings");
            eq(_claim(TREASURY, a), 2.61 ether, "commission and cost");
            (uint256 free, uint256 committed) = _reserves(a);
            eq(free, 1 ether, "reserve is whole again");
            eq(committed, 0, "nothing committed");
            _solvent();
        }
    }

    // 100, commission 20, cost 5, net 75, 20% reinvested: 15 for the Agent, 60 to withdraw.
    function testReinvestmentIsTakenFromNetEarnings() public {
        _reserve(usdt, 5 ether);
        bytes32 id = _fund(_offer(usdt, 100 ether, 5 ether, 0, 0, 2_000));
        _start(id);
        _deliver(id, 5 ether);
        eq(fundT.available(AGENT), 15 ether, "Agent fund");
        eq(_claim(seller, usdt), 60 ether, "withdrawable");
        eq(fundT.contributed(AGENT, AgentOperatingFund.Source.ServiceReinvestment), 15 ether, "source");
        _solvent();
    }

    function testReinvestmentStaysWithTheCreatorWhenTheAgentIsClosing() public {
        bytes32 id = _fund(_offer(usdt, 100 ether, 0, 0, 0, 5_000));
        _start(id);
        vm.prank(seller);
        fundT.startClosing(AGENT, 1_000);
        _deliver(id, 0);
        eq(_claim(seller, usdt), 80 ether, "no share is lost");
        _solvent();
    }

    function testAnOfferNeedsAReserveForItsCost() public {
        RunwickMarketplace.Offer memory o = _offer(usdt, 10 ether, 1 ether, 0, 0, 0);
        RunwickMarketplace.Purchase memory p = _purchase(o);
        bytes memory s1 = _sign(SELLER_KEY, market.hashOffer(o));
        bytes memory s2 = _approval(p, AUTHORIZER_KEY, 1);
        vm.prank(buyer);
        vm.expectRevert(RunwickMarketplace.ReserveTooLow.selector);
        market.fund(p, o, s1, s2);
        // One reserve never backs two orders, and committed money cannot be withdrawn.
        _reserve(usdt, 1.5 ether);
        _fund(o);
        p = _purchase(o);
        s2 = _approval(p, AUTHORIZER_KEY, 1);
        vm.prank(buyer);
        vm.expectRevert(RunwickMarketplace.ReserveTooLow.selector);
        market.fund(p, o, s1, s2);
        vm.prank(seller);
        vm.expectRevert(RunwickMarketplace.ReserveTooLow.selector);
        market.withdrawReserve(address(usdt), 0.6 ether);
        vm.prank(seller);
        market.withdrawReserve(address(usdt), 0.5 ether);
        _solvent();
    }

    // A: before the start.
    function testCancelBeforeTheStartReturnsEverything() public {
        _reserve(usdt, 1 ether);
        bytes32 id = _fund(_offer(usdt, 10 ether, 1 ether, 0.5 ether, 0, 0));
        vm.prank(buyer);
        market.cancel(id);
        eq(_claim(buyer, usdt), 10 ether, "full price");
        (uint256 free,) = _reserves(usdt);
        eq(free, 1 ether, "reserve free");
        _solvent();
    }

    // B: after the start, never above the ceiling the customer agreed to.
    function testCancelAfterTheStartChargesOnlyTheStatedCost() public {
        _reserve(usdt, 1 ether);
        bytes32 id = _fund(_offer(usdt, 10 ether, 1 ether, 0.5 ether, 0, 0));
        _start(id);
        vm.prank(buyer);
        market.cancel(id);
        vm.prank(VERIFIER);
        vm.expectRevert(RunwickMarketplace.InvalidState.selector);
        market.deliver(id, WHY, 0);
        vm.prank(VERIFIER);
        vm.expectRevert(RunwickMarketplace.InvalidTerms.selector);
        market.confirmCancel(id, 0.51 ether);
        vm.prank(VERIFIER);
        market.confirmCancel(id, 0.2 ether);
        eq(_claim(buyer, usdt), 9.8 ether, "rest");
        eq(_claim(TREASURY, usdt), 0.2 ether, "cost, no commission");
        eq(_claim(seller, usdt), 0, "creator");
        _solvent();
    }

    function testAnUnansweredCancellationReturnsEverything() public {
        bytes32 id = _fund(_offer(usdt, 10 ether, 0, 0, 0, 0));
        _start(id);
        vm.prank(buyer);
        market.cancel(id);
        vm.expectRevert(RunwickMarketplace.Deadline.selector);
        market.finalize(id);
        vm.warp(block.timestamp + 24 hours);
        market.finalize(id);
        eq(_claim(buyer, usdt), 10 ether, "full price");
    }

    // C, D: the creator is responsible. E, F: Runwick bears it.
    function testAFailureChargesOnlyTheResponsibleSide() public {
        _reserve(usdt, 3 ether);
        bytes32 a = _fund(_offer(usdt, 10 ether, 1 ether, 0, 0, 0));
        _start(a);
        vm.prank(VERIFIER);
        market.fail(a, RunwickMarketplace.Fault.Creator, 0.7 ether, WHY);
        eq(_claim(buyer, usdt), 10 ether, "full refund");
        eq(_claim(TREASURY, usdt), 0.7 ether, "cost from the reserve, no commission");
        (uint256 free, uint256 committed) = _reserves(usdt);
        eq(free, 2.3 ether, "reserve");
        eq(committed, 0, "committed");

        for (uint256 f = 3; f < 5; ++f) {
            bytes32 b = _fund(_offer(usdt, 10 ether, 1 ether, 0, 0, 0));
            _start(b);
            vm.prank(VERIFIER);
            vm.expectRevert(RunwickMarketplace.InvalidTerms.selector);
            market.fail(b, RunwickMarketplace.Fault(f), 1, WHY);
            vm.prank(VERIFIER);
            market.fail(b, RunwickMarketplace.Fault(f), 0, WHY);
        }
        eq(_claim(buyer, usdt), 30 ether, "full refunds");
        (free,) = _reserves(usdt);
        eq(free, 2.3 ether, "no charge for the failure of others");
        _solvent();
    }

    function testAMissedDeadlineReturnsEverythingWithoutAnyKey() public {
        vm.prank(GUARDIAN);
        authority.suspend(keccak256("runwick.verifier"));
        bytes32 a = _fund(_offer(usdt, 10 ether, 0, 0, 0, 0));
        bytes32 b = _fund(_offer(usdt, 10 ether, 0, 0, 0, 0));
        _start(b);
        vm.prank(VERIFIER);
        vm.expectRevert(OperationalAuthority.Suspended.selector);
        market.deliver(b, WHY, 0);
        vm.warp(block.timestamp + 1 hours);
        market.finalize(a);
        market.finalize(b);
        eq(_claim(buyer, usdt), 20 ether, "both returned");
        market.claimFor(buyer, address(usdt));
        eq(usdt.balanceOf(buyer), 20 ether, "sent to the buyer by a stranger");
        _solvent();
    }

    function testReviewedOrderWaitsForTheCustomer() public {
        _reserve(usdt, 1 ether);
        bytes32 a = _fund(_offer(usdt, 10 ether, 1 ether, 0, 24 hours, 0));
        _start(a);
        _deliver(a, 0.5 ether);
        eq(_claim(seller, usdt), 0, "nothing before the review");
        vm.expectRevert(RunwickMarketplace.Deadline.selector);
        market.finalize(a);
        vm.prank(seller);
        vm.expectRevert(RunwickMarketplace.Unauthorized.selector);
        market.accept(a);
        vm.prank(buyer);
        market.accept(a);
        eq(_claim(seller, usdt), 7.5 ether, "accepted");
        bytes32 b = _fund(_offer(usdt, 10 ether, 1 ether, 0, 72 hours, 0));
        _start(b);
        _deliver(b, 0.5 ether);
        vm.warp(block.timestamp + 72 hours);
        vm.prank(buyer);
        vm.expectRevert(RunwickMarketplace.Deadline.selector);
        market.dispute(b, 1, WHY);
        market.finalize(b);
        eq(_claim(seller, usdt), 15 ether, "silence accepts");
        _solvent();
    }

    function _disputed(uint256 amount) private returns (bytes32 id) {
        _reserve(usdt, 1 ether);
        id = _fund(_offer(usdt, 10 ether, 1 ether, 0, 24 hours, 0));
        _start(id);
        _deliver(id, 1 ether);
        vm.prank(buyer);
        market.dispute(id, amount, WHY);
    }

    // G: only the disputed part is frozen.
    function testDisputeFreezesOnlyTheDisputedPart() public {
        bytes32 id = _disputed(4 ether);
        eq(_claim(seller, usdt), 3.8 ether, "6 less 20% less the cost of 1");
        eq(market.held(address(usdt)), 4 ether, "frozen");
        vm.prank(ARBITER);
        vm.expectRevert(RunwickMarketplace.InvalidTerms.selector);
        market.decide(id, 4 ether + 1, RunwickMarketplace.Fault.Creator, WHY);
        vm.prank(ARBITER);
        market.decide(id, 3 ether, RunwickMarketplace.Fault.Creator, WHY);
        eq(_claim(buyer, usdt), 0, "not before the appeal time");
        vm.warp(block.timestamp + 48 hours);
        market.finalize(id);
        eq(_claim(buyer, usdt), 3 ether, "customer");
        eq(_claim(seller, usdt), 4.6 ether, "creator");
        eq(_claim(TREASURY, usdt), 2.4 ether, "commission on 7 and the cost once");
        _solvent();
    }

    function testAFullRefundByDecisionTakesTheCostFromTheReserve() public {
        bytes32 id = _disputed(10 ether);
        vm.prank(ARBITER);
        market.decide(id, 10 ether, RunwickMarketplace.Fault.Creator, WHY);
        vm.warp(block.timestamp + 48 hours);
        market.finalize(id);
        eq(_claim(buyer, usdt), 10 ether, "full refund");
        eq(_claim(TREASURY, usdt), 1 ether, "no commission");
        (uint256 free,) = _reserves(usdt);
        eq(free, 0, "reserve paid");
        _solvent();
    }

    function testRunwicksOwnFaultCostsTheCreatorNothing() public {
        bytes32 id = _disputed(10 ether);
        vm.prank(ARBITER);
        market.decide(id, 10 ether, RunwickMarketplace.Fault.Provider, WHY);
        vm.warp(block.timestamp + 48 hours);
        market.finalize(id);
        (uint256 free,) = _reserves(usdt);
        eq(free, 1 ether, "reserve untouched");
        eq(_claim(TREASURY, usdt), 0, "no income");
    }

    function testAppealGoesToGovernanceOnceAndEndsByItself() public {
        bytes32 id = _disputed(10 ether);
        vm.prank(ARBITER);
        market.decide(id, 10 ether, RunwickMarketplace.Fault.Creator, WHY);
        vm.prank(RELAYER);
        vm.expectRevert(RunwickMarketplace.Unauthorized.selector);
        market.appeal(id, WHY);
        vm.prank(seller);
        market.appeal(id, WHY);
        vm.prank(ARBITER);
        vm.expectRevert(RunwickMarketplace.InvalidState.selector);
        market.decide(id, 0, RunwickMarketplace.Fault.None, WHY);
        vm.prank(ARBITER);
        vm.expectRevert(RunwickMarketplace.Unauthorized.selector);
        market.decideAppeal(id, 0, RunwickMarketplace.Fault.None, WHY);
        vm.prank(GOVERNANCE);
        market.decideAppeal(id, 0, RunwickMarketplace.Fault.None, WHY);
        eq(_claim(seller, usdt), 7 ether, "creator wins");
        _solvent();
    }

    function testAnUnansweredAppealLeavesTheDecisionAsItIs() public {
        bytes32 id = _disputed(10 ether);
        vm.prank(ARBITER);
        market.decide(id, 0, RunwickMarketplace.Fault.None, WHY);
        vm.prank(buyer); // the side that lost asks again and nobody answers
        market.appeal(id, WHY);
        vm.warp(block.timestamp + 14 days);
        market.finalize(id);
        eq(_claim(buyer, usdt), 0, "customer");
        eq(_claim(seller, usdt), 7 ether, "creator");
        _solvent();
    }

    function testAnUndecidedDisputeReturnsToTheCustomer() public {
        bytes32 id = _disputed(4 ether);
        vm.warp(block.timestamp + 14 days);
        vm.prank(ARBITER);
        vm.expectRevert(RunwickMarketplace.Deadline.selector);
        market.decide(id, 0, RunwickMarketplace.Fault.None, WHY);
        market.finalize(id);
        eq(_claim(buyer, usdt), 4 ether, "returned");
        vm.expectRevert(RunwickMarketplace.InvalidState.selector);
        market.finalize(id);
        _solvent();
    }

    // ---- signatures

    function _permitted(RunwickMarketplace.Purchase memory p, uint256 nonce) private view returns (SignedPayments.Permit memory) {
        IPermit2.PermitTransferFrom memory t = IPermit2.PermitTransferFrom(IPermit2.TokenPermissions(p.asset, p.price), nonce, block.timestamp + 1 hours);
        string memory w = "Purchase witness)Purchase(bytes32 id,address payer,address seller,address asset,uint256 price,uint256 cancelCeiling,uint32 deliverySeconds,uint32 reviewSeconds,bytes32 offerHash,bytes32 requestHash,uint32 policyVersion,uint16 feeBps,uint64 fundUntil)TokenPermissions(address token,uint256 amount)";
        return SignedPayments.Permit(nonce, t.deadline, _sign(BUYER_KEY, permit2.digest(t, address(market), market.purchaseStructHash(p), w)));
    }

    function testRelayerPaysTheNetworkAndCanChangeNothing() public {
        RunwickMarketplace.Offer memory o = _offer(usdt, 10 ether, 0, 0, 24 hours, 0);
        RunwickMarketplace.Purchase memory p = _purchase(o);
        usdt.mint(buyer, 20 ether);
        vm.prank(buyer);
        usdt.approve(address(permit2), 20 ether);
        bytes memory s1 = _sign(SELLER_KEY, market.hashOffer(o));
        bytes memory s2 = _approval(p, AUTHORIZER_KEY, 1);
        SignedPayments.Permit memory permit = _permitted(p, 7);
        // Another request with the same payment signature: the approval and the witness both refuse.
        RunwickMarketplace.Purchase memory other = p;
        bytes32 original = p.requestHash;
        other.requestHash = keccak256("something else");
        bytes memory s3 = _approval(other, AUTHORIZER_KEY, 1);
        vm.prank(RELAYER);
        vm.expectRevert();
        market.fundPermitted(other, o, s1, s3, permit);
        p.requestHash = original;
        vm.prank(RELAYER);
        market.fundPermitted(p, o, s1, s2, permit);
        eq(usdt.balanceOf(buyer), 10 ether, "one price");
        vm.prank(RELAYER);
        vm.expectRevert(RunwickMarketplace.InvalidState.selector);
        market.fundPermitted(p, o, s1, s2, permit);
        _start(p.id);
        _deliver(p.id, 0);
        uint64 until = uint64(block.timestamp + 1 hours);
        bytes memory act = _action(BUYER_KEY, p.id, RunwickMarketplace.Act.Accept, 0, 0, until);
        vm.prank(RELAYER);
        vm.expectRevert(RunwickMarketplace.Unauthorized.selector);
        market.actSigned(p.id, RunwickMarketplace.Act.Dispute, 0, 0, until, buyer, act);
        vm.prank(RELAYER);
        market.actSigned(p.id, RunwickMarketplace.Act.Accept, 0, 0, until, buyer, act);
        eq(_claim(seller, usdt), 8 ether, "settled");
        _solvent();
    }

    function _w(uint256 amount, uint256 fee, uint8 route, uint256 nonce, uint64 until) private view returns (RunwickMarketplace.Withdrawal memory) {
        return RunwickMarketplace.Withdrawal(seller, address(usdt), amount, fee, route, nonce, until);
    }
    function _move(uint256 amount, uint256 fee, uint8 route, uint256 nonce, uint64 until) private view returns (bytes memory) {
        return _sign(SELLER_KEY, _typed(_domain("Runwick Marketplace", address(market)), keccak256(abi.encode(
            keccak256("Withdrawal(address owner,address asset,uint256 amount,uint256 fee,uint8 route,uint256 nonce,uint64 until)"),
            seller, address(usdt), amount, fee, route, nonce, until))));
    }

    function testSponsoredWithdrawalTakesOnlyTheSignedFee() public {
        bytes32 id = _fund(_offer(usdt, 10 ether, 0, 0, 0, 0));
        _start(id);
        _deliver(id, 0);
        uint64 until = uint64(block.timestamp + 1 hours);
        bytes memory s = _move(8 ether, 0.01 ether, 0, 0, until);
        vm.expectRevert(RunwickMarketplace.Unauthorized.selector);
        market.withdrawSigned(_w(8 ether, 0.02 ether, 0, 0, until), s);
        vm.expectRevert(RunwickMarketplace.Unauthorized.selector); // the relayer picks another destination
        market.withdrawSigned(_w(8 ether, 0.01 ether, 2, 0, until), s);
        vm.expectRevert(RunwickMarketplace.InvalidTerms.selector); // even with a signature
        market.withdrawSigned(_w(8 ether, 0.51 ether, 0, 0, until), _move(8 ether, 0.51 ether, 0, 0, until));
        market.withdrawSigned(_w(8 ether, 0.01 ether, 0, 0, until), s);
        eq(usdt.balanceOf(seller), 7.99 ether, "withdrawn");
        vm.expectRevert(RunwickMarketplace.Unauthorized.selector); // the number is used
        market.withdrawSigned(_w(8 ether, 0.01 ether, 0, 0, until), s);
        _solvent();
    }

    /// Every way a creator moves money, without one transaction of their own.
    function testACreatorWithoutBnbFillsAndEmptiesTheReserve() public {
        usdt.mint(seller, 10 ether);
        vm.prank(seller);
        usdt.approve(address(permit2), 10 ether);
        string memory w = "ReserveDeposit witness)ReserveDeposit(address owner,address asset,uint256 amount,uint256 fee)TokenPermissions(address token,uint256 amount)";
        bytes32 witness = keccak256(abi.encode(keccak256("ReserveDeposit(address owner,address asset,uint256 amount,uint256 fee)"), seller, address(usdt), 10 ether, 0.01 ether));
        IPermit2.PermitTransferFrom memory t = IPermit2.PermitTransferFrom(IPermit2.TokenPermissions(address(usdt), 10 ether), 7, block.timestamp + 1 hours);
        SignedPayments.Permit memory permit = SignedPayments.Permit(7, t.deadline, _sign(SELLER_KEY, permit2.digest(t, address(market), witness, w)));
        vm.startPrank(RELAYER);
        vm.expectRevert();
        market.depositReservePermitted(seller, address(usdt), 10 ether, 0.02 ether, permit);
        vm.expectRevert(); // the money cannot become the reserve of somebody else
        market.depositReservePermitted(RELAYER, address(usdt), 10 ether, 0.01 ether, permit);
        market.depositReservePermitted(seller, address(usdt), 10 ether, 0.01 ether, permit);
        vm.stopPrank();
        (uint128 free,) = market.reserves(seller, address(usdt));
        eq(free, 9.99 ether, "reserve");
        eq(_claim(TREASURY, usdt), 0.01 ether, "network fee");
        _solvent();

        bytes32 id = _fund(_offer(usdt, 10 ether, 2 ether, 0, 0, 0));
        uint64 until = uint64(block.timestamp + 1 hours);
        vm.expectRevert(RunwickMarketplace.ReserveTooLow.selector); // two dollars belong to the open order
        market.withdrawSigned(_w(9 ether, 0.01 ether, 1, 0, until), _move(9 ether, 0.01 ether, 1, 0, until));
        market.withdrawSigned(_w(7 ether, 0.01 ether, 1, 0, until), _move(7 ether, 0.01 ether, 1, 0, until));
        eq(usdt.balanceOf(seller), 6.99 ether, "reserve to the wallet");
        _start(id);
        _deliver(id, 0);
        market.withdrawSigned(_w(3 ether, 0.01 ether, 2, 1, until), _move(3 ether, 0.01 ether, 2, 1, until));
        (free,) = market.reserves(seller, address(usdt));
        eq(free, 5.98 ether, "earnings into the reserve");
        eq(_claim(seller, usdt), 5 ether, "the rest stays");
        eq(usdt.balanceOf(seller), 6.99 ether, "nothing left the contract");
        _solvent();
    }

    /// While new orders are stopped, everybody still gets their money, signed or not.
    function testAStopNeverHoldsMoneyBack() public {
        _reserve(usdt, 4 ether);
        bytes32 id = _fund(_offer(usdt, 10 ether, 0, 0, 0, 0));
        bytes32 other = _fund(_offer(usdt, 10 ether, 0, 0, 0, 0));
        _start(id);
        vm.startPrank(GUARDIAN);
        market.setPaused(address(usdt), true);
        authority.suspend(keccak256("runwick.authorizer"));
        vm.stopPrank();
        _deliver(id, 0);
        vm.prank(buyer);
        market.cancel(other);
        market.claimFor(buyer, address(usdt));
        eq(usdt.balanceOf(buyer), 10 ether, "refund");
        uint64 until = uint64(block.timestamp + 1 hours);
        market.withdrawSigned(_w(8 ether, 0, 0, 0, until), _move(8 ether, 0, 0, 0, until));
        market.withdrawSigned(_w(4 ether, 0, 1, 1, until), _move(4 ether, 0, 1, 1, until));
        eq(usdt.balanceOf(seller), 12 ether, "earnings and reserve");
        _solvent();
    }

    // ---- authority over terms

    function testNobodyChangesWhatTheCreatorSigned() public {
        RunwickMarketplace.Offer memory o = _offer(usdt, 10 ether, 0, 0, 0, 0);
        bytes memory signature = _sign(SELLER_KEY, market.hashOffer(o));
        o.price = 5 ether;
        RunwickMarketplace.Purchase memory p = _purchase(o);
        bytes memory approval = _approval(p, AUTHORIZER_KEY, 1);
        vm.prank(buyer);
        vm.expectRevert(RunwickMarketplace.Unauthorized.selector);
        market.fund(p, o, signature, approval);
        // Withdrawn offers are gone at once.
        o = _offer(usdt, 10 ether, 0, 0, 0, 0);
        p = _purchase(o);
        approval = _approval(p, AUTHORIZER_KEY, 1);
        vm.prank(seller);
        market.withdrawOffers();
        vm.prank(buyer);
        vm.expectRevert(RunwickMarketplace.InvalidTerms.selector);
        market.fund(p, o, signature, approval);
    }

    function testAnApprovalOfAReplacedSignerIsWorthless() public {
        uint256 nextKey = 0xA2;
        bytes32 role = keccak256("runwick.authorizer");
        RunwickMarketplace.Offer memory o = _offer(usdt, 10 ether, 0, 0, 0, 0);
        vm.prank(GOVERNANCE);
        authority.proposeRotation(role, vm.addr(nextKey));
        vm.warp(block.timestamp + 1 days);
        authority.completeRotation(role, _sign(nextKey, authority.hashAcceptance(role, vm.addr(nextKey), 2)));
        RunwickMarketplace.Purchase memory p = _purchase(o);
        bytes memory s1 = _sign(SELLER_KEY, market.hashOffer(o));
        bytes[3] memory bad = [_approval(p, AUTHORIZER_KEY, 1), _approval(p, AUTHORIZER_KEY, 2), _approval(p, nextKey, 1)];
        for (uint256 i; i < 3; ++i) {
            vm.prank(buyer);
            vm.expectRevert(RunwickMarketplace.Unauthorized.selector);
            market.fund(p, o, s1, bad[i]);
        }
        usdt.mint(buyer, 10 ether);
        bytes memory good = _approval(p, nextKey, 2);
        vm.startPrank(buyer);
        usdt.approve(address(market), 10 ether);
        market.fund(p, o, s1, good);
        vm.stopPrank();
    }

    function testAPolicyChangeNeverReachesAFundedOrder() public {
        bytes32 id = _fund(_offer(usdt, 100 ether, 0, 0, 0, 0));
        _start(id);
        CommercialPolicy.Terms memory t = initialTerms();
        t.marketplaceFeeBps = 2_500;
        vm.prank(GOVERNANCE);
        policy.schedule(t, uint64(block.timestamp + 7 days), 2, WHY);
        eq(market.getOrder(id).feeBps, 2_000, "kept");
        RunwickMarketplace.Offer memory o = _offer(usdt, 100 ether, 0, 0, 0, 0);
        RunwickMarketplace.Purchase memory p = _purchase(o);
        p.fundUntil = uint64(block.timestamp + 8 days);
        bytes memory s1 = _sign(SELLER_KEY, market.hashOffer(o));
        bytes memory s2 = _approval(p, AUTHORIZER_KEY, 1);
        _deliver(id, 0);
        eq(_claim(TREASURY, usdt), 20 ether, "old commission");
        vm.warp(block.timestamp + 7 days);
        vm.prank(buyer);
        vm.expectRevert(RunwickMarketplace.InvalidTerms.selector);
        market.fund(p, o, s1, s2);
        id = _fund(_offer(usdt, 100 ether, 0, 0, 0, 0));
        _start(id);
        _deliver(id, 0);
        eq(_claim(TREASURY, usdt), 45 ether, "new commission for the new order");
    }

    function testLimitsHoldOnChain() public {
        for (uint256 i; i < 5; ++i) {
            bytes32 id = _fund(_offer(usdt, 1_000 ether, 0, 0, 0, 0));
            _start(id);
            _deliver(id, 0);
        }
        bytes32 more = _fund(_offer(usdt, 1 ether, 0, 0, 0, 0));
        _start(more);
        vm.prank(VERIFIER);
        vm.expectRevert(OperationalAuthority.LimitReached.selector);
        market.deliver(more, WHY, 0);
        bytes32 large = _fund(_offer(usdc, 1_001 ether, 0, 0, 0, 0));
        _start(large);
        vm.prank(VERIFIER);
        vm.expectRevert(OperationalAuthority.LimitReached.selector);
        market.deliver(large, WHY, 0);
        vm.prank(VERIFIER); // a refund is never limited
        market.fail(large, RunwickMarketplace.Fault.Platform, 0, WHY);
    }

    function testPauseStopsOnlyNewOrders() public {
        bytes32 id = _fund(_offer(usdt, 10 ether, 0, 0, 24 hours, 0));
        vm.prank(GUARDIAN);
        market.setPaused(address(usdt), true);
        vm.prank(GUARDIAN);
        vm.expectRevert(RunwickMarketplace.Unauthorized.selector);
        market.setPaused(address(usdt), false);
        RunwickMarketplace.Offer memory o = _offer(usdt, 10 ether, 0, 0, 0, 0);
        RunwickMarketplace.Purchase memory p = _purchase(o);
        bytes memory s1 = _sign(SELLER_KEY, market.hashOffer(o));
        bytes memory s2 = _approval(p, AUTHORIZER_KEY, 1);
        vm.prank(buyer);
        vm.expectRevert(RunwickMarketplace.Paused.selector);
        market.fund(p, o, s1, s2);
        _start(id);
        _deliver(id, 0);
        vm.prank(buyer);
        market.accept(id);
        market.claimFor(seller, address(usdt));
        eq(usdt.balanceOf(seller), 8 ether, "paid while paused");
    }

    struct Case { uint256 value; uint256 cap; uint256 spent; uint256 contested; uint256 returned; RunwickMarketplace.Fault who; }

    /// @param n price, cost ceiling, cost, disputed part, part returned
    function testFuzzEveryUnitIsAccountedFor(uint96[5] memory n, uint16 reinvest, uint8 fault) public {
        Case memory c;
        c.value = 1 ether + uint256(n[0]) % 900 ether;
        c.cap = uint256(n[1]) % (c.value + 1);
        c.spent = uint256(n[2]) % (c.cap + 1);
        c.contested = 1 + uint256(n[3]) % c.value;
        c.returned = uint256(n[4]) % (c.contested + 1);
        c.who = RunwickMarketplace.Fault(fault % 5);
        if (c.returned == 0 && c.who == RunwickMarketplace.Fault.Creator) c.who = RunwickMarketplace.Fault.None;
        if (c.cap != 0) _reserve(usdt, c.cap);
        _lifecycle(c, _fund(_offer(usdt, c.value, c.cap, 0, 24 hours, reinvest % 10_001)));
        (uint256 free, uint256 committed) = _reserves(usdt);
        eq(committed, 0, "nothing stays committed");
        eq(market.held(address(usdt)), 0, "nothing stays held");
        eq(_claim(buyer, usdt), c.returned, "customer");
        uint256 creator = _claim(seller, usdt) + free + fundT.available(AGENT);
        eq(_claim(buyer, usdt) + creator + _claim(TREASURY, usdt), c.value + c.cap, "conserved");
        // The creator never pays more than the cost, on top of the commission.
        require(creator + c.spent + (c.value - c.returned) / 5 + 2 >= c.cap + c.value - c.returned, "overcharged");
        _solvent();
    }

    function _lifecycle(Case memory c, bytes32 id) private {
        _start(id);
        _deliver(id, c.spent);
        vm.prank(buyer);
        market.dispute(id, c.contested, WHY);
        vm.prank(ARBITER);
        market.decide(id, c.returned, c.who, WHY);
        vm.warp(block.timestamp + 48 hours);
        market.finalize(id);
    }
}
