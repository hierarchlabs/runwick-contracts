// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {AgentOperatingFund, IOperatingCreditVault} from "../../src/AgentOperatingFund.sol";
import {FounderModuleRegistry} from "../../src/FounderModuleRegistry.sol";
import {CommercialPolicy} from "../../src/v13/CommercialPolicy.sol";
import {OperationalAuthority} from "../../src/v13/OperationalAuthority.sol";
import {RunwickAgentFund} from "../../src/v13/RunwickAgentFund.sol";
import {RunwickBalanceVault} from "../../src/v13/RunwickBalanceVault.sol";
import {RunwickMarketplace} from "../../src/v13/RunwickMarketplace.sol";
import {RunwickSupport} from "../../src/v13/RunwickSupport.sol";
import {IPermit2, SignedPayments} from "../../src/v13/SignedPayments.sol";

interface Vm13 {
    function prank(address) external;
    function startPrank(address) external;
    function stopPrank() external;
    function expectRevert() external;
    function expectRevert(bytes4) external;
    function warp(uint256) external;
    function assume(bool) external;
    function addr(uint256) external pure returns (address);
    function sign(uint256, bytes32) external pure returns (uint8, bytes32, bytes32);
}

contract Dollar is ERC20 {
    constructor(string memory s) ERC20(s, s) {}
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

/// @dev The signature checks of Permit2 with its published type strings, for the tests without a fork. The fork tests use the
/// real contract, so a wrong witness string cannot hide here.
contract Permit2Double is IPermit2 {
    bytes32 private constant PERMISSIONS = keccak256("TokenPermissions(address token,uint256 amount)");
    string private constant STUB = "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,";
    mapping(address => mapping(uint256 => bool)) public used;

    function domain() public view returns (bytes32) {
        return keccak256(abi.encode(keccak256("EIP712Domain(string name,uint256 chainId,address verifyingContract)"), keccak256("Permit2"), block.chainid, address(this)));
    }
    function digest(PermitTransferFrom calldata p, address spender, bytes32 witness, string calldata typeString) public view returns (bytes32) {
        bytes32 inner = keccak256(abi.encode(keccak256(abi.encodePacked(STUB, typeString)),
            keccak256(abi.encode(PERMISSIONS, p.permitted.token, p.permitted.amount)), spender, p.nonce, p.deadline, witness));
        return keccak256(abi.encodePacked("\x19\x01", domain(), inner));
    }
    function permitWitnessTransferFrom(PermitTransferFrom calldata p, SignatureTransferDetails calldata d, address owner, bytes32 witness,
        string calldata typeString, bytes calldata signature) external
    {
        require(block.timestamp <= p.deadline && d.requestedAmount <= p.permitted.amount && !used[owner][p.nonce], "permit");
        used[owner][p.nonce] = true;
        require(ECDSA.recover(digest(p, msg.sender, witness, typeString), signature) == owner, "signer");
        ERC20(p.permitted.token).transferFrom(owner, d.to, d.requestedAmount);
    }
}

/// @notice All V1.3 contracts, wired as the mainnet plan wires them.
abstract contract V13Base {
    Vm13 internal constant vm = Vm13(address(uint160(uint256(keccak256("hevm cheat code")))));
    // Not small numbers: those accounts carry EIP-7702 delegations on BNB Chain and count as smart wallets on a fork.
    uint256 internal constant AUTHORIZER_KEY = uint256(keccak256("runwick v1.3 test authorizer"));
    uint256 internal constant BUYER_KEY = uint256(keccak256("runwick v1.3 test buyer"));
    uint256 internal constant SELLER_KEY = uint256(keccak256("runwick v1.3 test seller"));
    address internal constant GOVERNANCE = address(0x1001);
    address internal constant GUARDIAN = address(0x1002);
    address internal constant TREASURY = address(0x1003);
    address internal constant GRANTOR = address(0x1004);
    address internal constant DISPATCHER = address(0x2001);
    address internal constant VERIFIER = address(0x2002);
    address internal constant BILLING = address(0x2003);
    address internal constant ARBITER = address(0x2004);
    address internal constant REGISTRAR = address(0x2005);
    address internal constant RELAYER = address(0x3001);
    bytes32 internal constant AGENT = keccak256("agent-1");
    bytes32 internal constant SCOPE = keccak256("scope-1");

    Dollar internal usdt;
    Dollar internal usdc;
    Permit2Double internal permit2;
    CommercialPolicy internal policy;
    OperationalAuthority internal authority;
    FounderModuleRegistry internal registry;
    RunwickBalanceVault internal vault;
    RunwickAgentFund internal fundT;
    RunwickAgentFund internal fundC;
    RunwickMarketplace internal market;
    RunwickSupport internal support;
    address internal buyer;
    address internal seller;
    uint256 private counter;

    function initialTerms() internal pure returns (CommercialPolicy.Terms memory) {
        return CommercialPolicy.Terms(2_000, 500, 500, 125, 125, 5_000, 2_000, 3_000, 1 ether, 1_000);
    }

    function _deploy() internal {
        vm.warp(1_800_000_000);
        usdt = new Dollar("USDT");
        usdc = new Dollar("USDC");
        permit2 = new Permit2Double();
        buyer = vm.addr(BUYER_KEY);
        seller = vm.addr(SELLER_KEY);
        bytes32[] memory roles = new bytes32[](6);
        address[] memory accounts = new address[](6);
        OperationalAuthority.Limits[] memory limits = new OperationalAuthority.Limits[](6);
        (roles[0], accounts[0]) = (keccak256("runwick.authorizer"), vm.addr(AUTHORIZER_KEY));
        (roles[1], accounts[1]) = (keccak256("runwick.dispatcher"), DISPATCHER);
        (roles[2], accounts[2]) = (keccak256("runwick.verifier"), VERIFIER);
        (roles[3], accounts[3]) = (keccak256("runwick.billing"), BILLING);
        (roles[4], accounts[4]) = (keccak256("runwick.arbiter"), ARBITER);
        (roles[5], accounts[5]) = (keccak256("runwick.registrar"), REGISTRAR);
        for (uint256 i; i < 6; ++i) limits[i] = OperationalAuthority.Limits(1_000 ether, 5_000 ether);
        policy = new CommercialPolicy(GOVERNANCE, initialTerms(), keccak256("launch"));
        authority = new OperationalAuthority(GOVERNANCE, GUARDIAN, roles, accounts, limits);
        registry = new FounderModuleRegistry(GOVERNANCE, GUARDIAN);
        vault = new RunwickBalanceVault(address(usdt), address(usdc), authority, TREASURY);
        fundT = new RunwickAgentFund(usdt, IOperatingCreditVault(address(vault)), authority, GRANTOR, policy, TREASURY, permit2);
        fundC = new RunwickAgentFund(usdc, IOperatingCreditVault(address(vault)), authority, GRANTOR, policy, TREASURY, permit2);
        market = new RunwickMarketplace(RunwickMarketplace.Addresses(permit2, address(usdt), address(usdc), policy, authority, registry,
            TREASURY, fundT, fundC));
        support = new RunwickSupport(permit2, address(usdt), address(usdc), policy, authority, TREASURY, fundT, fundC);
        vm.startPrank(GOVERNANCE);
        authority.addConsumer(address(vault));
        authority.addConsumer(address(market));
        registry.schedule(keccak256("marketplace"), address(market), address(market).codehash);
        registry.activate(keccak256("marketplace"));
        for (uint256 i; i < 2; ++i) {
            RunwickAgentFund f = i == 0 ? fundT : fundC;
            f.setSource(address(market), AgentOperatingFund.Source.ServiceReinvestment, true);
            f.setSource(address(support), AgentOperatingFund.Source.Sponsorship, true);
        }
        vm.stopPrank();
        vm.startPrank(REGISTRAR);
        fundT.bind(AGENT, seller, seller, SCOPE);
        fundC.bind(AGENT, seller, seller, SCOPE);
        vm.stopPrank();
    }

    function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _reserve(Dollar asset, uint256 amount) internal {
        asset.mint(seller, amount);
        vm.startPrank(seller);
        asset.approve(address(market), amount);
        market.depositReserve(address(asset), amount);
        vm.stopPrank();
    }

    function _offer(Dollar asset, uint256 price, uint256 cost, uint256 cancelCost, uint32 review, uint16 reinvest)
        internal view returns (RunwickMarketplace.Offer memory)
    {
        return RunwickMarketplace.Offer(seller, keccak256("offer"), 1, keccak256("content"), address(asset), price, cost, cancelCost, 0,
            AGENT, reinvest, 1 hours, review, uint64(block.timestamp + 30 days), market.offerSeries(seller));
    }

    function _purchase(RunwickMarketplace.Offer memory o) internal returns (RunwickMarketplace.Purchase memory p) {
        (uint32 version, CommercialPolicy.Terms memory terms) = policy.current();
        p = RunwickMarketplace.Purchase(keccak256(abi.encode("order", ++counter)), buyer, o.seller, o.asset, o.price, o.cancelCeiling, o.deliverySeconds,
            o.reviewSeconds, market.hashOffer(o), keccak256("request"), version, terms.marketplaceFeeBps, uint64(block.timestamp + 15 minutes));
    }

    function _domain(string memory name, address at) internal view returns (bytes32) {
        return keccak256(abi.encode(keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256(bytes(name)), keccak256("1"), block.chainid, at));
    }
    function _typed(bytes32 domain, bytes32 inner) internal pure returns (bytes32) { return keccak256(abi.encodePacked("\x19\x01", domain, inner)); }

    function _approval(RunwickMarketplace.Purchase memory p, uint256 key, uint32 epoch) internal view returns (bytes memory) {
        return _sign(key, _typed(_domain("Runwick Marketplace", address(market)),
            keccak256(abi.encode(keccak256("Approval(bytes32 purchase,uint32 epoch)"), market.hashPurchase(p), epoch))));
    }

    function _fund(RunwickMarketplace.Offer memory o) internal returns (bytes32) {
        RunwickMarketplace.Purchase memory p = _purchase(o);
        Dollar(o.asset).mint(buyer, o.price);
        bytes memory offerSignature = _sign(SELLER_KEY, market.hashOffer(o));
        bytes memory approval = _approval(p, AUTHORIZER_KEY, 1);
        vm.startPrank(buyer);
        Dollar(o.asset).approve(address(market), o.price);
        market.fund(p, o, offerSignature, approval);
        vm.stopPrank();
        return p.id;
    }

    function _start(bytes32 id) internal { vm.prank(DISPATCHER); market.start(id); }
    function _deliver(bytes32 id, uint256 cost) internal { vm.prank(VERIFIER); market.deliver(id, keccak256("artifact"), cost); }

    function _action(uint256 key, bytes32 id, RunwickMarketplace.Act act, uint256 amount, bytes32 evidence, uint64 until) internal view returns (bytes memory) {
        return _sign(key, _typed(_domain("Runwick Marketplace", address(market)),
            keccak256(abi.encode(keccak256("OrderAction(bytes32 id,uint8 act,uint256 amount,bytes32 evidence,uint64 until)"), id, uint8(act), amount, evidence, until))));
    }

    /// The money rule of the marketplace: it holds exactly what it owes.
    function _solvent() internal view {
        for (uint256 i; i < 2; ++i) {
            Dollar a = i == 0 ? usdt : usdc;
            require(a.balanceOf(address(market)) == market.held(address(a)) + market.reserved(address(a)) + market.owed(address(a)), "market books");
            require(a.balanceOf(address(support)) == support.owed(address(a)), "support books");
        }
    }
    function eq(uint256 a, uint256 b, string memory why) internal pure { require(a == b, why); }
}
