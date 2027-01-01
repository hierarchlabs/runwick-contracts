// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {V1Factory} from "../src/V1Factory.sol";
import {V1Economics, IERC20V1, IAgentIdRegistryV1} from "../src/V1Economics.sol";
import {V1Market} from "../src/V1Market.sol";
import {IV2Factory, IV2Pair, V2PoolAdapter, V2PoolAdapterFactory} from "../src/V2PoolAdapter.sol";

interface VmBnbFork {
    function prank(address sender) external;
    function skip(bool skipTest) external;
    function deal(address account, uint256 balance) external;
}

/// @dev Pinned BNB fork check for real Agent ID ownership plus native BNB/WBNB
/// accounting and the historical PancakeSwap V2 fallback adapter. Infinity
/// CLAMM tiers require their separate focused fork suite.
contract V2BnbForkTest {
    VmBnbFork private constant vm = VmBnbFork(address(uint160(uint256(keccak256("hevm cheat code")))));
    IV2Factory private constant DEX = IV2Factory(0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73);
    IERC20Metadata private constant WBNB = IERC20Metadata(0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c);
    IAgentIdRegistryV1 private constant AGENT_ID_REGISTRY =
        IAgentIdRegistryV1(0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F);
    address private constant CREATOR = 0xFAc0A475a2c5c9184274bea4785422aFa418F483;
    address private constant OPERATIONS = address(0xB0B);
    address private constant PLATFORM = address(0xCAFE);

    function testForkAgentIdHolderLaunchesAllThreeBNBTiers() external {
        vm.skip(block.chainid != 56);
        require(block.number == 135439742, "pin BNB fork block");
        require(WBNB.decimals() == 18, "WBNB decimals");
        require(AGENT_ID_REGISTRY.balanceOf(CREATOR) > 0, "creator Agent ID");

        V1Factory factory = new V1Factory(
            WBNB,
            new V2PoolAdapterFactory(DEX),
            AGENT_ID_REGISTRY,
            address(this),
            PLATFORM
        );
        vm.deal(CREATOR, 100 ether);
        uint256[3] memory targets = [uint256(1 ether), uint256(3 ether), uint256(5 ether)];
        for (uint256 i; i < targets.length; ++i) {
            _launchAndMigrate(factory, targets[i], i);
        }
    }

    function _launchAndMigrate(V1Factory factory, uint256 target, uint256 index) private {
        bytes32 agent = keccak256(abi.encode("fork Agent", index));
        bytes32 metadata = keccak256(abi.encode("BNB/WBNB fork fixture", index));
        string memory name = "Fork Agent";
        string memory symbol = index == 0 ? "F1" : index == 1 ? "F3" : "F5";
        bytes32 listingDigest = keccak256(abi.encode(name, symbol, metadata, target));
        factory.authorize(agent, CREATOR, OPERATIONS, listingDigest, target, block.timestamp + 1);

        vm.prank(CREATOR);
        V1Market market = factory.launch(agent, name, symbol, metadata, target);
        require(market.graduationTargetWBNB() == target, "immutable target");

        (,, uint256 total) = market.quoteBuy(V1Economics.CURVE_INVENTORY);
        vm.prank(CREATOR);
        market.buy{value: total}(V1Economics.CURVE_INVENTORY, total, block.timestamp);
        require(market.reserve() == target && market.graduationReady(), "backed target");
        market.migrate();

        IV2Pair pair = IV2Pair(DEX.getPair(address(market.project()), address(WBNB)));
        require(IERC20V1(address(WBNB)).balanceOf(address(pair)) == target, "WBNB funding");
        require(market.project().balanceOf(address(pair)) == V1Economics.DEX_INVENTORY, "project funding");
        require(pair.balanceOf(V2PoolAdapter(address(market.pool())).LP_SINK()) == pair.totalSupply() - 1_000, "LP sink");
        require(market.claims().totalAccrued() == target * 125 / 10_000 && market.reserve() == 0, "accounting");
        require(market.migrated(), "ordinary transfers unlocked");
    }
}
