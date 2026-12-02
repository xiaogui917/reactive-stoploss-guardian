pragma solidity ^0.8.29;

import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {MockERC20} from "./MockERC20.sol";

contract StopLossVault is AbstractCallback {
    address public immutable owner;
    address public immutable priceFeed;
    MockERC20 public immutable riskyToken;
    MockERC20 public immutable stableToken;
    uint256 public stopPrice;
    uint256 public position;
    bool public triggered;

    event Deposited(uint256 amount, uint256 newPosition);
    event StableFunded(address indexed funder, uint256 amount);
    event StopLossSkipped(string reason);
    event StopLossExecuted(uint256 triggerPrice, uint256 riskyIn, uint256 stableOut, uint256 timestamp);
    event StopLossReset();

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    constructor(
        IPayable proxy_,
        address guardian_,
        address priceFeed_,
        address riskyToken_,
        address stableToken_,
        address owner_,
        uint256 stopPrice_
    ) payable AbstractCallback(proxy_, guardian_) {
        require(owner_ != address(0), "zero owner");
        require(priceFeed_ != address(0), "zero price feed");
        require(riskyToken_ != address(0), "zero risky token");
        require(stableToken_ != address(0), "zero stable token");
        require(address(proxy_) != address(0), "zero proxy");
        require(guardian_ != address(0), "zero guardian");
        require(stopPrice_ > 0, "zero stop price");
        priceFeed = priceFeed_;
        riskyToken = MockERC20(riskyToken_);
        stableToken = MockERC20(stableToken_);
        owner = owner_;
        stopPrice = stopPrice_;
    }

    function deposit(uint256 amount) external onlyOwner {
        require(amount > 0, "zero deposit");
        require(!triggered, "already triggered");
        require(riskyToken.transferFrom(msg.sender, address(this), amount), "risky transfer failed");
        position += amount;
        emit Deposited(amount, position);
    }

    function withdrawRisky(uint256 amount) external onlyOwner {
        require(amount > 0, "zero withdrawal");
        uint256 balance = riskyToken.balanceOf(address(this));
        require(amount <= balance, "insufficient risky balance");
        if (amount <= position) {
            position -= amount;
        } else {
            position = 0;
        }
        require(riskyToken.transfer(owner, amount), "risky transfer failed");
    }

    function setStopPrice(uint256 newStopPrice) external onlyOwner {
        require(newStopPrice > 0, "zero stop price");
        stopPrice = newStopPrice;
    }

    function fundStable(uint256 amount) external onlyOwner {
        require(amount > 0, "zero funding");
        require(stableToken.transferFrom(msg.sender, address(this), amount), "stable transfer failed");
        emit StableFunded(msg.sender, amount);
    }

    function executeStopLoss(address reactive_, uint256 triggerPrice)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
    {
        if (triggered) {
            emit StopLossSkipped("already triggered");
            return;
        }
        if (position == 0) {
            emit StopLossSkipped("empty position");
            return;
        }
        if (triggerPrice == 0 || stopPrice == 0 || triggerPrice > stopPrice) {
            emit StopLossSkipped("invalid trigger price");
            return;
        }

        uint256 riskyIn = position;
        uint256 stableOut = riskyIn * triggerPrice / 1e18;
        uint256 available = stableToken.balanceOf(address(this));
        if (stableOut == 0) {
            emit StopLossSkipped("zero payout");
            return;
        }
        if (available < stableOut) {
            emit StopLossSkipped("insufficient stable liquidity");
            return;
        }

        position = 0;
        triggered = true;
        require(stableToken.transfer(owner, stableOut), "stable transfer failed");
        emit StopLossExecuted(triggerPrice, riskyIn, stableOut, block.timestamp);
    }

    function coverDebt() external payable {
        _coverDebt();
    }

    function withdrawStable(uint256 amount) external onlyOwner {
        require(amount > 0, "zero withdrawal");
        require(stableToken.transfer(owner, amount), "stable transfer failed");
    }

    function reset() external onlyOwner {
        triggered = false;
        emit StopLossReset();
    }
}
