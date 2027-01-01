// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {PriorityFactoryFixture, PriorityMarketFixture} from "../src/PriorityMarketFixture.sol";
import {V1Factory, V1ProjectToken} from "../src/V1Factory.sol";
import {V1Market} from "../src/V1Market.sol";
import {PoolFactoryFixture} from "./V1Factory.t.sol";
import {AgentIdFixture, MockWBNB} from "./V1Economics.t.sol";
import {VmEscrow} from "./TestHelpers.sol";

interface VmPriority is VmEscrow {
    function deal(address account, uint256 amount) external;
    function etch(address account, bytes calldata code) external;
    function chainId(uint256 id) external;
}

contract PriorityMarketFixtureTest {
    VmPriority private constant vm = VmPriority(address(uint160(uint256(keccak256("hevm cheat code")))));
    uint256 private constant BUYER_KEY = 33;
    uint256 private constant RECIPIENT_KEY = 44;
    uint256 private constant TARGET = 1 ether;
    uint256 private constant CAP = 20_000_000 ether;
    bytes32 private constant METADATA = keccak256("verified Agent fixture");
    address private buyer;
    address private recipient;
    AgentIdFixture private registry;
    PriorityFactoryFixture private factory;
    MockWBNB private wrapped;

    function setUp() external {
        buyer = vm.addr(BUYER_KEY);
        recipient = vm.addr(RECIPIENT_KEY);
        registry = new AgentIdFixture();
        wrapped = new MockWBNB();
        registry.setEligible(address(this), true);
        factory = new PriorityFactoryFixture(IERC20Metadata(address(wrapped)), new PoolFactoryFixture(),
            registry, address(this), address(0xCAFE));
        vm.deal(buyer, 20 ether);
        vm.deal(recipient, 20 ether);
    }

    function testPriorityBoundariesAndPostWindowExit() external {
        uint16[3] memory lengths = [uint16(900), 1800, 3600];
        for (uint256 i; i < lengths.length; ++i) {
            PriorityMarketFixture market = _launch(lengths[i], i);
            _prove(market, BUYER_KEY, buyer);
            _prove(market, RECIPIENT_KEY, recipient);
            registry.setEligible(buyer, false);
            uint256 cost = _cost(market, buyer, 2 ether);
            vm.warp(market.priorityEndsAt() - 1);
            vm.prank(buyer);
            vm.expectRevert(V1Market.MissingAgentId.selector);
            market.buy{value: cost}(2 ether, cost, block.timestamp);
            registry.setEligible(buyer, true);
            vm.prank(buyer);
            market.buy{value: cost}(2 ether, cost, block.timestamp);
            V1ProjectToken token = V1ProjectToken(address(market.project()));
            vm.prank(buyer);
            vm.expectRevert(PriorityMarketFixture.TransfersLocked.selector);
            token.transfer(recipient, 1 ether);

            vm.warp(market.priorityEndsAt());
            registry.setEligible(buyer, false);
            vm.prank(buyer);
            token.transfer(recipient, 1 ether);
            vm.prank(recipient);
            token.approve(address(market), 1 ether);
            (,, uint256 proceeds) = market.quoteSell(1 ether);
            vm.prank(recipient);
            market.sellToWBNB(1 ether, proceeds, block.timestamp);
            require(wrapped.balanceOf(recipient) > 0);
        }
    }

    function testCapClampsRecipientAndRefundsPayment() external {
        PriorityMarketFixture market = _launch(0, 4);
        _prove(market, BUYER_KEY, buyer);
        _prove(market, RECIPIENT_KEY, recipient);
        uint256 cost = _cost(market, recipient, 2 * CAP);
        uint256 before = buyer.balance;
        vm.prank(buyer);
        market.buyWithMinimum{value: cost + 1 ether}(recipient, 2 * CAP, CAP, cost + 1 ether, block.timestamp);
        require(buyer.balance == before - cost && market.project().balanceOf(recipient) == CAP);
        _buy(market, buyer, 1 ether);
        V1ProjectToken token = V1ProjectToken(address(market.project()));
        vm.prank(buyer);
        vm.expectRevert(PriorityMarketFixture.WalletCap.selector);
        token.transfer(recipient, 1);
    }

    function testReceiversRequireProofAndSupportDelegatedAccounts() external {
        PriorityMarketFixture market = _launch(0, 5);
        _prove(market, BUYER_KEY, buyer);
        _buy(market, buyer, 1 ether);
        V1ProjectToken token = V1ProjectToken(address(market.project()));
        address unproven = address(0xABCD);
        vm.prank(buyer);
        vm.expectRevert(PriorityMarketFixture.IneligibleRecipient.selector);
        token.transfer(unproven, 1);
        address pool = address(market.pool());
        vm.prank(buyer);
        vm.expectRevert(PriorityMarketFixture.IneligibleRecipient.selector);
        token.transfer(pool, 1);
        vm.etch(recipient, abi.encodePacked(hex"ef0100", address(0x1234)));
        _prove(market, RECIPIENT_KEY, recipient);
        vm.prank(buyer);
        token.transfer(recipient, 1);
        require(token.balanceOf(recipient) == 1);
    }

    function testBoundedDelegateBindsRecipientAndMinimum() external {
        PriorityMarketFixture market = _launch(0, 6);
        _prove(market, RECIPIENT_KEY, recipient);
        uint256 cost = _cost(market, recipient, CAP);
        V1Market.DelegatedBuy memory order = V1Market.DelegatedBuy({
            buyer: buyer, payer: buyer, recipient: recipient, caller: buyer,
            amount: CAP * 2, maxPayment: cost, nonce: 0, deadline: block.timestamp
        });
        bytes memory approval = _sign(BUYER_KEY, market.boundedBuyDigest(order, CAP));
        vm.prank(buyer);
        vm.expectRevert(V1Market.InvalidBuyAuthorization.selector);
        market.buyDelegatedWithMinimum{value: cost}(order, 1, approval);
        vm.prank(buyer);
        market.buyDelegatedWithMinimum{value: cost}(order, CAP, approval);
        require(market.project().balanceOf(recipient) == CAP);
    }

    function testPublicNetworksCannotCreateFixtureFactory() external {
        vm.chainId(56);
        PoolFactoryFixture pools = new PoolFactoryFixture();
        vm.expectRevert(V1Factory.InvalidConfiguration.selector);
        new PriorityFactoryFixture(IERC20Metadata(address(wrapped)), pools, registry, address(this), address(0xCAFE));
    }

    function _launch(uint16 seconds_, uint256 index) private returns (PriorityMarketFixture) {
        bytes32 id = keccak256(abi.encode("priority", index));
        bytes32 terms = keccak256(abi.encode("Priority Agent", "PRIO", METADATA, TARGET, seconds_));
        factory.authorizeWindow(id, address(this), address(0xB0B), terms, TARGET, block.timestamp + 1 hours, seconds_);
        return PriorityMarketFixture(payable(address(factory.launch(id, "Priority Agent", "PRIO", METADATA, TARGET))));
    }

    function _prove(PriorityMarketFixture market, uint256 key, address account) private {
        market.proveRecipient(account, _sign(key, market.recipientDigest(account)));
    }

    function _cost(PriorityMarketFixture market, address account, uint256 amount) private view returns (uint256 total) {
        (, total) = market.quoteFor(account, amount);
    }

    function _buy(PriorityMarketFixture market, address account, uint256 amount) private {
        uint256 total = _cost(market, account, amount);
        vm.prank(account);
        market.buy{value: total}(amount, total, block.timestamp);
    }

    function _sign(uint256 key, bytes32 digest) private returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }
}
