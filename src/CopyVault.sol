// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "./interfaces/IERC20.sol";
import {IDEXRouter} from "./interfaces/IDEXRouter.sol";

interface IBurnable {
    function burn(uint256 amount) external;
}

/// @title CopyVault — Copula's copy-trading treasury
/// @notice One deposit, and the treasury copies a transparent, ranked set of top Hyperliquid
///         traders/vaults (the allocation committed in the TraderRegistry). A keeper mirrors the
///         allocation on Hyperliquid, deploying capital to the bridge and settling realized PnL back
///         on-chain. Depositors hold shares priced at NAV. Two revenue streams feed a
///         **buy-back-and-burn** of $COPULA:
///           1. a performance fee on the treasury's realized profit, and
///           2. protocol fees routed in via {fundBuyback} (the "fee wallet").
///         When buyback runs, the collateral is swapped to $COPULA and burned — supply falls as the
///         strategy and the protocol earn.
///
/// Accounting is realized-only: NAV = idle collateral + capital currently deployed (keeper-tracked).
/// Profit/loss is recognized when the keeper {settle}s a returned batch, so there is no mark-to-market
/// to game. The keeper/bridge trust boundary is explicit and every capital flow is an on-chain event.
contract CopyVault {
    // --- share token (ERC20) ---
    string public constant name = "Copula Copy Vault";
    string public constant symbol = "cvCOPULA";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    // --- config ---
    IERC20 public immutable collateral; // deposit/redeem asset (e.g. USDC / HYPE)
    IBurnable public immutable copula; // $COPULA (burned on buyback)
    IDEXRouter public router; // swaps buyback collateral -> $COPULA
    address public owner;
    address public keeper; // mirrors the allocation, deploys/settles capital
    address public bridge; // where capital is sent to trade on Hyperliquid
    uint16 public perfFeeBps; // performance fee on realized profit -> buyback

    uint256 public constant MIN_LIQUIDITY = 1e3;

    // --- accounting ---
    uint256 public deployedCapital; // collateral currently on the bridge / in positions
    uint256 public buybackPot; // collateral earmarked for buy-back-and-burn
    uint256 public totalProfitRealized;
    uint256 public totalBuybackBurned;

    // redemption queue
    mapping(address => uint256) public pendingWithdrawal;
    uint256 public totalPending;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event Deposit(address indexed user, uint256 assets, uint256 shares);
    event RedeemRequested(address indexed user, uint256 shares, uint256 assets);
    event Claimed(address indexed user, uint256 assets);
    event CapitalDeployed(uint256 amount);
    event Settled(uint256 principal, int256 pnl, uint256 returned, uint256 perfFee);
    event BuybackFunded(uint256 amount);
    event BuybackAndBurn(uint256 collateralIn, uint256 copulaBurned);
    event KeeperSet(address indexed keeper);
    event BridgeSet(address indexed bridge);
    event RouterSet(address indexed router);
    event PerfFeeSet(uint16 bps);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotOwner();
    error NotKeeper();
    error ZeroAddress();
    error ZeroAmount();
    error InsufficientBalance();
    error InsufficientAllowance();
    error NothingPending();
    error NoLiquidity();
    error TooMuchPrincipal();
    error NothingToBuyback();
    error TransferFailed();
    error BadFee();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyKeeper() {
        if (msg.sender != keeper) revert NotKeeper();
        _;
    }

    constructor(
        address collateral_,
        address copula_,
        address router_,
        address owner_,
        address keeper_,
        address bridge_,
        uint16 perfFeeBps_
    ) {
        if (collateral_ == address(0) || copula_ == address(0) || owner_ == address(0) || keeper_ == address(0)) {
            revert ZeroAddress();
        }
        if (perfFeeBps_ > 3000) revert BadFee(); // cap perf fee at 30%
        collateral = IERC20(collateral_);
        copula = IBurnable(copula_);
        router = IDEXRouter(router_);
        owner = owner_;
        keeper = keeper_;
        bridge = bridge_;
        perfFeeBps = perfFeeBps_;
        emit OwnershipTransferred(address(0), owner_);
    }

    // --------------------------------------------------------------- NAV

    /// @notice Treasury value backing shares = idle collateral + capital out trading.
    function totalAssets() public view returns (uint256) {
        uint256 bal = collateral.balanceOf(address(this));
        uint256 reserved = totalPending + buybackPot;
        uint256 idle = bal > reserved ? bal - reserved : 0;
        return idle + deployedCapital;
    }

    function pricePerShare() public view returns (uint256) {
        if (totalSupply == 0) return 1e18;
        return (totalAssets() * 1e18) / totalSupply;
    }

    /// @notice Idle collateral free to deploy (not earmarked for claims or buyback).
    function availableLiquidity() public view returns (uint256) {
        uint256 bal = collateral.balanceOf(address(this));
        uint256 reserved = totalPending + buybackPot;
        return bal > reserved ? bal - reserved : 0;
    }

    // --------------------------------------------------------------- deposit / redeem

    function deposit(uint256 assets, address to) external returns (uint256 shares) {
        if (assets == 0) revert ZeroAmount();
        uint256 ta = totalAssets();
        shares = totalSupply == 0 ? assets : (assets * totalSupply) / ta;
        if (shares == 0) revert ZeroAmount();
        if (!collateral.transferFrom(msg.sender, address(this), assets)) revert TransferFailed();
        if (totalSupply == 0) {
            if (shares <= MIN_LIQUIDITY) revert ZeroAmount();
            _mint(address(0xdEaD), MIN_LIQUIDITY);
            shares -= MIN_LIQUIDITY;
        }
        _mint(to, shares);
        emit Deposit(to, assets, shares);
    }

    function redeem(uint256 shares, address to) external returns (uint256 assets) {
        if (shares == 0) revert ZeroAmount();
        uint256 b = balanceOf[msg.sender];
        if (b < shares) revert InsufficientBalance();
        assets = (shares * totalAssets()) / totalSupply;
        _burn(msg.sender, shares);
        pendingWithdrawal[to] += assets;
        totalPending += assets;
        emit RedeemRequested(to, shares, assets);
    }

    function claim() external returns (uint256 paid) {
        uint256 owed = pendingWithdrawal[msg.sender];
        if (owed == 0) revert NothingPending();
        uint256 bal = collateral.balanceOf(address(this));
        paid = owed <= bal ? owed : bal;
        if (paid == 0) revert NoLiquidity();
        pendingWithdrawal[msg.sender] = owed - paid;
        totalPending -= paid;
        if (!collateral.transfer(msg.sender, paid)) revert TransferFailed();
        emit Claimed(msg.sender, paid);
    }

    // --------------------------------------------------------------- keeper (copy-trade)

    /// @notice Deploy idle capital to the bridge to mirror the committed allocation on Hyperliquid.
    function deployCapital(uint256 amount) external onlyKeeper {
        if (bridge == address(0)) revert ZeroAddress();
        if (amount > availableLiquidity()) revert NoLiquidity();
        deployedCapital += amount;
        if (!collateral.transfer(bridge, amount)) revert TransferFailed();
        emit CapitalDeployed(amount);
    }

    /// @notice Settle a returned batch: `principal` leaves the deployed book, and `pnl` (signed) is
    ///         its realized result. On profit, a performance fee is earmarked for buyback; the rest
    ///         raises NAV for depositors. `from` (the bridge) must have approved the returned amount.
    function settle(uint256 principal, int256 pnl, address from) external onlyKeeper {
        if (principal > deployedCapital) revert TooMuchPrincipal();
        deployedCapital -= principal;

        uint256 back;
        uint256 perfFee;
        if (pnl >= 0) {
            uint256 profit = uint256(pnl);
            back = principal + profit;
            perfFee = (profit * perfFeeBps) / 10_000;
            buybackPot += perfFee;
            totalProfitRealized += profit;
        } else {
            uint256 loss = uint256(-pnl);
            back = loss >= principal ? 0 : principal - loss;
        }
        if (back != 0) {
            if (!collateral.transferFrom(from, address(this), back)) revert TransferFailed();
        }
        emit Settled(principal, pnl, back, perfFee);
    }

    // --------------------------------------------------------------- buyback & burn

    /// @notice Route protocol fees (the "fee wallet") into the buyback pot. Anyone may fund.
    function fundBuyback(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        if (!collateral.transferFrom(msg.sender, address(this), amount)) revert TransferFailed();
        buybackPot += amount;
        emit BuybackFunded(amount);
    }

    /// @notice Swap the whole buyback pot to $COPULA and burn it.
    function buybackAndBurn(uint256 minCopulaOut) external onlyKeeper returns (uint256 burned) {
        uint256 amount = buybackPot;
        if (amount == 0) revert NothingToBuyback();
        buybackPot = 0;
        collateral.approve(address(router), amount);
        burned = router.swapExactIn(address(collateral), address(copula), amount, minCopulaOut, address(this));
        copula.burn(burned);
        totalBuybackBurned += burned;
        emit BuybackAndBurn(amount, burned);
    }

    // --------------------------------------------------------------- admin

    function setKeeper(address k) external onlyOwner {
        if (k == address(0)) revert ZeroAddress();
        keeper = k;
        emit KeeperSet(k);
    }

    function setBridge(address b) external onlyOwner {
        bridge = b;
        emit BridgeSet(b);
    }

    function setRouter(address r) external onlyOwner {
        if (r == address(0)) revert ZeroAddress();
        router = IDEXRouter(r);
        emit RouterSet(r);
    }

    function setPerfFee(uint16 bps) external onlyOwner {
        if (bps > 3000) revert BadFee();
        perfFeeBps = bps;
        emit PerfFeeSet(bps);
    }

    function transferOwnership(address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, to);
        owner = to;
    }

    // --------------------------------------------------------------- ERC20 core

    function transfer(address to, uint256 value) external returns (bool) {
        _transfer(msg.sender, to, value);
        return true;
    }

    function approve(address spender, uint256 value) external returns (bool) {
        allowance[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) {
            if (a < value) revert InsufficientAllowance();
            unchecked {
                allowance[from][msg.sender] = a - value;
            }
        }
        _transfer(from, to, value);
        return true;
    }

    function _transfer(address from, address to, uint256 value) internal {
        if (to == address(0)) revert ZeroAddress();
        uint256 b = balanceOf[from];
        if (b < value) revert InsufficientBalance();
        unchecked {
            balanceOf[from] = b - value;
            balanceOf[to] += value;
        }
        emit Transfer(from, to, value);
    }

    function _mint(address to, uint256 value) internal {
        totalSupply += value;
        unchecked {
            balanceOf[to] += value;
        }
        emit Transfer(address(0), to, value);
    }

    function _burn(address from, uint256 value) internal {
        unchecked {
            balanceOf[from] -= value; // caller checked
            totalSupply -= value;
        }
        emit Transfer(from, address(0), value);
    }
}
