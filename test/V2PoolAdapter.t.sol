// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {V1Factory, V1ProjectToken} from "../src/V1Factory.sol";
import {V1Market} from "../src/V1Market.sol";
import {IERC20V1, V1Economics} from "../src/V1Economics.sol";
import {IV2Factory, V2PoolAdapter, V2PoolAdapterFactory} from "../src/V2PoolAdapter.sol";
import {StableFixture, VmFactory} from "./V1Factory.t.sol";
import {AgentIdFixture} from "./V1Economics.t.sol";

contract PairFixture {
    address public immutable factory = msg.sender;
    address public immutable token0;
    address public immutable token1;
    uint256 public totalSupply;
    uint112 private reserve0;
    uint112 private reserve1;
    mapping(address => uint256) public balanceOf;

    constructor(address a, address b) {
        (token0, token1) = a < b ? (a, b) : (b, a);
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (reserve0, reserve1, 0);
    }

    function mint(address recipient) external returns (uint256 liquidity) {
        require(totalSupply == 0);
        reserve0 = uint112(IERC20V1(token0).balanceOf(address(this)));
        reserve1 = uint112(IERC20V1(token1).balanceOf(address(this)));
        totalSupply = Math.sqrt(uint256(reserve0) * uint256(reserve1));
        liquidity = totalSupply - 1_000;
        balanceOf[address(0)] = 1_000;
        balanceOf[recipient] = liquidity;
    }
}

contract DexFixture is IV2Factory {
    mapping(address => mapping(address => address)) public getPair;

    function createPair(address a, address b) external returns (address pair) {
        require(getPair[a][b] == address(0));
        pair = address(new PairFixture(a, b));
        getPair[a][b] = pair;
        getPair[b][a] = pair;
    }
}

contract V2PoolAdapterTest {
    VmFactory private constant vm = VmFactory(address(uint160(uint256(keccak256("hevm cheat code")))));
    bytes32 private constant AGENT = keccak256("agent");
    bytes32 private constant METADATA = keccak256("verified research");
    StableFixture private quote;
    DexFixture private dex;
    AgentIdFixture private registry;
    V1Market private market;

    function setUp() public {
        quote = new StableFixture();
        dex = new DexFixture();
        registry = new AgentIdFixture();
        registry.setEligible(address(this), true);
        V1Factory factory = new V1Factory(
            IERC20Metadata(address(quote)), new V2PoolAdapterFactory(dex), registry, address(this), address(0xCAFE)
        );
        factory.authorize(
            AGENT,
            address(this),
            address(0xB0B),
            keccak256(abi.encode("Research", "RSH", METADATA, 3 ether)),
            3 ether,
            block.timestamp + 1 hours
        );
        market = factory.launch(AGENT, "Research", "RSH", METADATA, 3 ether);
        vm.deal(address(this), 20 ether);
        (,, uint256 total) = market.quoteBuy(V1Economics.CURVE_INVENTORY);
        market.buy{value: total}(V1Economics.CURVE_INVENTORY, total, block.timestamp);
    }

    function testV2MigrationSeedsCanonicalPairAndRetiresMintedLP() external {
        V2PoolAdapter adapter = V2PoolAdapter(address(market.pool()));
        vm.expectRevert(V2PoolAdapter.UnauthorizedMarket.selector);
        adapter.prepare();
        market.migrate();
        address token = address(market.project());
        PairFixture pair = PairFixture(dex.getPair(token, address(quote)));
        require(quote.balanceOf(address(pair)) == 3e18, "quote side");
        require(market.project().balanceOf(address(pair)) == V1Economics.DEX_INVENTORY, "project side");
        require(pair.balanceOf(adapter.LP_SINK()) == pair.totalSupply() - 1_000, "LP sink");
        require(market.claims().totalAccrued() == 3.75e16 && market.reserve() == 0, "accounting");
    }

    function testExistingPairWithNonzeroQuoteKeepsCurveExitAvailable() external {
        V1ProjectToken token = V1ProjectToken(address(market.project()));
        address pair = dex.createPair(address(token), address(quote));
        quote.mint(pair, 1);
        vm.expectRevert(V1Market.InvalidPool.selector);
        market.migrate();
        require(!market.migrated() && market.reserve() == 3e18, "migration rolled back");
        token.approve(address(market), V1Economics.CURVE_INVENTORY);
        (,, uint256 proceeds) = market.quoteSell(V1Economics.CURVE_INVENTORY);
        market.sellToWBNB(V1Economics.CURVE_INVENTORY, proceeds, block.timestamp);
        require(market.reserve() == 0 && quote.balanceOf(address(this)) == proceeds, "curve exit");
    }
}
