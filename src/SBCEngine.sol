// SPDX-License-Identifier: MIT

pragma solidity ^0.8.0;

import {StableCoin} from "./stable.sol";
import {
    ReentrancyGuard
} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    AggregatorV3Interface
} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";

error SBCEngine__NotAllowedCollateral();
error SBCEngine__MustBeGreaterThanZero();
error SBCEngine__TransferFailder();
error SBCEngine__MintFailed();
error SBCEngine__BreakHealthFactor(uint256);
error SBCEngine__HealthFactorOk();
error SBCEngine__HealthFactorNotImproved(uint256, uint256);
error SBCEngine__AccessDenied();
error SBCEngine__EachAddressMustHavePriceFeed();

contract SBCEngine is ReentrancyGuard {
    StableCoin private immutable i_sbc;

    uint256 private constant LIQUIDATION_TRESHOLD = 50;
    uint256 private constant LIQUIDATION_PRECISION = 100;
    uint256 private constant LIQUIDATION_BONUS = 10;
    uint256 private constant ADDITIONAL_FEED_PRECISION = 1e10;
    uint256 private constant PRECISION = 1e18;
    uint256 private constant MIN_HEALTH_FACTOR = 1e18;
    uint256 private constant FEED_PRECISION = 1e8;
    uint256 private protocolFee;
    address private immutable i_dao;

    mapping(address collateral => address pricefeed) private s_priceFeed;
    mapping(address user => mapping(address collateral => uint256 amount))
        private s_deposited;
    mapping(address user => uint256 sbcMinted) private s_sbcMinted;
    address[] private s_collateralToken;

    modifier allowedCollateral(address _collateral) {
        if (s_priceFeed[_collateral] == address(0)) {
            revert SBCEngine__NotAllowedCollateral();
        }
        _;
    }

    modifier nonZeroValue(uint256 _amount) {
        if (_amount <= 0) {
            revert SBCEngine__MustBeGreaterThanZero();
        }
        _;
    }

    event CollateralDeposited(
        address indexed depositer,
        address indexed collateral,
        uint256 amount
    );
    event CollateralWithdrawn(
        address indexed from,
        address indexed to,
        address indexed collateral,
        uint256 amount
    );

    constructor(
        address _dao,
        address[] memory collateral,
        address[] memory priceFeed
    ) {
        if (collateral.length != priceFeed.length) {
            revert SBCEngine__EachAddressMustHavePriceFeed();
        }
        s_collateralToken = collateral;
        for (uint256 i = 0; i < collateral.length; i++) {
            s_priceFeed[collateral[i]] = priceFeed[i];
        }
        i_dao = _dao;
    }

    function depositCollateralAndMintSBC(
        address _collateral,
        uint256 _collateralAmount,
        uint256 _sbcAmount
    ) external {
        depositCollateral(_collateral, _collateralAmount);
        mintSBC(_sbcAmount);
    }

    function redeemCollateralForSBC(
        address _collateral,
        uint256 _collateralAmount,
        uint256 _sbcAmount
    ) external nonZeroValue(_collateralAmount) allowedCollateral(_collateral) {
        _burnSBC(_sbcAmount, msg.sender, msg.sender);
        _redeemCollateral(
            _collateral,
            _collateralAmount,
            msg.sender,
            msg.sender
        );
        _revertIfHealthFactorIsLow(msg.sender);
    }

    function redeemCollateral(
        address _collateral,
        uint256 _collateralAmount,
        address to
    )
        external
        nonZeroValue(_collateralAmount)
        allowedCollateral(_collateral)
        nonReentrant
    {
        _redeemCollateral(_collateral, _collateralAmount, msg.sender, to);
        _revertIfHealthFactorIsLow(msg.sender);
    }

    function burnSBC(uint256 _amount) public nonZeroValue(_amount) {
        _burnSBC(_amount, msg.sender, msg.sender);
        _revertIfHealthFactorIsLow(msg.sender);
    }

    function liquidate(
        address _collateral,
        address _for,
        uint256 _sbcCover
    )
        external
        allowedCollateral(_collateral)
        nonZeroValue(_sbcCover)
        nonReentrant
    {
        uint256 health = _healthFactor(_for);
        if (health > MIN_HEALTH_FACTOR) {
            revert SBCEngine__HealthFactorOk();
        }

        uint256 amountOfCollateral = collateralAmountFromSBC(
            _collateral,
            _sbcCover
        );
        uint256 bonus = (amountOfCollateral * LIQUIDATION_BONUS) /
            LIQUIDATION_PRECISION;

        _redeemCollateral(
            _collateral,
            (amountOfCollateral + bonus),
            _for,
            msg.sender
        );
        _burnSBC(_sbcCover, _for, msg.sender);
        if (protocolFee > 0) {
            uint256 protocolFee_ = (amountOfCollateral * protocolFee) /
                LIQUIDATION_PRECISION;
            _redeemCollateral(_collateral, protocolFee_, _for, address(this));
        }

        uint256 healthAfterLiquidation = _healthFactor(_for);
        if (healthAfterLiquidation <= health) {
            revert SBCEngine__HealthFactorNotImproved(
                health,
                healthAfterLiquidation
            );
        }
        _revertIfHealthFactorIsLow(_for);
    }

    function mintSBC(uint256 _amount) public nonZeroValue(_amount) {
        s_sbcMinted[msg.sender] += _amount;
        _revertIfHealthFactorIsLow(msg.sender);
        bool minted = i_sbc.mint(msg.sender, _amount);
        if (minted != true) {
            revert SBCEngine__MintFailed();
        }
    }

    function depositCollateral(
        address _collateral,
        uint256 _collateralAmount
    )
        public
        allowedCollateral(_collateral)
        nonZeroValue(_collateralAmount)
        nonReentrant
    {
        s_deposited[msg.sender][_collateral] += _collateralAmount;
        (bool success) = IERC20(_collateral).transferFrom(
            msg.sender,
            address(this),
            _collateralAmount
        );
        if (!success) {
            revert SBCEngine__TransferFailder();
        }
        emit CollateralDeposited(msg.sender, _collateral, _collateralAmount);
    }

    function getCollateralValue(
        address _user
    ) public view returns (uint256 value) {
        for (uint256 i = 0; i < s_collateralToken.length; i++) {
            address token = s_collateralToken[i];
            uint256 amount = s_deposited[_user][token];
            value += _getValueUsd(token, amount);
        }
        return value;
    }

    function calculateHealthFactor(address user) public view {
        _healthFactor(user);
    }

    function getUsdValue(address collateral, uint256 amount) public view {
        _getValueUsd(collateral, amount);
    }

    function getCollateralBalanceOfUser(
        address _user,
        address _collateral
    ) public view returns (uint256 value) {
        value = s_deposited[_user][_collateral];
    }

    function collateralAmountFromSBC(
        address _collateral,
        uint256 _sbcAmount
    ) public view returns (uint256) {
        (, int256 price, , , ) = AggregatorV3Interface(s_priceFeed[_collateral])
            .latestRoundData();
        return ((_sbcAmount * PRECISION) /
            (uint256(price) * ADDITIONAL_FEED_PRECISION));
    }

    function setProtocolFee(uint256 _protocolFee) external {
        if (msg.sender != i_dao) {
            revert SBCEngine__AccessDenied();
        }
        protocolFee = _protocolFee;
    }

    function _revertIfHealthFactorIsLow(address _user) internal view {
        uint256 healthFactor = _healthFactor(_user);
        if (healthFactor < MIN_HEALTH_FACTOR) {
            revert SBCEngine__BreakHealthFactor(healthFactor);
        }
    }

    function _redeemCollateral(
        address _collateral,
        uint256 _amount,
        address from,
        address to
    ) private {
        s_deposited[from][_collateral] -= _amount;
        bool success = IERC20(_collateral).transferFrom(from, to, _amount);
        if (!success) {
            revert SBCEngine__TransferFailder();
        }
        emit CollateralWithdrawn(from, to, _collateral, _amount);
    }

    function _burnSBC(uint256 _amount, address _for, address _from) private {
        s_sbcMinted[_for] -= _amount;
        bool success = i_sbc.transferFrom(_from, address(this), _amount);
        if (!success) {
            revert SBCEngine__TransferFailder();
        }
        i_sbc.burn(_amount);
    }

    function _healthFactor(address _user) internal view returns (uint256) {
        (uint256 totalSBCMinted, uint256 collateralSBCValue) = _getAccountInfo(
            _user
        );
        return _calculateHealthFactor(totalSBCMinted, collateralSBCValue);
    }

    function _calculateHealthFactor(
        uint256 minted,
        uint256 coverage
    ) internal pure returns (uint256) {
        if (minted == 0) return type(uint256).max;
        uint256 collateralAdjustedForTreshold = (coverage *
            LIQUIDATION_TRESHOLD) / LIQUIDATION_PRECISION;
        return (collateralAdjustedForTreshold * PRECISION) / minted;
    }

    function _getAccountInfo(
        address _user
    )
        internal
        view
        returns (uint256 _totalSBCMinted, uint256 _collateralSBCValue)
    {
        _totalSBCMinted = s_sbcMinted[_user];
        _collateralSBCValue = getCollateralValue(_user);
    }

    function _getValueUsd(
        address _collateral,
        uint256 _amount
    ) internal view returns (uint256 value) {
        (, int256 price, , , ) = AggregatorV3Interface(s_priceFeed[_collateral])
            .latestRoundData();
        value =
            (_amount * (uint256(price) * ADDITIONAL_FEED_PRECISION)) /
            PRECISION;
    }
}
