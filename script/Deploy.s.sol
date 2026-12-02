// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {CopulaToken} from "../src/CopulaToken.sol";
import {TraderRegistry} from "../src/TraderRegistry.sol";
import {CopyVault} from "../src/CopyVault.sol";

/// @notice Deploys the Copula stack to Elysium: the $COPULA token, the TraderRegistry (ranked set
///         of Hyperliquid traders/vaults to copy), and the CopyVault (fee-funded copy-trading
///         treasury with buy-back-and-burn). Governance/keeper/scorer/bridge default to the
///         broadcasting account; set COLLATERAL and ROUTER via env.
///
/// Usage:
///   export PRIVATE_KEY=0x... COLLATERAL=0x... ROUTER=0x...
///   forge script script/Deploy.s.sol --rpc-url elysium --broadcast --private-key $PRIVATE_KEY
contract DeployScript is Script {
    function run() external returns (CopulaToken token, TraderRegistry registry, CopyVault vault) {
        address gov = msg.sender;
        address collateral = vm.envAddress("COLLATERAL");
        address routerAddr = vm.envAddress("ROUTER");
        address keeper = vm.envOr("KEEPER", gov);
        address scorer = vm.envOr("SCORER", gov);
        address bridge = vm.envOr("BRIDGE", gov);
        uint16 perfFeeBps = uint16(vm.envOr("PERF_FEE_BPS", uint256(2000))); // 20%

        vm.startBroadcast();
        token = new CopulaToken(gov);
        registry = new TraderRegistry(gov, scorer);
        vault = new CopyVault(collateral, address(token), routerAddr, gov, keeper, bridge, perfFeeBps);
        vm.stopBroadcast();

        console2.log("CopulaToken ($COPULA):", address(token));
        console2.log("TraderRegistry:", address(registry));
        console2.log("CopyVault:", address(vault));
        console2.log("Collateral:", collateral);
        console2.log("Router:", routerAddr);
    }
}
