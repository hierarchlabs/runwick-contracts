// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {InfinityClInitializeHook, InfinityClPoolKey} from "../src/InfinityClInitializeHook.sol";

interface VmInfinityFork {
    function prank(address sender) external;
    function skip(bool skipTest) external;
    function deal(address account, uint256 balance) external;
}

interface IERC20Infinity {
    function balanceOf(address owner) external view returns (uint256);
    function transfer(address recipient, uint256 amount) external returns (bool);
    function deposit() external payable;
}

struct InfinityPoolKey {
    address currency0;
    address currency1;
    address hooks;
    address poolManager;
    uint24 fee;
    bytes32 parameters;
}

struct BnbSeed {
    InfinityPoolKey key;
    address project;
    uint128 projectBudget;
    uint128 quoteBudget;
    uint160 sqrtPrice;
    uint128 liquidity;
    uint256 amount0;
    uint256 amount1;
}

struct TokenBalances {
    uint256 currency0;
    uint256 currency1;
}

interface IInfinityClManager {
    function initialize(InfinityClPoolKey calldata key, uint160 sqrtPriceX96) external returns (int24);
    function getLiquidity(bytes32 id) external view returns (uint128);
    function getSlot0(bytes32 id) external view returns (uint160, int24, uint24, uint24);
}

interface IInfinityClPositionManager {
    function initializePool(InfinityPoolKey calldata key, uint160 sqrtPriceX96) external payable returns (int24);
    function modifyLiquidities(bytes calldata payload, uint256 deadline) external payable;
    function nextTokenId() external view returns (uint256);
    function getPositionLiquidity(uint256 tokenId) external view returns (uint128);
    function ownerOf(uint256 tokenId) external view returns (address);
}

contract LockedForkPosition {}

contract InfinityForkToken is ERC20 {
    constructor() ERC20("Infinity fixture", "AZIF") {}

    function mint(address recipient, uint256 amount) external {
        _mint(recipient, amount);
    }
}

contract InfinityClForkTest {
    VmInfinityFork private constant vm = VmInfinityFork(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant QUOTE = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
    address private constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address private constant CL_MANAGER = 0xa0FfB9c1CE1Fe56963B0321B32E7A0302114058b;
    address private constant CL_POSITION_MANAGER = 0x55f4c8abA71A1e923edC303eb4fEfF14608cC226;
    address private constant VAULT = 0x238a358808379702088667322f80aC48bAd5e6c4;
    uint160 private constant SQRT_PRICE_QUOTE_PER_PROJECT = 112045541949572279837463876;
    uint160 private constant SQRT_PRICE_PROJECT_PER_QUOTE = 56022770974786139918731938227458;
    uint160 private constant SQRT_AT_TICK_NEG_887220 = 4_306_310_044;
    uint160 private constant SQRT_AT_TICK_NEG_887210 = 4_308_463_629;
    uint160 private constant SQRT_AT_TICK_POS_887210 =
        1_456_923_459_513_174_888_177_096_659_913_351_959_389_623_495_732;
    uint160 private constant SQRT_AT_TICK_POS_887220 =
        1_457_652_066_949_847_389_969_617_340_386_294_118_487_833_376_468;

    event SeedEvidence(uint256 projectConsumed, uint256 quoteConsumed, uint256 projectResidual, uint256 quoteResidual);
    event BnbTierSeedEvidence(uint256 targetWbnb, uint256 projectConsumed, uint256 quoteConsumed,
        uint256 projectResidual, uint256 quoteResidual, uint256 liquidity);

    function testForkInitializesOfficialInfinityClPoolsForAllBnbTiers() external {
        vm.skip(block.chainid != 56);
        require(block.number == 135660387, "pin BNB fork block");
        uint256[3] memory targets = [uint256(1 ether), uint256(3 ether), uint256(5 ether)];
        bool projectIsCurrency0;
        bool projectIsCurrency1;
        for (uint256 i; i < targets.length; ++i) {
            if (_seedBnbTier(targets[i], false)) projectIsCurrency0 = true;
            else projectIsCurrency1 = true;
        }
        require(projectIsCurrency0 && projectIsCurrency1, "both currency orderings");
    }

    function testForkSeedsProtectedInfinityClPoolsForAllBnbTiers() external {
        vm.skip(block.chainid != 56);
        require(block.number == 135660387, "pin BNB fork block");
        uint256[3] memory targets = [uint256(1 ether), uint256(3 ether), uint256(5 ether)];
        for (uint256 i; i < targets.length; ++i) {
            _seedBnbTier(targets[i], true);
        }
    }

    function _seedBnbTier(uint256 target, bool protectedPool) private returns (bool) {
        BnbSeed memory tier;
        tier.project = address(new InfinityForkToken());
        IInfinityClPositionManager positionManager = IInfinityClPositionManager(CL_POSITION_MANAGER);
        IInfinityClManager poolManager = IInfinityClManager(CL_MANAGER);
        if (tier.project < WBNB) {
            tier.key = InfinityPoolKey(tier.project, WBNB, address(0), CL_MANAGER, 2500, bytes32(uint256(10) << 16));
        } else {
            tier.key = InfinityPoolKey(WBNB, tier.project, address(0), CL_MANAGER, 2500, bytes32(uint256(10) << 16));
        }
        tier.projectBudget = 400_000_000e18;
        tier.quoteBudget = uint128(target);
        tier.amount0 = tier.key.currency0 == tier.project ? tier.projectBudget : tier.quoteBudget;
        tier.amount1 = tier.key.currency1 == WBNB ? tier.quoteBudget : tier.projectBudget;
        tier.sqrtPrice = uint160(Math.sqrt(Math.mulDiv(tier.amount1, uint256(1) << 192, tier.amount0)));
        if (protectedPool) {
            InfinityClInitializeHook hook = new InfinityClInitializeHook(
                CL_MANAGER, address(this), tier.key.currency0, tier.key.currency1, tier.sqrtPrice
            );
            InfinityClPoolKey memory key = hook.poolKey();
            tier.key.hooks = key.hooks;
            tier.key.parameters = key.parameters;
            poolManager.initialize(key, tier.sqrtPrice);
        } else {
            require(positionManager.initializePool(tier.key, tier.sqrtPrice) != type(int24).max, "pool initialized");
        }
        (uint160 actualPrice,,,) = poolManager.getSlot0(_poolId(tier.key));
        require(actualPrice == tier.sqrtPrice, "exact opening price");

        InfinityForkToken(tier.project).mint(address(positionManager), tier.projectBudget);
        vm.deal(address(this), target);
        IERC20Infinity(WBNB).deposit{value: target}();
        require(IERC20Infinity(WBNB).transfer(address(positionManager), target), "WBNB fixture funding");

        uint256 sqrtPriceX96 = tier.sqrtPrice;
        uint256 lower = 4_295_128_739;
        uint256 upper = 1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_342;
        uint256 liquidity0 = Math.mulDiv(tier.amount0, sqrtPriceX96, uint256(1) << 96);
        liquidity0 = Math.mulDiv(liquidity0, upper, upper - sqrtPriceX96);
        uint256 liquidity1 = Math.mulDiv(tier.amount1, uint256(1) << 96, sqrtPriceX96 - lower);
        tier.liquidity = uint128(liquidity0 < liquidity1 ? liquidity0 : liquidity1);
        _seedBnbPosition(positionManager, tier, target);
        return tier.key.currency0 == tier.project;
    }

    function _seedBnbPosition(
        IInfinityClPositionManager positionManager,
        BnbSeed memory tier,
        uint256 target
    ) private {
        uint256 projectBefore = IERC20Infinity(tier.project).balanceOf(VAULT);
        uint256 quoteBefore = IERC20Infinity(WBNB).balanceOf(VAULT);
        _mintWidePosition(positionManager, tier);
        _seedExactResidualPositions(positionManager, tier);
        _assertExactBnbSeed(tier, projectBefore, quoteBefore, target);
    }

    function _mintWidePosition(IInfinityClPositionManager positionManager, BnbSeed memory tier) private {
        address sink = address(new LockedForkPosition());
        uint256 id = positionManager.nextTokenId();
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(tier.key, int24(-887220), int24(887220), tier.liquidity,
            tier.amount0, tier.amount1, sink, bytes(""));
        params[1] = abi.encode(tier.key.currency0, uint256(0), false);
        params[2] = abi.encode(tier.key.currency1, uint256(0), false);
        positionManager.modifyLiquidities(abi.encode(hex"020b0b", params), block.timestamp + 1 hours);

        require(positionManager.nextTokenId() == id + 1 && positionManager.ownerOf(id) == sink, "locked position");
        require(positionManager.getPositionLiquidity(id) == tier.liquidity, "position liquidity");
    }

    function _seedExactResidualPositions(IInfinityClPositionManager positionManager, BnbSeed memory tier) private {
        uint256 residual0 = IERC20Infinity(tier.key.currency0).balanceOf(CL_POSITION_MANAGER);
        uint256 residual1 = IERC20Infinity(tier.key.currency1).balanceOf(CL_POSITION_MANAGER);
        require(residual0 > 0 && residual1 > 0, "rounding residual fixture");
        _seedExactResidualPositions(positionManager, tier.key, residual0, residual1);
    }

    function _assertExactBnbSeed(
        BnbSeed memory tier,
        uint256 projectBefore,
        uint256 quoteBefore,
        uint256 target
    ) private {
        uint256 totalProject = IERC20Infinity(tier.project).balanceOf(VAULT) - projectBefore;
        uint256 totalQuote = IERC20Infinity(WBNB).balanceOf(VAULT) - quoteBefore;
        require(totalProject == tier.projectBudget, "exact project inventory consumed");
        require(totalQuote == tier.quoteBudget, "exact WBNB inventory consumed");
        emit BnbTierSeedEvidence(target, totalProject, totalQuote, 0, 0, tier.liquidity);
    }

    function _seedExactResidualPositions(
        IInfinityClPositionManager positionManager,
        InfinityPoolKey memory key,
        uint256 residual0,
        uint256 residual1
    ) private {
        // Current spot is between these ranges. They consume only currency0 and currency1 respectively.
        _mintOneSided(positionManager, key, 887210, 887220, residual0, true);
        _mintOneSided(positionManager, key, -887220, -887210, residual1, false);
    }

    function _mintOneSided(
        IInfinityClPositionManager positionManager,
        InfinityPoolKey memory key,
        int24 lowerTick,
        int24 upperTick,
        uint256 residual,
        bool currency0Only
    ) private {
        TokenBalances memory beforeBalances = TokenBalances(
            IERC20Infinity(key.currency0).balanceOf(CL_POSITION_MANAGER),
            IERC20Infinity(key.currency1).balanceOf(CL_POSITION_MANAGER)
        );
        uint160 sqrtLower = currency0Only ? SQRT_AT_TICK_POS_887210 : SQRT_AT_TICK_NEG_887220;
        uint160 sqrtUpper = currency0Only ? SQRT_AT_TICK_POS_887220 : SQRT_AT_TICK_NEG_887210;
        uint128 liquidity = currency0Only
            ? _liquidityForAmount0(residual, sqrtLower, sqrtUpper)
            : _liquidityForAmount1(residual, sqrtLower, sqrtUpper);
        uint256 max0 = currency0Only ? residual : 0;
        uint256 max1 = currency0Only ? 0 : residual;
        uint256 positionId = positionManager.nextTokenId();
        address sink = _mintPosition(positionManager, key, lowerTick, upperTick, liquidity, max0, max1);
        _verifyResidualPosition(positionManager, positionId, liquidity, sink);
        _verifyResidualDebit(key, beforeBalances, residual, currency0Only);
    }

    function _mintPosition(
        IInfinityClPositionManager positionManager,
        InfinityPoolKey memory key,
        int24 lowerTick,
        int24 upperTick,
        uint128 liquidity,
        uint256 max0,
        uint256 max1
    ) private returns (address sink) {
        sink = address(new LockedForkPosition());
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(key, lowerTick, upperTick, liquidity, max0, max1, sink, bytes(""));
        params[1] = abi.encode(key.currency0, uint256(0), false);
        params[2] = abi.encode(key.currency1, uint256(0), false);
        positionManager.modifyLiquidities(abi.encode(hex"020b0b", params), block.timestamp + 1 hours);
    }

    function _verifyResidualPosition(
        IInfinityClPositionManager positionManager,
        uint256 positionId,
        uint128 liquidity,
        address sink
    ) private view {
        require(positionManager.ownerOf(positionId) == sink, "residual position locked");
        require(positionManager.getPositionLiquidity(positionId) == liquidity, "residual position liquidity");
        require(positionManager.nextTokenId() == positionId + 1, "residual position created");
    }

    function _verifyResidualDebit(
        InfinityPoolKey memory key,
        TokenBalances memory beforeBalances,
        uint256 residual,
        bool currency0Only
    ) private view {
        uint256 currency0After = IERC20Infinity(key.currency0).balanceOf(CL_POSITION_MANAGER);
        uint256 currency1After = IERC20Infinity(key.currency1).balanceOf(CL_POSITION_MANAGER);
        if (currency0Only) {
            require(beforeBalances.currency0 - currency0After == residual, "exact currency0 residual consumed");
            require(currency1After == beforeBalances.currency1, "currency1 unchanged in currency0 range");
        } else {
            require(beforeBalances.currency1 - currency1After == residual, "exact currency1 residual consumed");
            require(currency0After == beforeBalances.currency0, "currency0 unchanged in currency1 range");
        }
    }

    function _liquidityForAmount0(uint256 amount, uint160 sqrtLower, uint160 sqrtUpper)
        private pure returns (uint128)
    {
        uint128 low;
        uint128 high = type(uint128).max;
        while (low < high) {
            uint128 mid = low + uint128((uint256(high) - low + 1) / 2);
            if (_amount0ForLiquidity(mid, sqrtLower, sqrtUpper) <= amount) low = mid;
            else high = mid - 1;
        }
        require(low > 0 && _amount0ForLiquidity(low, sqrtLower, sqrtUpper) == amount, "currency0 residual is not exactly representable");
        return low;
    }

    function _liquidityForAmount1(uint256 amount, uint160 sqrtLower, uint160 sqrtUpper)
        private pure returns (uint128)
    {
        uint128 low;
        uint128 high = type(uint128).max;
        while (low < high) {
            uint128 mid = low + uint128((uint256(high) - low + 1) / 2);
            if (_amount1ForLiquidity(mid, sqrtLower, sqrtUpper) <= amount) low = mid;
            else high = mid - 1;
        }
        require(low > 0 && _amount1ForLiquidity(low, sqrtLower, sqrtUpper) == amount, "currency1 residual is not exactly representable");
        return low;
    }

    function _amount0ForLiquidity(uint128 liquidity, uint160 sqrtLower, uint160 sqrtUpper)
        private pure returns (uint256)
    {
        uint256 first = Math.mulDiv(
            uint256(liquidity) << 96, sqrtUpper - sqrtLower, sqrtUpper, Math.Rounding.Ceil
        );
        return Math.ceilDiv(first, sqrtLower);
    }

    function _amount1ForLiquidity(uint128 liquidity, uint160 sqrtLower, uint160 sqrtUpper)
        private pure returns (uint256)
    {
        return Math.mulDiv(liquidity, sqrtUpper - sqrtLower, uint256(1) << 96, Math.Rounding.Ceil);
    }

    function testForkInitializesOfficialInfinityClPoolAndMeasuresBroadPosition() external {
        vm.skip(block.chainid != 56);
        require(block.number == 135439742, "pin BNB fork block");
        InfinityForkToken project = new InfinityForkToken();
        IInfinityClPositionManager positionManager = IInfinityClPositionManager(CL_POSITION_MANAGER);
        InfinityPoolKey memory key;
        if (address(project) < QUOTE) {
            key = InfinityPoolKey(address(project), QUOTE, address(0), CL_MANAGER, 2500, bytes32(uint256(10) << 16));
        } else {
            key = InfinityPoolKey(QUOTE, address(project), address(0), CL_MANAGER, 2500, bytes32(uint256(10) << 16));
        }
        uint160 sqrtPrice = key.currency0 == address(project) ? SQRT_PRICE_QUOTE_PER_PROJECT : SQRT_PRICE_PROJECT_PER_QUOTE;
        int24 initializedTick = positionManager.initializePool(key, sqrtPrice);
        require(initializedTick != type(int24).max, "pool initialized");
        (uint160 actualPrice,,,) = IInfinityClManager(CL_MANAGER).getSlot0(_poolId(key));
        require(actualPrice == sqrtPrice, "opening price");

        uint128 projectBudget = 400_000_000e18;
        uint128 quoteBudget = 800e18;
        project.mint(CL_POSITION_MANAGER, projectBudget);
        address quotePair = 0xd99c7F6C65857AC913a8f880A4cb84032AB2FC5b;
        vm.prank(quotePair);
        require(IERC20Infinity(QUOTE).transfer(CL_POSITION_MANAGER, quoteBudget), "quote fixture funding");

        _seed(positionManager, key, address(project), projectBudget, quoteBudget);
    }

    function _seed(IInfinityClPositionManager positionManager, InfinityPoolKey memory key, address project, uint128 projectBudget, uint128 quoteBudget) private {
        address sink = address(new LockedForkPosition());
        uint256 projectBefore = IERC20Infinity(project).balanceOf(VAULT);
        uint256 quoteBefore = IERC20Infinity(QUOTE).balanceOf(VAULT);
        _seedBroad(positionManager, key, sink, key.currency0 == project ? projectBudget : quoteBudget,
            key.currency0 == project ? quoteBudget : projectBudget);
        uint256 projectConsumed = IERC20Infinity(project).balanceOf(VAULT) - projectBefore;
        uint256 quoteConsumed = IERC20Infinity(QUOTE).balanceOf(VAULT) - quoteBefore;
        require(projectConsumed > 0 && quoteConsumed > 0, "two assets funded");
        emit SeedEvidence(projectConsumed, quoteConsumed, projectBudget - projectConsumed, quoteBudget - quoteConsumed);
    }

    function _seedBroad(IInfinityClPositionManager positionManager, InfinityPoolKey memory key, address sink, uint128 amount0, uint128 amount1) private {
        uint256 positionId = positionManager.nextTokenId();
        bytes[] memory params = new bytes[](3);
        // Floor sqrt(400m * 800) in base units. This experiment measures the residual from a single wide range.
        params[0] = abi.encode(key, int24(-887220), int24(887220), uint256(565685424949238019520675), amount0, amount1, sink, bytes(""));
        params[1] = abi.encode(key.currency0, uint256(0), false);
        params[2] = abi.encode(key.currency1, uint256(0), false);
        bytes memory actions = hex"020b0b";
        positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp + 1 hours);

        require(positionManager.nextTokenId() == positionId + 1, "position minted");
        require(positionManager.ownerOf(positionId) == sink, "immutable sink");
        require(positionManager.getPositionLiquidity(positionId) > 0, "position liquidity");
        require(IInfinityClManager(CL_MANAGER).getLiquidity(_poolId(key)) > 0, "pool liquidity");
    }

    function _poolId(InfinityPoolKey memory key) private pure returns (bytes32 id) {
        id = keccak256(abi.encode(key));
    }
}
