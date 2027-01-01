// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {CommercialPolicy} from "../../src/v13/CommercialPolicy.sol";
import {RunwickMarket, RunwickMarketDeployer} from "../../src/v13/RunwickMarketFactory.sol";
import {V1Market, IV1Pool} from "../../src/V1Market.sol";
import {V1Economics, IAgentIdRegistryV1, IERC20V1, IWrappedNativeV1} from "../../src/V1Economics.sol";
import {V13Base, Dollar} from "./V13Base.sol";

contract Wrapped is Dollar("WBNB") {
    function deposit() external payable { _mint(msg.sender, msg.value); }
    function withdraw(uint256 a) external { _burn(msg.sender, a); (bool ok,) = msg.sender.call{value: a}(""); require(ok); }
}
contract Ids { function balanceOf(address) external pure returns (uint256) { return 1; } }
contract NoPool {}

contract LaunchpadV13Test is V13Base {
    address private constant CREATOR = address(0xC0);
    address private constant OPERATIONS = address(0x0F);
    Wrapped private wbnb;
    RunwickMarketDeployer private deployer;

    receive() external payable {}

    function setUp() public {
        _deploy();
        wbnb = new Wrapped();
        deployer = new RunwickMarketDeployer(policy);
    }

    function _market() private returns (V1Market m, Dollar token) {
        token = new Dollar("AGT");
        m = deployer.create(IWrappedNativeV1(address(wbnb)), IERC20V1(address(token)), IV1Pool(address(new NoPool())), IAgentIdRegistryV1(address(new Ids())),
            3 ether, CREATOR, OPERATIONS, TREASURY);
        token.mint(address(m), 1_000_000_000 ether);
    }

    function _trade(V1Market m, Dollar token, uint256 amount) private returns (uint256 fees) {
        (uint256 principal, uint256 fee, uint256 total) = m.quoteBuy(amount);
        eq(fee, principal * m.buyFeeBps() / 10_000, "buy fee");
        m.buy{value: total}(amount, total, block.timestamp);
        (uint256 gross, uint256 sellFee,) = m.quoteSell(amount);
        eq(sellFee, gross * m.sellFeeBps() / 10_000, "sell fee");
        token.approve(address(m), amount);
        m.sell(amount, 0, block.timestamp);
        return fee + sellFee;
    }

    function testAMarketKeepsTheTermsItWasCreatedWith() public {
        (V1Market first, Dollar a) = _market();
        eq(first.buyFeeBps(), 125, "1.25%");
        eq(first.sellFeeBps(), 125, "1.25%");
        CommercialPolicy.Terms memory t = initialTerms();
        (t.buyFeeBps, t.sellFeeBps, t.creatorBps, t.operationsBps, t.platformBps) = (200, 50, 6_000, 2_500, 1_500);
        vm.prank(GOVERNANCE);
        policy.schedule(t, uint64(block.timestamp + 7 days), 2, keccak256("n"));
        vm.warp(block.timestamp + 7 days);
        (V1Market second, Dollar b) = _market();
        uint256 f = _trade(first, a, 50_000_000 ether);
        eq(first.claims().accrued(CREATOR), _twice(f, 5_000, 125), "50%");
        eq(first.claims().accrued(TREASURY) + first.claims().accrued(CREATOR) + first.claims().accrued(OPERATIONS), f, "nothing lost");
        require(first.claims().accrued(TREASURY) * 10_000 / f == 3_000, "30%");
        _trade(second, b, 50_000_000 ether);
        eq(second.buyFeeBps(), 200, "new terms");
        eq(second.sellFeeBps(), 50, "new terms");
        eq(second.claims().creatorBps(), 6_000, "new split");
        eq(second.claims().operationsBps(), 2_500, "new split");
        eq(first.buyFeeBps(), 125, "old market unchanged");
    }

    /// Two equal fees, each rounded on its own.
    function _twice(uint256 sum, uint256 share, uint256) private pure returns (uint256) { return 2 * (sum / 2 * share / 10_000); }

    function testOnlyTheFactoryCreatesMarkets() public {
        vm.prank(CREATOR);
        vm.expectRevert(RunwickMarketDeployer.UnauthorizedFactory.selector);
        deployer.create(IWrappedNativeV1(address(wbnb)), IERC20V1(address(usdt)), IV1Pool(address(this)), IAgentIdRegistryV1(address(this)), 3 ether, CREATOR, OPERATIONS, TREASURY);
    }

    function testFuzzASplitLosesNothing(uint128 fee, uint16 creator, uint16 operations) public pure {
        creator = 5_000 + creator % 4_001;
        operations = 1_000 + operations % (9_001 - creator);
        V1Economics.FeeShares memory s = V1Economics.split(fee, creator, operations);
        eq(s.creator + s.operations + s.platform, fee, "whole");
        eq(s.creator, uint256(fee) * creator / 10_000, "creator");
        eq(s.operations, uint256(fee) * operations / 10_000, "operations");
    }
}
