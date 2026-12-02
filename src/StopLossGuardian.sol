pragma solidity ^0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";

contract StopLossGuardian is AbstractReactive {
    uint256 public constant PRICE_TOPIC0 = uint256(keccak256("PriceUpdated(uint256,uint256)"));
    uint256 public constant SKIPPED_TOPIC0 = uint256(keccak256("StopLossSkipped(string)"));
    uint256 public constant EXECUTED_TOPIC0 = uint256(keccak256("StopLossExecuted(uint256,uint256,uint256,uint256)"));
    uint256 public constant RESET_TOPIC0 = uint256(keccak256("StopLossReset()"));
    uint64 public constant CALLBACK_GAS_LIMIT = 1_000_000;

    uint256 public immutable originChainId;
    uint256 public immutable destinationChainId;
    address public immutable priceFeed;
    address public immutable owner;

    address public recipient;
    uint256 public stopPrice;
    bool public triggered;
    bool public hasPrice;
    uint256 public lastPrice;
    uint256 public lastUpdatedAt;

    event StopLossTriggered(uint256 price, uint256 updatedAt);
    event GuardianResynced(bool triggered);

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    constructor(uint256 originChainId_, uint256 destinationChainId_, address priceFeed_, uint256 stopPrice_) payable {
        require(originChainId_ != 0, "zero origin chain");
        require(destinationChainId_ != 0, "zero destination chain");
        require(priceFeed_ != address(0), "zero price feed");
        originChainId = originChainId_;
        destinationChainId = destinationChainId_;
        priceFeed = priceFeed_;
        stopPrice = stopPrice_;
        owner = msg.sender;
        SYSTEM.subscribe(originChainId_, priceFeed_, PRICE_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function setRecipient(address newRecipient) external onlyOwner {
        require(newRecipient != address(0), "zero recipient");
        if (recipient != newRecipient) {
            if (recipient != address(0)) {
                SYSTEM.unsubscribe(destinationChainId, recipient, SKIPPED_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
                SYSTEM.unsubscribe(destinationChainId, recipient, EXECUTED_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
                SYSTEM.unsubscribe(destinationChainId, recipient, RESET_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            }
            recipient = newRecipient;
            // Keep the guardian latch in sync with the vault's actual outcome:
            // a skipped execution re-arms the guardian, an executed one confirms it,
            // and a vault reset re-arms it for the next position.
            SYSTEM.subscribe(destinationChainId, newRecipient, SKIPPED_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            SYSTEM.subscribe(destinationChainId, newRecipient, EXECUTED_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            SYSTEM.subscribe(destinationChainId, newRecipient, RESET_TOPIC0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
        _tryTrigger();
    }

    function setStopPrice(uint256 newStopPrice) external onlyOwner {
        stopPrice = newStopPrice;
        _tryTrigger();
    }

    function reset() external onlyOwner {
        triggered = false;
        _tryTrigger();
    }

    function react(IReactive.LogRecord memory log_) external override onlySystem {
        if (log_.topic0 == PRICE_TOPIC0) {
            if (log_.chainId != originChainId || log_.contractAddress != priceFeed) {
                return;
            }
            if (log_.opCode != 1 || log_.data.length != 64) {
                return;
            }
            (uint256 price, uint256 updatedAt) = abi.decode(log_.data, (uint256, uint256));
            if (price == 0) {
                return;
            }
            if (hasPrice && updatedAt < lastUpdatedAt) {
                return;
            }
            hasPrice = true;
            lastPrice = price;
            lastUpdatedAt = updatedAt;
            _tryTrigger();
        } else if (log_.topic0 == SKIPPED_TOPIC0) {
            if (log_.chainId != destinationChainId || log_.contractAddress != recipient) {
                return;
            }
            // The vault declined to execute (e.g. insufficient liquidity or empty
            // position); re-arm so the next price update can fire again. The one
            // exception is "already triggered": the vault has executed, so the
            // guardian must stay latched instead of looping wasted callbacks.
            bool alreadyTriggered = false;
            if (log_.data.length >= 96) {
                string memory reason = abi.decode(log_.data, (string));
                alreadyTriggered = keccak256(bytes(reason)) == keccak256(bytes("already triggered"));
            }
            triggered = alreadyTriggered;
            emit GuardianResynced(alreadyTriggered);
        } else if (log_.topic0 == RESET_TOPIC0) {
            if (log_.chainId != destinationChainId || log_.contractAddress != recipient) {
                return;
            }
            triggered = false;
            emit GuardianResynced(false);
        } else if (log_.topic0 == EXECUTED_TOPIC0) {
            if (log_.chainId != destinationChainId || log_.contractAddress != recipient) {
                return;
            }
            triggered = true;
            emit GuardianResynced(true);
        }
        // Anything else falls through at no extra cost.
    }

    function _tryTrigger() internal {
        if (!hasPrice || triggered || recipient == address(0) || lastPrice > stopPrice) {
            return;
        }

        bytes memory payload = abi.encodeWithSignature("executeStopLoss(address,uint256)", address(0), lastPrice);
        ISystemContract.CallbackConfiguration_V_1_0 memory config = ISystemContract.CallbackConfiguration_V_1_0({
            chainId: destinationChainId,
            recipient: recipient,
            gasLimit: CALLBACK_GAS_LIMIT,
            payload: payload
        });

        triggered = true;
        try SYSTEM.requestCallbackV_1_0(config) {
            emit StopLossTriggered(lastPrice, lastUpdatedAt);
        } catch {
            triggered = false;
            return;
        }
    }

    function coverDebt() external payable {
        _coverDebt();
    }
}
