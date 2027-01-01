// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {V13Base, Dollar} from "./V13Base.sol";
import {SourceBook} from "./SourceBook.sol";
import {Wrapped} from "./Launchpad.t.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AgentOperatingFund as Fund} from "../../src/AgentOperatingFund.sol";
import {AgentTradingFeeFundV12 as Fees} from "../../src/AgentTradingFeeFundV12.sol";
import {RestrictedModelFund, IModelFundConverter} from "../../src/RestrictedFunds.sol";
import {IAgentIdRegistryV1} from "../../src/V1Economics.sol";
import {V1Factory} from "../../src/V1Factory.sol";
import {V1Market} from "../../src/V1Market.sol";
import {IInfinityClMigrationPositions} from "../../src/InfinityClPoolAdapter.sol";
import {InfinityClOperatingPoolFactory} from "../../src/V1OperatingMarketFactory.sol";
import {IV2CreditRouter} from "../../src/V2ModelFundConverter.sol";
import {IV2Factory} from "../../src/V2PoolAdapter.sol";
import {RunwickMarketFactory} from "../../src/v13/RunwickMarketFactory.sol";

/// Stand-ins only for the external exchange addresses and the one-to-one conversion used in this test.
contract LocalExchange {
    Wrapped public immutable input;
    Dollar public immutable output;

    constructor(Wrapped w, Dollar stable) { input = w; output = stable; }

    function factory() external view returns (address) { return address(this); }
    function router() external view returns (address) { return address(this); }
    function vault() external view returns (address) { return address(this); }
    function clPoolManager() external view returns (address) { return address(this); }
    function permit2() external view returns (address) { return address(this); }
    function quote(uint256 amount) external pure returns (uint256, uint256) { return (amount, 0); }
    function convert(uint256 amount, uint256, uint256) external {
        input.transferFrom(msg.sender, address(this), amount);
        output.mint(msg.sender, amount);
    }
}

contract IssuerRegistry {
    mapping(address => bool) private holders;
    bool private stopped;
    function set(address holder, bool allowed) external { holders[holder] = allowed; }
    function stop() external { stopped = true; }
    function balanceOf(address holder) external view returns (uint256) {
        require(!stopped, "registry offline");
        return holders[holder] ? 1 : 0;
    }
}

contract MarketBindingTest is V13Base {
    IssuerRegistry private ids;
    bytes32 private constant OTHER = keccak256("agent-2");
    bytes32 private constant SCOPE2 = keccak256("scope-2");
    bytes32 private constant METADATA = keccak256("published listing");
    RunwickMarketFactory private factory;
    LocalExchange private exchange;
    Wrapped private wrapped;
    Fees private first;
    Fees private second;
    SourceBook private book;

    function setUp() public {
        _deploy();
        wrapped = new Wrapped();
        exchange = new LocalExchange(wrapped, usdt);
        ids = new IssuerRegistry();
        ids.set(seller, true);
        factory = new RunwickMarketFactory(wrapped, new InfinityClOperatingPoolFactory(IInfinityClMigrationPositions(address(exchange))),
            IAgentIdRegistryV1(address(ids)), authority, TREASURY, IV2CreditRouter(address(exchange)),
            IV2Factory(address(exchange)), policy, registry);
        vm.startPrank(REGISTRAR);
        fundT.bind(OTHER, seller, seller, SCOPE2);
        fundC.bind(OTHER, seller, seller, SCOPE2);
        vm.stopPrank();
        first = _fees(AGENT, SCOPE);
        second = _fees(OTHER, SCOPE2);
        book = new SourceBook(factory, fundT, fundC, address(exchange));
        book.record(AGENT, address(first));
        book.record(OTHER, address(second));
        vm.startPrank(GOVERNANCE);
        factory.bindTradingSources(book);
        registry.schedule(keccak256("launchpad"), address(factory), address(factory).codehash);
        registry.activate(keccak256("launchpad"));
        fundT.setSource(address(first), Fund.Source.TradingFee, true);
        fundT.setSource(address(second), Fund.Source.TradingFee, true);
        vm.stopPrank();
    }

    function _fees(bytes32 id, bytes32 scope) private returns (Fees) {
        return new Fees(wrapped, usdt, vault, IModelFundConverter(address(exchange)),
            RestrictedModelFund.Configuration(seller, address(factory), scope, 1, 1), fundT, id);
    }

    function _approve(bytes32 id, Fees fees) private {
        vm.prank(REGISTRAR);
        factory.authorize(id, seller, address(fees), keccak256(abi.encode("Listing", "LST", METADATA, uint256(1 ether))),
            1 ether, block.timestamp + 10 minutes);
    }

    function _launch(bytes32 id) private returns (V1Market) {
        vm.prank(seller);
        return factory.launch(id, "Listing", "LST", METADATA, 1 ether);
    }

    function _empty() private view {
        require(address(factory.markets(AGENT)) == address(0) && registry.agentFactory(AGENT) == address(0), "no launch");
        require(address(factory.markets(OTHER)) == address(0) && registry.agentFactory(OTHER) == address(0), "sibling unchanged");
        require(first.feeSource() == address(0) && second.feeSource() == address(0), "no claims bound");
    }

    function testRegistrarCannotReplaceTheGovernanceBinding() public {
        vm.prank(REGISTRAR);
        vm.expectRevert(V1Factory.UnauthorizedLaunch.selector);
        factory.bindTradingSources(book);
        vm.prank(GOVERNANCE);
        vm.expectRevert(V1Factory.InvalidConfiguration.selector);
        factory.bindTradingSources(book);
    }

    function testSourceRecordAloneIsInsufficient() public {
        book.record(AGENT, address(second));
        vm.expectRevert(V1Factory.InvalidConfiguration.selector);
        _approve(AGENT, second);
        Fees wrongScope = _fees(AGENT, SCOPE2);
        vm.prank(GOVERNANCE);
        fundT.setSource(address(wrongScope), Fund.Source.TradingFee, true);
        book.record(AGENT, address(wrongScope));
        vm.expectRevert(V1Factory.InvalidConfiguration.selector);
        _approve(AGENT, wrongScope);
        _empty();
    }

    function testCreatorMustMatchTheOperatingAccount() public {
        ids.set(buyer, true); // A credential does not prove ownership of the operating account.
        vm.prank(REGISTRAR);
        vm.expectRevert(V1Factory.InvalidConfiguration.selector);
        factory.authorize(AGENT, buyer, address(first), METADATA, 1 ether, block.timestamp + 10 minutes);
        _empty();
    }

    function testOnlyTheRegisteredAndCorrectlyClassifiedSourceIsValid() public {
        Fees unlisted = _fees(AGENT, SCOPE);
        vm.startPrank(GOVERNANCE);
        fundT.setSource(address(unlisted), Fund.Source.TradingFee, true);
        fundT.setSource(address(first), Fund.Source.Sponsorship, true);
        vm.stopPrank();
        vm.expectRevert(V1Factory.InvalidConfiguration.selector);
        _approve(AGENT, unlisted);
        vm.expectRevert(V1Factory.InvalidConfiguration.selector);
        _approve(AGENT, first);
        _empty();
    }

    function testAnIdenticalAgentInAnotherOperatingFundIsNotTheDestination() public {
        Fees wrong = new Fees(wrapped, usdc, vault, IModelFundConverter(address(exchange)),
            RestrictedModelFund.Configuration(seller, address(factory), SCOPE, 1, 1), fundC, AGENT);
        vm.prank(GOVERNANCE);
        fundT.setSource(address(wrong), Fund.Source.TradingFee, true);
        book.record(AGENT, address(wrong));
        vm.expectRevert(V1Factory.InvalidConfiguration.selector);
        _approve(AGENT, wrong);
        _empty();
    }

    function testBothOperatingAccountsMustStillBeActive() public {
        _approve(AGENT, first);
        vm.prank(seller);
        fundC.startClosing(AGENT, 1000);
        vm.expectRevert(V1Factory.InvalidConfiguration.selector);
        _launch(AGENT);
        _empty();
    }

    function testSameCreatorCannotAuthorizeSiblingFeeFund() public {
        vm.expectRevert(V1Factory.InvalidConfiguration.selector);
        _approve(AGENT, second);
        _empty();
    }

    function testNoMarketCanUseTheOtherAgentsSource() public {
        bytes32 digest = keccak256(abi.encode("Listing", "LST", METADATA, uint256(1 ether)));
        vm.prank(REGISTRAR);
        try factory.authorize(AGENT, seller, address(second), digest, 1 ether, block.timestamp + 10 minutes) {
            vm.expectRevert(V1Factory.InvalidConfiguration.selector);
            _launch(AGENT);
        } catch (bytes memory reason) {
            require(bytes4(reason) == V1Factory.InvalidConfiguration.selector, "configuration rejection");
        }
        _empty();
    }

    function testSourceMustStillBeAuthorizedAtLaunch() public {
        _approve(AGENT, first);
        vm.prank(GOVERNANCE);
        fundT.setSource(address(first), Fund.Source.TradingFee, false);
        vm.expectRevert(V1Factory.InvalidConfiguration.selector);
        _launch(AGENT);
        _empty();
    }

    receive() external payable {}

    function testOnlyIssuersNeedAnIdAtAuthorizationAndAgainAtLaunch() public {
        ids.set(seller, false);
        vm.expectRevert(V1Factory.MissingAgentId.selector);
        _approve(AGENT, first);
        ids.set(seller, true);
        _approve(AGENT, first);
        ids.set(seller, false);
        vm.expectRevert(V1Factory.MissingAgentId.selector);
        _launch(AGENT);
        _empty();
        ids.set(seller, true);
        require(address(_launch(AGENT)) != address(0), "eligible issuer");
    }

    function _openMarket() private returns (V1Market m) {
        _approve(AGENT, first);
        m = _launch(AGENT);
        require(ids.balanceOf(address(this)) == 0 && ids.balanceOf(buyer) == 0 && ids.balanceOf(RELAYER) == 0, "ordinary wallets");
    }

    function testOrdinaryWalletCanBuyOneBaseUnitAndSellForBnb() public {
        V1Market m = _openMarket();
        (,, uint256 total) = m.quoteBuy(1);
        eq(total, 1, "first base unit costs one wei");
        uint256 beforeBalance = address(this).balance;
        m.buy{value: total}(1, total, block.timestamp);
        eq(m.project().balanceOf(address(this)), 1, "one base unit");
        IERC20 token = IERC20(address(m.project()));
        token.approve(address(m), 1);
        m.sell(1, 1, block.timestamp);
        eq(address(this).balance, beforeBalance, "one wei returned");
        eq(m.reserve(), 0, "no residual reserve");
    }

    function testSponsorAndRecipientCanTradeWithoutAnIdOrRegistryReads() public {
        V1Market m = _openMarket();
        ids.stop();
        uint256 amount = 5_000_000 ether;
        (,, uint256 total) = m.quoteBuy(amount);
        m.buyFor{value: total}(buyer, amount, total, block.timestamp);
        eq(m.project().balanceOf(buyer), amount, "gift to ordinary recipient");
        eq(m.project().balanceOf(address(this)), 0, "sponsor received no tokens");
        (,, uint256 proceeds) = m.quoteSell(amount);
        vm.startPrank(buyer);
        IERC20(address(m.project())).approve(address(m), amount);
        m.sellToWBNB(amount, proceeds, block.timestamp);
        vm.stopPrank();
        eq(wrapped.balanceOf(buyer), proceeds, "wrapped sale");
        eq(m.reserve(), 0, "fully sold");
        require(m.claims().accrued(address(first)) > 0 && m.claims().accrued(address(second)) == 0, "correct Agent only");
    }

    function testDelegationKeepsSignatureNoncePriceAndRefundWithoutIds() public {
        V1Market m = _openMarket();
        uint256 amount = 500_000 ether;
        (,, uint256 total) = m.quoteBuy(amount);
        address recipient = address(0xA131);
        V1Market.DelegatedBuy memory order = V1Market.DelegatedBuy(
            buyer, RELAYER, recipient, address(this), amount, total + 7, 0, block.timestamp + 10 minutes
        );
        bytes memory signature = _sign(BUYER_KEY, m.hashDelegatedBuy(order));
        bytes memory otherSignature = _sign(SELLER_KEY, m.hashDelegatedBuy(order));
        vm.expectRevert(V1Market.InvalidBuyAuthorization.selector);
        m.buyDelegated{value: total}(order, otherSignature);
        vm.expectRevert(V1Market.QuoteOutsideLimit.selector);
        m.buyDelegated{value: total - 1}(order, signature);
        eq(m.delegatedBuyNonce(buyer), 0, "failed payment preserves nonce");
        uint256 beforeBalance = RELAYER.balance;
        m.buyDelegated{value: total + 7}(order, signature);
        eq(RELAYER.balance, beforeBalance + 7, "change to designated payer");
        eq(m.project().balanceOf(recipient), amount, "exact recipient");
        eq(m.delegatedBuyNonce(buyer), 1, "one signed purchase");
        vm.expectRevert(V1Market.InvalidBuyAuthorization.selector);
        m.buyDelegated{value: total}(order, signature);
        order.nonce = 1;
        signature = _sign(BUYER_KEY, m.hashDelegatedBuy(order));
        vm.warp(order.deadline + 1);
        vm.expectRevert(V1Market.DeadlinePassed.selector);
        m.buyDelegated{value: total}(order, signature);
    }

    function testOpenTradingRetainsDeadlineRecipientAndSlippageChecks() public {
        V1Market m = _openMarket();
        uint256 amount = 1 ether;
        (,, uint256 total) = m.quoteBuy(amount);
        vm.expectRevert(V1Market.InvalidConfiguration.selector);
        m.buyFor{value: total}(address(0), amount, total, block.timestamp);
        vm.expectRevert(V1Market.DeadlinePassed.selector);
        m.buy{value: total}(amount, total, block.timestamp - 1);
        vm.expectRevert(V1Market.QuoteOutsideLimit.selector);
        m.buy{value: total}(amount, total - 1, block.timestamp);
        m.buy{value: total}(amount, total, block.timestamp);
        (,, uint256 proceeds) = m.quoteSell(amount);
        IERC20(address(m.project())).approve(address(m), amount);
        vm.expectRevert(V1Market.QuoteOutsideLimit.selector);
        m.sell(amount, proceeds + 1, block.timestamp);
        eq(m.project().balanceOf(address(this)), amount, "no debit outside the limit");
    }

    function testTwoMarketsCreditOnlyTheirOwnAgent() public {
        _approve(AGENT, first);
        _approve(OTHER, second);
        V1Market a = _launch(AGENT);
        V1Market b = _launch(OTHER);
        require(a == factory.markets(AGENT) && b == factory.markets(OTHER) && a != b, "markets");
        require(first.feeSource() == address(a.claims()) && second.feeSource() == address(b.claims()), "sources");
        uint256 x = _trade(a, first, 10_000_000 ether);
        eq(fundT.available(AGENT), x, "first fees");
        eq(fundT.available(OTHER), 0, "no other fees");
        uint256 y = _trade(b, second, 20_000_000 ether);
        eq(fundT.available(AGENT), x, "first unchanged");
        eq(fundT.available(OTHER), y, "second fees");
        eq(fundT.contributed(AGENT, Fund.Source.TradingFee), x, "first origin");
        eq(fundT.contributed(OTHER, Fund.Source.TradingFee), y, "second origin");
        eq(usdt.balanceOf(address(fundT)), x + y, "all converted fees");
    }

    function _trade(V1Market m, Fees fees, uint256 amount) private returns (uint256 converted) {
        (,, uint256 total) = m.quoteBuy(amount);
        m.buy{value: total}(amount, total, block.timestamp);
        fees.collectCurveFees();
        converted = fees.pendingWrapped();
        require(converted > 0, "positive fees");
        vm.prank(seller);
        fees.convertToCredits(converted, converted, block.timestamp);
    }
}
