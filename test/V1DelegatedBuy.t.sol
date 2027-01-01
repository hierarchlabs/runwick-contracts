// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {V1Market} from "../src/V1Market.sol";
import {IWrappedNativeV1, V1Economics} from "../src/V1Economics.sol";
import {AgentIdFixture, MockWBNB} from "./V1Economics.t.sol";
import {TestPool} from "./V1Market.t.sol";

interface VmDelegatedBuy {
    function addr(uint256 key) external returns (address);
    function deal(address account, uint256 amount) external;
    function sign(uint256 key, bytes32 digest) external returns (uint8 v, bytes32 r, bytes32 s);
    function prank(address caller) external;
    function expectRevert(bytes4 selector) external;
    function warp(uint256 time) external;
}

contract EligibleSmartWallet is IERC1271 {
    address private immutable controller;

    constructor(address controller_) {
        controller = controller_;
    }

    function isValidSignature(bytes32 digest, bytes memory signature) external view returns (bytes4) {
        return ECDSA.recover(digest, signature) == controller ? IERC1271.isValidSignature.selector : bytes4(0xffffffff);
    }

    function directBuy(V1Market market, uint256 amount) external payable {
        require(msg.sender == controller);
        market.buy{value: msg.value}(amount, msg.value, block.timestamp);
    }
}

contract V1DelegatedBuyTest {
    VmDelegatedBuy private constant vm = VmDelegatedBuy(address(uint160(uint256(keccak256("hevm cheat code")))));
    uint256 private constant BUYER_KEY = 0xA11CE;
    uint256 private constant TARGET = 3 ether;
    uint256 private constant AMOUNT = 1_000_000 ether;
    address private constant RECIPIENT = address(0xB0B);
    address private constant PAYER = address(0xD00D);
    address private constant OTHER = address(0xBEEF);
    address private buyer;
    AgentIdFixture private registry;
    MockWBNB private quote;
    MockWBNB private project;
    V1Market private market;

    function setUp() external {
        buyer = vm.addr(BUYER_KEY);
        registry = new AgentIdFixture();
        quote = new MockWBNB();
        project = new MockWBNB();
        market = _market();
        registry.setEligible(buyer, true);
        registry.setEligible(RECIPIENT, true);
        vm.deal(PAYER, TARGET * 2);
        vm.deal(buyer, TARGET * 2);
    }

    function testDelegatedBuyDeliversToRecipientAndRefundsOnlyThePayer() external {
        (uint256 principal, uint256 fee, uint256 total) = market.quoteBuy(AMOUNT);
        V1Market.DelegatedBuy memory order = _order(buyer, RECIPIENT, total + 1 ether);
        bytes memory signature = _sign(market, order);
        uint256 payerBefore = PAYER.balance;
        uint256 buyerBefore = buyer.balance;
        vm.prank(PAYER);
        market.buyDelegated{value: order.maxPayment}(order, signature);
        require(PAYER.balance == payerBefore - total && buyer.balance == buyerBefore, "payer refund");
        require(project.balanceOf(RECIPIENT) == AMOUNT && project.balanceOf(PAYER) == 0, "direct eligible delivery");
        require(market.reserve() == principal && quote.balanceOf(address(market.claims())) == fee, "shared economics");
        require(market.delegatedBuyNonce(buyer) == 1, "nonce consumed");
        _assertRejected(market, order, signature, PAYER, V1Market.InvalidBuyAuthorization.selector);
    }

    function testRelayerCanProvideNativeValueWhenPayerIsBoundForRefund() external {
        (,, uint256 total) = market.quoteBuy(AMOUNT);
        V1Market.DelegatedBuy memory order = _order(buyer, RECIPIENT, total + 1 ether);
        order.caller = OTHER;
        bytes memory signature = _sign(market, order);
        vm.deal(OTHER, total + 1 ether);
        uint256 payerBefore = PAYER.balance;
        uint256 relayerBefore = OTHER.balance;
        vm.prank(OTHER);
        market.buyDelegated{value: order.maxPayment}(order, signature);
        require(PAYER.balance == payerBefore + 1 ether, "excess refund to payer");
        require(OTHER.balance == relayerBefore - total - 1 ether, "relayer funded value");
        require(project.balanceOf(RECIPIENT) == AMOUNT, "relayed delivery");
    }

    function testDelegatedBuyBindsMarketAmountCallerAndExpiry() external {
        (,, uint256 total) = market.quoteBuy(AMOUNT);
        V1Market.DelegatedBuy memory order = _order(buyer, RECIPIENT, total);
        bytes memory signature = _sign(market, order);
        _assertRejected(_market(), order, signature, PAYER, V1Market.InvalidBuyAuthorization.selector);
        vm.deal(OTHER, TARGET);
        _assertRejected(market, order, signature, OTHER, V1Market.InvalidBuyAuthorization.selector);
        order.amount += 1;
        _assertRejected(market, order, signature, PAYER, V1Market.InvalidBuyAuthorization.selector);
        order.amount -= 1;
        order.payer = OTHER;
        _assertRejected(market, order, signature, PAYER, V1Market.InvalidBuyAuthorization.selector);
        order.payer = PAYER;
        vm.warp(order.deadline + 1);
        _assertRejected(market, order, signature, PAYER, V1Market.DeadlinePassed.selector);
        require(market.delegatedBuyNonce(buyer) == 0, "rejections leave nonce intact");
    }

    function testDelegatedBuyRechecksBothCredentialsAndRegistryAvailability() external {
        (,, uint256 total) = market.quoteBuy(AMOUNT);
        V1Market.DelegatedBuy memory order = _order(buyer, RECIPIENT, total);
        bytes memory signature = _sign(market, order);
        registry.setEligible(buyer, false);
        _assertRejected(market, order, signature, PAYER, V1Market.MissingAgentId.selector);
        registry.setEligible(buyer, true);
        registry.setEligible(RECIPIENT, false);
        _assertRejected(market, order, signature, PAYER, V1Market.MissingAgentId.selector);
        registry.setEligible(RECIPIENT, true);
        registry.setRevertReads(true);
        _assertRejected(market, order, signature, PAYER, V1Market.AgentIdRegistryUnavailable.selector);
        require(market.delegatedBuyNonce(buyer) == 0, "failed eligibility leaves nonce intact");
    }

    function testEligibleSmartWalletCanBuyDirectlyAndDelegateThroughErc1271() external {
        EligibleSmartWallet account = new EligibleSmartWallet(buyer);
        registry.setEligible(address(account), true);
        (,, uint256 total) = market.quoteBuy(AMOUNT);
        vm.prank(buyer);
        account.directBuy{value: total}(market, AMOUNT);
        require(project.balanceOf(address(account)) == AMOUNT, "eligible contract wallet direct delivery");

        (,, total) = market.quoteBuy(AMOUNT);
        V1Market.DelegatedBuy memory order = _order(address(account), address(account), total);
        bytes memory signature = _sign(market, order);
        vm.prank(PAYER);
        market.buyDelegated{value: total}(order, signature);
        require(project.balanceOf(address(account)) == 2 * AMOUNT, "1271 direct delivery");
    }

    function testMigrationClosesAStillValidDelegatedAuthorization() external {
        (,, uint256 total) = market.quoteBuy(AMOUNT);
        V1Market.DelegatedBuy memory order = _order(buyer, RECIPIENT, total);
        bytes memory signature = _sign(market, order);
        (,, uint256 full) = market.quoteBuy(V1Economics.CURVE_INVENTORY);
        vm.prank(buyer);
        market.buy{value: full}(V1Economics.CURVE_INVENTORY, full, block.timestamp);
        market.migrate();
        _assertRejected(market, order, signature, PAYER, V1Market.TradingClosed.selector);
        require(market.delegatedBuyNonce(buyer) == 0, "closed market leaves nonce intact");
    }

    function _market() private returns (V1Market result) {
        result = new V1Market(
            IWrappedNativeV1(address(quote)), project, new TestPool(), registry, TARGET, buyer, RECIPIENT, OTHER
        );
        project.mint(address(result), V1Economics.INITIAL_SUPPLY);
    }

    function _order(address signer, address recipient, uint256 maxPayment)
        private view returns (V1Market.DelegatedBuy memory)
    {
        return V1Market.DelegatedBuy(signer, PAYER, recipient, PAYER, AMOUNT, maxPayment, 0, block.timestamp + 1 hours);
    }

    function _sign(V1Market venue, V1Market.DelegatedBuy memory order) private returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(BUYER_KEY, venue.hashDelegatedBuy(order));
        return abi.encodePacked(r, s, v);
    }

    function _assertRejected(
        V1Market venue, V1Market.DelegatedBuy memory order, bytes memory signature, address caller, bytes4 selector
    ) private {
        vm.expectRevert(selector);
        vm.prank(caller);
        venue.buyDelegated{value: order.maxPayment}(order, signature);
    }
}
