// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AgentOperatingFund} from "../AgentOperatingFund.sol";
import {AgentTradingFeeFundV12} from "../AgentTradingFeeFundV12.sol";
import {FounderModuleRegistry} from "../FounderModuleRegistry.sol";
import {ModelCreditVault} from "../ModelCreditVault.sol";
import {IModelFundConverter, RestrictedModelFund} from "../RestrictedFunds.sol";
import {OperationalAuthority} from "./OperationalAuthority.sol";
import {RunwickAgentFund} from "./RunwickAgentFund.sol";
import {RunwickMarketFactory} from "./RunwickMarketFactory.sol";

interface ISourceSafe {
    function execTransactionFromModule(address to, uint256 value, bytes calldata data, uint8 operation) external returns (bool);
}

/// @notice Governance may enable this module on the V1.3 BSC Safe. Its only Safe call registers a new
/// AgentTradingFeeFundV12 it constructs itself. No external source, recipient, amount or payload is accepted.
/// Disabling the module stops new registrations. Each existing source can be revoked permanently by governance.
contract RunwickTradingSourceModule {
    error Unavailable();
    error InvalidAgent();
    error RegistrationFailed();

    // Addresses are part of the runtime, with no initialization, upgrade path or configurable destinations.
    ISourceSafe public constant GOVERNANCE = ISourceSafe(0x4B3cdF6bAE89d232e209ebFe3A0d47DE045285Cd);
    OperationalAuthority public constant AUTHORITY = OperationalAuthority(0x1b2BCF204e368b2d43512B8f896DF3516F8C1117);
    FounderModuleRegistry public constant REGISTRY = FounderModuleRegistry(0xA2a9898E1469C8a3af0643D68c2cAc6Cb3C3d126);
    RunwickMarketFactory public immutable FACTORY;
    RunwickAgentFund public constant FUND = RunwickAgentFund(0xD6C8BB42fc891834cd0a718BC426b3E8B0642CC3);
    RunwickAgentFund public constant SECOND_FUND = RunwickAgentFund(0x8a628b800f8803350A5C2EdB5c20BB17dE9E972e);
    ModelCreditVault public constant VAULT = ModelCreditVault(0xC3Bb2C0040dC2bc02edF66BfE01dE29f48480D32);
    IModelFundConverter public constant CONVERTER = IModelFundConverter(0x53DB77b434A728523C464312B35437c97B720298);
    IERC20 public constant WBNB = IERC20(0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c);
    IERC20 public constant USDT = IERC20(0x55d398326f99059fF775485246999027B3197955);

    mapping(bytes32 => address) public sourceFor;
    event Registered(bytes32 indexed agentId, address indexed creator, address indexed source, uint32 epoch);

    constructor(RunwickMarketFactory factory) {
        if (address(factory).code.length == 0 || factory.authority() != AUTHORITY || factory.moduleRegistry() != REGISTRY) {
            revert Unavailable();
        }
        FACTORY = factory;
    }

    function register(string calldata id, uint32 epoch, uint64 until) external returns (address source) {
        (address account, uint32 current, bool active) = AUTHORITY.signerOf(keccak256("runwick.registrar"));
        if (block.chainid != 56 || !active || msg.sender != account || epoch != current || current < 2
            || block.timestamp >= until || until > block.timestamp + 10 minutes
            || !REGISTRY.admits(keccak256("launchpad"), address(FACTORY))
            || address(FACTORY.tradingSources()) != address(this)) revert Unavailable();

        _checkId(bytes(id));
        bytes32 agent = keccak256(bytes(id));
        bytes32 scope = keccak256(abi.encodePacked("agent-zero-managed-model-credits-v1:", id));
        address creator = _creator(agent, scope);
        // As in the original release tool, the unused direct grant caps must be positive.
        source = address(new AgentTradingFeeFundV12(WBNB, USDT, VAULT, CONVERTER,
            RestrictedModelFund.Configuration(creator, address(FACTORY), scope, 1, 1), FUND, agent));
        sourceFor[agent] = source;
        if (!GOVERNANCE.execTransactionFromModule(address(FUND), 0, abi.encodeCall(AgentOperatingFund.setSource,
                (source, AgentOperatingFund.Source.TradingFee, true)), 0)
            || !FUND.authorizedSource(source) || FUND.sourceOf(source) != AgentOperatingFund.Source.TradingFee) {
            revert RegistrationFailed();
        }
        emit Registered(agent, creator, source, epoch);
    }

    function _creator(bytes32 agent, bytes32 scope) private view returns (address creator) {
        if (sourceFor[agent] != address(0) || REGISTRY.agentFactory(agent) != address(0)
            || address(FACTORY.markets(agent)) != address(0)) revert InvalidAgent();
        (, address previous,,,) = FACTORY.approvals(agent);
        if (previous != address(0)) revert InvalidAgent();
        creator = _bound(FUND, agent, scope);
        if (_bound(SECOND_FUND, agent, scope) != creator || FACTORY.agentIdRegistry().balanceOf(creator) == 0) revert InvalidAgent();
    }

    function _bound(RunwickAgentFund fund, bytes32 agent, bytes32 scope) private view returns (address) {
        (address creator,, bytes32 binding, ) = fund.agents(agent);
        (,, RunwickAgentFund.Status status,,) = fund.lives(agent);
        if (creator == address(0) || binding != scope || fund.accountOf(agent).code.length == 0
            || status != RunwickAgentFund.Status.Active) revert InvalidAgent();
        return creator;
    }

    function _checkId(bytes calldata id) private pure {
        if (id.length != 36) revert InvalidAgent();
        for (uint256 i; i < id.length; ++i) {
            bytes1 c = id[i];
            if (i == 8 || i == 13 || i == 18 || i == 23) {
                if (c != "-") revert InvalidAgent();
            } else if ((c < "0" || c > "9") && (c < "a" || c > "f")) revert InvalidAgent();
        }
    }
}
