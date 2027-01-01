// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "../src/V1Economics.sol";

interface VmV1 {
    function prank(address caller) external;
    function deal(address account, uint256 balance) external;
    function expectRevert(bytes4 selector) external;
}

contract MockWBNB is IERC20V1 {
    mapping(address => uint256) public override balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address recipient, uint256 amount) external override returns (bool) {
        _transfer(msg.sender, recipient, amount);
        return true;
    }

    function transferFrom(address owner, address recipient, uint256 amount) external override returns (bool) {
        uint256 allowed = allowance[owner][msg.sender];
        if (allowed != type(uint256).max) allowance[owner][msg.sender] = allowed - amount;
        _transfer(owner, recipient, amount);
        return true;
    }

    function deposit() external payable {
        balanceOf[msg.sender] += msg.value;
    }

    function withdraw(uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        (bool success,) = payable(msg.sender).call{value: amount}("");
        require(success, "native transfer");
    }

    function mint(address recipient, uint256 amount) external {
        balanceOf[recipient] += amount;
    }

    function burn(address account, uint256 amount) external {
        balanceOf[account] -= amount;
    }

    function _transfer(address owner, address recipient, uint256 amount) private {
        balanceOf[owner] -= amount;
        balanceOf[recipient] += amount;
    }

    receive() external payable {}
}

contract AgentIdFixture is IAgentIdRegistryV1 {
    mapping(address => uint256) private balances;
    bool public revertReads;

    function setEligible(address account, bool eligible) external {
        balances[account] = eligible ? 1 : 0;
    }

    function setRevertReads(bool shouldRevert) external {
        revertReads = shouldRevert;
    }

    function balanceOfChecked(address account) external view returns (uint256) {
        if (revertReads) revert("registry unavailable");
        return balances[account];
    }

    function balanceOf(address account) external view override returns (uint256) {
        if (revertReads) revert("registry unavailable");
        return balances[account];
    }
}

contract V1EconomicsTest {
    VmV1 private constant vm = VmV1(address(uint160(uint256(keccak256("hevm cheat code")))));
    uint256 private constant TOKEN = 1e18;
    uint256 private constant CURVE = 600_000_000e18;

    function testAllGraduationTargetsAndEndpointReserve() external pure {
        uint256[3] memory targets = [uint256(1 ether), uint256(3 ether), uint256(5 ether)];
        for (uint256 i; i < targets.length; ++i) {
            uint256 target = targets[i];
            require(V1Economics.reserveAt(0, target) == 0, "zero");
            require(V1Economics.reserveAt(CURVE, target) == target, "terminal reserve");
            require(V1Economics.reserveTarget(target) == target, "selected target");
            require(V1Economics.graduationReady(CURVE, target, target, target), "ready");
        }
    }

    function testOnlyApprovedGraduationTargets() external {
        (bool ok,) = address(this).call(abi.encodeWithSelector(this.invalidTarget.selector));
        require(!ok, "invalid target accepted");
    }

    function invalidTarget() external pure { V1Economics.reserveTarget(2 ether); }

    function testBuyAndSellFeesAndFeeDistribution() external pure {
        uint256 principal = 1 ether;
        require(V1Economics.buyFee(principal) == 0.0125 ether, "buy fee");
        require(V1Economics.sellFee(principal) == 0.0125 ether, "sell fee");
        V1Economics.FeeShares memory shares = V1Economics.feeShares(1 ether);
        // Commercial V1.2: creator 50%, restricted operating fund 20%, platform 30% (V1.1 was 60/10/30).
        require(shares.creator == 0.5 ether, "creator");
        require(shares.operations == 0.2 ether, "operations");
        require(shares.platform == 0.3 ether, "platform");
    }

    function testRepresentativeBuySellQuotesScaleWithTier() external pure {
        uint256 amount = 10_000_000 * TOKEN;
        uint256 light = V1Economics.buyPrincipal(0, amount, 1 ether);
        uint256 standard = V1Economics.buyPrincipal(0, amount, 3 ether);
        uint256 deep = V1Economics.buyPrincipal(0, amount, 5 ether);
        require(light < standard && standard < deep, "buy scale");
        require(standard > light * 3 - 3 && standard < light * 3 + 3, "3x scale");
        require(deep > light * 5 - 5 && deep < light * 5 + 5, "5x scale");
        require(
            V1Economics.sellGross(amount, amount, 3 ether) == V1Economics.reserveAt(amount, 3 ether),
            "sell quote"
        );
    }

    function testDonationFeesAndVolumeDoNotSatisfyGraduation() external pure {
        require(!V1Economics.graduationReady(CURVE, 0, 100 ether, 3 ether), "donation excluded");
        require(!V1Economics.graduationReady(CURVE, 3 ether, 0, 3 ether), "actual backing");
        require(!V1Economics.graduationReady(CURVE - 1, 3 ether, 3 ether, 3 ether), "inventory");
    }

    function testMigrationPlanUsesImmutableSelectedTarget() external pure {
        V1Economics.MigrationPlan memory plan = V1Economics.migrationPlan(CURVE, 5 ether, 5 ether, 5 ether);
        require(plan.tokenAmount == V1Economics.DEX_INVENTORY, "token inventory");
        require(plan.quoteAmount == 5 ether, "selected target");
    }

    function testFeeRemainderAlwaysAllocated() external pure {
        for (uint256 fee; fee < 10_000; ++fee) {
            V1Economics.FeeShares memory shares = V1Economics.feeShares(fee);
            require(shares.creator + shares.operations + shares.platform == fee, "conservation");
        }
    }

    function testReserveDeltaRoundTripAcrossTier() external pure {
        uint256 sold = 123_456_789 * TOKEN;
        uint256 amount = 987_654 * TOKEN;
        uint256 target = 3 ether;
        uint256 buy = V1Economics.buyPrincipal(sold, amount, target);
        uint256 sell = V1Economics.sellGross(sold + amount, amount, target);
        require(buy == sell, "same reserve delta");
        require(V1Economics.reserveAt(0, target) == 0, "initial");
        require(V1Economics.reserveAt(CURVE, target) == target, "terminal");
    }

    function testServiceDistributionRemainsEightyFiveFifteen() external pure {
        V1Economics.ServiceShares memory shares = V1Economics.serviceShares(100 ether);
        require(shares.creator == 85 ether && shares.platform == 15 ether, "service split");
    }

    function testFeeClaimsRemainFundedAndPullBased() external {
        MockWBNB wbnb = new MockWBNB();
        address creator = address(0xA11CE);
        address operations = address(0xB0B);
        address platform = address(0xCAFE);
        V1FeeClaims claims = new V1FeeClaims(IERC20V1(address(wbnb)), address(this), creator, operations, platform, 5_000, 2_000);
        wbnb.mint(address(claims), 1 ether);
        vm.expectRevert(V1FeeClaims.OnlyMarket.selector);
        vm.prank(address(0xBAD));
        claims.creditFee(1 ether);
        claims.creditFee(1 ether);
        require(claims.totalAccrued() == 1 ether, "funded");
        vm.prank(creator);
        claims.claim();
        require(wbnb.balanceOf(creator) == 0.5 ether, "creator claim");
        require(claims.totalAccrued() == 0.5 ether, "remaining liabilities");
    }
}
