// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {CopulaToken} from "../src/CopulaToken.sol";
import {TraderRegistry} from "../src/TraderRegistry.sol";
import {CopyVault} from "../src/CopyVault.sol";
import {IDEXRouter} from "../src/interfaces/IDEXRouter.sol";

contract MockERC20 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        uint256 al = allowance[f][msg.sender];
        if (al != type(uint256).max) allowance[f][msg.sender] = al - a;
        balanceOf[f] -= a;
        balanceOf[to] += a;
        return true;
    }
}

contract MockRouter is IDEXRouter {
    address public copula;
    uint256 public rate = 1e18; // COPULA per collateral unit (1:1)

    constructor(address copula_) {
        copula = copula_;
    }

    function swapExactIn(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address to)
        external
        returns (uint256 out)
    {
        // pull collateral from the vault
        (bool ok,) = tokenIn.call(abi.encodeWithSelector(0x23b872dd, msg.sender, address(this), amountIn));
        require(ok, "pull");
        out = (amountIn * rate) / 1e18;
        require(out >= minOut, "slippage");
        // send COPULA out
        (bool ok2,) = tokenOut.call(abi.encodeWithSelector(0xa9059cbb, to, out));
        require(ok2, "send");
    }
}

contract CopulaTest is Test {
    MockERC20 usd;
    CopulaToken copula;
    MockRouter router;
    CopyVault vault;
    TraderRegistry registry;

    address owner = address(this);
    address keeper = address(0x2);
    address scorer = address(0x5);
    address bridge = address(0x3);
    address alice = address(0xA1);
    address bob = address(0xB0B);

    function setUp() public {
        usd = new MockERC20();
        copula = new CopulaToken(address(this));
        router = new MockRouter(address(copula));
        vault = new CopyVault(address(usd), address(copula), address(router), owner, keeper, bridge, 2000); // 20% perf
        registry = new TraderRegistry(address(this), scorer);

        copula.mint(address(router), 1_000_000e18); // router inventory for buybacks
        usd.mint(alice, 100_000e18);
        usd.mint(bob, 100_000e18);
        usd.mint(bridge, 1_000_000e18); // bridge can return principal + trading profit

        vm.prank(bridge);
        usd.approve(address(vault), type(uint256).max);
    }

    // --------------------------------------------------------- vault

    function _deposit(address who, uint256 amt) internal returns (uint256 shares) {
        vm.startPrank(who);
        usd.approve(address(vault), type(uint256).max);
        shares = vault.deposit(amt, who);
        vm.stopPrank();
    }

    function test_DepositAtNav() public {
        uint256 s = _deposit(alice, 1000e18);
        assertApproxEqAbs(s, 1000e18, vault.MIN_LIQUIDITY());
        assertEq(vault.totalAssets(), 1000e18);
        assertEq(vault.pricePerShare(), 1e18);
    }

    function test_CopyTradeProfitRaisesNavAndFeesBuyback() public {
        _deposit(alice, 1000e18);

        vm.prank(keeper);
        vault.deployCapital(1000e18);
        assertEq(usd.balanceOf(bridge) >= 1000e18, true);
        assertEq(vault.deployedCapital(), 1000e18);

        // strategy returns +200 profit on the 1000 principal
        vm.prank(keeper);
        vault.settle(1000e18, int256(200e18), bridge);

        // 20% of 200 = 40 goes to buyback; 160 to depositors
        assertEq(vault.buybackPot(), 40e18);
        assertEq(vault.deployedCapital(), 0);
        assertApproxEqAbs(vault.totalAssets(), 1160e18, 1e6);
        assertEq(vault.totalProfitRealized(), 200e18);
    }

    function test_BuybackAndBurnReducesSupply() public {
        _deposit(alice, 1000e18);
        vm.prank(keeper);
        vault.deployCapital(1000e18);
        vm.prank(keeper);
        vault.settle(1000e18, int256(200e18), bridge); // 40 to buyback pot

        uint256 supplyBefore = copula.totalSupply();
        vm.prank(keeper);
        uint256 burned = vault.buybackAndBurn(0);
        assertEq(burned, 40e18); // 1:1 router
        assertEq(copula.totalSupply(), supplyBefore - 40e18);
        assertEq(vault.buybackPot(), 0);
        assertEq(vault.totalBuybackBurned(), 40e18);
    }

    function test_FundBuybackFromFeeWallet() public {
        vm.startPrank(bob);
        usd.approve(address(vault), type(uint256).max);
        vault.fundBuyback(50e18); // protocol fees routed in
        vm.stopPrank();
        assertEq(vault.buybackPot(), 50e18);

        vm.prank(keeper);
        uint256 burned = vault.buybackAndBurn(0);
        assertEq(burned, 50e18);
    }

    function test_LossReducesNav() public {
        _deposit(alice, 1000e18);
        vm.prank(keeper);
        vault.deployCapital(1000e18);
        vm.prank(keeper);
        vault.settle(1000e18, -int256(300e18), bridge); // -300 loss
        assertEq(vault.buybackPot(), 0);
        assertApproxEqAbs(vault.totalAssets(), 700e18, 1e6);
    }

    function test_RedeemQueueAndClaim() public {
        _deposit(alice, 1000e18);
        uint256 shares = vault.balanceOf(alice);
        vm.prank(alice);
        vault.redeem(shares, alice);
        uint256 before = usd.balanceOf(alice);
        vm.prank(alice);
        uint256 paid = vault.claim();
        assertApproxEqAbs(paid, 1000e18, vault.MIN_LIQUIDITY());
        assertApproxEqAbs(usd.balanceOf(alice) - before, 1000e18, vault.MIN_LIQUIDITY());
    }

    function test_OnlyKeeperDeploysAndSettles() public {
        _deposit(alice, 1000e18);
        vm.prank(alice);
        vm.expectRevert(CopyVault.NotKeeper.selector);
        vault.deployCapital(1e18);
    }

    function test_PerfFeeCapped() public {
        vm.expectRevert(CopyVault.BadFee.selector);
        new CopyVault(address(usd), address(copula), address(router), owner, keeper, bridge, 3001);
    }

    // --------------------------------------------------------- registry

    function test_RegistryScoreAndAllocation() public {
        bytes32 t1 = keccak256("trader1");
        bytes32 t2 = keccak256("vaultA");
        registry.addCandidate(t1, false);
        registry.addCandidate(t2, true);

        vm.startPrank(scorer);
        registry.setScore(t1, 950);
        registry.setScore(t2, 1200);

        bytes32[] memory ids = new bytes32[](2);
        uint16[] memory w = new uint16[](2);
        ids[0] = t2;
        ids[1] = t1;
        w[0] = 6000;
        w[1] = 4000;
        registry.commitAllocation(ids, w);
        vm.stopPrank();

        assertEq(registry.allocationSize(), 2);
        assertEq(registry.weightBps(t2), 6000);
        (bytes32[] memory gi, uint16[] memory gw) = registry.getAllocation();
        assertEq(gi.length, 2);
        assertEq(gw[0], 6000);
    }

    function test_AllocationMustSumTo10000() public {
        bytes32 t1 = keccak256("t1");
        registry.addCandidate(t1, false);
        bytes32[] memory ids = new bytes32[](1);
        uint16[] memory w = new uint16[](1);
        ids[0] = t1;
        w[0] = 9000;
        vm.prank(scorer);
        vm.expectRevert(TraderRegistry.WeightsMustSumTo10000.selector);
        registry.commitAllocation(ids, w);
    }

    function test_OnlyScorerScores() public {
        bytes32 t1 = keccak256("t1");
        registry.addCandidate(t1, false);
        vm.prank(alice);
        vm.expectRevert(TraderRegistry.NotScorer.selector);
        registry.setScore(t1, 100);
    }

    // --------------------------------------------------------- token

    function test_TokenBurnAndMintSeal() public {
        copula.mint(alice, 100e18);
        vm.prank(alice);
        copula.burn(40e18);
        assertEq(copula.balanceOf(alice), 60e18);

        copula.finishMinting();
        vm.expectRevert(CopulaToken.MintingOver.selector);
        copula.mint(alice, 1e18);
    }
}
