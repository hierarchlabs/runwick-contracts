// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ModelCreditVault} from "../src/ModelCreditVault.sol";

interface VmCredits {
    function prank(address caller) external;
    function warp(uint256 timestamp) external;
    function expectRevert(bytes4 selector) external;
}

contract CreditAsset is ERC20 {
    bool private immutable shortTransfer;

    constructor(bool shortTransfer_) ERC20("Fixture credit asset", "FIX") {
        shortTransfer = shortTransfer_;
    }

    function mint(address recipient, uint256 amount) external {
        _mint(recipient, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (shortTransfer && from != address(0) && to != address(0)) {
            super._update(from, address(0), 1);
            value--;
        }
        super._update(from, to, value);
    }
}

contract ModelCreditVaultTest {
    VmCredits private constant vm = VmCredits(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant CREATOR = address(0x100);
    address private constant BILLING = address(0x200);
    address private constant BENEFICIARY = address(0x300);
    bytes32 private constant SCOPE = keccak256("agent:fixture");
    bytes32 private constant RECEIPT = keccak256("off-chain receipt");
    CreditAsset private a;
    CreditAsset private b;
    ModelCreditVault private vault;

    function setUp() external {
        a = new CreditAsset(false);
        b = new CreditAsset(false);
        vault = new ModelCreditVault(address(a), address(b), BILLING, BENEFICIARY);
    }

    function testSettlesCumulativeDeltaAndConservesBothAssets() external {
        _deposit(vault, a, 120);
        _deposit(vault, b, 35);
        _open(a);
        vm.prank(CREATOR);
        vm.expectRevert(ModelCreditVault.InsufficientBalance.selector);
        vault.withdraw(address(a), 81);
        vm.prank(BILLING);
        vault.settle(CREATOR, address(a), 1, 11, RECEIPT);
        vm.prank(BILLING);
        vault.settle(CREATOR, address(a), 1, 22, keccak256("next receipt"));
        require(vault.accrued(address(a)) == 22 && vault.available(CREATOR, address(a)) == 80);
        _check(a, 98, 22);
        _check(b, 35, 0);
        vm.prank(BILLING);
        vm.expectRevert(ModelCreditVault.Unauthorized.selector);
        vault.claim(address(a));
        vm.prank(BENEFICIARY);
        vault.claim(address(a));
        require(a.balanceOf(BENEFICIARY) == 22);
        vm.prank(CREATOR);
        vault.withdraw(address(b), 35);
        _check(a, 98, 0);
        _check(b, 0, 0);
    }

    function testCapsAndCallerAuthority() external {
        _deposit(vault, a, 120);
        _open(a);
        vm.prank(CREATOR);
        vm.expectRevert(ModelCreditVault.InsufficientBalance.selector);
        vault.commit(address(a), 1);
        vm.prank(CREATOR);
        vm.expectRevert(ModelCreditVault.Unauthorized.selector);
        vault.settle(CREATOR, address(a), 1, 10, RECEIPT);
        vm.prank(BILLING);
        vm.expectRevert(ModelCreditVault.InsufficientBalance.selector);
        vault.settle(CREATOR, address(a), 1, 41, RECEIPT);
        vm.prank(BILLING);
        vault.settle(CREATOR, address(a), 1, 40, RECEIPT);
        vm.prank(BILLING);
        vm.expectRevert(ModelCreditVault.InvalidTerms.selector);
        vault.settle(CREATOR, address(a), 1, 40, RECEIPT);
        vm.prank(CREATOR);
        vm.expectRevert(ModelCreditVault.InsufficientBalance.selector);
        vault.commit(address(a), 11);
        vm.prank(CREATOR);
        vault.commit(address(a), 10);
        vm.prank(BILLING);
        vault.settle(CREATOR, address(a), 1, 50, keccak256("remaining usage"));
        _check(a, 70, 50);
    }

    function testRevocationFreezesCommitAndReleasesExactlyAtDeadline() external {
        _deposit(vault, a, 120);
        _open(a);
        vm.prank(CREATOR);
        vault.revoke(address(a));
        uint256 closeAt = block.timestamp + 48 hours;
        vm.prank(CREATOR);
        vm.expectRevert(ModelCreditVault.InvalidState.selector);
        vault.commit(address(a), 1);
        vm.warp(closeAt - 1);
        vm.expectRevert(ModelCreditVault.InvalidState.selector);
        vault.close(CREATOR, address(a));
        vm.prank(BILLING);
        vault.settle(CREATOR, address(a), 1, 11, RECEIPT);
        vm.warp(closeAt);
        vm.prank(BILLING);
        vm.expectRevert(ModelCreditVault.InvalidState.selector);
        vault.settle(CREATOR, address(a), 1, 12, RECEIPT);
        vault.close(CREATOR, address(a));
        require(vault.available(CREATOR, address(a)) == 109);
        _open(a);
        vm.prank(BILLING);
        vm.expectRevert(ModelCreditVault.InvalidState.selector);
        vault.settle(CREATOR, address(a), 1, 12, RECEIPT);
        _check(a, 109, 11);
    }

    function testRejectsUnsupportedAndInexactDepositsWithoutCredit() external {
        CreditAsset shortAsset = new CreditAsset(true);
        ModelCreditVault isolated = new ModelCreditVault(address(a), address(shortAsset), BILLING, BENEFICIARY);
        vm.prank(CREATOR);
        vm.expectRevert(ModelCreditVault.InvalidTerms.selector);
        isolated.deposit(address(b), 1);
        shortAsset.mint(CREATOR, 50);
        vm.prank(CREATOR);
        shortAsset.approve(address(isolated), 50);
        vm.prank(CREATOR);
        vm.expectRevert(ModelCreditVault.TransferMismatch.selector);
        isolated.deposit(address(shortAsset), 50);
        require(shortAsset.balanceOf(CREATOR) == 50 && shortAsset.balanceOf(address(isolated)) == 0);
        require(isolated.available(CREATOR, address(shortAsset)) == 0);
    }

    function _open(CreditAsset asset) private {
        vm.prank(CREATOR);
        vault.open(address(asset), SCOPE, 50, 40, 40);
    }

    function _deposit(ModelCreditVault target, CreditAsset asset, uint256 amount) private {
        asset.mint(CREATOR, amount);
        vm.prank(CREATOR);
        asset.approve(address(target), amount);
        vm.prank(CREATOR);
        target.deposit(address(asset), amount);
    }

    function _check(CreditAsset asset, uint256 credits, uint256 claim) private view {
        require(vault.creditLiability(address(asset)) == credits && vault.accrued(address(asset)) == claim);
        require(asset.balanceOf(address(vault)) == credits + claim);
    }
}
