// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

/// @notice The operational signers of Runwick and what each may do in a day.
///
/// - Suspending a role works at once, for the guardian and for governance. Only governance ends it.
/// - Replacing a signer takes a day and a signature of the new key, so no address without a working key is installed.
/// - Every signer has an epoch. An approval names the epoch it was made in, so nothing signed by an earlier key counts.
/// - Limits hold on chain, whoever sends the transaction. Lowering one works at once, raising it takes seven days.
///
/// This contract holds no money and names no recipient. The contracts that ask it decide what a role can do, and none of them
/// lets a role choose where money goes.
contract OperationalAuthority is EIP712 {
    error Unauthorized();
    error InvalidRequest();
    error NotReady();
    error Suspended();
    error LimitReached();

    /// Approves an order. Signs only, sends nothing.
    bytes32 public constant AUTHORIZER = keccak256("runwick.authorizer");
    /// Marks an order as started.
    bytes32 public constant DISPATCHER = keccak256("runwick.dispatcher");
    /// Records a delivery, a failure and who is responsible for it.
    bytes32 public constant VERIFIER = keccak256("runwick.verifier");
    /// Charges prepaid balances for finished runs.
    bytes32 public constant BILLING = keccak256("runwick.billing");
    /// Divides the disputed part of one order between its two sides.
    bytes32 public constant ARBITER = keccak256("runwick.arbiter");
    /// Registers Agents with the operating funds and approves single launches.
    bytes32 public constant REGISTRAR = keccak256("runwick.registrar");

    uint64 public constant ROTATION_DELAY = 1 days;
    uint64 public constant RAISE_DELAY = 7 days;
    bytes32 public constant ACCEPT_TYPEHASH = keccak256("AcceptRole(bytes32 role,address signer,uint32 epoch)");

    struct Limits { uint128 perOperation; uint128 perDay; }
    struct Signer { address account; uint32 epoch; bool suspended; Limits limits; }
    struct Rotation { address next; uint64 readyAt; }
    struct Raise { Limits limits; uint64 readyAt; }

    address public immutable governance;
    address public guardian;
    mapping(bytes32 => Signer) private signers;
    mapping(bytes32 => Rotation) public rotations;
    mapping(bytes32 => Raise) public raises;
    /// Contracts whose use of a role counts against its limits.
    mapping(address => bool) public consumers;
    mapping(bytes32 => mapping(uint256 => uint256)) public usedOn;

    event RoleSuspended(bytes32 indexed role, address indexed by);
    event RoleResumed(bytes32 indexed role);
    event RotationProposed(bytes32 indexed role, address indexed next, uint64 readyAt);
    event RotationCancelled(bytes32 indexed role, address indexed by);
    event RoleRotated(bytes32 indexed role, address indexed previous, address indexed next, uint32 epoch);
    event LimitsRaiseProposed(bytes32 indexed role, Limits limits, uint64 readyAt);
    event LimitsChanged(bytes32 indexed role, Limits limits);
    event ConsumerAdded(address indexed consumer);
    event GuardianChanged(address indexed guardian);

    constructor(address governance_, address guardian_, bytes32[] memory roles, address[] memory accounts, Limits[] memory limits)
        EIP712("Runwick Operational Authority", "1")
    {
        if (governance_ == address(0) || guardian_ == address(0) || roles.length != accounts.length || roles.length != limits.length) {
            revert InvalidRequest();
        }
        governance = governance_;
        guardian = guardian_;
        emit GuardianChanged(guardian_);
        for (uint256 i; i < roles.length; ++i) {
            if (roles[i] == bytes32(0) || accounts[i] == address(0) || signers[roles[i]].epoch != 0 || !_sound(limits[i])) revert InvalidRequest();
            signers[roles[i]] = Signer(accounts[i], 1, false, limits[i]);
            emit RoleRotated(roles[i], address(0), accounts[i], 1);
            emit LimitsChanged(roles[i], limits[i]);
        }
    }

    modifier onlyGovernance() {
        if (msg.sender != governance) revert Unauthorized();
        _;
    }

    modifier onlySafety() {
        if (msg.sender != governance && msg.sender != guardian) revert Unauthorized();
        _;
    }

    // ---- what other contracts ask

    function signerOf(bytes32 role) external view returns (address account, uint32 epoch, bool active) {
        Signer storage signer = signers[role];
        return (signer.account, signer.epoch, signer.epoch != 0 && !signer.suspended);
    }

    function limitsOf(bytes32 role) external view returns (Limits memory) { return signers[role].limits; }

    /// @notice Reverts unless `account` holds the role now.
    function check(bytes32 role, address account) public view {
        Signer storage signer = signers[role];
        if (signer.suspended) revert Suspended();
        if (signer.epoch == 0 || signer.account != account) revert Unauthorized();
    }

    /// @notice Like check, and counts the amount against the limits of the role. Both settlement assets are dollars with 18
    /// decimals, so one figure covers them.
    function consume(bytes32 role, address account, uint256 amount) external {
        if (!consumers[msg.sender]) revert Unauthorized();
        check(role, account);
        Limits memory limits = signers[role].limits;
        uint256 today = block.timestamp / 1 days;
        uint256 used = usedOn[role][today] + amount;
        if (amount > limits.perOperation || used > limits.perDay) revert LimitReached();
        usedOn[role][today] = used;
    }

    // ---- suspension

    function suspend(bytes32 role) external onlySafety {
        if (signers[role].epoch == 0) revert InvalidRequest();
        signers[role].suspended = true;
        emit RoleSuspended(role, msg.sender);
    }

    function resume(bytes32 role) external onlyGovernance {
        if (!signers[role].suspended) revert InvalidRequest();
        signers[role].suspended = false;
        emit RoleResumed(role);
    }

    // ---- replacement

    function proposeRotation(bytes32 role, address next) external onlyGovernance {
        if (signers[role].epoch == 0 || next == address(0) || next == signers[role].account) revert InvalidRequest();
        uint64 readyAt = uint64(block.timestamp) + ROTATION_DELAY;
        rotations[role] = Rotation(next, readyAt);
        emit RotationProposed(role, next, readyAt);
    }

    function cancelRotation(bytes32 role) external onlySafety {
        if (rotations[role].next == address(0)) revert InvalidRequest();
        delete rotations[role];
        emit RotationCancelled(role, msg.sender);
    }

    function hashAcceptance(bytes32 role, address next, uint32 epoch) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(ACCEPT_TYPEHASH, role, next, epoch)));
    }

    /// @notice Installs the proposed signer. Anybody may send it, because the signature of the new key decides. A suspended
    /// role stays suspended until governance resumes it.
    function completeRotation(bytes32 role, bytes calldata proof) external {
        Rotation memory rotation = rotations[role];
        if (rotation.next == address(0)) revert InvalidRequest();
        if (block.timestamp < rotation.readyAt) revert NotReady();
        Signer storage signer = signers[role];
        uint32 epoch = signer.epoch + 1;
        if (!SignatureChecker.isValidSignatureNow(rotation.next, hashAcceptance(role, rotation.next, epoch), proof)) revert Unauthorized();
        delete rotations[role];
        address previous = signer.account;
        signer.account = rotation.next;
        signer.epoch = epoch;
        emit RoleRotated(role, previous, rotation.next, epoch);
    }

    // ---- limits

    /// @notice Lowers the limits of a role at once.
    function lowerLimits(bytes32 role, Limits calldata limits) external onlySafety {
        Limits memory present = signers[role].limits;
        if (signers[role].epoch == 0 || limits.perOperation > present.perOperation || limits.perDay > present.perDay || !_sound(limits)) {
            revert InvalidRequest();
        }
        delete raises[role];
        signers[role].limits = limits;
        emit LimitsChanged(role, limits);
    }

    function proposeRaise(bytes32 role, Limits calldata limits) external onlyGovernance {
        if (signers[role].epoch == 0 || !_sound(limits)) revert InvalidRequest();
        uint64 readyAt = uint64(block.timestamp) + RAISE_DELAY;
        raises[role] = Raise(limits, readyAt);
        emit LimitsRaiseProposed(role, limits, readyAt);
    }

    function completeRaise(bytes32 role) external onlyGovernance {
        Raise memory raise = raises[role];
        if (raise.readyAt == 0) revert InvalidRequest();
        if (block.timestamp < raise.readyAt) revert NotReady();
        delete raises[role];
        signers[role].limits = raise.limits;
        emit LimitsChanged(role, raise.limits);
    }

    // ---- setup

    /// @notice Names a contract that may count against limits. It can only use up a day's limit, which is less than what
    /// governance can do by suspending the role, so no delay protects anybody here.
    function addConsumer(address consumer) external onlyGovernance {
        if (consumer.code.length == 0 || consumers[consumer]) revert InvalidRequest();
        consumers[consumer] = true;
        emit ConsumerAdded(consumer);
    }

    function setGuardian(address next) external onlyGovernance {
        if (next == address(0)) revert InvalidRequest();
        guardian = next;
        emit GuardianChanged(next);
    }

    function _sound(Limits memory limits) private pure returns (bool) { return limits.perOperation <= limits.perDay; }
}
