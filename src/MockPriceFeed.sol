pragma solidity ^0.8.29;

contract MockPriceFeed {
    address public immutable owner;
    uint256 private _price;

    event PriceUpdated(uint256 newPrice, uint256 updatedAt);

    constructor() {
        owner = msg.sender;
    }

    function setPrice(uint256 newPrice) external {
        require(msg.sender == owner, "not owner");
        require(newPrice > 0, "zero price");
        _price = newPrice;
        emit PriceUpdated(newPrice, block.timestamp);
    }

    function getPrice() external view returns (uint256) {
        return _price;
    }
}
