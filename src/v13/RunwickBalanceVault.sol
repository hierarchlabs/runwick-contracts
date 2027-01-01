// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ModelCreditVault} from "../ModelCreditVault.sol";
import {OperationalAuthority} from "./OperationalAuthority.sol";

/// @notice Prepaid balances for Agent runs, V1.3. The custody rules are those of ModelCreditVault: an owner can always withdraw
/// what is not committed, a grant caps what can ever be charged, and closing one takes 48 hours and no permission.
///
/// New is who charges. The signer comes from the operational authority, so it can be suspended and replaced without moving a
/// single balance, and every charge counts against limits per operation and per day.
/// `billing()` returns the authority, not a signer.
contract RunwickBalanceVault is ModelCreditVault {
    bytes32 private constant BILLING = keccak256("runwick.billing");

    constructor(address assetA_, address assetB_, OperationalAuthority authority_, address beneficiary_)
        ModelCreditVault(assetA_, assetB_, address(authority_), beneficiary_)
    {
        if (address(authority_).code.length == 0) revert InvalidTerms();
    }

    function _checkBilling(uint256 amount) internal override {
        OperationalAuthority(billing).consume(BILLING, msg.sender, amount);
    }
}
