// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {FounderModuleRegistry} from "../../src/FounderModuleRegistry.sol";
import {OperationalAuthority} from "../../src/v13/OperationalAuthority.sol";
import {RunwickAgentFund} from "../../src/v13/RunwickAgentFund.sol";
import {RunwickMarketFactory, ITradingSources} from "../../src/v13/RunwickMarketFactory.sol";

/// Local counterpart of the BSC registration record. The funds, vault, authorization and fee flows are real.
contract SourceBook is ITradingSources {
    address public immutable GOVERNANCE;
    address public immutable FACTORY;
    OperationalAuthority public immutable AUTHORITY;
    FounderModuleRegistry public immutable REGISTRY;
    RunwickAgentFund public immutable FUND;
    RunwickAgentFund public immutable SECOND_FUND;
    address public immutable VAULT;
    address public immutable CONVERTER;
    mapping(bytes32 => address) public sourceFor;

    constructor(RunwickMarketFactory factory, RunwickAgentFund primary, RunwickAgentFund secondary, address converter) {
        GOVERNANCE = factory.moduleRegistry().owner();
        FACTORY = address(factory);
        AUTHORITY = factory.authority();
        REGISTRY = factory.moduleRegistry();
        FUND = primary;
        SECOND_FUND = secondary;
        VAULT = address(primary.vault());
        CONVERTER = converter;
    }

    function record(bytes32 id, address fees) external { sourceFor[id] = fees; }
}
