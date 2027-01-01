// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {AgentOperatingFund, AgentCreditAccount, IOperatingCreditVault} from "../src/AgentOperatingFund.sol";
import {ModelCreditVault} from "../src/ModelCreditVault.sol";

interface VmFund {
    function prank(address) external;
    function expectRevert(bytes4) external;
    function warp(uint256) external;
}

contract FundStable is ERC20 {
    constructor(string memory symbol) ERC20(symbol, symbol) {}
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

/// @dev A contract standing in for an authorized settlement or fee-conversion source.
contract SourceFixture {
    function contribute(AgentOperatingFund fund, FundStable token, bytes32 agentId, address creator, uint256 amount) external {
        token.approve(address(fund), amount);
        fund.contribute(agentId, creator, amount);
    }
}

/// @notice All tests use the real ModelCreditVault (no mock), as required by the V1.2 review.
contract AgentOperatingFundTest {
    VmFund private constant vm = VmFund(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant CREATOR = address(0xC0);
    address private constant OPERATOR = address(0x0F);
    address private constant SPONSOR = address(0x5B);
    address private constant GRANTOR = address(0x6A);
    address private constant BILLING = address(0xB111);
    address private constant TREASURY = address(0x7EA5);
    bytes32 private constant AGENT = keccak256("agent");
    bytes32 private constant SCOPE = keccak256("scope");
    FundStable private stable = new FundStable("USDT");
    FundStable private other = new FundStable("USDC");
    ModelCreditVault private vault = new ModelCreditVault(address(stable), address(other), BILLING, TREASURY);
    AgentOperatingFund private fund = new AgentOperatingFund(stable, IOperatingCreditVault(address(vault)), address(this), GRANTOR);

    function _fund(address from, uint256 amount, bool reinvest) private {
        stable.mint(from, amount);
        vm.prank(from); stable.approve(address(fund), amount);
        vm.prank(from); fund.deposit(AGENT, amount, reinvest);
    }

    function testSourcesAreDerivedFromTheCallerWithoutCommission() external {
        fund.bind(AGENT, CREATOR, OPERATOR, SCOPE);
        _fund(CREATOR, 100 ether, false);
        _fund(CREATOR, 20 ether, true);
        _fund(SPONSOR, 30 ether, true); // a sponsor cannot label itself as reinvestment
        _fund(GRANTOR, 50 ether, false);
        require(fund.available(AGENT) == 200 ether, "no commission");
        require(stable.balanceOf(address(fund)) == 200 ether, "exact custody");
        require(fund.contributed(AGENT, AgentOperatingFund.Source.CreatorDeposit) == 100 ether);
        require(fund.contributed(AGENT, AgentOperatingFund.Source.ServiceReinvestment) == 20 ether);
        require(fund.contributed(AGENT, AgentOperatingFund.Source.Sponsorship) == 30 ether);
        require(fund.contributed(AGENT, AgentOperatingFund.Source.EcosystemGrant) == 50 ether);
    }

    function testOnlyTheOperatorCommitsAndOnlyToTheAgentScope() external {
        fund.bind(AGENT, CREATOR, OPERATOR, SCOPE);
        _fund(SPONSOR, 10 ether, false);
        vm.prank(CREATOR);
        vm.expectRevert(AgentOperatingFund.Unauthorized.selector);
        fund.openCredits(AGENT, 1 ether, 1 ether, 1 ether);
        vm.prank(OPERATOR);
        fund.openCredits(AGENT, 4 ether, 8 ether, 4 ether);
        (, bytes32 scope,,, uint256 committed,,) = vault.grants(fund.accountOf(AGENT), address(stable));
        require(scope == SCOPE && committed == 4 ether && fund.available(AGENT) == 6 ether, "bound to agent scope");
        vm.prank(OPERATOR);
        vm.expectRevert(AgentOperatingFund.InvalidAmount.selector);
        fund.commitCredits(AGENT, 7 ether);
    }

    function testAccountIsCallableOnlyByItsFund() external {
        fund.bind(AGENT, CREATOR, OPERATOR, SCOPE);
        AgentCreditAccount account = AgentCreditAccount(fund.accountOf(AGENT));
        require(account.fund() == address(fund) && account.agentId() == AGENT);
        vm.prank(CREATOR);
        vm.expectRevert(AgentCreditAccount.Unauthorized.selector);
        account.returnReleased();
        vm.prank(OPERATOR);
        vm.expectRevert(AgentCreditAccount.Unauthorized.selector);
        account.depositAndCommit(1);
    }

    function testBindingsAreImmutableAndRegistrarOnly() external {
        vm.prank(SPONSOR);
        vm.expectRevert(AgentOperatingFund.Unauthorized.selector);
        fund.bind(AGENT, SPONSOR, SPONSOR, SCOPE);
        fund.bind(AGENT, CREATOR, OPERATOR, SCOPE);
        vm.expectRevert(AgentOperatingFund.InvalidAgent.selector);
        fund.bind(AGENT, SPONSOR, SPONSOR, SCOPE);
    }

    function testOperatorRotationByCreatorOnly() external {
        fund.bind(AGENT, CREATOR, OPERATOR, SCOPE);
        _fund(SPONSOR, 10 ether, false);
        vm.prank(OPERATOR);
        vm.expectRevert(AgentOperatingFund.Unauthorized.selector);
        fund.rotateOperator(AGENT, SPONSOR);
        vm.prank(CREATOR);
        fund.rotateOperator(AGENT, address(0x0E));
        vm.prank(OPERATOR);
        vm.expectRevert(AgentOperatingFund.Unauthorized.selector);
        fund.openCredits(AGENT, 1 ether, 2 ether, 1 ether);
        vm.prank(address(0x0E));
        fund.openCredits(AGENT, 1 ether, 2 ether, 1 ether);
    }

    function testAuthorizedSourcesAndCrossAgentReinvestmentRejected() external {
        fund.bind(AGENT, CREATOR, OPERATOR, SCOPE);
        SourceFixture settlement = new SourceFixture();
        SourceFixture converter = new SourceFixture();
        stable.mint(address(settlement), 50 ether);
        stable.mint(address(converter), 50 ether);
        vm.expectRevert(AgentOperatingFund.Unauthorized.selector);
        settlement.contribute(fund, stable, AGENT, CREATOR, 1 ether); // not yet authorized
        vm.expectRevert(AgentOperatingFund.InvalidAgent.selector);
        fund.setSource(address(settlement), AgentOperatingFund.Source.Sponsorship, true); // only two kinds allowed
        fund.setSource(address(settlement), AgentOperatingFund.Source.ServiceReinvestment, true);
        fund.setSource(address(converter), AgentOperatingFund.Source.TradingFee, true);
        vm.expectRevert(AgentOperatingFund.Unauthorized.selector);
        settlement.contribute(fund, stable, AGENT, SPONSOR, 1 ether); // another creator's earnings
        settlement.contribute(fund, stable, AGENT, CREATOR, 16 ether);
        converter.contribute(fund, stable, AGENT, address(0), 4 ether);
        require(fund.contributed(AGENT, AgentOperatingFund.Source.ServiceReinvestment) == 16 ether);
        require(fund.contributed(AGENT, AgentOperatingFund.Source.TradingFee) == 4 ether);
        vm.prank(SPONSOR);
        vm.expectRevert(AgentOperatingFund.Unauthorized.selector);
        fund.setSource(address(converter), AgentOperatingFund.Source.TradingFee, true);
    }

    function testNoWithdrawalPathExists() external {
        fund.bind(AGENT, CREATOR, OPERATOR, SCOPE);
        _fund(CREATOR, 5 ether, false);
        for (uint256 i; i < 4; ++i) {
            bytes4 selector = [bytes4(keccak256("withdraw(bytes32,uint256)")), bytes4(keccak256("withdraw(address,uint256)")),
                bytes4(keccak256("sweep(address)")), bytes4(keccak256("rescue(address,uint256)"))][i];
            vm.prank(CREATOR);
            (bool ok,) = address(fund).call(abi.encodeWithSelector(selector, AGENT, 5 ether));
            require(!ok, "unexpected withdrawal function");
        }
        require(stable.balanceOf(address(fund)) == 5 ether);
    }
}
