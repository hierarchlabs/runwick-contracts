// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {RunwickMarketplace} from "../../src/v13/RunwickMarketplace.sol";
import {RunwickSupport} from "../../src/v13/RunwickSupport.sol";
import {V13Base, Dollar} from "./V13Base.sol";

/// @notice Random orders, deliveries, failures, cancellations, disputes, gifts, withdrawals and passing time. The handler writes
/// its own books from what was minted, so the invariants compare the contracts with something other than themselves.
contract Handler13 is V13Base {
    bytes32[] public orders;
    mapping(bytes32 => uint256) public endings;
    uint256[2] public minted;
    uint256 public secondEndings;
    uint256 public done;

    constructor() { _deploy(); }

    function _asset(uint256 a) private view returns (Dollar) { return a % 2 == 0 ? usdt : usdc; }
    function _pick(uint256 n) private view returns (bytes32) { return orders.length == 0 ? bytes32(0) : orders[n % orders.length]; }
    function total() external view returns (uint256) { return orders.length; }
    function parts() external view returns (address, address, address, address, address, address, address) {
        return (address(market), address(support), address(fundT), address(fundC), address(usdt), address(usdc), address(vault));
    }
    function people() external view returns (address, address, address) { return (buyer, seller, TREASURY); }

    function _ended(bytes32 id) private {
        RunwickMarketplace.State s = market.getOrder(id).state;
        if (s != RunwickMarketplace.State.Settled && s != RunwickMarketplace.State.Refunded) return;
        if (endings[id] != 0) ++secondEndings;
        endings[id] = 1;
        ++done;
    }

    function open(uint256 a, uint256 price, uint256 cost, uint256 cancelCost, uint8 review, uint16 reinvest) external {
        Dollar asset = _asset(a);
        price = 1 ether + price % 100 ether;
        cost %= price / 2 + 1;
        cancelCost %= cost + 1;
        if (cost != 0) { minted[a % 2] += cost; _reserve(asset, cost); }
        minted[a % 2] += price;
        orders.push(_fund(_offer(asset, price, cost, cancelCost, review % 2 == 0 ? 0 : 24 hours, reinvest % 10_001)));
    }

    function begin(uint256 n) external { vm.prank(DISPATCHER); try market.start(_pick(n)) {} catch {} }

    function deliver(uint256 n, uint256 cost) external {
        bytes32 id = _pick(n);
        cost %= uint256(market.getOrder(id).costCeiling) + 1;
        vm.prank(VERIFIER);
        try market.deliver(id, keccak256("work"), cost) { _ended(id); } catch {}
    }

    function fail(uint256 n, uint8 fault, uint256 cost) external {
        bytes32 id = _pick(n);
        cost %= uint256(market.getOrder(id).costCeiling) + 1;
        vm.prank(VERIFIER);
        try market.fail(id, RunwickMarketplace.Fault(2 + fault % 3), fault % 3 == 0 ? cost : 0, keccak256("why")) { _ended(id); } catch {}
    }

    function customer(uint256 n, uint8 what, uint256 amount) external {
        bytes32 id = _pick(n);
        vm.prank(buyer);
        if (what % 3 == 0) { try market.cancel(id) { _ended(id); } catch {} }
        else if (what % 3 == 1) { try market.accept(id) { _ended(id); } catch {} }
        else { amount = 1 + amount % (uint256(market.getOrder(id).price) + 1); try market.dispute(id, amount, keccak256("bad")) {} catch {} }
    }

    function confirm(uint256 n, uint256 cost) external {
        bytes32 id = _pick(n);
        cost %= uint256(market.getOrder(id).cancelCeiling) + 1;
        vm.prank(VERIFIER);
        try market.confirmCancel(id, cost) { _ended(id); } catch {}
    }

    function decide(uint256 n, uint256 back, uint8 fault, bool appeal) external {
        bytes32 id = _pick(n);
        back %= uint256(market.getOrder(id).disputed) + 1;
        vm.prank(ARBITER);
        try market.decide(id, back, RunwickMarketplace.Fault(fault % 5), keccak256("d")) {} catch {}
        if (!appeal) return;
        vm.prank(seller);
        try market.appeal(id, keccak256("a")) {} catch {}
        vm.prank(GOVERNANCE);
        try market.decideAppeal(id, back / 2, RunwickMarketplace.Fault(fault % 5), keccak256("e")) { _ended(id); } catch {}
    }

    function time(uint256 n, uint32 seconds_) external {
        vm.warp(block.timestamp + seconds_ % 4 days);
        bytes32 id = _pick(n);
        try market.finalize(id) { _ended(id); } catch {}
    }

    function gift(uint8 kind, uint256 a, uint256 amount) external {
        Dollar asset = _asset(a);
        amount = 1 + amount % 50 ether;
        address fan = address(0xFA);
        RunwickSupport.Gift memory g = RunwickSupport.Gift(keccak256(abi.encode(minted, done, amount, kind)), fan, kind % 2, AGENT, seller, address(asset), amount, 1, 500, 0, uint64(block.timestamp));
        minted[a % 2] += amount;
        asset.mint(fan, amount);
        vm.startPrank(fan);
        asset.approve(address(support), amount);
        support.give(g);
        vm.stopPrank();
    }

    function leave(uint256 who, uint256 a) external {
        address owner = who % 3 == 0 ? buyer : who % 3 == 1 ? seller : TREASURY;
        try market.claimFor(owner, address(_asset(a))) {} catch {}
        try support.claimFor(owner, address(_asset(a))) {} catch {}
    }
}

contract V13InvariantTest {
    Handler13 private h;

    struct FuzzSelector { address addr; bytes4[] selectors; }

    function setUp() public { h = new Handler13(); }
    function targetContracts() public view returns (address[] memory t) { t = new address[](1); t[0] = address(h); }

    /// Every contract holds exactly what it owes, in both assets.
    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 200
    function invariantBooksEqualBalances() public view {
        (address m, address s, address f1, address f2, address t, address c,) = h.parts();
        address[2] memory a = [t, c];
        address[2] memory f = [f1, f2];
        for (uint256 i; i < 2; ++i) {
            require(Dollar(a[i]).balanceOf(m) == RunwickMarketplace(m).held(a[i]) + RunwickMarketplace(m).reserved(a[i]) + RunwickMarketplace(m).owed(a[i]), "market");
            require(Dollar(a[i]).balanceOf(s) == RunwickSupport(s).owed(a[i]), "support");
            require(Dollar(a[i]).balanceOf(f[i]) == F(f[i]).available(keccak256("agent-1")), "fund");
        }
    }

    /// Nothing is created and nothing disappears.
    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 200
    function invariantMoneyIsConserved() public view {
        (address m, address s, address f1, address f2, address t, address c,) = h.parts();
        (address b, address e, address p) = h.people();
        _conserved(Dollar(t), [m, s, f1, b, e, p], h.minted(0));
        _conserved(Dollar(c), [m, s, f2, b, e, p], h.minted(1));
    }

    function _conserved(Dollar d, address[6] memory owners, uint256 minted) private view {
        uint256 sum;
        for (uint256 i; i < 6; ++i) sum += d.balanceOf(owners[i]);
        require(sum == minted && sum == d.totalSupply(), "conserved");
    }

    /// No order ends twice, and open prices equal the held amount.
    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 200
    function invariantOrdersEndOnce() public view {
        require(h.secondEndings() == 0, "ended twice");
        (address m,,,, address t, address c,) = h.parts();
        uint256[2] memory open;
        for (uint256 i; i < h.total(); ++i) {
            RunwickMarketplace.Order memory o = RunwickMarketplace(m).getOrder(h.orders(i));
            if (o.state == RunwickMarketplace.State.Settled || o.state == RunwickMarketplace.State.Refunded) continue;
            bool disputed = o.state == RunwickMarketplace.State.Disputed || o.state == RunwickMarketplace.State.Resolved || o.state == RunwickMarketplace.State.Appealed;
            open[o.asset == t ? 0 : 1] += disputed ? o.disputed : o.price;
        }
        require(open[0] == RunwickMarketplace(m).held(t) && open[1] == RunwickMarketplace(m).held(c), "held");
    }
}

interface F { function available(bytes32) external view returns (uint256); }
