// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {RunwickMarketplace as Market} from "../../src/v13/RunwickMarketplace.sol";
import {V13Base, Dollar} from "./V13Base.sol";

/// Only actions recorded before the active deadline may establish responsibility or a cost.
contract MarketplaceDeadlineTest is V13Base {
    bytes32 private constant ROLE = keccak256("runwick.verifier");
    bytes32 private constant REPORT = keccak256("work report");

    function setUp() public { _deploy(); }

    function _order(Dollar token, Market.State state) private returns (bytes32 id) {
        _reserve(token, 30 ether);
        id = _fund(_offer(token, 100 ether, 30 ether, 10 ether, 24 hours, 0));
        if (state != Market.State.Funded) _start(id);
        if (state == Market.State.Cancelling) {
            vm.prank(buyer);
            market.cancel(id);
        }
        require(market.getOrder(id).state == state, "fixture");
    }

    function _timeout(bytes32 id, Dollar token) private {
        Market.Order memory o = market.getOrder(id);
        require(o.state == Market.State.Refunded && o.deadline == 0, "timeout must be final");
        require(o.fault == Market.Fault.None && o.costOwed == 0, "timeout is neutral");
        eq(market.claimable(buyer, address(token)), 100 ether, "full price");
        eq(market.claimable(TREASURY, address(token)), 0, "zero fee");
        eq(market.claimable(seller, address(token)), 0, "no earnings");
        (uint128 available, uint128 committed) = market.reserves(seller, address(token));
        eq(available, 30 ether, "reserve restored");
        eq(committed, 0, "reserve released");
        eq(market.held(address(token)), 0, "nothing held");
        eq(authority.usedOn(ROLE, block.timestamp / 1 days), 0, "no cost recorded");
        vm.prank(VERIFIER);
        vm.expectRevert(Market.InvalidState.selector);
        market.confirmCancel(id, 10 ether);
        vm.expectRevert(Market.InvalidState.selector);
        market.finalize(id);
        market.claimFor(buyer, address(token));
        eq(token.balanceOf(buyer), 100 ether, "actual refund");
        _solvent();
    }

    function testCancelAtDeliveryDeadlineReturnsFullPrice() public {
        bytes32 id = _order(usdt, Market.State.Started);
        vm.warp(market.getOrder(id).deadline);
        vm.prank(buyer);
        market.cancel(id);
        _timeout(id, usdt);
    }

    function testSignedCancelReceivedAfterDeliveryDeadlineReturnsFullPrice() public {
        bytes32 id = _order(usdc, Market.State.Started);
        uint64 deadline = market.getOrder(id).deadline;
        uint64 until = deadline + 30 minutes;
        bytes memory signature = _action(BUYER_KEY, id, Market.Act.Cancel, 0, 0, until);
        vm.warp(deadline + 1);
        market.actSigned(id, Market.Act.Cancel, 0, 0, until, buyer, signature);
        _timeout(id, usdc);
    }

    function testCancelAfterStartWindowIsANeutralTimeout() public {
        bytes32 id = _order(usdt, Market.State.Funded);
        vm.warp(market.getOrder(id).deadline + 1);
        vm.prank(buyer);
        market.cancel(id);
        _timeout(id, usdt);
    }

    function testTimelyCancelKeepsFullResponseWindowAndAgreedFee() public {
        bytes32 id = _order(usdt, Market.State.Started);
        uint64 requested = market.getOrder(id).deadline - 1;
        vm.warp(requested);
        vm.prank(buyer);
        market.cancel(id);
        uint64 response = market.getOrder(id).deadline;
        eq(response, requested + 24 hours, "response period");
        vm.warp(response - 1);
        vm.prank(VERIFIER);
        market.confirmCancel(id, 10 ether);
        eq(market.claimable(buyer, address(usdt)), 90 ether, "timely cancellation");
        eq(market.claimable(TREASURY, address(usdt)), 10 ether, "agreed charge");
        eq(market.reserved(address(usdt)), 30 ether, "reserve unchanged");
        _solvent();
    }

    function _lateFailure(Market.State state, uint64 elapsed, uint256 cost) private {
        bytes32 id = _order(usdt, state);
        vm.warp(market.getOrder(id).deadline + elapsed);
        vm.prank(VERIFIER);
        vm.expectRevert(Market.Deadline.selector);
        market.fail(id, Market.Fault.Creator, cost, REPORT);
        if (state == Market.State.Cancelling) {
            vm.prank(VERIFIER);
            vm.expectRevert(Market.Deadline.selector);
            market.confirmCancel(id, 10 ether);
        }
        market.finalize(id);
        _timeout(id, usdt);
    }

    function testNoFailureAtStartDeadline() public { _lateFailure(Market.State.Funded, 0, 0); }
    function testNoReserveChargeAtDeliveryDeadline() public { _lateFailure(Market.State.Started, 0, 30 ether); }
    function testNoReserveChargeAfterDeliveryDeadline() public { _lateFailure(Market.State.Started, 1, 30 ether); }
    function testNoReserveChargeAtResponseDeadline() public { _lateFailure(Market.State.Cancelling, 0, 30 ether); }
    function testNoReserveChargeAfterResponseDeadline() public { _lateFailure(Market.State.Cancelling, 1, 30 ether); }

    function testTimelyFailureKeepsTheAgreedCreatorCost() public {
        bytes32 id = _order(usdc, Market.State.Started);
        vm.warp(market.getOrder(id).deadline - 1);
        vm.prank(VERIFIER);
        market.fail(id, Market.Fault.Creator, 30 ether, REPORT);
        eq(market.claimable(buyer, address(usdc)), 100 ether, "customer");
        eq(market.claimable(TREASURY, address(usdc)), 30 ether, "documented cost");
        eq(market.reserved(address(usdc)), 0, "creator cost");
        eq(authority.usedOn(ROLE, block.timestamp / 1 days), 30 ether, "limit recorded");
        _solvent();
    }

    function testTimelyPlatformAndProviderFailuresProtectTheReserve() public {
        for (uint256 i; i < 2; i++) {
            Dollar token = i == 0 ? usdt : usdc;
            bytes32 id = _order(token, Market.State.Started);
            vm.prank(VERIFIER);
            market.fail(id, i == 0 ? Market.Fault.Platform : Market.Fault.Provider, 0, REPORT);
            eq(market.claimable(buyer, address(token)), 100 ether, "full refund");
            eq(market.reserved(address(token)), 30 ether, "no reserve charge");
            _solvent();
        }
    }
}
