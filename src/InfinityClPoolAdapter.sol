// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IV1Pool, V1Market} from "./V1Market.sol";
import {IV1PoolFactory, V1ProjectToken} from "./V1Factory.sol";
import {V1Economics} from "./V1Economics.sol";
import {InfinityClInitializeHook, InfinityClPoolKey} from "./InfinityClInitializeHook.sol";
import {InfinityFeeCustody, IInfinityFeePositions} from "./InfinityFeeCustody.sol";

interface IInfinityClMigrationManager {
    function initialize(InfinityClPoolKey calldata key, uint160 sqrtPriceX96) external returns (int24);
    function getSlot0(bytes32 id) external view returns (uint160, int24, uint24, uint24);
    function getLiquidity(bytes32 id) external view returns (uint128);
}

interface IInfinityClMigrationPositions {
    function clPoolManager() external view returns (IInfinityClMigrationManager);
    function vault() external view returns (IInfinityClMigrationVault);
    function permit2() external view returns (IInfinityClPermit2);
    function modifyLiquidities(bytes calldata payload, uint256 deadline) external payable;
    function nextTokenId() external view returns (uint256);
    function getPositionLiquidity(uint256 tokenId) external view returns (uint128);
    function ownerOf(uint256 tokenId) external view returns (address);
}

interface IInfinityClMigrationVault {
    function reservesOfApp(address app, address currency) external view returns (uint256);
}

interface IInfinityClPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

contract InfinityClPoolAdapterFactory is IV1PoolFactory {
    address public immutable quote;
    IInfinityClMigrationPositions public immutable positionManager;

    constructor(address quote_, IInfinityClMigrationPositions positionManager_) {
        if (quote_.code.length == 0 || address(positionManager_).code.length == 0) {
            revert InfinityClLiquiditySeed.InvalidConfiguration();
        }
        quote = quote_;
        positionManager = positionManager_;
    }

    function create(address project, address quote_, uint256 target) external returns (IV1Pool) {
        if (quote_ != quote) revert InfinityClLiquiditySeed.InvalidConfiguration();
        return new InfinityClPoolAdapter(positionManager, project, quote, target);
    }
}

/// @notice Immutable NFT recipient. It has no calls, approvals, or principal and fee withdrawals.
contract InfinityClPermanentCustody {}

abstract contract InfinityClLiquiditySeed {
    using SafeERC20 for IERC20;

    error InvalidConfiguration();
    error InvalidSeed();

    uint256 internal constant Q96 = 1 << 96;
    uint160 internal constant SQRT_NEG_887220 = 4_306_310_044;
    uint160 private constant SQRT_NEG_887210 = 4_308_463_629;
    uint160 private constant SQRT_POS_887210 = 1_456_923_459_513_174_888_177_096_659_913_351_959_389_623_495_732;
    uint160 internal constant SQRT_POS_887220 = 1_457_652_066_949_847_389_969_617_340_386_294_118_487_833_376_468;

    IInfinityClMigrationPositions public immutable positionManager;
    IInfinityClMigrationManager public immutable manager;
    IInfinityClMigrationVault public immutable vault;
    IInfinityClPermit2 public immutable permit2;

    struct Balances {
        uint256 adapter;
        uint256 vaultTokens;
        uint256 vaultReserves;
    }

    event PositionsLocked(bytes32 indexed poolId, address indexed custody, uint256 firstPosition, uint256 positionCount,
        uint128 activeLiquidity, uint256 residual0, uint256 residual1);

    constructor(IInfinityClMigrationPositions positionManager_) {
        positionManager = positionManager_;
        manager = positionManager_.clPoolManager();
        vault = positionManager_.vault();
        permit2 = positionManager_.permit2();
        if (address(vault).code.length == 0 || address(permit2).code.length == 0) revert InvalidConfiguration();
    }

    function _seedPositions(
        InfinityClPoolKey memory key, uint160 openingPrice, uint256 amount0, uint256 amount1, address lockedRecipient
    ) internal {
        Balances memory before0 = _balances(key.currency0);
        Balances memory before1 = _balances(key.currency1);
        _approve(key.currency0, amount0);
        _approve(key.currency1, amount1);

        uint256 firstPosition = positionManager.nextTokenId();
        uint128 activeLiquidity = _mintWide(key, openingPrice, amount0, amount1, lockedRecipient);
        uint256 residual0 = amount0 - (before0.adapter - IERC20(key.currency0).balanceOf(address(this)));
        uint256 residual1 = amount1 - (before1.adapter - IERC20(key.currency1).balanceOf(address(this)));
        if (residual0 > amount0 / 100 || residual1 > amount1 / 100) revert InvalidSeed();
        if (residual0 != 0) {
            _mint(key, 887210, 887220, _liquidityForAmount0(residual0), residual0, 0, lockedRecipient);
        }
        if (residual1 != 0) {
            uint128 liquidity = uint128(Math.mulDiv(residual1, Q96, SQRT_NEG_887210 - SQRT_NEG_887220));
            _mint(key, -887220, -887210, liquidity, 0, residual1, lockedRecipient);
        }
        _approve(key.currency0, 0);
        _approve(key.currency1, 0);
        _verifyFunding(key.currency0, before0, amount0);
        _verifyFunding(key.currency1, before1, amount1);
        bytes32 poolId = keccak256(abi.encode(key));
        (uint160 actualPrice,,,) = manager.getSlot0(poolId);
        if (actualPrice != openingPrice || manager.getLiquidity(poolId) != activeLiquidity) {
            revert InvalidSeed();
        }
        emit PositionsLocked(poolId, lockedRecipient, firstPosition, positionManager.nextTokenId() - firstPosition,
            activeLiquidity, residual0, residual1);
    }

    function _mintWide(InfinityClPoolKey memory key, uint256 price, uint256 amount0, uint256 amount1, address recipient)
        private returns (uint128)
    {
        uint256 wide0 = Math.mulDiv(amount0, price, Q96);
        wide0 = Math.mulDiv(wide0, SQRT_POS_887220, SQRT_POS_887220 - price);
        uint256 wide1 = Math.mulDiv(amount1, Q96, price - SQRT_NEG_887220);
        uint128 liquidity = uint128(Math.min(wide0, wide1));
        _mint(key, -887220, 887220, liquidity, amount0, amount1, recipient);
        return liquidity;
    }

    function _widePositionPrincipal(uint160 price, uint128 liquidity, bool currency0) internal pure returns (uint256) {
        uint160 bounded = uint160(Math.min(Math.max(price, SQRT_NEG_887220), SQRT_POS_887220));
        if (currency0) {
            return Math.mulDiv(uint256(liquidity) << 96, SQRT_POS_887220 - bounded, SQRT_POS_887220) / bounded;
        }
        return Math.mulDiv(liquidity, bounded - SQRT_NEG_887220, Q96);
    }

    function _mint(
        InfinityClPoolKey memory key, int24 lower, int24 upper, uint128 liquidity, uint256 max0, uint256 max1, address lockedRecipient
    ) private {
        if (liquidity == 0) revert InvalidSeed();
        uint256 id = positionManager.nextTokenId();
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(key, lower, upper, liquidity, uint128(max0), uint128(max1), lockedRecipient, bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1);
        // Official CL_MINT_POSITION and SETTLE_PAIR. Permit2 debits this adapter into the Vault.
        positionManager.modifyLiquidities(abi.encode(hex"020d", params), block.timestamp);
        if (
            positionManager.nextTokenId() != id + 1 || positionManager.ownerOf(id) != lockedRecipient
                || positionManager.getPositionLiquidity(id) != liquidity
        ) revert InvalidSeed();
    }

    function _liquidityForAmount0(uint256 amount) private pure returns (uint128) {
        uint128 low;
        uint128 high = uint128(type(int128).max);
        while (low < high) {
            uint128 mid = low + uint128((uint256(high) - low + 1) / 2);
            if (_amount0(mid) <= amount) low = mid;
            else high = mid - 1;
        }
        if (_amount0(low) != amount) revert InvalidSeed();
        return low;
    }

    function _amount0(uint128 liquidity) private pure returns (uint256) {
        uint256 rounded = Math.mulDiv(uint256(liquidity) << 96, SQRT_POS_887220 - SQRT_POS_887210,
            SQRT_POS_887220, Math.Rounding.Ceil);
        return Math.ceilDiv(rounded, SQRT_POS_887210);
    }

    function _approve(address currency, uint256 amount) private {
        if (amount == 0) permit2.approve(currency, address(positionManager), 0, 0);
        IERC20(currency).forceApprove(address(permit2), amount);
        if (amount != 0) permit2.approve(currency, address(positionManager), uint160(amount), uint48(block.timestamp));
    }

    function _balances(address currency) private view returns (Balances memory) {
        return Balances(
            IERC20(currency).balanceOf(address(this)),
            IERC20(currency).balanceOf(address(vault)),
            vault.reservesOfApp(address(manager), currency)
        );
    }

    function _verifyFunding(address currency, Balances memory previous, uint256 amount) private view {
        Balances memory current = _balances(currency);
        if (
            current.adapter != previous.adapter - amount || current.vaultTokens != previous.vaultTokens + amount
                || current.vaultReserves != previous.vaultReserves + amount
        ) revert InvalidSeed();
    }
}

contract InfinityClPoolAdapter is IV1Pool, InfinityClLiquiditySeed {
    error UnauthorizedMarket();

    InfinityClInitializeHook public immutable hook;
    address private immutable permanentCustody;
    bytes32 public immutable poolId;
    address public immutable project;
    uint256 public immutable graduationTargetWBNB;

    constructor(IInfinityClMigrationPositions positionManager_, address project_, address quote, uint256 target)
        InfinityClLiquiditySeed(positionManager_)
    {
        if (!V1Economics.validGraduationTarget(target)) revert InvalidConfiguration();
        project = project_;
        graduationTargetWBNB = target;
        bool projectFirst = project_ < quote;
        (address currency0, address currency1) = projectFirst ? (project_, quote) : (quote, project_);
        (uint256 amount0, uint256 amount1) =
            projectFirst ? (V1Economics.DEX_INVENTORY, target) : (target, V1Economics.DEX_INVENTORY);
        uint160 openingPrice = uint160(Math.sqrt(Math.mulDiv(amount1, Q96 * Q96, amount0)));
        hook = new InfinityClInitializeHook(address(manager), address(this), currency0, currency1, openingPrice);
        poolId = keccak256(abi.encode(hook.poolKey()));
        permanentCustody = address(new InfinityClPermanentCustody());
    }

    function custody() public view virtual returns (address) {
        return permanentCustody;
    }

    function prepare() external returns (address) {
        if (!_market().graduationReady()) revert UnauthorizedMarket();
        manager.initialize(hook.poolKey(), hook.openingSqrtPriceX96());
        return address(this);
    }

    function seed(address receiver, uint256 projectAmount, uint256 quoteAmount) external returns (bool) {
        if (_market().migrationFunding() != address(this)) revert UnauthorizedMarket();
        if (
            receiver != address(this) || projectAmount != V1Economics.DEX_INVENTORY
                || quoteAmount != graduationTargetWBNB
        ) revert InvalidSeed();
        InfinityClPoolKey memory key = hook.poolKey();
        (uint256 amount0, uint256 amount1) =
            key.currency0 == project ? (projectAmount, quoteAmount) : (quoteAmount, projectAmount);
        _seedPositions(key, hook.openingSqrtPriceX96(), amount0, amount1, custody());
        return true;
    }

    function _market() private view returns (V1Market market) {
        market = V1ProjectToken(project).market();
        if (msg.sender != address(market)) revert UnauthorizedMarket();
    }
}

/// @notice Opt-in adapter whose permanent custody collects to a fixed recipient.
contract InfinityClFeePoolAdapter is InfinityClPoolAdapter {
    address private immutable feeCustody;

    constructor(IInfinityClMigrationPositions positions, address project_, address quote, uint256 target, address recipient,
        bool notify)
        InfinityClPoolAdapter(positions, project_, quote, target)
    {
        feeCustody = address(new InfinityFeeCustody(IInfinityFeePositions(address(positions)), hook.poolKey(), recipient, notify));
    }

    function custody() public view override returns (address) {
        return feeCustody;
    }
}
