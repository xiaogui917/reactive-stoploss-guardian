pragma solidity ^0.8.29;

import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {MockERC20} from "../src/MockERC20.sol";
import {MockPriceFeed} from "../src/MockPriceFeed.sol";
import {StopLossVault} from "../src/StopLossVault.sol";
import {StopLossGuardian} from "../src/StopLossGuardian.sol";

interface Vm {
    function etch(address target, bytes calldata code) external;
    function prank(address msgSender) external;
    function expectRevert() external;
    function expectEmit(bool checkTopic1, bool checkTopic2, bool checkTopic3, bool checkData, address emitter) external;
}

contract MockSystemContract is ISystemContract {
    uint256 public subscriptionCount;
    uint256 public unsubscribeCount;
    uint256 public callbackCount;
    address public lastSubscriber;
    uint256 public lastSubscriptionChainId;
    address public lastSubscriptionContract;
    uint256 public lastSubscriptionTopic0;
    uint256 public lastSubscriptionTopic1;
    uint256 public lastSubscriptionTopic2;
    uint256 public lastSubscriptionTopic3;
    CallbackConfiguration_V_1_0 private _lastCallback;

    function subscribe(
        uint256 chainId_,
        address contract_,
        uint256 topic0_,
        uint256 topic1_,
        uint256 topic2_,
        uint256 topic3_
    ) external override {
        subscriptionCount += 1;
        lastSubscriber = msg.sender;
        lastSubscriptionChainId = chainId_;
        lastSubscriptionContract = contract_;
        lastSubscriptionTopic0 = topic0_;
        lastSubscriptionTopic1 = topic1_;
        lastSubscriptionTopic2 = topic2_;
        lastSubscriptionTopic3 = topic3_;
    }

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external override {
        unsubscribeCount += 1;
    }

    function requestCallback(CallbackVersion, bytes memory) external pure override {
        revert("unsupported callback version");
    }

    function requestCallbackV_1_0(CallbackConfiguration_V_1_0 memory config_) external override {
        callbackCount += 1;
        _lastCallback = config_;
    }

    function getLastCallback() external view returns (CallbackConfiguration_V_1_0 memory) {
        return _lastCallback;
    }

    function debt(address) external pure override returns (uint256) {
        return 0;
    }

    receive() external payable override {}
}

contract MockCallbackProxy is IPayable {
    function debt(address) external pure override returns (uint256) {
        return 0;
    }

    receive() external payable override {}
}

contract StopLossTest {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant SYSTEM_ADDRESS = 0x8888888888888888888888888888888888888888;
    uint256 private constant ORIGIN_CHAIN_ID = 84_532;
    uint256 private constant STOP_PRICE = 100 ether;
    uint256 private constant POSITION = 10 ether;
    uint256 private constant STABLE_LIQUIDITY = 2_000 ether;
    uint256 private constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;

    MockSystemContract private system;
    MockCallbackProxy private proxy;
    MockERC20 private risky;
    MockERC20 private stable;
    MockPriceFeed private feed;
    StopLossGuardian private guardian;
    StopLossVault private vault;
    address private owner;

    event StopLossExecuted(uint256 triggerPrice, uint256 riskyIn, uint256 stableOut, uint256 timestamp);
    event StopLossSkipped(string reason);

    function setUp() external {
        vm.etch(SYSTEM_ADDRESS, type(MockSystemContract).runtimeCode);
        system = MockSystemContract(payable(SYSTEM_ADDRESS));
        owner = address(this);
        risky = new MockERC20("Risky Token", "RISKY", owner);
        stable = new MockERC20("Stable Token", "STABLE", owner);
        feed = new MockPriceFeed();
        guardian = new StopLossGuardian(ORIGIN_CHAIN_ID, ORIGIN_CHAIN_ID, address(feed), STOP_PRICE);
        proxy = new MockCallbackProxy();
        vault = new StopLossVault(
            IPayable(payable(address(proxy))),
            address(guardian),
            address(feed),
            address(risky),
            address(stable),
            owner,
            STOP_PRICE
        );
        guardian.setRecipient(address(vault));
        risky.mint(owner, POSITION * 2);
        stable.mint(owner, STABLE_LIQUIDITY * 2);
        risky.approve(address(vault), POSITION);
        stable.approve(address(vault), STABLE_LIQUIDITY);
        vault.deposit(POSITION);
        vault.fundStable(STABLE_LIQUIDITY);
    }

    function testConstructorSubscribesWithCorrectCriteria() external view {
        // Constructor subscribes to PriceUpdated; setRecipient adds vault outcome subscriptions.
        assertEq(system.subscriptionCount(), 4, "subscription count");
        assertEq(system.lastSubscriber(), address(guardian), "subscriber");
        assertEq(system.lastSubscriptionChainId(), ORIGIN_CHAIN_ID, "destination chain");
        assertEq(system.lastSubscriptionContract(), address(vault), "vault outcome contract");
        assertEq(system.lastSubscriptionTopic0(), guardian.RESET_TOPIC0(), "topic0");
        assertEq(system.lastSubscriptionTopic1(), IGNORE, "topic1");
        assertEq(system.lastSubscriptionTopic2(), IGNORE, "topic2");
        assertEq(system.lastSubscriptionTopic3(), IGNORE, "topic3");
    }

    function testReactAboveStopDoesNotRequestCallback() external {
        uint256 price = STOP_PRICE + 1;
        react(priceLog(guardian.PRICE_TOPIC0(), 1, price));
        assertEq(system.callbackCount(), 0, "callback count");
        assertEq(guardian.lastPrice(), price, "last price");
        require(!guardian.triggered(), "guardian triggered");
    }

    function testReactAtStopRequestsCorrectCallback() external {
        uint256 price = STOP_PRICE;
        react(priceLog(guardian.PRICE_TOPIC0(), 1, price));
        assertEq(system.callbackCount(), 1, "callback count");
        require(guardian.triggered(), "guardian not triggered");

        ISystemContract.CallbackConfiguration_V_1_0 memory config = system.getLastCallback();
        assertEq(config.chainId, ORIGIN_CHAIN_ID, "callback chain");
        assertEq(config.recipient, address(vault), "callback recipient");
        assertEq(config.gasLimit, uint256(1_000_000), "callback gas");
        bytes memory expected = abi.encodeWithSignature("executeStopLoss(address,uint256)", address(0), price);
        assertBytesEq(config.payload, expected, "callback payload");
        (address reactive, uint256 triggerPrice) = decodeCallbackPayload(config.payload);
        assertEq(reactive, address(0), "payload reactive placeholder");
        assertEq(triggerPrice, price, "payload price");
    }

    function testReactBelowStopLatchesCallback() external {
        react(priceLog(guardian.PRICE_TOPIC0(), 1, STOP_PRICE - 1));
        react(priceLog(guardian.PRICE_TOPIC0(), 1, STOP_PRICE - 2));
        assertEq(system.callbackCount(), 1, "second callback requested");
        assertEq(guardian.lastPrice(), STOP_PRICE - 2, "last price not updated");
    }

    function testReactFromNonSystemReverts() external {
        uint256 topic0 = guardian.PRICE_TOPIC0();
        IReactive.LogRecord memory log_ = priceLog(topic0, 1, STOP_PRICE);
        vm.expectRevert();
        guardian.react(log_);
    }

    function testReactIgnoresWrongTopicAndOpcode() external {
        react(priceLog(uint256(keccak256("Wrong(uint256,uint256)")), 1, STOP_PRICE));
        react(priceLog(guardian.PRICE_TOPIC0(), 2, STOP_PRICE));
        IReactive.LogRecord memory malformed = priceLog(guardian.PRICE_TOPIC0(), 1, STOP_PRICE);
        malformed.data = hex"01";
        react(malformed);
        assertEq(system.callbackCount(), 0, "ignored log requested callback");
        assertEq(guardian.lastPrice(), 0, "ignored log changed price");
        require(!guardian.triggered(), "ignored log triggered guardian");
    }

    function testVaultExecuteStopLossPaysOwnerAndEmitsEvent() external {
        uint256 triggerPrice = 90 ether;
        uint256 expectedOut = POSITION * triggerPrice / 1 ether;
        uint256 ownerBefore = stable.balanceOf(owner);
        vm.expectEmit(false, false, false, true, address(vault));
        emit StopLossExecuted(triggerPrice, POSITION, expectedOut, block.timestamp);
        vm.prank(address(proxy));
        vault.executeStopLoss(address(guardian), triggerPrice);
        assertEq(stable.balanceOf(owner), ownerBefore + expectedOut, "owner stable balance");
        assertEq(stable.balanceOf(address(vault)), STABLE_LIQUIDITY - expectedOut, "vault stable balance");
        assertEq(vault.position(), 0, "position");
        require(vault.triggered(), "vault not triggered");
    }

    function testVaultExecuteStopLossAuthentication() external {
        vm.expectRevert();
        vault.executeStopLoss(address(guardian), STOP_PRICE);
        vm.prank(address(proxy));
        vm.expectRevert();
        vault.executeStopLoss(address(this), STOP_PRICE);
    }

    function testVaultAlreadyTriggeredSkipsWithoutRevert() external {
        vm.prank(address(proxy));
        vault.executeStopLoss(address(guardian), STOP_PRICE);
        uint256 ownerBefore = stable.balanceOf(owner);
        uint256 vaultBefore = stable.balanceOf(address(vault));
        vm.expectEmit(false, false, false, true, address(vault));
        emit StopLossSkipped("already triggered");
        vm.prank(address(proxy));
        vault.executeStopLoss(address(guardian), STOP_PRICE);
        assertEq(stable.balanceOf(owner), ownerBefore, "owner balance changed");
        assertEq(stable.balanceOf(address(vault)), vaultBefore, "vault balance changed");
        assertEq(vault.position(), 0, "position changed");
    }

    function testVaultEmptyPositionSkipsWithoutRevert() external {
        vm.prank(address(proxy));
        vault.executeStopLoss(address(guardian), STOP_PRICE);
        vault.reset();
        uint256 ownerBefore = stable.balanceOf(owner);
        uint256 vaultBefore = stable.balanceOf(address(vault));
        vm.expectEmit(false, false, false, true, address(vault));
        emit StopLossSkipped("empty position");
        vm.prank(address(proxy));
        vault.executeStopLoss(address(guardian), STOP_PRICE);
        assertEq(stable.balanceOf(owner), ownerBefore, "owner balance changed");
        assertEq(stable.balanceOf(address(vault)), vaultBefore, "vault balance changed");
        require(!vault.triggered(), "empty callback latched vault");
    }

    function testEndToEnd() external {
        uint256 triggerPrice = 95 ether;
        uint256 updatedAt = block.timestamp;
        uint256 ownerBefore = stable.balanceOf(owner);
        feed.setPrice(triggerPrice);
        assertEq(feed.getPrice(), triggerPrice, "feed price");

        IReactive.LogRecord memory log = priceLog(guardian.PRICE_TOPIC0(), 1, triggerPrice);
        react(log);
        assertEq(system.callbackCount(), 1, "callback count");
        ISystemContract.CallbackConfiguration_V_1_0 memory config = system.getLastCallback();
        assertEq(config.chainId, ORIGIN_CHAIN_ID, "destination chain");
        assertEq(config.recipient, address(vault), "destination vault");
        (address placeholder, uint256 callbackPrice) = decodeCallbackPayload(config.payload);
        assertEq(placeholder, address(0), "callback placeholder");
        assertEq(callbackPrice, triggerPrice, "callback trigger price");

        vm.prank(address(proxy));
        vault.executeStopLoss(address(guardian), callbackPrice);
        uint256 expectedOut = POSITION * triggerPrice / 1 ether;
        assertEq(stable.balanceOf(owner), ownerBefore + expectedOut, "final owner balance");
        assertEq(stable.balanceOf(address(vault)), STABLE_LIQUIDITY - expectedOut, "final vault balance");
        assertEq(vault.position(), 0, "final position");
        require(guardian.triggered(), "guardian not triggered");
        require(vault.triggered(), "vault not triggered");
        assertEq(guardian.lastPrice(), triggerPrice, "guardian last price");
        assertEq(updatedAt, block.timestamp, "event timestamp");
    }

    function testVaultInsufficientLiquidityKeepsPosition() external {
        vault.withdrawStable(STABLE_LIQUIDITY - 500 ether);
        vm.expectEmit(false, false, false, true, address(vault));
        emit StopLossSkipped("insufficient stable liquidity");
        vm.prank(address(proxy));
        vault.executeStopLoss(address(guardian), STOP_PRICE);
        assertEq(vault.position(), POSITION, "position wiped on underfunding");
        require(!vault.triggered(), "underfunded callback latched vault");
    }

    function testVaultInvalidTriggerPriceSkips() external {
        vm.expectEmit(false, false, false, true, address(vault));
        emit StopLossSkipped("invalid trigger price");
        vm.prank(address(proxy));
        vault.executeStopLoss(address(guardian), STOP_PRICE + 1);
        assertEq(vault.position(), POSITION, "position changed");
        require(!vault.triggered(), "invalid price latched vault");
    }

    function testWithdrawRisky() external {
        uint256 ownerBefore = risky.balanceOf(owner);
        vault.withdrawRisky(4 ether);
        assertEq(vault.position(), POSITION - 4 ether, "position after withdrawal");
        assertEq(risky.balanceOf(owner), ownerBefore + 4 ether, "owner risky balance");
        vm.expectRevert();
        vault.withdrawRisky(100 ether);
    }

    function testGuardianResyncOnSkip() external {
        react(priceLog(guardian.PRICE_TOPIC0(), 1, 90 ether));
        assertEq(system.callbackCount(), 1, "first callback");
        require(guardian.triggered(), "guardian not latched");
        IReactive.LogRecord memory skipLog = priceLog(guardian.SKIPPED_TOPIC0(), 1, 0);
        skipLog.contractAddress = address(vault);
        skipLog.data = abi.encode("empty position");
        react(skipLog);
        require(!guardian.triggered(), "guardian not re-armed after skip");
        react(priceLog(guardian.PRICE_TOPIC0(), 1, 85 ether));
        assertEq(system.callbackCount(), 2, "second callback after resync");
    }

    function testGuardianStaysLatchedOnAlreadyTriggeredSkip() external {
        react(priceLog(guardian.PRICE_TOPIC0(), 1, 90 ether));
        assertEq(system.callbackCount(), 1, "first callback");
        IReactive.LogRecord memory skipLog = priceLog(guardian.SKIPPED_TOPIC0(), 1, 0);
        skipLog.contractAddress = address(vault);
        skipLog.data = abi.encode("already triggered");
        react(skipLog);
        require(guardian.triggered(), "guardian unlatched on already-triggered skip");
        react(priceLog(guardian.PRICE_TOPIC0(), 1, 80 ether));
        assertEq(system.callbackCount(), 1, "wasted callback after already-triggered skip");
    }

    function testSetStopPriceRetriggers() external {
        react(priceLog(guardian.PRICE_TOPIC0(), 1, 150 ether));
        assertEq(system.callbackCount(), 0, "callback above stop");
        guardian.setStopPrice(200 ether);
        assertEq(system.callbackCount(), 1, "no retrigger after stop raise");
    }

    function testReactIgnoresWrongOrigin() external {
        IReactive.LogRecord memory log = priceLog(guardian.PRICE_TOPIC0(), 1, 50 ether);
        log.chainId = 1;
        react(log);
        log.chainId = ORIGIN_CHAIN_ID;
        log.contractAddress = address(this);
        react(log);
        assertEq(system.callbackCount(), 0, "wrong-origin log requested callback");
        assertEq(guardian.lastPrice(), 0, "wrong-origin log changed price");
    }

    function priceLog(uint256 topic0, uint256 opCode, uint256 price) private view returns (IReactive.LogRecord memory) {
        return IReactive.LogRecord({
            chainId: ORIGIN_CHAIN_ID,
            contractAddress: address(feed),
            topic0: topic0,
            topic1: 0,
            topic2: 0,
            topic3: 0,
            data: abi.encode(price, block.timestamp),
            blockNumber: block.number,
            opCode: opCode,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    function react(IReactive.LogRecord memory log) private {
        vm.prank(SYSTEM_ADDRESS);
        guardian.react(log);
    }

    function decodeCallbackPayload(bytes memory payload) private pure returns (address, uint256) {
        require(payload.length == 68, "invalid payload length");
        bytes memory arguments = new bytes(64);
        for (uint256 i = 0; i < 64; ++i) {
            arguments[i] = payload[i + 4];
        }
        return abi.decode(arguments, (address, uint256));
    }

    function assertEq(uint256 actual, uint256 expected, string memory message) private pure {
        require(actual == expected, message);
    }

    function assertEq(address actual, address expected, string memory message) private pure {
        require(actual == expected, message);
    }

    function assertBytesEq(bytes memory actual, bytes memory expected, string memory message) private pure {
        require(keccak256(actual) == keccak256(expected), message);
    }
}
