// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ModelCreditVault} from "../src/ModelCreditVault.sol";
import {AgentOperatingFund, IOperatingCreditVault} from "../src/AgentOperatingFund.sol";
import {AgentTradingFeeFundV12} from "../src/AgentTradingFeeFundV12.sol";
import {IModelFundConverter, RestrictedModelFund, WrappedFeeBudget} from "../src/RestrictedFunds.sol";

interface VmFee {
    function prank(address) external;
    function expectRevert(bytes4) external;
}

contract FeeToken is ERC20 {
    constructor(string memory s) ERC20(s, s) {}
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

/// @dev Stands in for the DEX conversion route only (the route itself is fork-tested in V2ModelFundConverterFork).
contract ConverterFixture is IModelFundConverter {
    FeeToken private immutable input;
    FeeToken private immutable output;
    constructor(FeeToken input_, FeeToken output_) { input = input_; output = output_; }
    function quote(uint256 amount) external pure returns (uint256, uint256) { return (amount * 600, 0); }
    function convert(uint256 amount, uint256, uint256) external {
        require(input.transferFrom(msg.sender, address(this), amount));
        output.mint(msg.sender, amount * 600);
    }
}

/// @dev Exposes the internal fee credit so the test does not need a live market.
contract TradingFeeFundHarness is AgentTradingFeeFundV12 {
    constructor(IERC20 w, IERC20 s, ModelCreditVault c, IModelFundConverter r, Configuration memory config,
        AgentOperatingFund fund, bytes32 id) AgentTradingFeeFundV12(w, s, c, r, config, fund, id) {}
    function creditForTest(uint256 amount) external { _credit(amount); }
}

contract AgentTradingFeeFundV12Test {
    VmFee private constant vm = VmFee(address(uint160(uint256(keccak256("hevm cheat code")))));
    bytes32 private constant AGENT = keccak256("agent");
    address private constant CREATOR = address(0xC0);
    address private constant OPERATOR = address(0x0F);

    function testConvertedTradingFeesJoinTheAgentOperatingFund() external {
        FeeToken wbnb = new FeeToken("WBNB");
        FeeToken usdt = new FeeToken("USDT");
        FeeToken usdc = new FeeToken("USDC");
        ModelCreditVault vault = new ModelCreditVault(address(usdt), address(usdc), address(0xB1), address(0xB2));
        AgentOperatingFund fund = new AgentOperatingFund(usdt, IOperatingCreditVault(address(vault)), address(this), address(0x6A));
        fund.bind(AGENT, CREATOR, OPERATOR, keccak256("scope"));
        ConverterFixture route = new ConverterFixture(wbnb, usdt);
        TradingFeeFundHarness feeFund = new TradingFeeFundHarness(wbnb, usdt, vault, route,
            RestrictedModelFund.Configuration(address(this), address(this), keccak256("market-scope"), 1_000 ether, 100 ether),
            fund, AGENT);
        fund.setSource(address(feeFund), AgentOperatingFund.Source.TradingFee, true);
        wbnb.mint(address(feeFund), 1 ether);
        feeFund.creditForTest(1 ether);
        feeFund.convertToCredits(0.5 ether, 300 ether, block.timestamp + 60);
        require(fund.available(AGENT) == 300 ether, "converted fees reach the agent fund");
        require(fund.contributed(AGENT, AgentOperatingFund.Source.TradingFee) == 300 ether, "attributed as trading fees");
        require(vault.available(address(feeFund), address(usdt)) == 0, "nothing stranded in the market fund slot");
        vm.expectRevert(WrappedFeeBudget.Unauthorized.selector);
        feeFund.commitCredits(1);
        // The agent operator then uses the normal per-agent credit path (repeatable and recoverable).
        vm.prank(OPERATOR);
        fund.openCredits(AGENT, 100 ether, 1_000 ether, 200 ether);
        vm.prank(OPERATOR);
        fund.commitCredits(AGENT, 100 ether);
    }
}
