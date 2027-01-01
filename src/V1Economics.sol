// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

library V1Economics {
    error InvalidGraduationTarget();
    error SoldAmountExceedsCurveInventory();
    error InvalidBuyAmount();
    error InvalidSellAmount();
    error GraduationNotReady();

    uint256 internal constant TOKEN = 1e18;
    uint256 internal constant INITIAL_SUPPLY = 1_000_000_000 * TOKEN;
    uint256 internal constant CURVE_INVENTORY = 600_000_000 * TOKEN;
    uint256 internal constant DEX_INVENTORY = 400_000_000 * TOKEN;
    uint256 internal constant VIRTUAL_TOKEN_RESERVE = 1_800_000_000 * TOKEN;
    uint256 internal constant BUY_FEE_BPS = 125;
    uint256 internal constant SELL_FEE_BPS = 125;
    // Commercial V1.2 (founder amendment 2026-12-02): creator 50%, restricted operating fund 20%, platform 30%.
    // Markets created by earlier deployed bytecode keep the V1.1 split of 60/10/30, which is recorded below.
    uint256 internal constant CREATOR_FEE_BPS = 5_000;
    uint256 internal constant OPERATIONS_FEE_BPS = 2_000;
    uint256 internal constant HISTORICAL_V1_1_CREATOR_FEE_BPS = 6_000;
    uint256 internal constant HISTORICAL_V1_1_OPERATIONS_FEE_BPS = 1_000;
    uint256 internal constant SERVICE_CREATOR_BPS = 8_500;
    uint256 internal constant FEE_DENOMINATOR = 10_000;

    uint256 internal constant GRADUATION_LIGHT = 1 ether;
    uint256 internal constant GRADUATION_STANDARD = 3 ether;
    uint256 internal constant GRADUATION_DEEP = 5 ether;
    // V1.2 custom targets: at least 5 BNB, in whole 0.01 BNB steps, up to a tested maximum of 1,000 BNB.
    // Arithmetic headroom is far larger (the reserve numerator 2*G*s stays below 2^256 for G < 9e49 wei), and the
    // Infinity opening price sqrt(G * 2^192 / 400M tokens) stays inside the tick range; the cap keeps targets within
    // the boundaries the tests exercise. Once a market is created its target is immutable.
    uint256 internal constant CUSTOM_GRADUATION_MINIMUM = 5 ether;
    uint256 internal constant CUSTOM_GRADUATION_MAXIMUM = 1_000 ether;
    uint256 internal constant CUSTOM_GRADUATION_STEP = 0.01 ether;

    /// @notice Trading terms of one market. They are fixed when the market is created.
    struct FeeTerms { uint16 buyFeeBps; uint16 sellFeeBps; uint16 creatorBps; uint16 operationsBps; }

    struct FeeShares {
        uint256 creator;
        uint256 operations;
        uint256 platform;
    }

    struct ServiceShares {
        uint256 creator;
        uint256 platform;
    }

    struct MigrationPlan {
        uint256 tokenAmount;
        uint256 quoteAmount;
    }

    /// @dev G is WBNB base units. Reserve division rounds up so every net-sold
    /// state is fully backed and the terminal reserve equals the chosen target.
    function validGraduationTarget(uint256 target) internal pure returns (bool) {
        return target == GRADUATION_LIGHT || target == GRADUATION_STANDARD || target == GRADUATION_DEEP
            || (target >= CUSTOM_GRADUATION_MINIMUM && target <= CUSTOM_GRADUATION_MAXIMUM
                && target % CUSTOM_GRADUATION_STEP == 0);
    }

    function reserveTarget(uint256 graduationTargetWBNB) internal pure returns (uint256) {
        if (!validGraduationTarget(graduationTargetWBNB)) revert InvalidGraduationTarget();
        return graduationTargetWBNB;
    }

    function reserveAt(uint256 netSold, uint256 graduationTargetWBNB) internal pure returns (uint256) {
        if (netSold > CURVE_INVENTORY) revert SoldAmountExceedsCurveInventory();
        uint256 denominator = VIRTUAL_TOKEN_RESERVE - netSold;
        // Maximum inputs are G=1_000e18 and s=600_000_000e18; 2*G*s is about 1.2e48, far below uint256 overflow.
        uint256 numerator = 2 * reserveTarget(graduationTargetWBNB) * netSold;
        uint256 quotient = numerator / denominator;
        return numerator % denominator == 0 ? quotient : quotient + 1;
    }

    function buyPrincipal(uint256 netSold, uint256 tokenAmount, uint256 graduationTargetWBNB)
        internal
        pure
        returns (uint256)
    {
        if (tokenAmount == 0) revert InvalidBuyAmount();
        if (netSold > CURVE_INVENTORY || tokenAmount > CURVE_INVENTORY - netSold) {
            revert SoldAmountExceedsCurveInventory();
        }
        return reserveAt(netSold + tokenAmount, graduationTargetWBNB)
            - reserveAt(netSold, graduationTargetWBNB);
    }

    function sellGross(uint256 netSold, uint256 tokenAmount, uint256 graduationTargetWBNB)
        internal
        pure
        returns (uint256)
    {
        if (tokenAmount == 0) revert InvalidSellAmount();
        if (netSold > CURVE_INVENTORY || tokenAmount > netSold) revert InvalidSellAmount();
        return reserveAt(netSold, graduationTargetWBNB)
            - reserveAt(netSold - tokenAmount, graduationTargetWBNB);
    }

    function buyFee(uint256 principal) internal pure returns (uint256) {
        return _fee(principal, BUY_FEE_BPS);
    }

    function sellFee(uint256 grossProceeds) internal pure returns (uint256) {
        return _fee(grossProceeds, SELL_FEE_BPS);
    }

    function feeShares(uint256 fee) internal pure returns (FeeShares memory shares) {
        shares.creator = _fee(fee, CREATOR_FEE_BPS);
        shares.operations = _fee(fee, OPERATIONS_FEE_BPS);
        shares.platform = fee - shares.creator - shares.operations;
    }

    function initialFeeTerms() internal pure returns (FeeTerms memory) {
        return FeeTerms(uint16(BUY_FEE_BPS), uint16(SELL_FEE_BPS), uint16(CREATOR_FEE_BPS), uint16(OPERATIONS_FEE_BPS));
    }

    /// @dev The platform receives what rounding leaves.
    function split(uint256 fee, uint256 creatorBps, uint256 operationsBps) internal pure returns (FeeShares memory shares) {
        shares.creator = _fee(fee, creatorBps);
        shares.operations = _fee(fee, operationsBps);
        shares.platform = fee - shares.creator - shares.operations;
    }

    function portion(uint256 amount, uint256 basisPoints) internal pure returns (uint256) { return _fee(amount, basisPoints); }

    /// @dev Only the historical ServiceEscrow uses this 85/15 rule. No current contract does.
    function serviceShares(uint256 acceptedPrice) internal pure returns (ServiceShares memory shares) {
        shares.creator = _fee(acceptedPrice, SERVICE_CREATOR_BPS);
        shares.platform = acceptedPrice - shares.creator;
    }

    function graduationReady(
        uint256 netSold,
        uint256 accountedReserve,
        uint256 actualQuoteBalance,
        uint256 graduationTargetWBNB
    ) internal pure returns (bool) {
        return netSold == CURVE_INVENTORY && accountedReserve == reserveTarget(graduationTargetWBNB)
            && actualQuoteBalance >= accountedReserve;
    }

    function migrationPlan(
        uint256 netSold,
        uint256 accountedReserve,
        uint256 actualQuoteBalance,
        uint256 graduationTargetWBNB
    ) internal pure returns (MigrationPlan memory plan) {
        if (!graduationReady(netSold, accountedReserve, actualQuoteBalance, graduationTargetWBNB)) {
            revert GraduationNotReady();
        }
        plan.tokenAmount = DEX_INVENTORY;
        plan.quoteAmount = reserveTarget(graduationTargetWBNB);
    }

    function _fee(uint256 amount, uint256 basisPoints) private pure returns (uint256) {
        return (amount / FEE_DENOMINATOR) * basisPoints + (amount % FEE_DENOMINATOR) * basisPoints / FEE_DENOMINATOR;
    }
}

interface IERC20V1 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address recipient, uint256 amount) external returns (bool);
    function transferFrom(address owner, address recipient, uint256 amount) external returns (bool);
}

interface IWrappedNativeV1 is IERC20V1 {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

interface IAgentIdRegistryV1 {
    function balanceOf(address account) external view returns (uint256);
}

/// @dev Economic fee-claim vault. A market credits only after transferring exact WBNB.
contract V1FeeClaims {
    error OnlyMarket();
    error NothingToClaim();
    error FeeNotFunded();
    error TokenTransferFailed();
    error ReentrantClaim();

    IERC20V1 public immutable quoteToken;
    address public immutable market;
    address public immutable creator;
    address public immutable operations;
    address public immutable platform;
    uint16 public immutable creatorBps;
    uint16 public immutable operationsBps;
    uint256 public totalAccrued;
    uint256 private _entered;
    mapping(address => uint256) public accrued;

    event FeeCredited(uint256 fee, uint256 creatorShare, uint256 operationsShare, uint256 platformShare);
    event FeeClaimed(address indexed payee, uint256 amount);

    constructor(IERC20V1 quoteToken_, address market_, address creator_, address operations_, address platform_,
        uint16 creatorBps_, uint16 operationsBps_)
    {
        creatorBps = creatorBps_;
        operationsBps = operationsBps_;
        quoteToken = quoteToken_;
        market = market_;
        creator = creator_;
        operations = operations_;
        platform = platform_;
    }

    /// @notice How this market divides any fee, on the curve and after graduation.
    function split(uint256 fee) public view returns (V1Economics.FeeShares memory) {
        return V1Economics.split(fee, creatorBps, operationsBps);
    }

    function creditFee(uint256 fee) external {
        if (msg.sender != market) revert OnlyMarket();
        if (quoteToken.balanceOf(address(this)) < totalAccrued + fee) revert FeeNotFunded();
        V1Economics.FeeShares memory shares = split(fee);
        accrued[creator] += shares.creator;
        accrued[operations] += shares.operations;
        accrued[platform] += shares.platform;
        totalAccrued += fee;
        emit FeeCredited(fee, shares.creator, shares.operations, shares.platform);
    }

    function claim() external {
        if (_entered != 0) revert ReentrantClaim();
        uint256 amount = accrued[msg.sender];
        if (amount == 0) revert NothingToClaim();
        _entered = 1;
        accrued[msg.sender] = 0;
        totalAccrued -= amount;
        if (!quoteToken.transfer(msg.sender, amount)) revert TokenTransferFailed();
        _entered = 0;
        emit FeeClaimed(msg.sender, amount);
    }
}
