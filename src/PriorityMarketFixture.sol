// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {V1Factory, V1ProjectToken, IV1PoolFactory} from "./V1Factory.sol";
import {V1Market, IV1Pool} from "./V1Market.sol";
import {V1Economics, IERC20V1, IWrappedNativeV1, IAgentIdRegistryV1} from "./V1Economics.sol";

contract PriorityProjectFixture is V1ProjectToken {
    constructor(string memory name, string memory symbol) V1ProjectToken(name, symbol) {}

    function _checkPeerTransfer(address recipient, uint256 amount) internal view override {
        PriorityMarketFixture(payable(address(market))).checkPeerTransfer(recipient, amount);
    }
}

/// @notice Agent ID purchase window and recipient cap shared by fixture and approved operating markets.
contract PriorityMarketFixture is V1Market {
    error IneligibleRecipient();
    error TransfersLocked();
    error WalletCap();

    uint256 public constant WALLET_CAP = V1Economics.INITIAL_SUPPLY / 50;
    bytes32 private constant RECIPIENT_PROOF = keccak256("RecipientProof(address recipient)");
    bytes32 private constant BOUNDED_BUY = keccak256(
        "BoundedBuy(address buyer,address payer,address recipient,address caller,uint256 amount,uint256 maxPayment,uint256 nonce,uint256 deadline,uint256 minimum)"
    );
    uint256 public immutable priorityEndsAt;
    mapping(address => bool) public recipientProof;

    struct Terms {
        uint256 target;
        address creator;
        address operations;
        address platform;
        uint16 window;
    }

    constructor(
        IWrappedNativeV1 wrapped, IERC20V1 token, IV1Pool pool_, IAgentIdRegistryV1 registry, Terms memory terms
    ) V1Market(wrapped, token, pool_, registry, terms.target, terms.creator, terms.operations, terms.platform) {
        uint16 window = terms.window;
        if (window != 0 && window != 900 && window != 1800 && window != 3600) {
            revert InvalidConfiguration();
        }
        priorityEndsAt = block.timestamp + window;
    }

    function recipientDigest(address recipient) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(RECIPIENT_PROOF, recipient)));
    }

    function proveRecipient(address recipient, bytes calldata signature) external {
        (address recovered, ECDSA.RecoverError status,) = ECDSA.tryRecover(recipientDigest(recipient), signature);
        if (status != ECDSA.RecoverError.NoError || recovered != recipient || !_keyAccount(recipient)) {
            revert IneligibleRecipient();
        }
        recipientProof[recipient] = true;
    }

    function checkPeerTransfer(address recipient, uint256 amount) external view {
        if (block.timestamp < priorityEndsAt) revert TransfersLocked();
        if (!_provenKeyAccount(recipient)) revert IneligibleRecipient();
        if (project.balanceOf(recipient) + amount > WALLET_CAP) revert WalletCap();
    }

    function quoteFor(address recipient, uint256 requested) external view returns (uint256 amount, uint256 total) {
        if (migrated) return (0, 0);
        amount = _fillAmount(recipient, requested);
        if (amount != 0) (,, total) = quoteBuy(amount);
    }

    function buyWithMinimum(address recipient, uint256 requested, uint256 minimum, uint256 maxPayment, uint256 deadline)
        external payable nonReentrant
    {
        if (minimum == 0 || _fillAmount(recipient, requested) < minimum) revert WalletCap();
        _buy(msg.sender, msg.sender, recipient, requested, maxPayment, deadline);
    }

    function boundedBuyDigest(DelegatedBuy calldata order, uint256 minimum) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(BOUNDED_BUY, order, minimum)));
    }

    function buyDelegatedWithMinimum(DelegatedBuy calldata order, uint256 minimum, bytes calldata signature)
        external payable nonReentrant
    {
        if (block.timestamp > order.deadline) revert DeadlinePassed();
        if (msg.sender != order.caller || order.payer == address(0) || order.buyer == address(0)
            || order.nonce != delegatedBuyNonce[order.buyer]
            || !SignatureChecker.isValidSignatureNow(order.buyer, boundedBuyDigest(order, minimum), signature)) {
            revert InvalidBuyAuthorization();
        }
        if (minimum == 0 || _fillAmount(order.recipient, order.amount) < minimum) revert WalletCap();
        delegatedBuyNonce[order.buyer] = order.nonce + 1;
        _buy(order.buyer, order.payer, order.recipient, order.amount, order.maxPayment, order.deadline);
        emit DelegatedPurchase(order.buyer, msg.sender, order.nonce);
    }

    function _validateBuyer(address buyer, address recipient) internal view override {
        if (block.timestamp < priorityEndsAt) {
            super._validateBuyer(buyer, recipient);
            // Contract wallets can buy for their own registered account during priority.
            if (buyer == recipient && !_keyAccount(recipient)) return;
        }
        if (!_provenKeyAccount(recipient)) revert IneligibleRecipient();
    }

    function _fillAmount(address recipient, uint256 requested) internal view override returns (uint256) {
        uint256 holding = project.balanceOf(recipient);
        if (holding >= WALLET_CAP) return 0;
        return Math.min(Math.min(requested, WALLET_CAP - holding), V1Economics.CURVE_INVENTORY - netSold);
    }

    function _provenKeyAccount(address account) private view returns (bool) {
        return recipientProof[account] && _keyAccount(account);
    }

    function _keyAccount(address account) private view returns (bool) {
        bytes memory code = account.code;
        return code.length == 0 || (code.length == 23 && bytes3(code) == 0xef0100);
    }
}

contract PriorityMarketDeployer {
    address private immutable factory = msg.sender;

    function create(IWrappedNativeV1 wrapped, IERC20V1 project, IV1Pool pool, IAgentIdRegistryV1 registry,
        PriorityMarketFixture.Terms calldata terms) external returns (PriorityMarketFixture)
    {
        if (msg.sender != factory) revert V1Factory.UnauthorizedLaunch();
        return new PriorityMarketFixture(wrapped, project, pool, registry, terms);
    }
}

contract PriorityFactoryFixture is V1Factory {
    mapping(bytes32 => uint16) public prioritySeconds;
    PriorityMarketDeployer private immutable marketDeployer;

    constructor(IERC20Metadata wrapped, IV1PoolFactory pools, IAgentIdRegistryV1 registry, address authorizer_, address platform_)
        V1Factory(wrapped, pools, registry, authorizer_, platform_)
    {
        if (block.chainid != 31337) revert InvalidConfiguration();
        marketDeployer = new PriorityMarketDeployer();
    }

    function authorizeWindow(
        bytes32 agentId, address creator, address operations, bytes32 listingDigest, uint256 target, uint256 expiry,
        uint16 seconds_
    ) external {
        authorize(agentId, creator, operations, listingDigest, target, expiry);
        if (seconds_ != 0 && seconds_ != 900 && seconds_ != 1800 && seconds_ != 3600) revert InvalidConfiguration();
        prioritySeconds[agentId] = seconds_;
    }

    function _listingDigest(bytes32 agentId, string calldata name, string calldata symbol, bytes32 metadataHash, uint256 target)
        internal view override returns (bytes32)
    {
        return keccak256(abi.encode(name, symbol, metadataHash, target, prioritySeconds[agentId]));
    }

    function _createProject(string calldata name, string calldata symbol) internal override returns (V1ProjectToken) {
        return new PriorityProjectFixture(name, symbol);
    }

    function _createMarket(bytes32 agentId, V1ProjectToken project, IV1Pool pool, uint256 target, address creator, address operations)
        internal override returns (V1Market)
    {
        PriorityMarketFixture.Terms memory terms = PriorityMarketFixture.Terms(
            target, creator, operations, platform, prioritySeconds[agentId]
        );
        return marketDeployer.create(wrappedNative, IERC20V1(address(project)), pool, agentIdRegistry, terms);
    }
}
