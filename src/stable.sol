// SPDX-License-Identifier: MIT

pragma solidity ^0.8.0;

import { ERC20Burnable, ERC20 } from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";

error StableCoin__AmountMustBeGreterThanZero();
error StableCoin__BurnAmountExeedsBalance();
error StableCoin__NotZeroAddress();


contract StableCoin is ERC20Burnable, Ownable {

    constructor() ERC20("StableCoin", "SBC") Ownable(msg.sender){}

    function burn(uint256 _amount) public override onlyOwner {
        uint256 balance = balanceOf(msg.sender);
        if(_amount <= 0) {
            revert StableCoin__AmountMustBeGreterThanZero();
        }

        if(balance < _amount) {
            revert StableCoin__BurnAmountExeedsBalance();
        }

        super.burn(_amount);
    }

    function mint(address _to, uint256 _amount) external onlyOwner returns(bool) {
        if(_to == address(0)) {
            revert StableCoin__NotZeroAddress();
        }
        if(_amount <= 0 ) {
            revert StableCoin__AmountMustBeGreterThanZero();
        }

        _mint(_to, _amount);
        return true;
    }

}