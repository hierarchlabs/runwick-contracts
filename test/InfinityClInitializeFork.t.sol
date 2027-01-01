// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {InfinityClInitializeHook, InfinityClPoolKey} from "../src/InfinityClInitializeHook.sol";
import {InfinityForkToken} from "./InfinityClFork.t.sol";

interface VmInfinityInitialize {
    function skip(bool skipTest) external;
    function prank(address sender) external;
}

interface IInfinityInitializeManager {
    function initialize(InfinityClPoolKey calldata key, uint160 sqrtPriceX96) external returns (int24);
    function getSlot0(bytes32 id) external view returns (uint160, int24, uint24, uint24);
}

contract InfinityClInitializeForkTest {
    VmInfinityInitialize private constant vm =
        VmInfinityInitialize(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    IInfinityInitializeManager private constant MANAGER =
        IInfinityInitializeManager(0xa0FfB9c1CE1Fe56963B0321B32E7A0302114058b);

    function testForkProtectsInfinityClInitializationForAllBnbTiers() external {
        vm.skip(block.chainid != 56);
        require(block.number == 135660387, "pin BNB fork block");
        uint256[3] memory targets = [uint256(1 ether), uint256(3 ether), uint256(5 ether)];
        for (uint256 i; i < targets.length; ++i) {
            _assertProtectedTier(targets[i]);
        }
    }

    function _assertProtectedTier(uint256 target) private {
        address token = address(new InfinityForkToken());
        bool projectFirst = token < WBNB;
        (address currency0, address currency1) = projectFirst ? (token, WBNB) : (WBNB, token);
        uint256 inventory = 400_000_000e18;
        (uint256 amount0, uint256 amount1) = projectFirst ? (inventory, target) : (target, inventory);
        uint160 price = uint160(Math.sqrt(Math.mulDiv(amount1, uint256(1) << 192, amount0)));
        InfinityClInitializeHook hook = new InfinityClInitializeHook(address(MANAGER), address(this), currency0, currency1, price);
        InfinityClPoolKey memory key = hook.poolKey();

        (bool forgedCallback,) = address(hook).call(abi.encodeCall(hook.beforeInitialize, (address(this), key, price)));
        require(!forgedCallback, "callback requires pinned manager");
        vm.prank(address(0x1234));
        (bool unauthorized,) = address(MANAGER).call(abi.encodeCall(MANAGER.initialize, (key, price)));
        require(!unauthorized, "unbound caller initialized canonical pool");
        (bool wrongPrice,) = address(MANAGER).call(abi.encodeCall(MANAGER.initialize, (key, price + 1)));
        require(!wrongPrice, "bound caller initialized at wrong price");

        InfinityClPoolKey memory modified = key;
        modified.fee = key.fee + 1;
        (bool wrongKey,) = address(MANAGER).call(abi.encodeCall(MANAGER.initialize, (modified, price)));
        require(!wrongKey, "bound caller initialized a different key with this hook");

        MANAGER.initialize(hook.poolKey(), price);
        (uint160 actualPrice,,,) = MANAGER.getSlot0(keccak256(abi.encode(hook.poolKey())));
        require(actualPrice == price, "canonical pool opening price");
        (bool repeated,) = address(MANAGER).call(abi.encodeCall(MANAGER.initialize, (hook.poolKey(), price)));
        require(!repeated, "canonical pool initialized twice");
    }
}
