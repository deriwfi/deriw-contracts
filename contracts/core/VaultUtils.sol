// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "./interfaces/IVault.sol";
import "../access/Governable.sol";
import "./interfaces/IEventStruct.sol";
import "../Pendant/interfaces/ISlippage.sol";
import "../Pendant/interfaces/IPhase.sol";
import "./interfaces/IPositionRouter.sol";
import "./interfaces/IOrderBook.sol";
import "../upgradeability/Synchron.sol";
import "../peripherals/interfaces/ITimelock.sol";
import "./interfaces/IDataReader.sol";
import "../Pendant/interfaces/ITradingMining.sol";
import "../Pendant/interfaces/ICoinData.sol";
import "../Pendant/interfaces/ILiquidateBuffer.sol";
import "../Pendant/interfaces/IBuybackTransfer.sol";

/**
 * @title VaultUtils
 * @dev Utility contract for vault operations including position validation, liquidation checks, and fee calculations
 * @notice This contract provides helper functions for the vault system including position management and liquidation validation
 */
contract VaultUtils is Synchron, IEventStruct {
    /// @notice Basis points divisor used for percentage calculations
    uint256 public constant BASIS_POINTS_DIVISOR = 10000;

    /// @notice Vault contract interface
    IVault public vault;
    /// @notice Position router contract interface
    IPositionRouter public positionRouter;
    /// @notice Order book contract interface
    IOrderBook public orderBook;
    /// @notice Slippage calculation contract interface
    ISlippage public slippage;
    /// @notice Phase management contract interface
    IPhase public phase;

    /// @notice Governance address
    address public gov;

    /// @notice Initialization status
    bool public initialized;

    /// @notice Market data mapping by position key
    mapping(bytes32 => CalculatePositionData) marketData;
    /// @notice Limit order data mapping by user and order index
    mapping(address => mapping(uint256 => CalculatePositionData)) limitData;

    /**
     * @dev Struct for storing position calculation data
     * @param position The position details
     * @param fee The fee amount in USD
     * @param feeTokens The fee amount in tokens
     * @param price The execution price
     * @param collateralDeltaUsd The collateral delta in USD
     */
    struct CalculatePositionData {
        Position position;
        uint256 fee;
        uint256 feeTokens;
        uint256 price;
        uint256 collateralDeltaUsd;
    }

    /**
     * @dev Struct for validation data
     * @param account The account address
     * @param collateralToken The collateral token address
     * @param indexToken The index token address
     * @param isLong Whether the position is long
     * @param isLiqu Whether the position is liquidated
     */
    struct ValidateData {
        address account; 
        address collateralToken; 
        address indexToken; 
        bool isLong;
        bool isLiqu;
    }

    /**
     * @dev Struct for increase position data
     * @param key The position key
     * @param account The account address
     * @param collateralToken The collateral token address
     * @param indexToken The index token address
     * @param sizeDelta The change in position size
     * @param isLong Whether the position is long
     * @param amount The token amount
     * @param price The sliding price
     */
    struct IncreaseData {
        bytes32 key;
        address account;
        address collateralToken;
        address indexToken;
        uint256 sizeDelta;
        bool isLong;
        uint256 amount;
        uint256 price;
    }

    /**
     * @dev Struct for liquidation validation data
     * @param account The account address
     * @param collateralToken The collateral token address
     * @param indexToken The index token address
     * @param isLong Whether the position is long
     * @param raise Whether to raise errors on validation failure
     */
    struct ValidateLiquidationData {
        address account;
        address collateralToken;
        address indexToken;
        bool isLong; 
        bool raise;
    }

    /// @notice Event emitted when governance address is changed
    event SetGov(address oldGov, address newGov);

    /**
     * @dev Constructor that sets initialized to true
     */
    constructor() {
        initialized = true;
    }

    /// @dev Modifier to restrict access to governance only
    modifier onlyGov() {
        require(msg.sender == gov, "Governable: forbidden");
        _;
    }

    /// @dev Modifier to restrict access to vault only
    modifier onlyVault() {
        require(address(vault) == msg.sender, "not vault");
        _;
    }

    /**
     * @notice Initializes the contract
     * @dev Can only be called once
     */
    function initialize() external {
        require(!initialized, "INIT");
        initialized = true;
        gov = msg.sender;
    }

    /**
     * @notice Sets the governance address
     * @dev Only callable by governance
     * @param _gov The new governance address
     */
    function setGov(address _gov) external onlyGov {
        require(_gov != address(0), "_gov err");
        address oldGov = gov;
        gov = _gov;

        emit SetGov(oldGov, _gov);
    }

    /**
     * @notice Sets the required contract addresses
     * @dev Only callable by governance
     * @param _vault The vault contract address
     * @param _positionRouter The position router contract address
     * @param _orderBook The order book contract address
     * @param _slippage The slippage contract address
     * @param _phase The phase contract address
     */
    function setContract(
        address _vault,
        address _positionRouter,
        address _orderBook,
        address _slippage,
        address _phase
    ) external onlyGov {
        require(
            _vault != address(0) &&
            _positionRouter != address(0) &&
            _orderBook != address(0) &&
            _slippage != address(0) &&
            _phase != address(0), 
            "addr err"
        );
        vault = IVault(_vault);
        positionRouter = IPositionRouter(_positionRouter);
        orderBook = IOrderBook(_orderBook);
        slippage = ISlippage(_slippage);
        phase = IPhase(_phase);
    }

    /**
     * @notice Validates liquidation for position increase from position router
     * @dev Only callable by position router
     * @param _key The position key
     * @param _account The account address
     * @param _collateralToken The collateral token address
     * @param _indexToken The index token address
     * @param _sizeDelta The change in position size
     * @param _isLong Whether the position is long
     * @param _amount The token amount
     * @return bool Whether validation passed
     */
    function validateLiquidationIncreasePositionRouter(
        bytes32 _key, 
        address _account, 
        address _collateralToken, 
        address _indexToken, 
        uint256 _sizeDelta, 
        bool _isLong,
        uint256 _amount
    ) external returns(bool) {
        require(msg.sender == address(positionRouter), "not positionRouter");
        uint256 index = positionRouter.increasePositionKeyToIndex(_key);

        IncreaseData memory iData = IncreaseData(_key, _account, _collateralToken, _indexToken, _sizeDelta, _isLong, _amount, 0);
        uint256 price = positionRouter.getSlippagePrice(iData.key, iData.indexToken, iData.sizeDelta, iData.isLong);
        iData.price = price;

        _validateIndexTokenFeeRate(_indexToken);
        (Position memory position, uint256 fee, uint256 feeTokens, uint256 collateralDeltaUsd) = _getIncreaseData(iData);
        marketData[iData.key].position = position;
        marketData[iData.key].fee = fee;
        marketData[iData.key].feeTokens = feeTokens;        
        marketData[iData.key].price = iData.price;
        marketData[iData.key].collateralDeltaUsd = collateralDeltaUsd;

        ValidateLiquidationData memory vData = ValidateLiquidationData(iData.account, iData.collateralToken, iData.indexToken, iData.isLong, false);

        (uint256 liquidationState,) = _validateLiquidation(position, vData);
        if(liquidationState != 0) {
            positionRouter.setErrState(index, 2);
            return false;
        }
        return true;
    }

    /**
     * @notice Validates liquidation for position increase from order book
     * @dev Only callable by order book
     * @param _key The position key
     * @param _collateralToken The collateral token address
     * @param _indexToken The index token address
     * @param _sizeDelta The change in position size
     * @param _isLong Whether the position is long
     * @param _amount The token amount
     * @return bool Whether validation passed
     */
    function validateLiquidationIncreaseOrderBook(
        bytes32 _key, 
        address _collateralToken, 
        address _indexToken, 
        uint256 _sizeDelta, 
        bool _isLong,
        uint256 _amount
    ) external returns(bool) {
        require(msg.sender == address(orderBook), "not orderBook");
        (address user, uint256 orderIndex, uint256 price) = orderBook.getCurrUserOrderIndex();

        IncreaseData memory iData = IncreaseData(_key, user, _collateralToken, _indexToken, _sizeDelta, _isLong, _amount, price);
        
        _validateIndexTokenFeeRate(_indexToken);
        (Position memory position, uint256 fee, uint256 feeTokens, uint256 collateralDeltaUsd) = _getIncreaseData(iData);

        limitData[user][orderIndex].position = position;
        limitData[user][orderIndex].fee = fee;
        limitData[user][orderIndex].feeTokens = feeTokens;        
        limitData[user][orderIndex].price = price;
        limitData[user][orderIndex].collateralDeltaUsd = collateralDeltaUsd;

        ValidateLiquidationData memory vData = ValidateLiquidationData(iData.account, iData.collateralToken, iData.indexToken, iData.isLong, true);

        _validateLiquidation(position, vData);

        return true;
    }

    /**
     * @notice Gets position details for an account
     * @dev Internal view function
     * @param _account The account address
     * @param _collateralToken The collateral token address
     * @param _indexToken The index token address
     * @param _isLong Whether the position is long
     * @return position The position details
     */
    function getPosition(address _account, address _collateralToken, address _indexToken, bool _isLong) internal view returns (Position memory) {
        IVault _vault = vault;
        Position memory position;
        {
            (uint256 size, uint256 collateral, uint256 averagePrice, , /* reserveAmount */, /* realisedPnl */, /* hasProfit */, uint256 lastIncreasedTime) = _vault.getPosition(_account, _collateralToken, _indexToken, _isLong);
            position.size = size;
            position.collateral = collateral;
            position.averagePrice = averagePrice;
            position.lastIncreasedTime = lastIncreasedTime;
        }
        return position;
    }

    
    /**
     * @notice Validates if a position can be liquidated
     * @dev Checks various liquidation conditions including losses, fees, and leverage
     * @param _account The account address
     * @param _collateralToken The collateral token address
     * @param _indexToken The index token address
     * @param _isLong Whether the position is long
     * @param _raise Whether to revert on validation failure or return error code
     * @return liquidationState 0 = safe, 1 = liquidatable, 2 = max leverage exceeded
     * @return marginFees The calculated margin fees for the position
     */
    function validateLiquidation(address _account, address _collateralToken, address _indexToken, bool _isLong, bool _raise) public view returns (uint256, uint256) {
        Position memory position = getPosition(_account, _collateralToken, _indexToken, _isLong);
        ValidateLiquidationData memory vData = ValidateLiquidationData(_account, _collateralToken, _indexToken, _isLong, _raise);

        return _validateLiquidation(position, vData);
    }

    /**
     * @notice Internal liquidation validation logic
     * @dev Performs detailed checks on position health including PnL, fees, and leverage ratios
     * @param position The position data
     * @param vData Validation parameters and flags
     * @return liquidationState 0 = safe, 1 = liquidatable, 2 = max leverage exceeded
     * @return marginFees The calculated margin fees
     */
    function _validateLiquidation(
        Position memory position,
        ValidateLiquidationData memory vData
    ) internal view returns (uint256, uint256) {
        // Price the health check WITHOUT the request-scoped execution cache: when this runs
        // inside a decrease request (e.g. validating the REMAINING position after a partial
        // decrease), the active cache holds the execution price of the closed sizeDelta and must
        // not be reused to evaluate the remaining exposure. Outside a request the fallback path
        // is identical to the previous behaviour. Called directly on phase (no Vault wrapper).
        (bool hasProfit, uint256 delta) = phase.getDeltaForLiquidation(vData.indexToken, position.size, position.averagePrice, vData.isLong, position.lastIncreasedTime);
        uint256 marginFees = getPositionFee(vData.account, vData.collateralToken, vData.indexToken, vData.isLong, position.size);

        if (!hasProfit && position.collateral < delta) {
            if (vData.raise) { revert("Vault: losses exceed collateral"); }
            return (1, marginFees);
        }

        uint256 remainingCollateral = position.collateral;
        if (!hasProfit) {
            remainingCollateral = position.collateral - delta;
        }

        if (remainingCollateral < marginFees) {
            if (vData.raise) { revert("Vault: fees exceed collateral"); }
            // cap the fees to the remainingCollateral
            return (1, remainingCollateral);
        }

        (uint256 liquidationFee,) = getLiquidationFee(vData.indexToken, vData.collateralToken, position.size);
        if (remainingCollateral < marginFees + liquidationFee) {
            if (vData.raise) { revert("Vault: liquidation fees exceed collateral"); }
            return (1, marginFees);
        }

        (,uint256 maxLeverage) = slippage.getTokenLeverage(vData.indexToken);
        if (remainingCollateral * maxLeverage < position.size * BASIS_POINTS_DIVISOR) {
            if (vData.raise) { revert("Vault: maxLeverage exceeded"); }
            return (2, marginFees);
        }

        if (address(liquidateBuffer) != address(0)) {
            if (liquidateBuffer.isForcedLiquidation(vData.indexToken, position.size, position.collateral, remainingCollateral)) {
                if (vData.raise) { revert("Vault: buffer exceeded"); }
                return (2, marginFees);
            }
        }

        return (0, marginFees);
    }

    /**
     * @notice Calculates position fees based on size delta
     * @dev Applies margin fee basis points to calculate the fee amount
     * @param _sizeDelta The change in position size
     * @return feeAmount The calculated fee amount
     */
    function getPositionFee(address /* _account */, address /* _collateralToken */, address _indexToken, bool /* _isLong */, uint256 _sizeDelta) public view returns (uint256) {
        if (_sizeDelta == 0) { return 0; }

        // _sizeDelta * (10000 - 2) / 10000
        uint256 afterFeeUsd = _sizeDelta * (BASIS_POINTS_DIVISOR - getFeeBasisPoints(_indexToken)) / BASIS_POINTS_DIVISOR;
        return _sizeDelta - afterFeeUsd;//2%
    }

    /**
     * @notice Validates position parameters for modification operations
     * @dev Checks position existence and sufficient size/collateral for the requested delta
     * @param _account The account address
     * @param _collateralToken The collateral token address
     * @param _indexToken The index token address
     * @param _collateralDelta The requested collateral change
     * @param _sizeDelta The requested position size change
     * @param _isLong Whether the position is long
     * @return key The position key
     * @return reserveDelta The calculated reserve amount delta
     */
    function validatePositionFrom(
        address _account, 
        address _collateralToken, 
        address _indexToken, 
        uint256 _collateralDelta, 
        uint256 _sizeDelta, 
        bool _isLong, 
        address /*_receiver*/
    ) external onlyVault view returns (bytes32, uint256) {
        bytes32 key = vault.getPositionKey(_account, _collateralToken, _indexToken, _isLong);
        Position memory position = vault.getPositionFrom(key);

        require(
            position.size > 0 && 
            position.size >= _sizeDelta && 
            position.collateral >= _collateralDelta, 
            "size err"
        );

        uint256 reserveDelta = position.reserveAmount * _sizeDelta / position.size;

        return (key, reserveDelta);        
    }

    /**
     * @notice Calculates margin fees in both USD and token amounts
     * @dev Converts USD fee amount to minimum token equivalent
     * @param _account The account address
     * @param _collateralToken The collateral token address
     * @param _indexToken The index token address
     * @param _isLong Whether the position is long
     * @param _sizeDelta The position size change
     * @return feeUsd The fee amount in USD
     * @return feeTokens The fee amount in tokens (minimum conversion)
     */
    function collectMarginFees(
        address _account,
        address _collateralToken, 
        address _indexToken, 
        bool _isLong, 
        uint256 _sizeDelta
    ) public view returns (uint256, uint256) {
        uint256 feeUsd = getPositionFee(_account, _collateralToken, _indexToken, _isLong, _sizeDelta);

        uint256 feeTokens = vault.usdToTokenMin(_collateralToken, feeUsd);

        return (feeUsd, feeTokens);
    }

    /**
     * @notice Batch validates liquidation status for multiple positions
     * @dev Processes an array of positions and returns their liquidation status
     * @param vData Array of validation data for multiple positions
     * @return data Array with updated liquidation flags
     */
    function batchValidateLiquidation(ValidateData[] memory vData) external view returns (ValidateData[] memory) {
        uint256 len = vData.length;
        ValidateData[] memory data = new ValidateData[](len);

        for(uint256 i = 0; i < len; i++) {
            ValidateData memory _data = vData[i];
            (uint256 liquidationState,) = validateLiquidation(
                _data.account, 
                _data.collateralToken, 
                _data.indexToken, 
                _data.isLong, 
                false    
            );

            data[i] = _data;
            if(liquidationState != 0) {
                data[i].isLiqu = true;
            }
        }
        return data;
    }

    // ***************************************
    /**
     * @notice Retrieves calculated position data for a given position key
     * @dev Fetches position details including fees and collateral data from storage
     * @param _key The position key identifier
     * @param _collateralToken The collateral token address
     * @param _indexToken The index token address
     * @return position The position data
     * @return fee The fee amount
     * @return feeTokens The fee in tokens
     * @return price The current price
     * @return collateralDeltaUsd The collateral change in USD
     */
    function getCalculatePositionData(
        bytes32 _key, 
        address _collateralToken, 
        address _indexToken
    ) external onlyVault view returns (Position memory position, uint256 fee, uint256 feeTokens, uint256 price, uint256 collateralDeltaUsd) {
        require(vault.isFrom(_collateralToken) && _collateralToken == vault.usdt(), "TOKEN");
        slippage.validateRemoveTime(_indexToken);
        require(vault.isLeverageEnabled(), "Vault: leverage not enabled");
        phase.validateTokens(_collateralToken, _indexToken);

        uint256 index = positionRouter.increasePositionKeyToIndex(_key);
        if(index != 0) {
            position = marketData[_key].position;
            fee = marketData[_key].fee;
            feeTokens = marketData[_key].feeTokens;
            price = marketData[_key].price;
            collateralDeltaUsd = marketData[_key].collateralDeltaUsd;
        } else{
            (address user, uint256 orderIndex,) = orderBook.getCurrUserOrderIndex();
            if(user == address(0)) {
                revert("unknown");
            }
            position = limitData[user][orderIndex].position;
            fee = limitData[user][orderIndex].fee;
            feeTokens = limitData[user][orderIndex].feeTokens;
            price = limitData[user][orderIndex].price;
            collateralDeltaUsd = limitData[user][orderIndex].collateralDeltaUsd;
        }
        require(position.size > 0 && position.size >= position.collateral, "position size err");
    }

    /**
     * @notice Internal function to calculate increase position data
     * @dev Updates position parameters and calculates fees for position increase
     * @param iData Increase position data parameters
     * @return position Updated position data
     * @return fee Calculated fee amount
     * @return feeTokens Fee amount in tokens
     * @return collateralDeltaUsd Collateral change in USD
     */
    function _getIncreaseData(
        IncreaseData memory iData
    ) internal view returns (Position memory, uint256, uint256, uint256) {
        bytes32 key = vault.getPositionKey(iData.account, iData.collateralToken, iData.indexToken, iData.isLong);
        Position memory position = vault.getPositionFrom(key);

        if (position.size == 0) {
            position.averagePrice = iData.price;
        }

        if (position.size > 0 && iData.sizeDelta > 0) {
            position.averagePrice = phase.getNextAveragePrice(iData.indexToken, position.size, position.averagePrice, iData.isLong, iData.price, iData.sizeDelta, position.lastIncreasedTime);
        }

        (uint256 fee, uint256 feeTokens) = collectMarginFees(iData.account, iData.collateralToken, iData.indexToken, iData.isLong, iData.sizeDelta);
        uint256 collateralDeltaUsd = phase.tokenToUsdMin(iData.collateralToken, iData.amount);
        position.collateral += collateralDeltaUsd;
        require(position.collateral >= fee, "Vault: insufficient collateral for fees");
        position.collateral -= fee;
        position.size += iData.sizeDelta;
        position.lastIncreasedTime = block.timestamp;

        return (position, fee, feeTokens, collateralDeltaUsd);
    }

    function _validateFeeRate() internal view {
        ITimelock timelock = ITimelock(vault.gov());
        uint256 mRate = vault.marginFeeBasisPoints();
        require(
            mRate == timelock.marginFeeBasisPoints() && mRate == timelock.maxMarginFeeBasisPoints(),
            "fee rate err"
        );
    }

    // **************************************************************
    event SetIndexTokenFeeBasisPoints(address indexed indexToken, uint256 feeBasisPoints);
    mapping(address => uint256) public indexTokenFeeBasisPoints;
    function setIndexTokenFeeBasisPoints(address _indexToken, uint256 _feeBasisPoints) external onlyGov() {
        _indexToken = dataReader().getIndexToken(_indexToken); 
        require(_indexToken != address(0) && _feeBasisPoints <= vault.MAX_FEE_BASIS_POINTS(), "setPoints err");
        indexTokenFeeBasisPoints[_indexToken] = _feeBasisPoints;

        emit SetIndexTokenFeeBasisPoints(_indexToken, _feeBasisPoints);
    }

    function getFeeBasisPoints(address _indexToken) public view returns(uint256) {
        _indexToken = dataReader().getIndexToken(_indexToken);    
        uint256 _feeBasisPoints = indexTokenFeeBasisPoints[_indexToken];
        return _feeBasisPoints == 0 ? vault.marginFeeBasisPoints() : _feeBasisPoints;
    }

    function _validateIndexTokenFeeRate(address _indexToken) internal view {
        _indexToken = dataReader().getIndexToken(_indexToken);  
        if(indexTokenFeeBasisPoints[_indexToken] == 0) {
            _validateFeeRate();
        }
    }

    // **************************************************************
    /// @notice Denominator of `liquidationFeeRate`: 6-decimal precision, so 1000000 = 100%
    /// @dev    Deliberately separate from BASIS_POINTS_DIVISOR (10000). The fee rate needs finer
    ///         granularity than 1 bp to express sub-basis-point fees at high leverage, where a
    ///         single bp of a large notional is a noticeable amount. Mixing the two divisors is
    ///         the one way to get this wrong, so they are never used interchangeably below.
    uint256 public constant LIQUIDATION_FEE_RATE_DIVISOR = 1e6;

    event SetLiquidationFeeRate(address indexed indexToken, uint256 liquidationFeeRate);
    /// @notice Per-token liquidation fee ratio with 6-decimal precision (must be <= 10000, i.e. <= 1%), set by governance
    mapping(address => uint256) liquidationFeeRate;
    /**
     * @notice Set the liquidation fee ratio (6-decimal precision) for a token
     * @dev    Only callable by governance. Resolves channel tokens to their underlying index token.
     *         Value must be less than or equal to 10000, which is 1% of LIQUIDATION_FEE_RATE_DIVISOR.
     *         1 bp = 100 in this scale, so the old basis-point values have to be multiplied by 100.
     * @param _indexToken The token to configure (auto-resolved to its underlying index token)
     * @param _liquidationFeeRate The new liquidation fee ratio, scaled by 1e6
     */
    function setLiquidationFeeRate(address _indexToken, uint256 _liquidationFeeRate) external onlyGov() {
        _indexToken = dataReader().getIndexToken(_indexToken);
        require(_indexToken != address(0) && _liquidationFeeRate <= 10000, "rate err");
        liquidationFeeRate[_indexToken] = _liquidationFeeRate;

        emit SetLiquidationFeeRate(_indexToken, _liquidationFeeRate);
    }

    /**
     * @notice Get the liquidation fee rate (6-decimal precision) for a token
     * @dev    Resolves channel tokens to their underlying index token before reading.
     *         Defaults to 1000, which is 10 basis points (0.1%) on the 1e6 scale.
     * @param  _indexToken The token to query (auto-resolved to its underlying index token)
     * @return The liquidation fee rate scaled by 1e6 (default 1000 if unset)
     */
    function getLiquidationFeeRate(address _indexToken) public view returns(uint256) {
        _indexToken = dataReader().getIndexToken(_indexToken);
        uint256 _liquidationFeeRate = liquidationFeeRate[_indexToken];
        return _liquidationFeeRate == 0 ? 1000 : _liquidationFeeRate;
    }

    /**
     * @notice Get the liquidation fee (in USD) for a position of a given size
     * @dev    Fee = sizeDelta * liquidationFeeRate / LIQUIDATION_FEE_RATE_DIVISOR.
     *         The result is the larger of this calculated fee and the vault's base
     *         liquidation fee (vault.liquidationFeeUsd()), ensuring a minimum fee.
     * @param  _indexToken The index token of the position (auto-resolved to its underlying index token)
     * @param  _sizeDelta  The position size (in USD) used to compute the liquidation fee
     * @return The liquidation fee in USD (max of computed fee and base fee)
     */
    function getLiquidationFee(address _indexToken, address _collateralToken, uint256 _sizeDelta) public view returns(uint256, uint256) {
        uint256 _liquidationFeeRate = getLiquidationFeeRate(_indexToken);
        uint256 _fee = _sizeDelta * _liquidationFeeRate / LIQUIDATION_FEE_RATE_DIVISOR;
        
        uint256 _baseFee = vault.liquidationFeeUsd();
        _fee = _fee > _baseFee ? _fee : _baseFee;
        return (_fee, vault.usdToTokenMin(_collateralToken, _fee));
    }


    // ***********************************************************************************

    /// @notice TradingMining contract address (address(0) = passthrough disabled)
    /// @dev Declared after every other state variable so the proxy storage layout stays
    ///      upgrade-safe: this slot is appended at the end of the existing layout.
    address public tradingMining;

    /// @notice Emitted when the TradingMining contract address is updated
    /// @param tradingMining New TradingMining address
    event SetTradingMining(address indexed tradingMining);

    /// @notice Set the TradingMining contract address
    /// @dev Only callable by governance. This is NOT an optional integration: the Vault depends on
    ///      the delta returned by `recordPnl` to settle a decrease, so pointing this at address(0)
    ///      (or at a contract that does not implement the interface) makes every close and
    ///      liquidation revert. Configure it once, right after deployment.
    /// @param _tradingMining TradingMining contract address (must implement ITradingMining)
    function setTradingMining(address _tradingMining) external onlyGov {
        tradingMining = _tradingMining;
        emit SetTradingMining(_tradingMining);
    }

    /// @notice Passthrough: report a realised PnL (profit or loss) to TradingMining
    /// @dev Only callable by the vault. TradingMining prices the closing part itself and decides
    ///      by profit / loss. The Vault needs the returned delta to settle the decrease, so a
    ///      missing / broken TradingMining makes the call fail (the call to address(0) reverts).
    /// @param _indexToken Index token of the position
    /// @param _collateralToken Collateral token of the position
    /// @param _account Position owner (DER recipient on losses)
    /// @param _isLong True for a long position
    /// @param _sizeDelta Size being closed (USD 30 decimals)
    /// @param _price Execution price used by the Vault for this decrease (USD 30 decimals)
    /// @return hasProfit True for a profit, false for a loss
    /// @return adjustedDelta Realised PnL of the closing part (USD 30 decimals, absolute value)
    /// @return payableUsd Profit payable immediately (USD 30 decimals); any remainder was enqueued
    function recordPnl(
        address _indexToken,
        address _collateralToken,
        address _account,
        bool _isLong,
        uint256 _sizeDelta,
        uint256 _price
    ) external returns (bool, uint256, uint256) {
        _requireVault();
        return ITradingMining(tradingMining).recordPnl(
            _indexToken, _collateralToken, _account, _isLong, _sizeDelta, _price
        );
    }

    /// @notice Passthrough: report a liquidation to TradingMining
    /// @dev Only callable by the vault. TradingMining reads the payout base (full collateral, the
    ///      liquidation fee is not deducted) from the vault position and uses `_poolCredit` to
    ///      rebuild the pre-settlement water level, because the pool was already credited with
    ///      `collateral - fees - liquidationFee`.
    ///      Like recordPnl this is not fire-and-forget: TradingMining must be configured, otherwise
    ///      the call fails and the liquidation reverts.
    /// @param _indexToken Index token of the liquidated position
    /// @param _collateralToken Collateral token of the position
    /// @param _account Position owner (DER recipient)
    /// @param _isLong True for a long position
    /// @param _poolCredit USD value already credited to the pool, 6 decimals
    ///        (collateral - fees - liquidation fee); converted to token units inside TradingMining
    function recordLiquidation(
        address _indexToken,
        address _collateralToken,
        address _account,
        bool _isLong,
        uint256 _poolCredit
    ) external {
        _requireVault();
        ITradingMining(tradingMining).recordLiquidation(_indexToken, _collateralToken, _account, _isLong, _poolCredit);
    }

    /// @notice Passthrough: persist the current peak water level as the high watermark
    /// @dev Called by the Vault after every pool-amount change so a peak that is later lowered
    ///      (profit payout, queue debt, withdrawal) is never lost (M-15). Writes storage only.
    ///      The resolved targetToken is passed back as well, so a single call both syncs H and
    ///      gives the Vault the pool index it needs (saves one dataReader round trip).
    /// @param _indexToken Index token of the pool whose accounting changed
    /// @return targetToken Main-pool targetToken resolved from `_indexToken`
    function syncTrackedLp(address _indexToken) external returns(address) {
        _requireVault();
        return ITradingMining(tradingMining).syncTrackedLp(_indexToken);
    }

    /// @notice Validate the reserved / pool ratio after a reserve or pool-amount change
    /// @dev Lives here (instead of the Vault) to keep the Vault bytecode small. Reverts directly
    ///      with "reserve err"; the legacy error codes 50 / 52 are dropped.
    ///      A main-pool close is exempt: exit paths must never be blocked by the reserve ratio.
    ///      The caller passes an already-resolved target token (the Vault resolves it before
    ///      updating its accounting), so no extra resolution is needed here.
    ///      Read-only by design (audit L-11): the water-level peak is persisted by
    ///      _decreasePoolAmount BEFORE it lowers the balance, which is the only moment that
    ///      matters. Syncing again here would run after the drop (useless) and on the open path
    ///      (the pool is unchanged), while adding an external call that can revert and thereby
    ///      block a close.
    ///      Reverts when this contract is not wired into the Vault, which is intentional: the
    ///      Vault must not be able to skip the check.
    /// @param _indexToken Index token / target token
    /// @param _collateralToken Collateral token
    /// @param _isIncrease true = reserve increase (open), false = pool decrease (close)
    /// @param _multiplier Reserve multiplier (basis 10000), passed by the Vault to save a call
    function validateReserveRatio(
        address _indexToken,
        address _collateralToken,
        bool _isIncrease,
        uint256 _multiplier
    ) external view {
        _requireVault();

        // Main-pool close: skip the reserve check entirely
        if(!_isIncrease && ICoinData(phase.coinData()).getCoinType(_indexToken) == 1) {
            return;
        }

        uint256 pool = vault.poolAmounts(_indexToken, _collateralToken);
        uint256 reserved = vault.reservedAmounts(_indexToken, _collateralToken);

        if(reserved > pool * _multiplier / 10000) revert("reserve err");
    }

    /// @dev Only the Vault may call the TradingMining passthroughs and the reserve-ratio check.
    ///      Implemented as an internal function (not a modifier) so the check body is emitted once
    ///      instead of being inlined into every caller.
    function _requireVault() internal view {
        if(msg.sender != address(vault)) revert("vault err");
    }

    /// @notice LiquidateBuffer contract (address(0) = buffer check disabled)
    /// @dev Appended after every other state variable so the proxy layout stays upgrade-safe.
    ILiquidateBuffer public liquidateBuffer;

    /// @notice Emitted when the LiquidateBuffer address is updated
    event SetLiquidateBuffer(address indexed liquidateBuffer);

    /// @notice Set the LiquidateBuffer contract
    /// @dev Optional integration: when unset (address(0)) the buffer check is skipped and the
    ///      liquidation rules are exactly the legacy ones.
    /// @param _liquidateBuffer LiquidateBuffer contract address (must implement ILiquidateBuffer)
    function setLiquidateBuffer(address _liquidateBuffer) external onlyGov {
        liquidateBuffer = ILiquidateBuffer(_liquidateBuffer);
        emit SetLiquidateBuffer(_liquidateBuffer);
    }

    // ***********************************************************************************

    function dataReader() internal view returns(IDataReader) {
        return IDataReader(ISlippage(slippage).dataReader());
    }
    
    /// @notice Emitted when a realised loss is split across the buyback / insurance / main pools
    /// @param indexToken Main-pool index token whose accounting changed
    /// @param collateralToken Collateral token of the loss
    /// @param account Trader whose loss was diverted
    /// @param isLong true for a long position
    /// @param totalAmount Total loss amount, in collateral token units
    /// @param lossSplit Per-slice receiver and amount
    event LossDiverted(
        address indexed indexToken,
        address indexed collateralToken,
        address indexed account,
        bool isLong,
        uint256 totalAmount,
        IBuybackTransfer.LossSplit lossSplit
    );

    /// @notice BuybackTransfer contract (address(0) = buyback diversion disabled)
    /// @dev Appended after `liquidateBuffer` so the proxy layout stays upgrade-safe.
    IBuybackTransfer public buybackTransfer;

    /// @notice Emitted when the BuybackTransfer address is updated
    event SetBuybackTransfer(address indexed buybackTransfer);

    /// @notice Set the BuybackTransfer contract
    /// @dev Optional integration: when unset (address(0)) callers must fall back to diverting
    ///      nothing, i.e. the whole income stays in the main pool.
    /// @param _buybackTransfer BuybackTransfer contract address (must implement IBuybackTransfer)
    function setBuybackTransfer(address _buybackTransfer) external onlyGov {
        buybackTransfer = IBuybackTransfer(_buybackTransfer);
        emit SetBuybackTransfer(_buybackTransfer);
    }

    /// @notice Divert a realised trader loss into the buyback / insurance / main pools
    /// @dev Called by the Vault right after the loss was credited to the main pool, so the pool
    ///      balance already contains `_amount`. Each slice is then transferred out of that pool to
    ///      its receiver. A receiver equal to the Vault itself is skipped, which is the way to say
    ///      "leave this slice in the main pool".
    ///      No-op when BuybackTransfer is not wired or no tier is active (splitLoss then returns
    ///      everything as main).
    /// @param _user Trader whose loss is being diverted
    /// @param _indexToken Index token of the pool whose accounting changed
    /// @param _collateralToken Collateral token of the loss
    /// @param _isLong true for a long position
    /// @param _amount Loss amount, in collateral token units
    function divertLoss(address _user, address _indexToken, address _collateralToken, bool _isLong, uint256 _amount) external {
        _requireVault();

        if(address(buybackTransfer) == address(0) || _amount == 0) return;

        IBuybackTransfer.LossSplit memory lossSplit = buybackTransfer.syncTier(_indexToken, _amount);
        if(lossSplit.mainReceiver == address(0)) return;

        if(lossSplit.buybackAmount > 0 && lossSplit.buybackReceiver != address(vault)) {
            vault.transferOutFor(_indexToken, _collateralToken, lossSplit.buybackReceiver, lossSplit.buybackAmount);
        }
        if(lossSplit.insuranceAmount > 0 && lossSplit.insuranceReceiver != address(vault)) {
            vault.transferOutFor(_indexToken, _collateralToken, lossSplit.insuranceReceiver, lossSplit.insuranceAmount);
        }

        if(lossSplit.mainAmount > 0 && lossSplit.mainReceiver != address(vault)) {
            vault.transferOutFor(_indexToken, _collateralToken, lossSplit.mainReceiver, lossSplit.mainAmount);
        }

        emit LossDiverted(_indexToken, _collateralToken, _user, _isLong, _amount, lossSplit);
    }

    function getTargetIndexToken(address _indexToken) external view returns(address) {
        return dataReader().getTargetIndexToken(_indexToken);
    }

    function whitelistedTokens(address token) external view returns(bool) {
        return dataReader().whitelistedTokens(token);  
    }

    function poolAmounts(address _indexToken, address _collateralToken) external view returns(uint256 _poolAmounts) {
        return dataReader().poolAmounts(_indexToken, _collateralToken);
    }

    function reservedAmounts(address _indexToken, address _collateralToken) external view returns(uint256 _reservedAmounts) {
        return dataReader().reservedAmounts(_indexToken, _collateralToken);
    }

    function guaranteedUsd(address _indexToken, address _collateralToken) external view returns(uint256 _guaranteedUsd) {
        return dataReader().guaranteedUsd(_indexToken, _collateralToken);
    }

    function tokenBalances(address _indexToken, address _collateralToken) external view returns(uint256 _tokenBalances) {
        return dataReader().tokenBalances(_indexToken, _collateralToken);
    }

    // ***********************************************************************************
    /// @notice Record that a position was opened or increased, forwarded to TradingMining
    /// @dev Vault only. Reverts when TradingMining is not wired instead of skipping: a silent skip
    ///      would leave the hold record empty and quietly disable the short-hold guard for every
    ///      position, which is far worse than failing the open.
    /// @param _key Position identifier from `IVault.getPositionKey`
    function touchLastIncreaseTime(bytes32 _key) external {
        _requireVault();
        if(tradingMining == address(0)) revert("tradingMining err");
        ITradingMining(tradingMining).touchLastIncreaseTime(_key);
    }

    /// @notice Drop the hold record of a closed position, forwarded to TradingMining
    /// @dev Same wiring requirement as `touchLastIncreaseTime`.
    /// @param _key Position identifier from `IVault.getPositionKey`
    function clearLastIncreaseTime(bytes32 _key) external {
        _requireVault();
        if(tradingMining == address(0)) revert("tradingMining err");
        ITradingMining(tradingMining).clearLastIncreaseTime(_key);
    }
}
