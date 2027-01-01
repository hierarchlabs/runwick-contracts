// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {V1Economics} from "../src/V1Economics.sol";

/// @dev Stateful handler: random buys and sells against one curve at a fixed or custom graduation target. It keeps
/// the reserve it was actually paid and the fees it collected, so invariants can compare them with the formula.
contract CurveHandler {
    uint256 public immutable target;
    uint256 public sold;
    uint256 public reserve;
    uint256 public feesCollected;
    uint256 public feesDistributed;
    uint256 public calls;

    constructor(uint256 target_) { target = target_; }

    function buy(uint256 amount) external {
        uint256 room = 600_000_000 ether - sold;
        if (room == 0) return;
        amount = 1 + amount % room;
        uint256 principal = V1Economics.buyPrincipal(sold, amount, target);
        uint256 fee = V1Economics.buyFee(principal);
        _distribute(fee);
        reserve += principal;
        sold += amount;
        calls++;
    }

    function sell(uint256 amount) external {
        if (sold == 0) return;
        amount = 1 + amount % sold;
        uint256 gross = V1Economics.sellGross(sold, amount, target);
        uint256 fee = V1Economics.sellFee(gross);
        _distribute(fee);
        reserve -= gross;
        sold -= amount;
        calls++;
    }

    function _distribute(uint256 fee) private {
        V1Economics.FeeShares memory shares = V1Economics.feeShares(fee);
        feesCollected += fee;
        feesDistributed += shares.creator + shares.operations + shares.platform;
    }

    function formulaReserve() external view returns (uint256) { return V1Economics.reserveAt(sold, target); }
}

contract CurveInvariantStandard {
    CurveHandler private handler;
    function setUp() external { handler = new CurveHandler(3 ether); }
    function targetContracts() external view returns (address[] memory list) { list = new address[](1); list[0] = address(handler); }
    function invariant_reserveMatchesFormula() external view { require(handler.reserve() == handler.formulaReserve(), "reserve drift"); }
    function invariant_reserveNeverExceedsTarget() external view { require(handler.reserve() <= handler.target(), "over target"); }
    function invariant_feesFullyDistributed() external view { require(handler.feesCollected() == handler.feesDistributed(), "fee leak"); }
}

contract CurveInvariantCustomMaximum {
    CurveHandler private handler;
    function setUp() external { handler = new CurveHandler(1_000 ether); }
    function targetContracts() external view returns (address[] memory list) { list = new address[](1); list[0] = address(handler); }
    function invariant_reserveMatchesFormula() external view { require(handler.reserve() == handler.formulaReserve(), "reserve drift"); }
    function invariant_reserveNeverExceedsTarget() external view { require(handler.reserve() <= handler.target(), "over target"); }
    function invariant_feesFullyDistributed() external view { require(handler.feesCollected() == handler.feesDistributed(), "fee leak"); }
}
