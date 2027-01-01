// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Delays changes to the application entry points for new business.
/// The first release of a module replaces nothing, so it may be activated at once. Every replacement and every change of
/// owner waits seven days.
/// Existing contracts and the assets bound to them remain directly accessible.
contract FounderModuleRegistry {
    error Unauthorized();
    error InvalidProposal();
    error NotReady();
    error AgentAlreadyIssued();

    uint256 public constant UPGRADE_DELAY = 7 days;
    bytes32 public constant LAUNCHPAD = keccak256("launchpad");
    bytes32 public constant MARKETPLACE = keccak256("marketplace");
    bytes32 public constant MODEL_CREDITS = keccak256("model-credits");
    bytes32 public constant FREE_RUNS = keccak256("free-runs");
    bytes32 public constant BUYBACK = keccak256("buyback");

    struct Release {
        address implementation;
        bytes32 codeHash;
        uint64 readyAt;
    }

    address public owner;
    uint256 public ownerEpoch;
    address public guardian;
    address public pendingOwner;
    uint64 public ownerReadyAt;
    mapping(bytes32 => Release) public current;
    mapping(bytes32 => Release) public pending;
    mapping(bytes32 => bool) public paused;
    mapping(bytes32 => mapping(address => bytes32)) public releasedCodeHash;
    mapping(bytes32 => address) public agentFactory;

    event ReleaseScheduled(bytes32 indexed module, address indexed implementation, bytes32 codeHash, uint64 readyAt);
    event ReleaseCancelled(bytes32 indexed module);
    event ReleaseActivated(bytes32 indexed module, address indexed implementation, bytes32 codeHash);
    event ModulePaused(bytes32 indexed module, bool paused, address indexed caller);
    event GuardianChanged(address indexed guardian);
    event OwnerScheduled(address indexed owner, uint64 readyAt);
    event OwnerChanged(address indexed owner);
    event AgentFactoryRecorded(bytes32 indexed agentId, address indexed factory);

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    constructor(address owner_, address guardian_) {
        if (owner_ == address(0)) revert InvalidProposal();
        owner = owner_;
        guardian = guardian_;
        emit OwnerChanged(owner_);
        emit GuardianChanged(guardian_);
    }

    function schedule(bytes32 module, address implementation, bytes32 codeHash) external onlyOwner {
        if (module == bytes32(0) || implementation == address(this) || implementation.code.length == 0
            || implementation.codehash != codeHash || current[module].implementation == implementation) {
            revert InvalidProposal();
        }
        uint64 readyAt = uint64(current[module].implementation == address(0) ? block.timestamp : block.timestamp + UPGRADE_DELAY);
        pending[module] = Release(implementation, codeHash, readyAt);
        emit ReleaseScheduled(module, implementation, codeHash, readyAt);
    }

    function cancel(bytes32 module) external onlyOwner {
        delete pending[module];
        emit ReleaseCancelled(module);
    }

    function activate(bytes32 module) external onlyOwner {
        Release memory release = pending[module];
        if (release.readyAt == 0 || block.timestamp < release.readyAt) revert NotReady();
        if (release.implementation.code.length == 0 || release.implementation.codehash != release.codeHash) {
            revert InvalidProposal();
        }
        delete pending[module];
        current[module] = release;
        releasedCodeHash[module][release.implementation] = release.codeHash;
        emit ReleaseActivated(module, release.implementation, release.codeHash);
    }

    /// @notice The guardian can stop new work. The owner can resume the current release.
    function setPaused(bytes32 module, bool value) external {
        if (msg.sender != owner && (!value || msg.sender != guardian)) revert Unauthorized();
        if (module == bytes32(0)) revert InvalidProposal();
        paused[module] = value;
        emit ModulePaused(module, value, msg.sender);
    }

    function admits(bytes32 module, address implementation) public view returns (bool) {
        Release memory release = current[module];
        return !paused[module] && release.implementation == implementation
            && implementation.code.length != 0 && implementation.codehash == release.codeHash;
    }

    function recordAgentFactory(bytes32 agentId) external {
        if (agentId == bytes32(0) || !admits(LAUNCHPAD, msg.sender)) revert Unauthorized();
        if (agentFactory[agentId] != address(0)) revert AgentAlreadyIssued();
        agentFactory[agentId] = msg.sender;
        emit AgentFactoryRecorded(agentId, msg.sender);
    }

    function setGuardian(address next) external onlyOwner {
        guardian = next;
        emit GuardianChanged(next);
    }

    function scheduleOwner(address next) external onlyOwner {
        if (next == owner) revert InvalidProposal();
        pendingOwner = next;
        ownerReadyAt = next == address(0) ? 0 : uint64(block.timestamp + UPGRADE_DELAY);
        emit OwnerScheduled(next, ownerReadyAt);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert Unauthorized();
        if (ownerReadyAt == 0 || block.timestamp < ownerReadyAt) revert NotReady();
        owner = msg.sender;
        ++ownerEpoch;
        pendingOwner = address(0);
        ownerReadyAt = 0;
        emit OwnerChanged(msg.sender);
    }
}
