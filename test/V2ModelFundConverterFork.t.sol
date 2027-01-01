// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IV2Factory} from "../src/V2PoolAdapter.sol";
import {IV2CreditRouter, V2ModelFundConverter} from "../src/V2ModelFundConverter.sol";

interface VmConverterFork {
    function deal(address account, uint256 amount) external;
    function expectRevert(bytes4 selector) external;
    function skip(bool reason) external;
}

interface IWrappedBnb is IERC20 {
    function deposit() external payable;
}

contract V2ModelFundConverterForkTest {
    VmConverterFork private constant vm = VmConverterFork(address(uint160(uint256(keccak256("hevm cheat code")))));

    function testForkConvertsWbnbThroughPinnedPancakeV2Pair() external {
        vm.skip(block.chainid != 56);
        require(block.number == 135660387);
        IWrappedBnb input = IWrappedBnb(0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c);
        IERC20 output = IERC20(0x55d398326f99059fF775485246999027B3197955);
        V2ModelFundConverter converter = new V2ModelFundConverter(input, output,
            IV2CreditRouter(0x10ED43C718714eb63d5aA57B78B54704E256024E),
            IV2Factory(0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73));
        vm.deal(address(this), 1 ether);
        uint256 amount = 0.01 ether;
        input.deposit{value: amount}();
        require(input.approve(address(converter), amount));
        (uint256 expected, uint256 impact) = converter.quote(amount);
        require(expected != 0 && impact <= 100);
        vm.expectRevert(V2ModelFundConverter.InvalidRoute.selector);
        converter.convert(amount, 1, block.timestamp);
        vm.expectRevert(V2ModelFundConverter.InvalidRoute.selector);
        converter.convert(amount, expected, block.timestamp - 1);
        uint256 before = output.balanceOf(address(this));
        converter.convert(amount, expected, block.timestamp);
        require(output.balanceOf(address(this)) - before == expected);
        require(input.balanceOf(address(converter)) == 0 && input.allowance(address(converter), address(converter.router())) == 0);
    }
}
