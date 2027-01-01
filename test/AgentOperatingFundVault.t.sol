// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {AgentOperatingFund, IOperatingCreditVault} from "../src/AgentOperatingFund.sol";
import {ModelCreditVault} from "../src/ModelCreditVault.sol";

interface VmReal {
    function prank(address) external;
    function expectRevert(bytes4) external;
    function warp(uint256) external;
}

contract RealStable is ERC20 {
    constructor(string memory symbol) ERC20(symbol, symbol) {}
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

/// @notice Real-contract integration of AgentOperatingFund with ModelCreditVault: several agents sharing one
/// settlement asset, repeated deposits and commitments, concurrent billing, exhausted-cap recovery, unused-credit
/// recovery, and exact accounting. Reproduces and closes the review finding (the original fund was one vault owner
/// for every agent, so the second commitment reverted in ModelCreditVault.open).
contract AgentOperatingFundRealVaultTest {
    VmReal private constant vm = VmReal(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant BILLING = address(0xB111);
    address private constant TREASURY = address(0x7EA5);
    address private constant SPONSOR = address(0x5B);
    bytes32 private constant A = keccak256("agent-a");
    bytes32 private constant B = keccak256("agent-b");
    bytes32 private constant C = keccak256("agent-c");

    RealStable private usdt = new RealStable("USDT");
    RealStable private usdc = new RealStable("USDC");
    ModelCreditVault private vault = new ModelCreditVault(address(usdt), address(usdc), BILLING, TREASURY);
    AgentOperatingFund private fund = new AgentOperatingFund(usdt, IOperatingCreditVault(address(vault)), address(this), address(0x6A));

    function _op(bytes32 id) private pure returns (address) { return address(uint160(uint256(id) >> 96)); }
    function _creator(bytes32 id) private pure returns (address) { return address(uint160(uint256(id))); }

    function _sponsor(bytes32 id, uint256 amount) private {
        usdt.mint(SPONSOR, amount);
        vm.prank(SPONSOR); usdt.approve(address(fund), amount);
        vm.prank(SPONSOR); fund.deposit(id, amount, false);
    }

    function _settle(bytes32 id, uint256 nonce, uint256 cumulative, bytes32 receipt) private {
        address account = fund.accountOf(id);
        vm.prank(BILLING);
        vault.settle(account, address(usdt), nonce, cumulative, receipt);
    }

    function _bindAll() private {
        fund.bind(A, _creator(A), _op(A), keccak256("scope-a"));
        fund.bind(B, _creator(B), _op(B), keccak256("scope-b"));
        fund.bind(C, _creator(C), _op(C), keccak256("scope-c"));
    }

    function testOriginalDesignCannotCommitTwiceAgainstTheRealVault() external {
        // A single owner (what the original fund was) cannot open a second grant for the same asset.
        usdt.mint(address(this), 10 ether);
        usdt.approve(address(vault), 10 ether);
        vault.deposit(address(usdt), 10 ether);
        vault.open(address(usdt), keccak256("agent-a"), 5 ether, 5 ether, 1 ether);
        vm.expectRevert(ModelCreditVault.InvalidState.selector);
        vault.open(address(usdt), keccak256("agent-b"), 5 ether, 5 ether, 1 ether);
    }

    function testMultipleAgentsSameAssetRepeatedDepositsAndCommitments() external {
        _bindAll();
        for (uint256 round; round < 3; ++round) { _sponsor(A, 10 ether); _sponsor(B, 10 ether); _sponsor(C, 10 ether); }
        vm.prank(_op(A)); fund.openCredits(A, 5 ether, 20 ether, 10 ether);
        vm.prank(_op(B)); fund.openCredits(B, 5 ether, 20 ether, 10 ether);
        vm.prank(_op(C)); fund.openCredits(C, 5 ether, 20 ether, 10 ether);
        vm.prank(_op(A)); fund.commitCredits(A, 3 ether);
        vm.prank(_op(A)); fund.commitCredits(A, 2 ether);
        vm.prank(_op(B)); fund.commitCredits(B, 5 ether);
        require(fund.accountOf(A) != fund.accountOf(B) && fund.accountOf(B) != fund.accountOf(C), "distinct owners");
        (,,,, uint256 committedA,,) = vault.grants(fund.accountOf(A), address(usdt));
        (,,,, uint256 committedB,,) = vault.grants(fund.accountOf(B), address(usdt));
        require(committedA == 10 ether && committedB == 10 ether, "independent grants");
        // maxCommitted is still enforced by the real vault.
        vm.prank(_op(A));
        vm.expectRevert(ModelCreditVault.InsufficientBalance.selector);
        fund.commitCredits(A, 1 ether);
        // A second open while one is active is refused by the fund itself.
        vm.prank(_op(C));
        vm.expectRevert(AgentOperatingFund.InvalidState.selector);
        fund.openCredits(C, 1 ether, 1 ether, 1 ether);
        require(fund.available(A) == 20 ether && fund.available(B) == 20 ether && fund.available(C) == 25 ether);
    }

    function testConcurrentBillingIsAttributedPerAgent() external {
        _bindAll();
        _sponsor(A, 10 ether); _sponsor(B, 10 ether);
        vm.prank(_op(A)); fund.openCredits(A, 6 ether, 10 ether, 6 ether);
        vm.prank(_op(B)); fund.openCredits(B, 6 ether, 10 ether, 6 ether);
        _settle(A, 1, 2 ether, keccak256("receipt-a1"));
        _settle(B, 1, 1 ether, keccak256("receipt-b1"));
        _settle(A, 1, 3 ether, keccak256("receipt-a2"));
        AgentOperatingFund.CreditPosition memory a = fund.creditPosition(A);
        AgentOperatingFund.CreditPosition memory b = fund.creditPosition(B);
        require(a.grantCharged == 3 ether && a.grantCommitted == 3 ether && a.lifetimeSpent == 3 ether, "agent A");
        require(b.grantCharged == 1 ether && b.grantCommitted == 5 ether && b.lifetimeSpent == 1 ether, "agent B");
        require(vault.accrued(address(usdt)) == 4 ether, "platform accrues actual usage only");
        // Billing cannot charge more than an agent committed: A has 3 committed left.
        address acct35271 = fund.accountOf(A);
        vm.prank(BILLING);
        vm.expectRevert(ModelCreditVault.InsufficientBalance.selector);
        vault.settle(acct35271, address(usdt), 1, 7 ether, keccak256("receipt-a3"));
    }

    function testExhaustedCapRecoveryAndReplenishment() external {
        _bindAll();
        _sponsor(A, 20 ether);
        vm.prank(_op(A)); fund.openCredits(A, 4 ether, 4 ether, 4 ether);
        _settle(A, 1, 4 ether, keccak256("all"));
        // The lifetime cap of grant 1 is exhausted: further commitments are refused by the vault.
        vm.prank(_op(A));
        vm.expectRevert(ModelCreditVault.InsufficientBalance.selector);
        fund.commitCredits(A, 1 ether);
        vm.prank(_creator(A)); fund.revokeCredits(A);
        vm.expectRevert(AgentOperatingFund.InvalidAmount.selector);
        fund.recoverCredits(A); // close delay not reached, nothing to return yet
        vm.warp(block.timestamp + 48 hours);
        fund.recoverCredits(A); // permissionless; frees the slot even with nothing left to return
        vm.prank(_op(A)); fund.openCredits(A, 5 ether, 10 ether, 5 ether);
        (uint256 nonce,,,, uint256 committed,,) = vault.grants(fund.accountOf(A), address(usdt));
        require(nonce == 2 && committed == 5 ether, "new grant after recovery");
        AgentOperatingFund.CreditPosition memory p = fund.creditPosition(A);
        require(p.available == 11 ether && p.sentToVault == 9 ether && p.lifetimeSpent == 4 ether);
    }

    function testUnusedCreditsReturnToTheSameAgentOnly() external {
        _bindAll();
        _sponsor(A, 10 ether); _sponsor(B, 10 ether);
        vm.prank(_op(A)); fund.openCredits(A, 8 ether, 10 ether, 8 ether);
        _settle(A, 1, 3 ether, keccak256("partial"));
        vm.prank(_op(A)); fund.revokeCredits(A);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(SPONSOR); // anyone can trigger recovery; value returns to A's restricted balance
        uint256 returned = fund.recoverCredits(A);
        require(returned == 5 ether && fund.available(A) == 7 ether && fund.available(B) == 10 ether, "no cross-agent");
        require(usdt.balanceOf(SPONSOR) == 0 && usdt.balanceOf(fund.accountOf(A)) == 0, "nothing leaks");
        require(usdt.balanceOf(address(fund)) == 17 ether, "custody equals restricted balances");
        // A grant closed directly through the vault is also recoverable.
        vm.prank(_op(B)); fund.openCredits(B, 2 ether, 2 ether, 2 ether);
        vm.prank(_op(B)); fund.revokeCredits(B);
        vm.warp(block.timestamp + 48 hours);
        vault.close(fund.accountOf(B), address(usdt));
        require(fund.recoverCredits(B) == 2 ether && fund.available(B) == 10 ether);
    }

    /// @dev Stateless fuzz across many agents: total custody always equals restricted balances plus vault positions.
    function testFuzzConservationAcrossAgents(uint96[6] memory deposits, uint96[6] memory commits, uint96[6] memory charges) external {
        bytes32[3] memory ids = [A, B, C];
        _bindAll();
        uint256 total;
        for (uint256 i; i < 6; ++i) {
            bytes32 id = ids[i % 3];
            uint256 amount = 1 + uint256(deposits[i]) % 1_000 ether;
            _sponsor(id, amount);
            total += amount;
        }
        for (uint256 i; i < 6; ++i) {
            bytes32 id = ids[i % 3];
            uint256 room = fund.available(id);
            if (room == 0) continue;
            uint256 amount = 1 + uint256(commits[i]) % room;
            (, bytes32 scope,,,,,) = vault.grants(fund.accountOf(id), address(usdt));
            if (scope == bytes32(0)) {
                vm.prank(_op(id));
                fund.openCredits(id, amount, 10_000 ether, 5_000 ether);
            } else {
                (,,, uint256 max, uint256 committed,,) = vault.grants(fund.accountOf(id), address(usdt));
                if (amount > max - committed) amount = max - committed;
                if (amount == 0) continue;
                vm.prank(_op(id));
                fund.commitCredits(id, amount);
            }
        }
        uint256 charged;
        for (uint256 i; i < 3; ++i) {
            AgentOperatingFund.CreditPosition memory p = fund.creditPosition(ids[i]);
            if (p.grantCommitted == 0) continue;
            uint256 delta = 1 + uint256(charges[i]) % p.grantCommitted;
            address acct20604 = fund.accountOf(ids[i]);
            vm.prank(BILLING);
            vault.settle(acct20604, address(usdt), p.grantNonce, delta, keccak256(abi.encode(i)));
            charged += delta;
        }
        uint256 restricted; uint256 inVault; uint256 spent;
        for (uint256 i; i < 3; ++i) {
            AgentOperatingFund.CreditPosition memory p = fund.creditPosition(ids[i]);
            restricted += p.available;
            inVault += p.grantCommitted + p.releasedInVault;
            spent += p.lifetimeSpent;
            require(p.available + p.sentToVault - p.recovered == fund.contributed(ids[i], AgentOperatingFund.Source.Sponsorship));
        }
        require(usdt.balanceOf(address(fund)) == restricted, "fund custody");
        require(spent == charged && vault.accrued(address(usdt)) == charged, "spend equals vault accrual");
        require(restricted + inVault + charged == total, "conservation");
    }
}
