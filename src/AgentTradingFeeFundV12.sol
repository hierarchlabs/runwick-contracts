// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ModelCreditVault} from "./ModelCreditVault.sol";
import {AgentOperatingFund as MarketOperatingFund, IModelFundConverter} from "./RestrictedFunds.sol";
import {AgentOperatingFund} from "./AgentOperatingFund.sol";

/// @notice Commercial V1.2 per-market fee fund. It keeps every V1.1 market-side rule (it is the `operations` address
/// that receives the 20% restricted share of curve and post-graduation liquidity fees, routes creator and platform
/// shares and burns the project-side platform share), but converted stablecoins no longer sit in a single fixed vault
/// grant. They are contributed to the agent's V1.2 AgentOperatingFund as `TradingFee`, where they join the agent's
/// other restricted sources and use its per-agent credit account (repeatable grants, exhausted-cap and unused-credit
/// recovery). There is still no withdrawal path.
contract AgentTradingFeeFundV12 is MarketOperatingFund {
    using SafeERC20 for IERC20;

    AgentOperatingFund public immutable operatingFund;
    bytes32 public immutable agentId;

    event TradingFeesContributed(bytes32 indexed agentId, uint256 amount);

    constructor(IERC20 wrapped_, IERC20 stable_, ModelCreditVault credits_, IModelFundConverter converter_,
        Configuration memory config, AgentOperatingFund operatingFund_, bytes32 agentId_)
        MarketOperatingFund(wrapped_, stable_, credits_, converter_, config)
    {
        if (address(operatingFund_.asset()) != address(stable_) || address(operatingFund_.vault()) != address(credits_)
            || agentId_ == bytes32(0)) revert InvalidBudget();
        operatingFund = operatingFund_;
        agentId = agentId_;
    }

    function _depositConverted(uint256 received) internal override {
        stable.forceApprove(address(operatingFund), received);
        operatingFund.contribute(agentId, address(0), received);
        stable.forceApprove(address(operatingFund), 0);
        emit TradingFeesContributed(agentId, received);
    }

    /// @notice Credits are committed through the agent's V1.2 operating fund, never from this contract.
    function commitCredits(uint256) external pure override {
        revert Unauthorized();
    }
}
