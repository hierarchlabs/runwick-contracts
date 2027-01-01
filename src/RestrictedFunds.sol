// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ModelCreditVault} from "./ModelCreditVault.sol";
import {V1Economics, V1FeeClaims} from "./V1Economics.sol";
import {InfinityFeeCustody, IInfinityFeeRecipient} from "./InfinityFeeCustody.sol";

interface IFeeCreditRecipient {
    function recordFees(uint256 amount) external;
}

interface IModelFundConverter {
    function quote(uint256 amount) external view returns (uint256 expected, uint256 impactBps);
    function convert(uint256 amount, uint256 minimumOut, uint256 deadline) external;
}

interface IFreeRunsFeeSource {
    function freeRuns() external view returns (address);
    function wrapped() external view returns (IERC20);
}

abstract contract WrappedFeeBudget is IFeeCreditRecipient {
    error Unauthorized();
    error InvalidBudget();

    IERC20 public immutable wrapped;
    address public immutable initializer;
    address public feeSource;
    uint256 public pendingWrapped;

    event FeeSourceBound(address indexed source);
    event FeesCredited(uint256 amount);

    constructor(IERC20 wrapped_, address initializer_) {
        if (address(wrapped_).code.length == 0 || initializer_ == address(0)) revert InvalidBudget();
        wrapped = wrapped_;
        initializer = initializer_;
    }

    function bindFeeSource(address source) public virtual {
        if (msg.sender != initializer || feeSource != address(0) || source.code.length == 0) revert Unauthorized();
        feeSource = source;
        emit FeeSourceBound(source);
    }

    function recordFees(uint256 amount) external {
        if (msg.sender != feeSource) revert Unauthorized();
        _credit(amount);
    }

    function _credit(uint256 amount) internal {
        if (amount == 0 || wrapped.balanceOf(address(this)) < pendingWrapped + amount) revert InvalidBudget();
        pendingWrapped += amount;
        emit FeesCredited(amount);
    }
}

/// @notice Converts fees into one non-withdrawable, fixed-scope ModelCreditVault grant.
contract RestrictedModelFund is WrappedFeeBudget, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct Configuration {
        address conversionOperator;
        address initializer;
        bytes32 scope;
        uint256 lifetimeCreditCap;
        uint256 maxCommitted;
    }

    ModelCreditVault public immutable credits;
    IERC20 public immutable stable;
    IModelFundConverter public immutable converter;
    bytes32 public immutable scope;
    address public immutable conversionOperator;
    uint256 public immutable lifetimeCreditCap;
    uint256 public immutable maxCommitted;
    bool public grantOpened;

    event CreditsDeposited(bytes32 indexed scope, uint256 wrappedSpent, uint256 stableAmount);

    constructor(IERC20 wrapped_, IERC20 stable_, ModelCreditVault credits_, IModelFundConverter converter_,
        Configuration memory config)
        WrappedFeeBudget(wrapped_, config.initializer)
    {
        if (config.conversionOperator == address(0) || config.scope == bytes32(0) || config.maxCommitted == 0
            || config.lifetimeCreditCap < config.maxCommitted || address(credits_).code.length == 0
            || address(converter_).code.length == 0 || address(wrapped_) == address(stable_)
            || (address(stable_) != credits_.assetA() && address(stable_) != credits_.assetB())) revert InvalidBudget();
        credits = credits_;
        stable = stable_;
        converter = converter_;
        scope = config.scope;
        conversionOperator = config.conversionOperator;
        lifetimeCreditCap = config.lifetimeCreditCap;
        maxCommitted = config.maxCommitted;
    }

    function collectCurveFees() external virtual nonReentrant {
        V1FeeClaims claims = V1FeeClaims(feeSource);
        if (address(claims.quoteToken()) != address(wrapped) || claims.operations() != address(this)) revert InvalidBudget();
        uint256 before = wrapped.balanceOf(address(this));
        claims.claim();
        _credit(wrapped.balanceOf(address(this)) - before);
    }

    function convertToCredits(uint256 amount, uint256 minimumOut, uint256 deadline) external nonReentrant {
        if (msg.sender != conversionOperator) revert Unauthorized();
        if (amount == 0 || amount > pendingWrapped) revert InvalidBudget();
        pendingWrapped -= amount;
        uint256 received = _convert(wrapped, converter, amount, minimumOut, deadline);
        emit CreditsDeposited(scope, amount, received);
    }

    function _convert(IERC20 input, IModelFundConverter route, uint256 amount, uint256 minimumOut, uint256 deadline)
        internal returns (uint256 received)
    {
        if (deadline < block.timestamp || deadline > block.timestamp + 5 minutes) revert InvalidBudget();
        (uint256 expected, uint256 impactBps) = route.quote(amount);
        if (expected == 0 || impactBps > 100 || minimumOut < Math.mulDiv(expected, 99, 100, Math.Rounding.Ceil)) {
            revert InvalidBudget();
        }
        uint256 inputBefore = input.balanceOf(address(this));
        uint256 stableBefore = stable.balanceOf(address(this));
        input.forceApprove(address(route), amount);
        route.convert(amount, minimumOut, deadline);
        input.forceApprove(address(route), 0);
        received = stable.balanceOf(address(this)) - stableBefore;
        if (input.balanceOf(address(this)) + amount != inputBefore || received < minimumOut) revert InvalidBudget();
        _depositConverted(received);
    }

    /// @dev V1.1 deposits converted stablecoins into this fund's own vault slot. V1.2 forwards them instead.
    function _depositConverted(uint256 received) internal virtual {
        stable.forceApprove(address(credits), received);
        credits.deposit(address(stable), received);
        stable.forceApprove(address(credits), 0);
    }

    function commitCredits(uint256 amount) external virtual {
        if (msg.sender != conversionOperator) revert Unauthorized();
        if (grantOpened) credits.commit(address(stable), amount);
        else {
            grantOpened = true;
            credits.open(address(stable), scope, lifetimeCreditCap, maxCommitted, amount);
        }
    }
}

contract AgentOperatingFund is RestrictedModelFund, IInfinityFeeRecipient {
    struct ProjectConversion {
        uint256 amount;
        uint256 minimumOut;
        uint256 deadline;
    }

    ERC20Burnable public project;
    IModelFundConverter public projectConverter;
    InfinityFeeCustody public custody;
    address public creator;
    address public platform;
    uint256 public pendingProject;
    ProjectConversion public projectApproval;

    event ProjectFeesCredited(uint256 amount);
    event ProjectConverterBound(address indexed converter);
    event ProjectConversionApproved(uint256 amount, uint256 minimumOut, uint256 deadline);
    event InfinityFeesRouted(uint256 wrappedFees, uint256 projectFees, uint256 wrappedOperating, uint256 projectOperating,
        uint256 wrappedPlatform, uint256 projectBurned);
    event ProjectCreditsDeposited(bytes32 indexed scope, address indexed project, uint256 projectSpent, uint256 stableAmount);

    constructor(IERC20 wrapped_, IERC20 stable_, ModelCreditVault credits_, IModelFundConverter converter_,
        Configuration memory config) RestrictedModelFund(wrapped_, stable_, credits_, converter_, config)
    {
        if (config.scope == keccak256("agent-zero-free-runs-v1")) revert InvalidBudget();
    }

    function bindFeeSource(address source) public override {
        super.bindFeeSource(source);
        V1FeeClaims claims = V1FeeClaims(source);
        if (claims.operations() != address(this) || address(claims.quoteToken()) != address(wrapped)) revert InvalidBudget();
    }

    function bindInfinityCustody(InfinityFeeCustody source, ERC20Burnable project_, bytes32 poolId,
        address creator_, address platform_) external
    {
        if (msg.sender != initializer || address(custody) != address(0)) revert Unauthorized();
        (address first, address second) = address(wrapped) < address(project_)
            ? (address(wrapped), address(project_)) : (address(project_), address(wrapped));
        if (address(source).code.length == 0 || address(project_).code.length == 0
            || address(project_) == address(stable) || address(project_) == address(wrapped)
            || creator_ == address(0) || platform_ == address(0) || creator_ == address(this) || platform_ == address(this)
            || poolId == bytes32(0) || source.poolId() != poolId || source.recipient() != address(this)
            || !source.notifyRecipient() || source.currency0() != first || source.currency1() != second) revert InvalidBudget();
        custody = source;
        project = project_;
        creator = creator_;
        platform = platform_;
    }

    function bindProjectConverter(IModelFundConverter route) external {
        if (msg.sender != initializer || address(projectConverter) != address(0)) revert Unauthorized();
        if (address(custody) == address(0) || address(route).code.length == 0) revert InvalidBudget();
        projectConverter = route;
        emit ProjectConverterBound(address(route));
    }

    function approveProjectConversion(uint256 amount, uint256 minimumOut, uint256 deadline) external {
        if (msg.sender != initializer) revert Unauthorized();
        if (address(projectConverter) == address(0) || amount == 0 || amount > pendingProject || minimumOut == 0
            || deadline < block.timestamp || deadline > block.timestamp + 5 minutes) revert InvalidBudget();
        // The listing authorizer sets an independent floor for this exact input. The owner still decides whether to execute.
        projectApproval = ProjectConversion(amount, minimumOut, deadline);
        emit ProjectConversionApproved(amount, minimumOut, deadline);
    }

    function onFeesCollected(uint256 amount0, uint256 amount1) external nonReentrant {
        if (msg.sender != address(custody)) revert Unauthorized();
        (uint256 wrappedFees, uint256 projectFees) = address(wrapped) == custody.currency0()
            ? (amount0, amount1) : (amount1, amount0);
        V1Economics.FeeShares memory wrappedSplit = V1FeeClaims(feeSource).split(wrappedFees);
        V1Economics.FeeShares memory projectSplit = V1FeeClaims(feeSource).split(projectFees);
        if (wrapped.balanceOf(address(this)) < pendingWrapped + wrappedFees
            || project.balanceOf(address(this)) < pendingProject + projectFees) revert InvalidBudget();
        if (wrappedSplit.operations != 0) _credit(wrappedSplit.operations);
        if (projectSplit.operations != 0) {
            pendingProject += projectSplit.operations;
            emit ProjectFeesCredited(projectSplit.operations);
        }
        if (wrappedSplit.creator != 0) SafeERC20.safeTransfer(wrapped, creator, wrappedSplit.creator);
        if (wrappedSplit.platform != 0) SafeERC20.safeTransfer(wrapped, platform, wrappedSplit.platform);
        if (projectSplit.creator != 0) SafeERC20.safeTransfer(project, creator, projectSplit.creator);
        if (projectSplit.platform != 0) project.burn(projectSplit.platform);
        emit InfinityFeesRouted(wrappedFees, projectFees, wrappedSplit.operations, projectSplit.operations,
            wrappedSplit.platform, projectSplit.platform);
    }

    function convertProjectToCredits(uint256 amount, uint256 minimumOut, uint256 deadline) external nonReentrant {
        if (msg.sender != conversionOperator) revert Unauthorized();
        ProjectConversion memory approval = projectApproval;
        if (amount == 0 || amount > pendingProject || amount != approval.amount || minimumOut < approval.minimumOut
            || deadline > approval.deadline) revert InvalidBudget();
        delete projectApproval;
        pendingProject -= amount;
        uint256 received = _convert(project, projectConverter, amount, minimumOut, deadline);
        emit ProjectCreditsDeposited(scope, address(project), amount, received);
    }
}

contract FreeRunsVault is RestrictedModelFund {
    bytes32 public constant PROGRAM_SCOPE = keccak256("agent-zero-free-runs-v1");

    constructor(IERC20 wrapped_, IERC20 stable_, ModelCreditVault credits_, IModelFundConverter converter_,
        address conversionOperator_, address initializer_, uint256 lifetimeCreditCap_, uint256 maxCommitted_)
        RestrictedModelFund(wrapped_, stable_, credits_, converter_,
            Configuration(conversionOperator_, initializer_, PROGRAM_SCOPE, lifetimeCreditCap_, maxCommitted_))
    {}

    function bindFeeSource(address source) public override {
        super.bindFeeSource(source);
        IFreeRunsFeeSource router = IFreeRunsFeeSource(source);
        if (router.freeRuns() != address(this) || address(router.wrapped()) != address(wrapped)) revert InvalidBudget();
    }

    function collectCurveFees() external pure override {
        revert Unauthorized();
    }
}
