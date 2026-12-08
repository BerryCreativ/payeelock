// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PayeeLock} from "../src/PayeeLock.sol";

/// @notice Deploys PayeeLock for tUSD8 on Aevum testnet.
///         No key is stored here: pass your own signer on the command line, for example
///         forge script script/Deploy.s.sol --rpc-url aevum --broadcast --account <keystore-name>
///         CHANGE_DELAY (seconds) defaults to 2 days.
contract Deploy is Script {
    address constant TUSD8 = 0x456569838f1d43009A91ebA4263147Afd7233483;

    function run() external returns (PayeeLock lock) {
        uint64 delay = uint64(vm.envOr("CHANGE_DELAY", uint256(2 days)));
        vm.startBroadcast();
        lock = new PayeeLock(IERC20(TUSD8), delay);
        vm.stopBroadcast();
        console.log("PayeeLock:", address(lock));
        console.log("change delay (s):", delay);
    }
}
