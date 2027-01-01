// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ModelCreditVault} from "../src/ModelCreditVault.sol";
import {RestrictedModelFund, WrappedFeeBudget, IModelFundConverter} from "../src/RestrictedFunds.sol";
import {EscrowAsset, VmEscrow} from "./TestHelpers.sol";

contract ModelConversionFixture is IModelFundConverter {
    IERC20 private immutable input;
    EscrowAsset private immutable output;

    constructor(IERC20 input_, EscrowAsset output_) { input = input_; output = output_; }
    function quote(uint256 amount) external pure returns (uint256, uint256) { return (amount * 600, 50); }
    function convert(uint256 amount, uint256 minimum, uint256) external {
        require(amount * 600 >= minimum && input.transferFrom(msg.sender, address(this), amount));
        output.mint(msg.sender, amount * 600);
    }
}

contract RestrictedFundsTest {
    VmEscrow private constant vm = VmEscrow(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant OPERATOR = address(9_001);
    address private constant BILLING = address(9_002);

    EscrowAsset private wrapped;
    EscrowAsset private stable;

    function setUp() external {
        wrapped = new EscrowAsset();
        stable = new EscrowAsset();
    }

    function testConversionOnlyFundsTheFixedModelCreditScope() external {
        ModelCreditVault credits = new ModelCreditVault(address(stable), address(new EscrowAsset()), BILLING, BILLING);
        RestrictedModelFund fund = new RestrictedModelFund(wrapped, stable, credits,
            new ModelConversionFixture(wrapped, stable),
            RestrictedModelFund.Configuration(OPERATOR, address(this), keccak256("agent-operation"), 10_000 ether, 2000 ether)
        );
        fund.bindFeeSource(address(this));
        wrapped.mint(address(fund), 4 ether); // One BNB is an uncredited donation.
        fund.recordFees(3 ether);
        vm.expectRevert(WrappedFeeBudget.Unauthorized.selector);
        vm.prank(BILLING);
        fund.convertToCredits(1 ether, 600 ether, block.timestamp);
        vm.expectRevert(WrappedFeeBudget.InvalidBudget.selector);
        vm.prank(OPERATOR);
        fund.convertToCredits(1 ether, 590 ether, block.timestamp);
        vm.prank(OPERATOR);
        fund.convertToCredits(2 ether, 1200 ether, block.timestamp);
        require(fund.pendingWrapped() == 1 ether && wrapped.balanceOf(address(fund)) == 2 ether);
        require(stable.balanceOf(address(fund)) == 0 && credits.available(address(fund), address(stable)) == 1200 ether);
        vm.prank(OPERATOR);
        fund.commitCredits(1000 ether);
        (, bytes32 scope,,, uint256 committed,,) = credits.grants(address(fund), address(stable));
        require(scope == fund.scope() && committed == 1000 ether);
        vm.prank(OPERATOR);
        (bool withdrew,) = address(fund).call(abi.encodeWithSignature("withdraw(address,uint256)", address(stable), 1));
        require(!withdrew);
        vm.prank(BILLING);
        credits.settle(address(fund), address(stable), 1, 50 ether, keccak256("usage"));
        require(credits.accrued(address(stable)) == 50 ether);
    }

}
