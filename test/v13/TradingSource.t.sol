// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {AgentOperatingFund} from "../../src/AgentOperatingFund.sol";
import {AgentTradingFeeFundV12} from "../../src/AgentTradingFeeFundV12.sol";
import {RunwickTradingSourceModule, ISourceSafe} from "../../src/v13/RunwickTradingSourceModule.sol";
import {RunwickMarketFactory} from "../../src/v13/RunwickMarketFactory.sol";
import {RunwickAgentFund} from "../../src/v13/RunwickAgentFund.sol";
import {V13Base} from "./V13Base.sol";

interface SourceVm {
    function chainId(uint256) external;
    function etch(address, bytes calldata) external;
    function mockCall(address, bytes calldata, bytes calldata) external;
    function computeCreateAddress(address, uint256) external pure returns (address);
}

/// The full Safe is used in the BSC fork rehearsal. This double rejects even a one-byte difference.
contract RegistrationSafe is ISourceSafe {
    address private immutable module;
    address private immutable target;
    address private immutable expected;
    uint8 public mode;
    uint256 public calls;

    constructor(address m, address f, address s) { module = m; target = f; expected = s; }
    function setMode(uint8 choice) external { mode = choice; }
    function execTransactionFromModule(address to, uint256 value, bytes calldata data, uint8 operation) external returns (bool) {
        require(msg.sender == module && to == target && value == 0 && operation == 0, "wrong call");
        require(keccak256(data) == keccak256(abi.encodeWithSignature("setSource(address,uint8,bool)", expected, 4, true)), "payload");
        calls++;
        if (mode == 1) return false;
        if (mode == 2) return true;
        if (mode == 3) revert("disabled");
        (bool ok,) = to.call(data);
        return ok;
    }
}

contract TradingSourceTest is V13Base {
    SourceVm private constant cheats = SourceVm(address(vm));
    string private constant ID = "71ada483-3165-426c-a404-83c4362eb630";
    bytes32 private constant KEY = keccak256(bytes(ID));
    bytes32 private constant BINDING = keccak256("agent-zero-managed-model-credits-v1:71ada483-3165-426c-a404-83c4362eb630");
    RunwickTradingSourceModule private module;
    RegistrationSafe private safe;
    address private expected;
    address private factory;
    address private registryAddress;
    uint64 private until;

    function setUp() public {
        cheats.chainId(56);
        _deploy();
        factory = address(0x9008);
        cheats.etch(factory, hex"00");
        cheats.mockCall(factory, abi.encodeWithSignature("authority()"), abi.encode(0x1b2BCF204e368b2d43512B8f896DF3516F8C1117));
        cheats.mockCall(factory, abi.encodeWithSignature("moduleRegistry()"), abi.encode(0xA2a9898E1469C8a3af0643D68c2cAc6Cb3C3d126));
        module = new RunwickTradingSourceModule(RunwickMarketFactory(factory));
        cheats.mockCall(factory, abi.encodeWithSignature("tradingSources()"), abi.encode(address(module)));
        registryAddress = address(module.REGISTRY());
        expected = cheats.computeCreateAddress(address(module), 1);
        until = uint64(block.timestamp + 300);
        safe = RegistrationSafe(address(module.GOVERNANCE()));
        // Real V1.3 fund logic, including its own gate on setSource. Mock only external reads at fixed BSC addresses.
        cheats.etch(address(safe), address(new RegistrationSafe(address(module), address(module.FUND()), expected)).code);
        cheats.mockCall(address(authority), abi.encodeWithSignature("governance()"), abi.encode(address(safe)));
        cheats.etch(address(module.FUND()), address(fundT).code);
        cheats.etch(address(module.SECOND_FUND()), address(fundC).code);
        fundT = module.FUND();
        fundC = module.SECOND_FUND();
        cheats.etch(address(module.WBNB()), address(usdt).code);
        cheats.etch(address(module.CONVERTER()), hex"00");
        cheats.etch(address(module.VAULT()), hex"00");
        cheats.mockCall(address(module.VAULT()), abi.encodeWithSignature("assetA()"), abi.encode(address(module.USDT())));
        // The real asset and vault addresses are enforced by the fee fund's constructor.
        cheats.mockCall(address(fundT), abi.encodeWithSignature("asset()"), abi.encode(address(module.USDT())));
        cheats.mockCall(address(fundT), abi.encodeWithSignature("vault()"), abi.encode(address(module.VAULT())));
        _role(2, true);
        _admit(true);
        cheats.mockCall(registryAddress, abi.encodeWithSignature("agentFactory(bytes32)", KEY), abi.encode(address(0)));
        cheats.mockCall(factory, abi.encodeWithSignature("markets(bytes32)", KEY), abi.encode(address(0)));
        _previous(address(0));
        cheats.mockCall(factory, abi.encodeWithSignature("agentIdRegistry()"), abi.encode(address(0x9009)));
        _identity(1);
    }

    function _role(uint32 epoch, bool active) private {
        cheats.mockCall(address(module.AUTHORITY()), abi.encodeWithSignature("signerOf(bytes32)", keccak256("runwick.registrar")),
            abi.encode(REGISTRAR, epoch, active));
    }
    function _admit(bool yes) private {
        cheats.mockCall(registryAddress, abi.encodeWithSignature("admits(bytes32,address)", keccak256("launchpad"), factory), abi.encode(yes));
    }
    function _identity(uint256 balance) private {
        cheats.mockCall(address(0x9009), abi.encodeWithSignature("balanceOf(address)", seller), abi.encode(balance));
    }
    function _previous(address previous) private {
        cheats.mockCall(factory, abi.encodeWithSignature("approvals(bytes32)", KEY),
            abi.encode(address(0), previous, bytes32(0), 0, 0));
    }
    function _bind() private {
        vm.startPrank(REGISTRAR);
        fundT.bind(KEY, seller, seller, BINDING);
        fundC.bind(KEY, seller, seller, BINDING);
        vm.stopPrank();
    }
    function _reject(string memory id, uint32 epoch, uint64 expiry) private {
        vm.prank(REGISTRAR);
        vm.expectRevert();
        module.register(id, epoch, expiry);
        require(module.sourceFor(KEY) == address(0) && expected.code.length == 0 && safe.calls() == 0, "not atomic");
    }

    function testCreatesOnlyTheCanonicalRouteAndNeverRestoresRevokedSources() public {
        _bind();
        vm.prank(REGISTRAR);
        address source = module.register(ID, 2, until);
        AgentTradingFeeFundV12 fee = AgentTradingFeeFundV12(source);
        require(source == expected && module.sourceFor(KEY) == expected && safe.calls() == 1, "one call");
        require(fee.agentId() == KEY && fee.scope() == BINDING && fee.conversionOperator() == seller && fee.initializer() == factory, "binding");
        require(address(fee.operatingFund()) == address(fundT) && fee.converter() == module.CONVERTER() && fee.credits() == module.VAULT(), "destination");
        require(fee.wrapped() == module.WBNB() && fee.stable() == module.USDT() && fee.feeSource() == address(0), "assets");
        require(fundT.authorizedSource(source) && uint8(fundT.sourceOf(source)) == 4 && !fundC.authorizedSource(source), "rights");
        vm.prank(REGISTRAR);
        vm.expectRevert(RunwickTradingSourceModule.InvalidAgent.selector);
        module.register(ID, 2, until);
        vm.prank(address(safe));
        fundT.setSource(source, AgentOperatingFund.Source.TradingFee, false);
        vm.prank(REGISTRAR);
        vm.expectRevert(RunwickTradingSourceModule.InvalidAgent.selector);
        module.register(ID, 2, until);
        require(!fundT.authorizedSource(source) && safe.calls() == 1, "revoked");
    }
    function testFuzzOnlyRegistrar(address other) public {
        vm.assume(other != REGISTRAR);
        _bind();
        vm.prank(other);
        vm.expectRevert(RunwickTradingSourceModule.Unavailable.selector);
        module.register(ID, 2, until);
    }
    function testOnlyTheFactoryBoundModuleMayRegister() public {
        _bind();
        cheats.mockCall(factory, abi.encodeWithSignature("tradingSources()"), abi.encode(address(0)));
        _reject(ID, 2, until);
        cheats.mockCall(factory, abi.encodeWithSignature("tradingSources()"), abi.encode(buyer));
        _reject(ID, 2, until);
    }

    function testRejectsStaleDisabledOrWrongChain() public {
        _bind();
        _reject(ID, 1, until);
        _reject(ID, 2, uint64(block.timestamp));
        _reject(ID, 2, uint64(block.timestamp + 601));
        _role(1, true);
        _reject(ID, 1, until);
        _role(2, false);
        _reject(ID, 2, until);
        _role(3, true);
        _reject(ID, 2, until);
        _admit(false);
        _reject(ID, 3, until);
        _admit(true);
        cheats.chainId(97);
        _reject(ID, 3, until);
    }
    function testRegistrationRequiresBothBindingsAndOneCreator() public {
        _reject(ID, 2, until);
        vm.prank(REGISTRAR);
        fundT.bind(KEY, seller, seller, BINDING);
        _reject(ID, 2, until);
        vm.prank(REGISTRAR);
        fundC.bind(KEY, buyer, buyer, BINDING);
        _reject(ID, 2, until);
    }
    function testRejectsWrongScope() public {
        vm.startPrank(REGISTRAR);
        fundT.bind(KEY, seller, seller, SCOPE);
        fundC.bind(KEY, seller, seller, SCOPE);
        vm.stopPrank();
        _reject(ID, 2, until);
    }
    function testRejectsClosedOrPreviousOrUncredentialled() public {
        _bind();
        _reject("71ADA483-3165-426c-a404-83c4362eb630", 2, until);
        _reject("bad", 2, until);
        _identity(0);
        _reject(ID, 2, until);
        _identity(1);
        _previous(buyer);
        _reject(ID, 2, until);
        _previous(address(0));
        vm.prank(seller);
        fundC.startClosing(KEY, 1000);
        _reject(ID, 2, until);
    }
    function testRefusesAlreadyIssuedAgent() public {
        _bind();
        cheats.mockCall(registryAddress, abi.encodeWithSignature("agentFactory(bytes32)", KEY), abi.encode(buyer));
        _reject(ID, 2, until);
    }
    function testNoOrphanSourceIfSafeFailsOrDoesNothing() public {
        _bind();
        for (uint8 mode = 1; mode < 4; mode++) {
            safe.setMode(mode);
            _reject(ID, 2, until);
        }
        safe.setMode(0);
        vm.prank(REGISTRAR);
        require(module.register(ID, 2, until) == expected, "retry");
    }
}
