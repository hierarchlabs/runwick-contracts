// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IOperatingCreditVault} from "../../src/AgentOperatingFund.sol";
import {RunwickAgentFund} from "../../src/v13/RunwickAgentFund.sol";
import {RunwickMarketplace} from "../../src/v13/RunwickMarketplace.sol";
import {RunwickSupport} from "../../src/v13/RunwickSupport.sol";
import {IPermit2, SignedPayments} from "../../src/v13/SignedPayments.sol";
import {V13Base, Permit2Double} from "./V13Base.sol";

interface VmFork { function skip(bool) external; function prank(address) external; }

/// @notice The signed payments with the real USDT, USDC and Permit2 of BNB Chain. The buyer owns no BNB in any of these tests.
contract V13PaymentsForkTest is V13Base {
    address private constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address private constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address private constant USDC = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
    string private constant PURCHASE = "Purchase witness)Purchase(bytes32 id,address payer,address seller,address asset,uint256 price,uint256 cancelCeiling,uint32 deliverySeconds,uint32 reviewSeconds,bytes32 offerHash,bytes32 requestHash,uint32 policyVersion,uint16 feeBps,uint64 fundUntil)TokenPermissions(address token,uint256 amount)";
    string private constant GIFT = "Gift witness)Gift(bytes32 id,address giver,uint8 kind,bytes32 agentId,address creator,address asset,uint256 amount,uint32 policyVersion,uint16 feeBps,uint256 networkFee,uint64 until)TokenPermissions(address token,uint256 amount)";

    function _real() private {
        VmFork(address(vm)).skip(block.chainid != 56);
        _deploy();
        // The books of the base stay, the money becomes real.
        fundT = new RunwickAgentFund(IERC20(USDT), IOperatingCreditVault(address(vault)), authority, GRANTOR, policy, TREASURY, IPermit2(PERMIT2));
        fundC = new RunwickAgentFund(IERC20(USDC), IOperatingCreditVault(address(vault)), authority, GRANTOR, policy, TREASURY, IPermit2(PERMIT2));
        market = new RunwickMarketplace(RunwickMarketplace.Addresses(IPermit2(PERMIT2), USDT, USDC, policy, authority, registry, TREASURY, fundT, fundC));
        support = new RunwickSupport(IPermit2(PERMIT2), USDT, USDC, policy, authority, TREASURY, fundT, fundC);
        vm.startPrank(GOVERNANCE);
        authority.addConsumer(address(market));
        registry.schedule(keccak256("marketplace"), address(market), address(market).codehash);
        vm.warp(block.timestamp + 7 days); // a replacement waits
        registry.activate(keccak256("marketplace"));
        vm.stopPrank();
        vm.startPrank(REGISTRAR);
        fundT.bind(AGENT, seller, seller, SCOPE);
        fundC.bind(AGENT, seller, seller, SCOPE);
        vm.stopPrank();
    }

    /// The largest pools and exchanges hold both tokens; the balance is taken from one of them on the fork.
    function _money(address asset, address to, uint256 amount) private {
        address holder = asset == USDT ? 0x16b9a82891338f9bA80E2D6970FddA79D1eb0daE : 0xd99c7F6C65857AC913a8f880A4cb84032AB2FC5b;
        vm.prank(holder);
        IERC20(asset).transfer(to, amount);
    }

    function _permit(address asset, uint256 amount, address spender, bytes32 witness, string memory kind, uint256 nonce) private view returns (SignedPayments.Permit memory) {
        uint256 deadline = block.timestamp + 1 hours;
        string memory stub = "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,";
        bytes32 inner = keccak256(abi.encode(keccak256(abi.encodePacked(stub, kind)),
            keccak256(abi.encode(keccak256("TokenPermissions(address token,uint256 amount)"), asset, amount)), spender, nonce, deadline, witness));
        bytes32 domain = keccak256(abi.encode(keccak256("EIP712Domain(string name,uint256 chainId,address verifyingContract)"), keccak256("Permit2"), block.chainid, PERMIT2));
        return SignedPayments.Permit(nonce, deadline, _sign(BUYER_KEY, _typed(domain, inner)));
    }

    function testForkBuyerWithoutBnbPaysOnePriceInBothAssets() public {
        _real();
        require(buyer.balance == 0, "no BNB");
        for (uint256 i; i < 2; ++i) {
            address asset = i == 0 ? USDT : USDC;
            _money(asset, buyer, 10 ether);
            vm.prank(buyer); // the one approval a paymaster or the buyer has to carry
            IERC20(asset).approve(PERMIT2, 10 ether);
            RunwickMarketplace.Offer memory o = _offer(usdt, 10 ether, 0, 0, 0, 0);
            o.asset = asset;
            RunwickMarketplace.Purchase memory p = _purchase(o);
            bytes memory s1 = _sign(SELLER_KEY, market.hashOffer(o));
            bytes memory s2 = _approval(p, AUTHORIZER_KEY, 1);
            SignedPayments.Permit memory permit = _permit(asset, 10 ether, address(market), market.purchaseStructHash(p), PURCHASE, i);
            vm.prank(RELAYER);
            market.fundPermitted(p, o, s1, s2, permit);
            eq(IERC20(asset).balanceOf(buyer), 0, "one price");
            _start(p.id);
            _deliver(p.id, 0);
            market.claimFor(seller, asset);
            eq(IERC20(asset).balanceOf(seller), 8 ether, "creator");
        }
    }

    function testForkATipIsSignedAndRelayed() public {
        _real();
        _money(USDC, buyer, 5 ether);
        vm.prank(buyer);
        IERC20(USDC).approve(PERMIT2, 5 ether);
        RunwickSupport.Gift memory g = RunwickSupport.Gift(keccak256("g"), buyer, 1, AGENT, seller, USDC, 5 ether, 1, 500, 0, uint64(block.timestamp + 1 hours));
        SignedPayments.Permit memory permit = _permit(USDC, 5 ether, address(support), support.giftStructHash(g), GIFT, 9);
        support.givePermitted(g, permit);
        support.claimFor(seller, USDC);
        eq(IERC20(USDC).balanceOf(seller), 4.75 ether, "95%");
    }
}
