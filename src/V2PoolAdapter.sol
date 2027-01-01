// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IV1Pool, V1Market} from "./V1Market.sol";
import {IV1PoolFactory} from "./V1Factory.sol";
import {IERC20V1} from "./V1Economics.sol";

interface IV2Factory {
    function getPair(address tokenA, address tokenB) external view returns (address);
    function createPair(address tokenA, address tokenB) external returns (address);
}

interface IV2Pair {
    function factory() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function getReserves() external view returns (uint112, uint112, uint32);
    function mint(address recipient) external returns (uint256);
    function balanceOf(address owner) external view returns (uint256);
    function totalSupply() external view returns (uint256);
}

interface IMarketBinding {
    function market() external view returns (address);
}

contract V2PoolAdapterFactory is IV1PoolFactory {
    IV2Factory public immutable dex;

    constructor(IV2Factory dex_) {
        if (address(dex_).code.length == 0) revert V2PoolAdapter.InvalidPair();
        dex = dex_;
    }

    function create(address project, address quote, uint256) external returns (IV1Pool) {
        return new V2PoolAdapter(dex, project, quote);
    }
}

contract V2PoolAdapter is IV1Pool {
    error InvalidPair();
    error ActivePair();
    error UnexpectedLiquidity();
    error UnauthorizedMarket();

    address public constant LP_SINK = address(0xdead);
    IV2Factory public immutable dex;
    address public immutable token0;
    address public immutable token1;
    address public immutable projectToken;
    bool private immutable projectIsToken0;

    constructor(IV2Factory dex_, address project, address quote) {
        dex = dex_;
        projectToken = project;
        projectIsToken0 = project < quote;
        (token0, token1) = projectIsToken0 ? (project, quote) : (quote, project);
    }

    function prepare() external returns (address pair) {
        _requireMarket();
        pair = dex.getPair(token0, token1);
        if (pair == address(0)) pair = dex.createPair(token0, token1);
        _requireUnseeded(pair);
        if (IERC20V1(token0).balanceOf(pair) != 0 || IERC20V1(token1).balanceOf(pair) != 0) {
            revert V1Market.InvalidPool();
        }
    }

    function seed(address pair, uint256 projectAmount, uint256 quoteAmount) external returns (bool) {
        _requireMarket();
        _requireUnseeded(pair);
        IV2Pair liquidityPair = IV2Pair(pair);
        uint256 liquidity = liquidityPair.mint(LP_SINK);
        (uint112 reserve0, uint112 reserve1,) = liquidityPair.getReserves();
        (uint256 expected0, uint256 expected1) =
            projectIsToken0 ? (projectAmount, quoteAmount) : (quoteAmount, projectAmount);
        if (
            reserve0 != expected0 || reserve1 != expected1 || liquidity == 0
                || IERC20V1(token0).balanceOf(pair) != expected0 || IERC20V1(token1).balanceOf(pair) != expected1
                || liquidityPair.balanceOf(LP_SINK) != liquidity
        ) revert UnexpectedLiquidity();
        return true;
    }

    function _requireMarket() private view {
        if (msg.sender != IMarketBinding(projectToken).market()) revert UnauthorizedMarket();
    }

    function _requireUnseeded(address pair) private view {
        if (
            pair.code.length == 0 || dex.getPair(token0, token1) != pair || IV2Pair(pair).factory() != address(dex)
                || IV2Pair(pair).token0() != token0 || IV2Pair(pair).token1() != token1
        ) revert InvalidPair();
        (uint112 reserve0, uint112 reserve1,) = IV2Pair(pair).getReserves();
        if (reserve0 != 0 || reserve1 != 0 || IV2Pair(pair).totalSupply() != 0) revert ActivePair();
    }
}
