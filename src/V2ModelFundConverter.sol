// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IModelFundConverter} from "./RestrictedFunds.sol";
import {IV2Factory, IV2Pair} from "./V2PoolAdapter.sol";

interface IV2CreditRouter {
    function factory() external view returns (address);
    function getAmountsOut(uint256 amount, address[] calldata path) external view returns (uint256[] memory);
    function swapExactTokensForTokens(uint256 amount, uint256 minimumOut, address[] calldata path, address recipient,
        uint256 deadline) external returns (uint256[] memory);
}

/// @notice Immutable single-pair route. The fund receives the output and accounts for its exact balance delta.
contract V2ModelFundConverter is IModelFundConverter, ReentrancyGuard {
    using SafeERC20 for IERC20;

    error InvalidRoute();
    IERC20 public immutable input;
    IERC20 public immutable output;
    IV2CreditRouter public immutable router;
    IV2Pair public immutable pair;
    bytes32 private immutable routerCodeHash;
    bytes32 private immutable pairCodeHash;
    bool private immutable inputFirst;

    constructor(IERC20 input_, IERC20 output_, IV2CreditRouter router_, IV2Factory factory_) {
        if (address(input_).code.length == 0 || address(output_).code.length == 0 || input_ == output_
            || address(router_).code.length == 0 || address(factory_).code.length == 0
            || router_.factory() != address(factory_)) revert InvalidRoute();
        IV2Pair pair_ = IV2Pair(factory_.getPair(address(input_), address(output_)));
        bool first = address(input_) < address(output_);
        if (address(pair_).code.length == 0 || pair_.factory() != address(factory_)
            || pair_.token0() != (first ? address(input_) : address(output_))
            || pair_.token1() != (first ? address(output_) : address(input_))) revert InvalidRoute();
        input = input_;
        output = output_;
        router = router_;
        pair = pair_;
        routerCodeHash = address(router_).codehash;
        pairCodeHash = address(pair_).codehash;
        inputFirst = first;
    }

    function quote(uint256 amount) public view returns (uint256 expected, uint256 impactBps) {
        if (amount == 0 || address(router).codehash != routerCodeHash || address(pair).codehash != pairCodeHash) {
            revert InvalidRoute();
        }
        (uint112 reserve0, uint112 reserve1,) = pair.getReserves();
        (uint112 reserveIn, uint112 reserveOut) = inputFirst ? (reserve0, reserve1) : (reserve1, reserve0);
        if (reserveIn == 0 || reserveOut == 0 || amount > reserveIn) revert InvalidRoute();
        uint256 spot = Math.mulDiv(amount, reserveOut, reserveIn);
        expected = router.getAmountsOut(amount, _path())[1];
        if (expected == 0 || expected > spot) revert InvalidRoute();
        impactBps = Math.mulDiv(spot - expected, 10_000, spot, Math.Rounding.Ceil);
    }

    function convert(uint256 amount, uint256 minimumOut, uint256 deadline) external nonReentrant {
        (uint256 expected, uint256 impactBps) = quote(amount);
        if (impactBps > 100 || minimumOut < Math.mulDiv(expected, 99, 100, Math.Rounding.Ceil)
            || deadline < block.timestamp || deadline > block.timestamp + 5 minutes) revert InvalidRoute();
        uint256 balance = input.balanceOf(address(this));
        input.safeTransferFrom(msg.sender, address(this), amount);
        if (input.balanceOf(address(this)) != balance + amount) revert InvalidRoute();
        input.forceApprove(address(router), amount);
        router.swapExactTokensForTokens(amount, minimumOut, _path(), msg.sender, deadline);
        input.forceApprove(address(router), 0);
        if (input.balanceOf(address(this)) != balance) revert InvalidRoute();
    }

    function _path() private view returns (address[] memory path) {
        path = new address[](2);
        path[0] = address(input);
        path[1] = address(output);
    }
}
