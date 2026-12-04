// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../upgradeability/Synchron.sol";
import "../libraries/utils/ReentrancyGuard.sol";
import "./interfaces/IPoolBridgeRouter.sol";
import "../Pendant/interfaces/ITradingMining.sol";

/// @title DerSwapPool
/// @notice DER / USDT redemption pool priced by a single rolling rate
///
/// @dev Operators call `updateSwapRate` to inject USDT and reprice the pool. The DER figure is
///      never passed in: it is the gap between two readings of `ITradingMining.totalMintedDer()`,
///      so whatever was mined since the last call is priced exactly once. The formula is
///
///          quota   = availableUsdt + usdtDeposited
///          rate    = quota * 1e18 / derAmount
///          usdtOut = derIn * rate / 1e18
///
///      Unspent quota carries over on its own. `availableUsdt` is only ever reduced by `swap`,
///      so the next update starts from whatever is left plus the new deposit.
///
///      An update with no new mining does not reprice: `updateSwapRate` emits `SwapRateSkipped`
///      and leaves `rate`, `availableUsdt` and `lastMintedDer` untouched. An update funded with
///      no new USDT still reprices against the carried quota, so `rate` only rounds to zero when
///      there is no carry left to pay with either.
///
///      A zero rate is a legal state where nothing can be paid, and it ignores `_partial`: the
///      whole request is taken into `pendingSweepDer` and leaves on the next bridge, which
///      destroys that DER on purpose. `previewSwap` reports `(0, derIn, false)` for it, so
///      `ok = false` never means "harmless" and never means "would revert" on its own
///
///      DER taken in by `swap` accumulates in `pendingSweepDer` and is bridged to `derBurner`
///      during the next `updateSwapRate`. That transfer is wrapped in try/catch: a failing bridge
///      emits `SweepFailed`, leaves the ledger untouched, and never stops the update. `sweepDer`
///      exposes the same transfer as a standalone call.
contract DerSwapPool is Synchron, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Fixed-point scale of `rate`
    /// @dev The rate is expressed as "USDT base units per 1e18 DER", so USDT (6 decimals) and DER
    ///      (18 decimals) multiply through without an intermediate normalisation
    uint256 public constant RATE_PRECISION = 1e18;

    /// @notice Whether `initialize` has been called
    bool public initialized;

    /// @notice Governance, may reconfigure every address and collect stranded ETH
    address public gov;

    /// @notice DER users pay in (18 decimals)
    address public derToken;

    /// @notice USDT users receive (6 decimals)
    address public usdt;

    /// @notice DER representation on the destination chain
    address public derL2Token;

    /// @notice Bridge router, the only contract the gateway accepts calls from
    /// @dev Despite the name this is a `UserL3ToL2Router` proxy, never an Arbitrum gateway
    address public router;

    /// @notice USDT source for every `updateSwapRate`
    /// @dev Whatever it holds is used, capped by the requested amount. It must approve this
    ///      contract, otherwise the pull reverts inside the token
    address public buybackPool;

    /// @notice Recipient of the redeemed DER on the destination chain
    address public derBurner;

    /// @notice Emission source whose cumulative counter prices each update
    address public tradingMining;

    /// @notice USDT base units per 1e18 DER
    /// @dev 0 before the first `updateSwapRate`, and a zero value can also be set on purpose:
    ///      redemption then pays nothing, which burns the DER of anyone who calls `swap`
    uint256 public rate;

    /// @notice USDT still redeemable, including everything carried over from earlier updates
    uint256 public availableUsdt;

    /// @notice `totalMintedDer` baseline the next update measures against
    /// @dev Starts at 0, so the first `updateSwapRate` prices everything mined since the counter
    ///      was deployed
    uint256 public lastMintedDer;

    /// @notice DER users redeemed that has not been swept yet
    /// @dev Counts only what `swap` took in, never a transfer sent here directly. Both the
    ///      automatic sweep and `sweepDer` move exactly this amount, so anything sent to the
    ///      contract on its own stays behind
    uint256 public pendingSweepDer;

    /// @notice Operator controlled switch. While true no redemption is accepted
    /// @dev Does not affect `updateSwapRate` or `sweepDer`: pausing redemptions must never block
    ///      the only route back to a working pool
    bool public paused;

    /// @notice Operators allowed to call `updateSwapRate` and `setPaused`
    mapping(address => bool) public isOperator;

    /// @notice Cumulative DER each account has redeemed
    mapping(address => uint256) public userSwapped;

    error NoPermission();
    error OperatorErr();
    error HasInitialized();
    error AddrErr();
    error BuybackPoolErr();
    error DerBurnerErr();
    error UsdtDepositedErr();
    error NothingToSweep();
    error DerBalanceErr();
    error SwapDisabled();
    error AmountErr();
    error AmountTooSmall();
    error InsufficientQuota();
    error ToErr();
    error NoEth();
    error EthTransferErr();
    error AccountErr();

    /// @notice Emitted once from `initialize`, carrying the full wiring in one record
    event Initialized(
        address derToken,
        address usdt,
        address router,
        address derL2Token,
        address buybackPool,
        address derBurner,
        address tradingMining
    );
    event GovSet(address gov);
    event OperatorSet(address indexed operator, bool allowed);
    event PausedSet(bool paused);

    /// @notice Records a new bridge router, always a `UserL3ToL2Router` proxy
    /// @param router Address of the router the pool now bridges through
    event RouterSet(address router);

    /// @notice Records the USDT funding source used by `updateSwapRate`
    /// @dev Only emitted from the setter, the initial value travels inside `Initialized`
    /// @param buybackPool Address the USDT is pulled from
    event BuybackPoolSet(address buybackPool);

    /// @notice Records where the redeemed DER is bridged to
    /// @dev Only emitted from the setter, the initial value travels inside `Initialized`
    /// @param derBurner Destination address on the other chain
    event DerBurnerSet(address derBurner);

    /// @notice Emitted whenever the rate is updated
    /// @param derAmount DER mined since the previous update, the figure the rate came from
    /// @param usdtDeposited USDT actually pulled from `buybackPool`, capped by what it held
    /// @param quota Total redeemable USDT after the pull, including the carried amount
    /// @param rate New redemption rate, scaled by `RATE_PRECISION`
    event SwapRateUpdated(uint256 derAmount, uint256 usdtDeposited, uint256 quota, uint256 rate);

    /// @notice Emitted when nothing was mined since the previous update, the rate is left alone
    event SwapRateSkipped();

    /// @notice Emitted on every redemption
    /// @param user Account that paid the DER
    /// @param derIn DER actually taken, which is less than requested when the quota ran short
    /// @param usdtOut USDT paid out (6 decimals), 0 when the rate is 0
    /// @param rate Rate the swap was priced at
    event Swapped(address indexed user, uint256 derIn, uint256 usdtOut, uint256 rate);

    /// @notice Emitted when the pending DER actually left the contract
    /// @param to Destination on the other chain, always `derBurner`
    /// @param amount DER bridged (18 decimals)
    event DerSwept(address indexed to, uint256 amount);

    /// @notice Emitted when the automatic sweep could not run, the update still goes through
    /// @param amount DER that stayed on this contract, `pendingSweepDer` is unchanged
    event SweepFailed(uint256 amount);

    /// @notice Records a manual rebase of `lastMintedDer`, see `resyncMinted`
    /// @param oldValue Baseline before the rebase
    /// @param newValue Baseline after the rebase
    event MintedResynced(uint256 oldValue, uint256 newValue);

    /// @notice Records an ETH withdrawal, see `sweepEth`
    /// @param to Recipient of the balance
    /// @param amount ETH transferred
    event EthSwept(address indexed to, uint256 amount);

    /// @dev Marks the implementation contract as initialised so it can never be taken over. The
    ///      proxy keeps its own storage, where `initialized` stays false until `initialize` runs
    constructor() {
        initialized = true;
    }

    modifier onlyGov() {
        if (msg.sender != gov) revert NoPermission();
        _;
    }

    modifier onlyOperator() {
        if (!isOperator[msg.sender]) revert OperatorErr();
        _;
    }

    /// @notice One time initialiser, callable through the proxy only
    /// @dev `lastMintedDer` is deliberately left at 0: anchoring it here would make the first
    ///      `updateSwapRate` see no new mining and skip pricing with `SwapRateSkipped`
    /// @param _derToken DER token on this chain
    /// @param _usdt USDT token on this chain
    /// @param _router Router that bridges the swept DER, see `IPoolBridgeRouter`
    /// @param _derL2Token DER representation on the destination chain
    /// @param _buybackPool USDT funding source, must not be this contract
    /// @param _derBurner Recipient of the redeemed DER, must not be this contract
    /// @param _tradingMining Emission source, read for its cumulative counter
    function initialize(
        address _derToken,
        address _usdt,
        address _router,
        address _derL2Token,
        address _buybackPool,
        address _derBurner,
        address _tradingMining
    ) external {
        if (initialized) revert HasInitialized();
        if (
            _derToken == address(0) ||
            _usdt == address(0) ||
            _router == address(0) ||
            _derL2Token == address(0) ||
            _buybackPool == address(0) ||
            _derBurner == address(0) ||
            _tradingMining == address(0)
        ) revert AddrErr();
        if (_buybackPool == address(this)) revert BuybackPoolErr();
        if (_derBurner == address(this)) revert DerBurnerErr();

        initialized = true;
        gov = msg.sender;
        derToken = _derToken;
        usdt = _usdt;
        router = _router;
        derL2Token = _derL2Token;
        buybackPool = _buybackPool;
        derBurner = _derBurner;
        tradingMining = _tradingMining;

        emit Initialized(
            _derToken, _usdt, _router, _derL2Token,
            _buybackPool, _derBurner, _tradingMining
        );
    }

    /// @notice Reprice the pool, sweep the backlog and pull USDT from the buyback pool
    /// @dev The pull is capped by what `buybackPool` actually holds: asking for more than it has
    ///      prices the update against the smaller figure instead of reverting. An update funded
    ///      with no new USDT still reprices against the carried quota, so the rate only rounds to
    ///      zero when nothing is left to pay with
    ///
    ///      An update with no new mining does not reprice at all: `SwapRateSkipped` is emitted and
    ///      `rate`, `availableUsdt` and `lastMintedDer` are all left untouched
    ///
    ///      `msg.value` is the bridge fee. It is consumed only when there is DER to sweep; with
    ///      an empty backlog the attached ETH stays here until `sweepEth` collects it
    /// @param _usdtDeposited USDT to add to the quota (6 decimals), capped by the pool balance
    function updateSwapRate(uint256 _usdtDeposited)
        external
        payable
        onlyOperator
        nonReentrant
    {
        if (_usdtDeposited == 0) revert UsdtDepositedErr();

        uint256 minted = ITradingMining(tradingMining).totalMintedDer();
        if (minted <= lastMintedDer) {
            _trySweep();
            emit SwapRateSkipped();
            return;
        }
        uint256 derAmount = minted - lastMintedDer;

        uint256 held = IERC20(usdt).balanceOf(buybackPool);
        uint256 deposit = _usdtDeposited > held ? held : _usdtDeposited;

        uint256 quota = availableUsdt + deposit;

        // A zero deposit only matters when there is no carry either: the rate then rounds to zero
        // because the quota is empty, not because the deposit was refused
        uint256 newRate = quota * RATE_PRECISION / derAmount;

        lastMintedDer = minted;
        rate = newRate;
        availableUsdt = quota;

        if (deposit != 0) {
            IERC20(usdt).safeTransferFrom(buybackPool, address(this), deposit);
        }

        _trySweep();

        emit SwapRateUpdated(derAmount, deposit, quota, newRate);
    }

    /// @notice Redeem DER for USDT at the current rate
    /// @dev `_partial` picks between the two fill modes. True fills as much as the quota allows
    ///      and only pulls the DER that payout covers, leaving the rest with the caller. False
    ///      requires the whole request to fit and reverts with `InsufficientQuota` otherwise
    ///
    ///      A zero rate is the exception and ignores `_partial`: nothing can be paid, so the whole
    ///      request is taken and added to `pendingSweepDer`, which only leaves for the destination
    ///      chain on the next `updateSwapRate` or `sweepDer`. Both modes destroy that DER, which
    ///      is intentional; `previewSwap` reports the same figure for either mode
    /// @param _derAmount DER the caller is willing to redeem (18 decimals)
    /// @param _partial True to accept a smaller fill, false to require the full amount
    /// @return usdtOut USDT paid out (6 decimals)
    function swap(uint256 _derAmount, bool _partial)
        external
        nonReentrant
        returns (uint256 usdtOut)
    {
        if (paused) revert SwapDisabled();
        if (_derAmount == 0) revert AmountErr();

        uint256 currentRate = rate;
        uint256 quota = availableUsdt;

        uint256 derCost;
        bool filled;
        (usdtOut, derCost, filled) = _quote(_derAmount, currentRate, quota, _partial);

        if (!filled) revert InsufficientQuota();
        if (derCost == 0) revert AmountTooSmall();

        availableUsdt = quota - usdtOut;
        pendingSweepDer += derCost;
        userSwapped[msg.sender] += derCost;

        IERC20(derToken).safeTransferFrom(msg.sender, address(this), derCost);
        if (usdtOut != 0) {
            IERC20(usdt).safeTransfer(msg.sender, usdtOut);
        }

        emit Swapped(msg.sender, derCost, usdtOut, currentRate);
    }

    /// @notice Bridge the backlog without repricing
    /// @dev Callable by governance or any operator, since clearing the backlog should not require
    ///      the same permission as repricing
    ///
    ///      Unlike the sweep inside `updateSwapRate`, this path does not swallow a failure: a
    ///      router revert is bubbled up as is, and a balance below `pendingSweepDer` reverts with
    ///      `DerBalanceErr`. Either way `pendingSweepDer` stays untouched, so the caller sees the
    ///      real reason instead of a quiet `SweepFailed`. `msg.value` must cover the gateway
    ///      retryable ticket
    function sweepDer() external payable nonReentrant {
        if (msg.sender != gov && !isOperator[msg.sender]) revert NoPermission();

        uint256 amount = pendingSweepDer;
        if (amount == 0) revert NothingToSweep();

        _sweep(amount, true);
    }

    /// @notice Pause or resume redemptions
    /// @param _paused True to block redemptions
    function setPaused(bool _paused) external onlyOperator {
        paused = _paused;
        emit PausedSet(_paused);
    }

    /// @notice Grant or revoke an operator
    /// @param _operator Address to update
    /// @param _allowed True to allow, false to revoke
    function setOperator(address _operator, bool _allowed) external onlyGov {
        if (_operator == address(0)) revert OperatorErr();
        isOperator[_operator] = _allowed;
        emit OperatorSet(_operator, _allowed);
    }

    /// @notice Point the pool at a different bridge router
    /// @param _router New router address, must implement `IPoolBridgeRouter`
    function setRouter(address _router) external onlyGov {
        if (_router == address(0)) revert AddrErr();
        router = _router;
        emit RouterSet(_router);
    }

    /// @notice Point the USDT source at a different address
    /// @dev The new source must approve this contract before the next `updateSwapRate`
    /// @param _buybackPool Address holding the USDT, must not be this contract
    function setBuybackPool(address _buybackPool) external onlyGov {
        if (_buybackPool == address(0) || _buybackPool == address(this)) revert AddrErr();
        buybackPool = _buybackPool;
        emit BuybackPoolSet(_buybackPool);
    }

    /// @notice Point the DER sweep at a different destination
    /// @param _derBurner Recipient on the other chain, must not be this contract
    function setDerBurner(address _derBurner) external onlyGov {
        if (_derBurner == address(0) || _derBurner == address(this)) revert AddrErr();
        derBurner = _derBurner;
        emit DerBurnerSet(_derBurner);
    }

    /// @notice Rebase `lastMintedDer` onto the current counter reading
    /// @dev Recovery path only. Advancing the baseline leaves everything mined since the previous
    ///      update unpriced, because the counter alone cannot tell "not yet sold" from "should be
    ///      skipped"
    /// @return The baseline after the rebase
    function resyncMinted() external onlyGov returns (uint256) {
        uint256 current = ITradingMining(tradingMining).totalMintedDer();
        uint256 old = lastMintedDer;
        lastMintedDer = current;

        emit MintedResynced(old, current);

        return current;
    }

    /// @notice Collect ETH held by this contract
    /// @param _to Recipient of the balance
    function sweepEth(address _to) external onlyGov nonReentrant {
        if (_to == address(0)) revert ToErr();
        uint256 balance = address(this).balance;
        if (balance == 0) revert NoEth();

        (bool ok, ) = _to.call{ value: balance }("");
        if (!ok) revert EthTransferErr();

        emit EthSwept(_to, balance);
    }

    /// @notice Transfer governance
    /// @param _gov New governance address
    function setGov(address _gov) external onlyGov {
        if (_gov == address(0)) revert AccountErr();
        gov = _gov;
        emit GovSet(_gov);
    }

    /// @notice Accepts ETH from the gateway refund and from direct transfers
    receive() external payable { }

    /// @notice Whether `swap` would currently pay something out
    /// @dev Coarse: a quota too small to buy one unit still reads true. A zero rate reads false
    function isSwapEnabled() external view returns (bool) {
        return !paused && rate > 0 && availableUsdt > 0;
    }

    /// @notice Quote a redemption against the current rate
    /// @dev `derCost` can be below `_derAmount` when the quota runs short. With `_partial` false,
    ///      `ok` is false whenever the full request does not fit. At a zero rate nothing is paid
    ///      and the whole request would be taken in either mode, so `derCost` mirrors `swap` and
    ///      reports `_derAmount` there
    /// @param _derAmount DER the caller is willing to redeem (18 decimals)
    /// @param _partial True to accept a smaller fill, false to require the full amount
    /// @return usdtOut USDT that would be paid out (6 decimals)
    /// @return derCost DER that would actually be taken (18 decimals)
    /// @return ok True only when `swap` with the same `_partial` would pay something out. False
    ///         means "no USDT in return", NOT "safe to call": at a zero rate `swap` still
    ///         succeeds, takes the whole request and pays 0, which destroys the caller's DER.
    ///         False also covers paused, a quote too small to pay one unit, and `_partial` false
    ///         with a quota that cannot cover the request
    function previewSwap(uint256 _derAmount, bool _partial)
        external
        view
        returns (uint256 usdtOut, uint256 derCost, bool ok)
    {
        if (_derAmount == 0 || paused) return (0, 0, false);

        uint256 currentRate = rate;
        if (currentRate != 0 && _derAmount > type(uint256).max / currentRate) {
            return (0, 0, false);
        }

        bool filled;
        (usdtOut, derCost, filled) = _quote(_derAmount, currentRate, availableUsdt, _partial);

        ok = filled && usdtOut > 0 && derCost > 0;
    }

    /// @dev Quote shared by `swap` and `previewSwap`, so both price a request the same way
    /// @param _derAmount DER the caller is willing to redeem (18 decimals)
    /// @param _currentRate `rate` read by the caller
    /// @param _availableUsdt `availableUsdt` read by the caller
    /// @param _partial True to accept a smaller fill, false to require the full amount
    /// @return usdtOut USDT that would be paid out (6 decimals)
    /// @return derCost DER that would actually be taken (18 decimals)
    /// @return filled False only when `_partial` is false and the quota cannot cover the request
    function _quote(
        uint256 _derAmount,
        uint256 _currentRate,
        uint256 _availableUsdt,
        bool _partial
    ) internal pure returns (uint256 usdtOut, uint256 derCost, bool filled) {
        // A zero rate pays nothing and takes everything, in either fill mode
        if (_currentRate == 0) return (0, _derAmount, true);

        uint256 wanted = _derAmount * _currentRate / RATE_PRECISION;
        usdtOut = wanted > _availableUsdt ? _availableUsdt : wanted;
        derCost = usdtOut == 0 ? 0 : usdtOut * RATE_PRECISION / _currentRate;

        filled = _partial || usdtOut == wanted;
    }

    /// @dev Sweep the backlog without letting a failing bridge stop the caller
    function _trySweep() internal {
        uint256 amount = pendingSweepDer;
        if (amount == 0) return;

        _sweep(amount, false);
    }

    /// @dev Bridge the backlog through the router, shared by `sweepDer` and `_trySweep`
    /// @param _amount DER to bridge (18 decimals)
    /// @param _strict True to bubble failures up as reverts, false to report and continue
    function _sweep(uint256 _amount, bool _strict) internal {
        // A balance below the ledger means DER left this contract without going through `swap`,
        // so there is nothing to bridge. The caller decides how that surfaces
        if (IERC20(derToken).balanceOf(address(this)) < _amount) {
            if (_strict) revert DerBalanceErr();
            emit SweepFailed(_amount);
            return;
        }

        // Outside the try below: a token that rejects the approval still reverts the caller,
        // only the gateway round trip is allowed to fail quietly. `forceApprove` handles tokens
        // that reject a non-zero to non-zero change on its own
        IERC20(derToken).forceApprove(router, _amount);

        try IPoolBridgeRouter(router).outboundTransferForPool{ value: msg.value }(
            derToken, derL2Token, derBurner, _amount
        ) {
            pendingSweepDer = 0;
            emit DerSwept(derBurner, _amount);
        } catch (bytes memory reason) {
            if (_strict) {
                // The caller asked for the real reason, so bubble the router's own revert up
                assembly {
                    revert(add(reason, 32), mload(reason))
                }
            }
            emit SweepFailed(_amount);
        }
    }
}
