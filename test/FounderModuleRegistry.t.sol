// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {FounderModuleRegistry} from "../src/FounderModuleRegistry.sol";
import {VmEscrow} from "./TestHelpers.sol";

contract FounderModuleRegistryTest {
    VmEscrow private constant vm = VmEscrow(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant GUARDIAN = address(0xa1);
    address private constant NEXT_OWNER = address(0xa2);

    function testDelayPauseAndReplacementAreIndependent() external {
        FounderModuleRegistry registry = new FounderModuleRegistry(address(this), GUARDIAN);
        address first = address(new ModuleReleaseFixture());
        address next = address(new ModuleReleaseFixture());
        bytes32 lane = registry.LAUNCHPAD();
        vm.expectRevert(FounderModuleRegistry.InvalidProposal.selector);
        registry.schedule(lane, first, bytes32(0));
        vm.prank(GUARDIAN);
        vm.expectRevert(FounderModuleRegistry.Unauthorized.selector);
        registry.schedule(lane, first, first.codehash);
        registry.schedule(lane, first, first.codehash);
        require(!registry.admits(lane, first), "scheduling alone releases nothing");
        vm.prank(GUARDIAN);
        vm.expectRevert(FounderModuleRegistry.Unauthorized.selector);
        registry.activate(lane);
        registry.activate(lane);
        require(registry.admits(lane, first), "the first release replaces nothing and does not wait");
        vm.expectRevert(FounderModuleRegistry.NotReady.selector);
        registry.activate(lane);

        registry.schedule(lane, next, next.codehash);
        uint256 nextReady = block.timestamp + 7 days;
        vm.warp(nextReady - 1);
        vm.expectRevert(FounderModuleRegistry.NotReady.selector);
        registry.activate(lane);
        require(registry.admits(lane, first), "a replacement waits seven days");
        vm.prank(GUARDIAN);
        registry.setPaused(lane, true);
        require(!registry.admits(lane, first));
        vm.prank(GUARDIAN);
        vm.expectRevert(FounderModuleRegistry.Unauthorized.selector);
        registry.setPaused(lane, false);
        vm.expectRevert(FounderModuleRegistry.NotReady.selector);
        registry.activate(lane);
        registry.setPaused(lane, false);
        require(registry.admits(lane, first) && !registry.admits(lane, next));
        vm.warp(nextReady);
        registry.activate(lane);
        require(registry.admits(lane, next) && !registry.admits(lane, first));
        require(registry.releasedCodeHash(lane, first) == first.codehash);
        require(!registry.admits(registry.MARKETPLACE(), next));

        // Going back to an earlier implementation is a replacement too.
        registry.schedule(lane, first, first.codehash);
        vm.expectRevert(FounderModuleRegistry.NotReady.selector);
        registry.activate(lane);
    }

    function testAWaitingFirstReleaseCannotShortenAReplacement() external {
        FounderModuleRegistry registry = new FounderModuleRegistry(address(this), GUARDIAN);
        address first = address(new ModuleReleaseFixture());
        address next = address(new ModuleReleaseFixture());
        bytes32 lane = registry.MARKETPLACE();
        // Only one release waits per module: proposing another before activation replaces the first proposal.
        registry.schedule(lane, first, first.codehash);
        registry.schedule(lane, next, next.codehash);
        registry.activate(lane);
        require(registry.admits(lane, next) && !registry.admits(lane, first));
        vm.expectRevert(FounderModuleRegistry.NotReady.selector);
        registry.activate(lane);
        registry.schedule(lane, first, first.codehash);
        (,, uint64 readyAt) = registry.pending(lane);
        require(readyAt == block.timestamp + 7 days);
        // Another module still has its own first release.
        registry.schedule(registry.BUYBACK(), first, first.codehash);
        registry.activate(registry.BUYBACK());
        require(registry.admits(registry.BUYBACK(), first));
    }

    function testCancellationAndOwnerRotationRequireFounderAuthority() external {
        FounderModuleRegistry registry = new FounderModuleRegistry(address(this), address(0));
        address candidate = address(new ModuleReleaseFixture());
        bytes32 lane = keccak256("future-extension");
        registry.schedule(lane, candidate, candidate.codehash);
        registry.cancel(lane);
        registry.scheduleOwner(NEXT_OWNER);
        vm.prank(NEXT_OWNER);
        vm.expectRevert(FounderModuleRegistry.NotReady.selector);
        registry.acceptOwnership();
        vm.warp(block.timestamp + 7 days);
        vm.expectRevert(FounderModuleRegistry.NotReady.selector);
        registry.activate(lane);
        vm.prank(NEXT_OWNER);
        registry.acceptOwnership();
        require(registry.owner() == NEXT_OWNER && registry.guardian() == address(0));
        vm.expectRevert(FounderModuleRegistry.Unauthorized.selector);
        registry.setGuardian(GUARDIAN);
        vm.prank(NEXT_OWNER);
        registry.setGuardian(GUARDIAN);
        require(registry.guardian() == GUARDIAN);
    }
}

contract ModuleReleaseFixture {}
