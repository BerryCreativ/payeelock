// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PayeeLock} from "../../src/PayeeLock.sol";
import {Signing} from "../Signing.sol";

interface ITUSD8 is IERC20 {
    function DOMAIN_SEPARATOR() external view returns (bytes32);
}

/// @notice Runs PayeeLock against the real tUSD8 on a local fork of Aevum testnet.
///         `deal` writes balances into the fork only; nothing is sent to the network.
///         Run: forge test --match-path 'test/fork/*' --fork-url aevum
contract PayeeLockForkTest is Test {
    ITUSD8 constant TUSD8 = ITUSD8(0x456569838f1d43009A91ebA4263147Afd7233483);

    function test_fork_gasless_invoice_payment_with_real_tusd8() public {
        assertEq(block.chainid, 44005, "run with --fork-url aevum");
        PayeeLock lock = new PayeeLock(TUSD8, 2 days);
        address owner = makeAddr("owner");
        address payout = makeAddr("payout");
        (address payer, uint256 key) = makeAddrAndKey("payer");
        deal(address(TUSD8), payer, 50e6);

        vm.prank(owner);
        lock.registerPayee("acme", payout);
        vm.prank(owner);
        uint256 id =
            lock.createInvoice("acme", payer, 25e6, uint64(block.timestamp + 7 days), keccak256("INV-7"));

        uint256 deadline = block.timestamp + 1 hours;
        Signing.Auth memory a = Signing.Auth({
            from: payer,
            to: address(lock),
            value: 25e6,
            validAfter: 0,
            validBefore: deadline,
            nonce: lock.authorizationNonce(id, payout, "s1")
        });
        (uint8 v, bytes32 r, bytes32 s) = Signing.signReceive(vm, key, TUSD8.DOMAIN_SEPARATOR(), a);
        vm.prank(makeAddr("relayer"));
        lock.payWithAuthorization(
            id, payer, 25e6, payout, "s1", PayeeLock.Authorization(0, deadline, v, r, s)
        );

        assertEq(TUSD8.balanceOf(payout), 25e6);
        assertEq(TUSD8.balanceOf(payer), 25e6);
        assertEq(uint8(lock.invoiceOf(id).status), uint8(PayeeLock.Status.Paid));
    }

    function test_fork_mismatch_moves_no_money() public {
        PayeeLock lock = new PayeeLock(TUSD8, 2 days);
        address owner = makeAddr("owner");
        address payout = makeAddr("payout");
        address payer = makeAddr("payer");
        deal(address(TUSD8), payer, 10e6);
        vm.startPrank(owner);
        lock.registerPayee("acme", payout);
        uint256 id = lock.createInvoice("acme", payer, 10e6, 0, bytes32(0));
        vm.stopPrank();
        vm.startPrank(payer);
        TUSD8.approve(address(lock), 10e6);
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.PayoutMismatch.selector, makeAddr("x"), payout));
        lock.pay(id, 10e6, makeAddr("x"));
        lock.pay(id, 10e6, payout);
        vm.stopPrank();
        assertEq(TUSD8.balanceOf(payout), 10e6);
    }
}
