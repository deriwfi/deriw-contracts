// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../upgradeability/Synchron.sol";
import "../libraries/utils/ReentrancyGuard.sol";
import "./interfaces/IPoolBridgeRouter.sol";

/// @title DerSwapPool
/// @notice Epoch based DER/USDT redemption pool
///
/// @dev Operators open an epoch by transferring the USDT that will fund the redemption. The DER
///      minted during the period is not passed in: it is derived from the DER balance held by the
///      pool address, see `openEpoch`. The rate is fixed for the whole epoch:
///
///          quota_N = usdtDeposited_N + carry_{N-1}
///          rate_N  = quota_N * 1e18 / derReported_N
///          usdtOut = derIn * rate_N / 1e18
///
///      Users redeem DER for USDT until the quota is exhausted, at which point the epoch closes
///      and every remaining USDT is carried into the next one. Redemptions are gated by two
///      independent switches, both of which must be off:
///
///        - `paused`, set by an operator, for emergencies
///        - `epochOpening`, held only during an `openEpoch` call
///
///      DER received from users stays in this contract until the next `openEpoch` sweeps it
///      cross chain through `UserL3ToL2Router`, which is deliberately not affected by `paused`.
contract DerSwapPool is Synchron, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Fixed-point scale of the per-epoch `rate`
    /// @dev The rate is expressed as "USDT base units per 1e18 DER", so USDT (6 decimals) and DER
    ///      (18 decimals) can be multiplied through without an intermediate normalisation
    uint256 public constant RATE_PRECISION = 1e18;

    /// @notice DER the pool address starts with (18 decimals), 7 billion
    /// @dev Used as the initial `lastSettledDer`, so the first epoch measures against the pool's
    ///      opening balance. Must match the pool actually deployed
    uint256 public constant DEFAULT_DER_SUPPLY = 7000000000 * 1e18;

    /// @notice Whether `initialize` has been called
    bool public initialized;

    /// @notice Governance address, the only one allowed to reconfigure the contract
    address public gov;

    /// @notice DER token on this chain (18 decimals), the token users pay with
    address public derToken;

    /// @notice USDT token on this chain (6 decimals), the token users receive
    address public usdt;

    /// @notice DER representation on the destination chain, used when an epoch sweeps DER
    address public derL2Token;

    /// @notice Router that bridges the swept DER
    /// @dev Despite the name this holds a `UserL3ToL2Router` proxy, never an Arbitrum gateway. The
    ///      gateway only accepts calls from that router, so the pool hands the DER over and lets
    ///      the router forward it, see `IPoolBridgeRouter`
    address public gatewayRouter;

    /// @notice Address holding the unmined DER, read on every `openEpoch` through `balanceOf`
    address public derPool;

    /// @notice USDT source for every epoch, pulled by `openEpoch`
    address public buybackPool;

    /// @notice Destination of the redeemed DER on the other chain
    address public derBurner;

    /// @notice DER users redeemed that has not been swept yet
    /// @dev Counts only what `swap` took in, never a transfer sent here directly. `_openEpoch`
    ///      sweeps exactly this amount, so a surplus sent here on its own stays behind
    uint256 public pendingSweepDer;

    /// @notice DER held by `derPool` when the current epoch opened
    uint256 public lastSettledDer;

    /// @notice Epoch currently open for redemptions, 0 before the first `openEpoch`
    uint256 public currentEpoch;

    /// @notice USDT still redeemable in the current epoch, in USDT base units
    uint256 public availableUsdt;

    /// @notice Operator controlled switch. While true no redemption is accepted
    bool public paused;

    /// @notice Held for the duration of an `openEpoch` call, blocks redemption regardless of `paused`
    bool public epochOpening;

    /// @notice Operators allowed to call `openEpoch` and `setPaused`
    mapping(address => bool) public isOperator;

    /// @dev Epoch number => snapshot, read it through `getEpochInfo`
    mapping(uint256 => EpochInfo) internal epochInfo;

    /// @notice Epoch number => user => DER redeemed in that epoch
    mapping(uint256 => mapping(address => uint256)) public userSwapped;

    /// @notice Per-epoch accounting snapshot
    /// @dev Field order is part of the storage layout. Appending is the only safe change
    /// @param epoch Epoch number, matches the mapping key
    /// @param derReported DER minted during the period, derived from the pool balance
    ///        (18 decimals)
    /// @param usdtDeposited USDT transferred in by the operator for this epoch (6 decimals)
    /// @param carryIn USDT carried over from the previous epoch (6 decimals)
    /// @param quota Total redeemable USDT for this epoch, `usdtDeposited + carryIn` (6 decimals)
    /// @param rate Redemption rate of this epoch, `quota * RATE_PRECISION / derReported`
    /// @param derSwapped DER redeemed by users so far (18 decimals)
    /// @param usdtSwapped USDT paid out so far (6 decimals)
    /// @param carryOut USDT left when the epoch closed, copied from `availableUsdt` (6 decimals)
    /// @param startedAt Block timestamp the epoch opened at
    /// @param closedAt Block timestamp the epoch closed at, 0 while still open
    /// @param derPoolBefore Pool DER balance when the previous epoch opened
    /// @param derPoolAfter Pool DER balance when this epoch opened
    struct EpochInfo {
        uint256 epoch;
        uint256 derReported;
        uint256 usdtDeposited;
        uint256 carryIn;
        uint256 quota;
        uint256 rate;
        uint256 derSwapped;
        uint256 usdtSwapped;
        uint256 carryOut;
        uint256 startedAt;
        uint256 closedAt;
        uint256 derPoolBefore;
        uint256 derPoolAfter;
    }

    event Initialized(
        address derToken,
        address usdt,
        address gatewayRouter,
        address derL2Token,
        address derPool,
        address buybackPool,
        address derBurner
    );
    event GovSet(address gov);
    event OperatorSet(address indexed operator, bool allowed);
    /// @notice Records a new bridge router, always a `UserL3ToL2Router` proxy
    /// @param router Address of the router the pool now bridges through
    event GatewayRouterSet(address router);
    /// @notice Records the emission pool and the opening snapshot. Emitted once, from `initialize`
    /// @param derPool Address holding the unmined DER
    /// @param settledDer Initial `lastSettledDer`, always `DEFAULT_DER_SUPPLY`
    event DerPoolSet(address derPool, uint256 settledDer);
    /// @notice Records the USDT funding source used by `openEpoch`
    /// @param buybackPool Address the USDT is pulled from
    event BuybackPoolSet(address buybackPool);
    /// @notice Records where redeemed DER is bridged when an epoch opens
    /// @param derBurner Destination address on the other chain
    event DerBurnerSet(address derBurner);
    /// @notice Records an ETH withdrawal, see `sweepEth`
    /// @param to Recipient of the balance
    /// @param amount ETH transferred
    event EthSwept(address indexed to, uint256 amount);
    /// @notice Records a manual rebase of `lastSettledDer`, see `resyncDerSnapshot`
    /// @param oldValue Snapshot before the rebase
    /// @param newValue Snapshot after the rebase
    event DerSnapshotResynced(uint256 oldValue, uint256 newValue);
    event PausedSet(bool paused);
    /// @notice True when an `openEpoch` call starts, false when it returns
    event EpochOpeningSet(bool epochOpening);
    event EpochOpened(uint256 indexed epoch, EpochInfo info);
    event EpochClosed(uint256 indexed epoch, uint256 carryOut);
    event Swapped(
        uint256 indexed epoch,
        address indexed user,
        uint256 derIn,
        uint256 usdtOut,
        uint256 rate
    );
    /// @notice Emitted when an epoch sweeps the redeemed DER out
    /// @param from Operator that opened the epoch, the caller the sweep runs under
    /// @param to Destination address on the other chain, always `derBurner`
    /// @param amount DER swept (18 decimals)
    /// @param l2Token DER representation on the destination chain
    event DerBridged(address indexed from, address indexed to, uint256 amount, address l2Token);

    /// @notice Emitted whenever an epoch opens, so the minted figure can be followed without
    ///         decoding the full `EpochInfo`
    /// @param epoch Epoch the reading belongs to
    /// @param derPoolBefore Pool balance carried in from the previous epoch opening
    /// @param derPoolAfter Pool balance read while opening this epoch
    /// @param derReported Difference, i.e. the DER minted during the period
    event DerSettled(
        uint256 indexed epoch,
        uint256 derPoolBefore,
        uint256 derPoolAfter,
        uint256 derReported
    );

    /// @dev Marks the implementation contract as initialised so it can never be taken over. The
    ///      proxy keeps its own storage, where `initialized` stays false until `initialize` runs
    constructor() {
        initialized = true;
    }

    modifier onlyGov() {
        if(msg.sender != gov) revert("no permission");
        _;
    }

    modifier onlyOperator() {
        if(!isOperator[msg.sender]) revert("operator err");
        _;
    }

    /// @notice Redemption gate: both switches must be off
    modifier canSwap() {
        if(paused || epochOpening) revert("swap disabled");
        _;
    }

    /// @notice One time initialiser, callable through the proxy only
    /// @dev The implementation contract sets `initialized` in its constructor, so it can never be
    ///      initialised directly
    /// @param _derToken DER token on this chain
    /// @param _usdt USDT token on this chain
    /// @param _gatewayRouter `UserL3ToL2Router` proxy, not an Arbitrum gateway; the sweep fails
    ///        with a missing selector if an actual gateway is passed here
    /// @param _derL2Token DER representation on the destination chain
    /// @param _derPool Address holding the unmined DER, read on every `openEpoch`
    /// @param _buybackPool USDT funding source for every epoch, must not be this contract
    /// @param _derBurner Recipient of the redeemed DER when an epoch opens
    function initialize(
        address _derToken,
        address _usdt,
        address _gatewayRouter,
        address _derL2Token,
        address _derPool,
        address _buybackPool,
        address _derBurner
    ) external {
        if(initialized) revert("has initialized");
        if(
            _derToken == address(0) ||
            _usdt == address(0) ||
            _gatewayRouter == address(0) ||
            _derL2Token == address(0) ||
            _derPool == address(0) ||
            _buybackPool == address(0) ||
            _derBurner == address(0)
        ) revert("addr err");
        // Both would make `balanceOf(derPool)` meaningless: the token reads its own total supply,
        // this contract reads the DER users redeemed in, and either trips `der increased` at once
        if(_derPool == address(this)) revert("derPool err");
        if(_derPool == _derToken) revert("derPool err");
        if(_buybackPool == address(this)) revert("buybackPool err");

        initialized = true;
        gov = msg.sender;
        derToken = _derToken;
        usdt = _usdt;
        gatewayRouter = _gatewayRouter;
        derL2Token = _derL2Token;
        derPool = _derPool;
        buybackPool = _buybackPool;
        derBurner = _derBurner;
        lastSettledDer = DEFAULT_DER_SUPPLY;

        emit Initialized(_derToken, _usdt, _gatewayRouter, _derL2Token, _derPool, _buybackPool, _derBurner);
        emit DerPoolSet(_derPool, DEFAULT_DER_SUPPLY);
    }

    // *******************************************************************************************
    // Operator entry points
    // *******************************************************************************************

    /// @notice Close the running epoch, sweep the redeemed DER out, pull USDT from the buyback
    ///         pool and open the next epoch
    /// @dev The DER figure is derived from the pool balance, not passed in: the gap between the
    ///      stored snapshot and `IERC20(derToken).balanceOf(derPool)` is what was minted during the
    ///      period
    ///
    ///      Before opening, whatever DER users redeemed (`pendingSweepDer`) is bridged to
    ///      `derBurner`. That call consumes `msg.value`, so the caller must attach enough ETH for
    ///      the gateway retryable ticket. When nothing is pending, no ETH is spent and the value
    ///      stays on this contract until `sweepEth` collects it
    /// @param _usdtDeposited USDT to fund this epoch (6 decimals), pulled from `buybackPool`
    function openEpoch(uint256 _usdtDeposited)
        external
        payable
        onlyOperator
        nonReentrant
    {
        epochOpening = true;
        emit EpochOpeningSet(true);

        _openEpoch(_usdtDeposited);

        epochOpening = false;
        emit EpochOpeningSet(false);
    }

    /// @notice Pause or resume redemptions
    /// @dev Does not affect `openEpoch`: pausing redemptions must never block the only route back
    ///      to a working pool
    /// @param _paused True to block redemptions
    function setPaused(bool _paused) external onlyOperator {
        paused = _paused;
        emit PausedSet(_paused);
    }

    // *******************************************************************************************
    // User entry points
    // *******************************************************************************************

    /// @notice Redeem DER for USDT at the current epoch rate
    /// @dev Reverts whole when the request does not fit the remaining quota, size it with
    ///      `previewSwap`
    /// @param _derAmount DER to redeem (18 decimals)
    /// @return usdtOut USDT paid out (6 decimals)
    function swap(uint256 _derAmount)
        external
        canSwap
        nonReentrant
        returns (uint256 usdtOut)
    {
        uint256 epoch = currentEpoch;
        if(epoch == 0) revert("no epoch");

        EpochInfo storage info = epochInfo[epoch];
        if(info.closedAt != 0) revert("epoch closed");
        if(_derAmount == 0) revert("amount err");

        uint256 rate = info.rate;
        usdtOut = _derAmount * rate / RATE_PRECISION;
        if(usdtOut == 0) revert("amount too small");
        if(usdtOut > availableUsdt) revert("insufficient quota");

        info.derSwapped += _derAmount;
        info.usdtSwapped += usdtOut;
        userSwapped[epoch][msg.sender] += _derAmount;
        pendingSweepDer += _derAmount;
        availableUsdt -= usdtOut;

        IERC20(derToken).safeTransferFrom(msg.sender, address(this), _derAmount);
        IERC20(usdt).safeTransfer(msg.sender, usdtOut);

        emit Swapped(epoch, msg.sender, _derAmount, usdtOut, rate);

        if(availableUsdt == 0) {
            _closeEpoch(epoch);
        }
    }

    // *******************************************************************************************
    // Governance
    // *******************************************************************************************

    /// @notice Grant or revoke an operator
    /// @param _operator Address to update
    /// @param _allowed True to allow, false to revoke
    function setOperator(address _operator, bool _allowed) external onlyGov {
        if(_operator == address(0)) revert("operator err");
        isOperator[_operator] = _allowed;
        emit OperatorSet(_operator, _allowed);
    }

    /// @notice Point the pool at a different bridge router
    /// @dev Expects a `UserL3ToL2Router` proxy, not an Arbitrum gateway address
    /// @param _router New router address, must implement `IPoolBridgeRouter`
    function setGatewayRouter(address _router) external onlyGov {
        if(_router == address(0)) revert("addr err");
        gatewayRouter = _router;
        emit GatewayRouterSet(_router);
    }

    /// @notice Point epoch funding at a different USDT source
    /// @dev The new source must approve this contract before the next `openEpoch`
    /// @param _buybackPool Address holding the USDT, must not be this contract
    function setBuybackPool(address _buybackPool) external onlyGov {
        if(_buybackPool == address(0) || _buybackPool == address(this)) revert("addr err");
        buybackPool = _buybackPool;
        emit BuybackPoolSet(_buybackPool);
    }

    /// @notice Point the DER sweep at a different destination
    /// @param _derBurner Recipient on the other chain
    function setDerBurner(address _derBurner) external onlyGov {
        if(_derBurner == address(0)) revert("addr err");
        derBurner = _derBurner;
        emit DerBurnerSet(_derBurner);
    }

    /// @notice Collect ETH held by this contract
    /// @dev ETH arrives three ways: `openEpoch` carries a value for the DER sweep and keeps it
    ///      when nothing is pending, the gateway refunds unused submission cost, and anyone can
    ///      send ETH here directly. This function and `receive` are the only two ways it moves
    /// @param _to Recipient of the balance
    function sweepEth(address _to) external onlyGov nonReentrant {
        if(_to == address(0)) revert("to err");
        uint256 balance = address(this).balance;
        if(balance == 0) revert("no eth");
        (bool ok, ) = _to.call{ value: balance }("");
        if(!ok) revert("eth transfer err");

        emit EthSwept(_to, balance);
    }

    /// @notice Accepts ETH from the gateway refund and from direct transfers
    receive() external payable { }

    /// @notice Rebase `lastSettledDer` onto the pool's current balance
    /// @dev Recovery path for the one case `openEpoch` cannot resolve: a transfer into `derPool`
    ///      raises the balance, and every later `openEpoch` reverts with `der increased`.
    ///
    ///      Realigning leaves whatever was mined since the previous epoch opening unpriced,
    ///      because the two causes cannot be told apart from a balance alone. Only call it when
    ///      the pool is stuck, never during a period that has real mining to account for.
    /// @return newValue The snapshot after the rebase
    function resyncDerSnapshot() external onlyGov returns (uint256 newValue) {
        if(derPool == address(0)) revert("derPool err");

        uint256 oldValue = lastSettledDer;
        newValue = IERC20(derToken).balanceOf(derPool);
        lastSettledDer = newValue;

        emit DerSnapshotResynced(oldValue, newValue);
    }

    /// @notice Transfer governance
    /// @param _gov New governance address
    function setGov(address _gov) external onlyGov {
        if(_gov == address(0)) revert("account err");
        gov = _gov;
        emit GovSet(_gov);
    }

    // *******************************************************************************************
    // Views
    // *******************************************************************************************

    /// @notice Whether `swap` would currently be accepted
    function isSwapEnabled() public view returns (bool) {
        return !paused && !epochOpening && currentEpoch != 0
            && epochInfo[currentEpoch].closedAt == 0;
    }

    /// @notice Both redemption switches, so callers can tell which one is holding
    /// @return _paused Operator switch
    /// @return _epochOpening True while an epoch is being opened
    function getPauseState() external view returns (bool _paused, bool _epochOpening) {
        return (paused, epochOpening);
    }

    /// @notice Snapshot of one epoch
    /// @param _epoch Epoch number, 0 returns a zeroed record
    /// @return The stored `EpochInfo`
    function getEpochInfo(uint256 _epoch) external view returns (EpochInfo memory) {
        return epochInfo[_epoch];
    }

    /// @notice Snapshot of the epoch currently open for redemptions
    /// @return The `EpochInfo` of `currentEpoch`, zeroed before the first `openEpoch`
    function getCurrentEpochInfo() external view returns (EpochInfo memory) {
        return epochInfo[currentEpoch];
    }

    /// @notice Number of epochs opened so far
    /// @return The highest epoch number written
    function getEpochCount() external view returns (uint256) {
        return currentEpoch;
    }

    /// @notice Page through the epoch history
    /// @dev Both bounds are clamped instead of reverting, `_limit` before it is added to `_from` so
    ///      a caller passing `type(uint256).max` cannot overflow the offset arithmetic
    /// @param _from First epoch number to return, 1-based; 0 is treated as 1
    /// @param _limit Maximum number of records to return
    /// @return list Epochs in ascending order, may be shorter than `_limit`
    function getEpochs(uint256 _from, uint256 _limit)
        external
        view
        returns (EpochInfo[] memory list)
    {
        uint256 last = currentEpoch;
        if(_from == 0) _from = 1;
        if(_from > last || _limit == 0) return new EpochInfo[](0);

        uint256 remaining = last - _from + 1;
        if(_limit > remaining) _limit = remaining;

        list = new EpochInfo[](_limit);
        for(uint256 i = 0; i < _limit; i++) {
            list[i] = epochInfo[_from + i];
        }
    }

    /// @notice Quote a redemption against the current epoch
    /// @dev `ok` covers everything `swap` checks, plus a zero-rate and an overflow guard, so a
    ///      caller can branch on one boolean
    /// @param _derAmount DER the caller intends to redeem (18 decimals)
    /// @return usdtOut USDT that would be paid out (6 decimals)
    /// @return ok True when `swap(_derAmount)` would succeed
    function previewSwap(uint256 _derAmount)
        external
        view
        returns (uint256 usdtOut, bool ok)
    {
        if(_derAmount == 0) return (0, false);

        uint256 epoch = currentEpoch;
        if(epoch == 0) return (0, false);

        uint256 rate = epochInfo[epoch].rate;
        if(rate == 0) return (0, false);

        // Guard the multiply instead of letting an oversized probe panic the call
        if(_derAmount > type(uint256).max / rate) return (0, false);

        usdtOut = _derAmount * rate / RATE_PRECISION;
        ok = usdtOut > 0 && usdtOut <= availableUsdt && isSwapEnabled();
    }

    // *******************************************************************************************
    // Internals
    // *******************************************************************************************

    /// @dev Open the next epoch. Every check lives here so `openEpoch` can release
    ///      `epochOpening` unconditionally on the success path
    /// @param _usdtDeposited USDT funding this epoch (6 decimals)
    function _openEpoch(uint256 _usdtDeposited) internal {
        if(derPool == address(0)) revert("derPool err");
        if(_usdtDeposited == 0) revert("usdtDeposited err");

        uint256 _derPoolBefore = lastSettledDer;
        uint256 _derPoolAfter = IERC20(derToken).balanceOf(derPool);
        if(_derPoolAfter > _derPoolBefore) revert("der increased");

        uint256 _derReported = _derPoolBefore - _derPoolAfter;
        if(_derReported == 0) revert("no der mined");

        // Price the epoch before touching the previous one: a rejected epoch should not pay for
        // closing it. The carry comes from `availableUsdt`, which already tracks what is left of
        // the previous epoch and equals the `carryOut` `_closeEpoch` is about to write
        uint256 previous = currentEpoch;
        uint256 _carryIn = previous == 0 ? 0 : availableUsdt;
        uint256 _quota = _carryIn + _usdtDeposited;
        uint256 _rate = _quota * RATE_PRECISION / _derReported;
        if(_rate == 0) revert("rate too small");

        lastSettledDer = _derPoolAfter;
        if(previous != 0) {
            _closeEpoch(previous);
        }

        // Every cheap check first, so a doomed call fails before paying for the gateway round trip
        if(IERC20(usdt).balanceOf(buybackPool) < _usdtDeposited) revert("buyback balance err");
        if(IERC20(usdt).allowance(buybackPool, address(this)) < _usdtDeposited) {
            revert("buyback allowance err");
        }

        uint256 _pendingDer = pendingSweepDer;
        if(_pendingDer != 0) {
            // The ledger decides the amount, never the balance: only DER that users redeemed in
            // may leave, so a surplus stays here untouched. A balance below the ledger means DER
            // left without going through `swap`, which must not be papered over
            if(IERC20(derToken).balanceOf(address(this)) < _pendingDer) revert("der balance err");
            _bridgeDer(derBurner, _pendingDer);
        }
        pendingSweepDer = 0;

        IERC20(usdt).safeTransferFrom(buybackPool, address(this), _usdtDeposited);

        currentEpoch = previous + 1;
        availableUsdt = _quota;

        EpochInfo memory info = EpochInfo({
            epoch: currentEpoch,
            derReported: _derReported,
            usdtDeposited: _usdtDeposited,
            carryIn: _carryIn,
            quota: _quota,
            rate: _rate,
            derSwapped: 0,
            usdtSwapped: 0,
            carryOut: 0,
            startedAt: block.timestamp,
            closedAt: 0,
            derPoolBefore: _derPoolBefore,
            derPoolAfter: _derPoolAfter
        });
        epochInfo[currentEpoch] = info;

        emit DerSettled(currentEpoch, _derPoolBefore, _derPoolAfter, _derReported);
        emit EpochOpened(currentEpoch, info);
    }

    /// @dev Close the running epoch and freeze what is left of its quota for the next one
    /// @param _epoch Epoch to close, must be `currentEpoch`; already closed epochs are left untouched
    function _closeEpoch(uint256 _epoch) internal {
        // `carryOut` is copied from the global cursor, so a wrong epoch would write this epoch's
        // balance into a historical record and mark it closed at the wrong time
        if(_epoch != currentEpoch) revert("epoch err");

        EpochInfo storage info = epochInfo[_epoch];
        if(info.closedAt != 0) return;

        info.closedAt = block.timestamp;
        // `availableUsdt` is the single source of the remaining quota: `swap` and `_openEpoch`
        // both keep it in step with `quota - usdtSwapped`, so the record copies from it instead of
        // recomputing the same figure from two fields
        info.carryOut = availableUsdt;

        emit EpochClosed(_epoch, info.carryOut);
    }

    /// @dev Approve and hand the DER to the router, which is the only contract the gateway accepts
    /// @param _to Recipient on the destination chain
    /// @param _amount DER amount to bridge (18 decimals)
    function _bridgeDer(address _to, uint256 _amount) internal returns (bytes memory) {
        if(derToken == address(0) || derL2Token == address(0)) revert("not initialized");
        if(gatewayRouter == address(0)) revert("gateway err");
        if(_to == address(0)) revert("to err");
        if(_amount == 0) revert("amount err");
        if(IERC20(derToken).balanceOf(address(this)) < _amount) revert("balance err");

        // Reset first: some ERC20 implementations only allow a non-zero allowance to be changed
        // through zero
        IERC20(derToken).safeApprove(gatewayRouter, 0);
        IERC20(derToken).safeApprove(gatewayRouter, _amount);

        bytes memory ret = IPoolBridgeRouter(gatewayRouter).outboundTransferForPool{
            value: msg.value
        }(derToken, derL2Token, _to, _amount);

        emit DerBridged(msg.sender, _to, _amount, derL2Token);

        return ret;
    }
}
