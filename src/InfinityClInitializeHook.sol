// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

struct InfinityClPoolKey {
    address currency0;
    address currency1;
    address hooks;
    address poolManager;
    uint24 fee;
    bytes32 parameters;
}

/// @notice Binds a single CLAMM pool initialization to its migration caller and opening price.
contract InfinityClInitializeHook {
    error InvalidConfiguration();
    error UnauthorizedInitialization();

    uint16 public constant HOOK_BITMAP = 1; // Infinity ICLHooks beforeInitialize, offset 0.
    bytes32 private constant PARAMETERS = bytes32((uint256(10) << 16) | HOOK_BITMAP);
    uint24 private constant FEE = 2500;

    address public immutable manager;
    address public immutable initializer;
    address public immutable currency0;
    address public immutable currency1;
    uint160 public immutable openingSqrtPriceX96;

    constructor(address manager_, address initializer_, address currency0_, address currency1_, uint160 price) {
        if (
            manager_.code.length == 0 || initializer_ == address(0) || currency0_ >= currency1_
                || currency0_.code.length == 0 || currency1_.code.length == 0 || price == 0
        ) revert InvalidConfiguration();
        manager = manager_;
        initializer = initializer_;
        currency0 = currency0_;
        currency1 = currency1_;
        openingSqrtPriceX96 = price;
    }

    function getHooksRegistrationBitmap() external pure returns (uint16) {
        return HOOK_BITMAP;
    }

    function poolKey() external view returns (InfinityClPoolKey memory) {
        return InfinityClPoolKey(currency0, currency1, address(this), manager, FEE, PARAMETERS);
    }

    function beforeInitialize(address sender, InfinityClPoolKey calldata key, uint160 sqrtPriceX96)
        external
        view
        returns (bytes4)
    {
        if (
            msg.sender != manager || sender != initializer || key.hooks != address(this) || key.poolManager != manager
                || key.currency0 != currency0 || key.currency1 != currency1 || key.fee != FEE
                || key.parameters != PARAMETERS || sqrtPriceX96 != openingSqrtPriceX96
        ) revert UnauthorizedInitialization();
        return this.beforeInitialize.selector;
    }
}
