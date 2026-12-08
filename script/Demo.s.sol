// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PayeeLock} from "../src/PayeeLock.sol";

/// @notice Walks through the main flow on a local fork of Aevum testnet (no keys, no real funds):
///         anvil --fork-url https://rpc-test.qday.info --auto-impersonate
///         forge script script/Demo.s.sol --rpc-url local
///         (simulation only; add --broadcast --unlocked --sender <addr> to send to the fork)
contract Demo is Script, StdCheats {
    address constant TUSD8 = 0x456569838f1d43009A91ebA4263147Afd7233483;

    function run() external {
        address supplier = makeAddr("supplier");
        address payout = makeAddr("supplier-payout");
        address customer = makeAddr("customer");
        address fake = makeAddr("redirected-payout");
        deal(TUSD8, customer, 100e6);

        PayeeLock lock = new PayeeLock(IERC20(TUSD8), 2 days);
        vm.prank(supplier);
        lock.registerPayee("acme-supplies", payout);
        vm.prank(supplier);
        uint256 id = lock.createInvoice(
            "acme-supplies", customer, 60e6, uint64(block.timestamp + 14 days), keccak256("INV-2026-0042")
        );
        console.log("invoice", id, "for 60 tUSD8 created");

        // someone with access to the supplier account tries to redirect payments
        vm.prank(supplier);
        lock.proposePayout("acme-supplies", fake);
        (bool ok, bool pending,, uint64 eff,) = lock.confirmPayee("acme-supplies", payout);
        console.log("confirmed payout still matches:", ok);
        console.log("change pending:", pending, "effective at:", eff);

        vm.startPrank(customer);
        IERC20(TUSD8).approve(address(lock), 60e6);
        try lock.pay(id, 60e6, fake) {
            console.log("UNEXPECTED: paid the new address");
        } catch {
            console.log("paying the new address before the delay: reverted, no money moved");
        }
        lock.pay(id, 60e6, payout);
        vm.stopPrank();
        console.log("paid to the confirmed address, balance:", IERC20(TUSD8).balanceOf(payout));

        vm.prank(supplier);
        lock.cancelPayoutChange("acme-supplies");
        console.log("supplier spotted the change and cancelled it");
    }
}
