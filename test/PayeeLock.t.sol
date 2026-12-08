// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {PayeeLock} from "../src/PayeeLock.sol";
import {MockUSD8} from "../src/MockUSD8.sol";
import {Signing} from "./Signing.sol";

contract PayeeLockTest is Test {
    MockUSD8 token;
    PayeeLock lock;
    uint64 constant DELAY = 2 days;
    bytes32 constant ACME = "acme-supplies";

    address owner = makeAddr("owner");
    address payout = makeAddr("payout");
    address attacker = makeAddr("attacker");
    address payer;
    uint256 payerKey;

    function setUp() public {
        token = new MockUSD8();
        lock = new PayeeLock(token, DELAY);
        (payer, payerKey) = makeAddrAndKey("payer");
        token.mint(payer, 1_000e6);
        vm.prank(payer);
        token.approve(address(lock), type(uint256).max);
        vm.prank(owner);
        lock.registerPayee(ACME, payout);
    }

    function _invoice(address who, uint256 amount) internal returns (uint256 id) {
        vm.prank(owner);
        id = lock.createInvoice(ACME, who, amount, uint64(block.timestamp + 7 days), keccak256("INV-001"));
    }

    function test_register_and_confirm() public view {
        (bool ok, bool pending,, uint64 eff, uint64 setAt) = lock.confirmPayee(ACME, payout);
        assertTrue(ok);
        assertFalse(pending);
        assertEq(eff, 0);
        assertEq(setAt, block.timestamp);
        (ok,,,,) = lock.confirmPayee(ACME, attacker);
        assertFalse(ok);
    }

    function test_register_rejects_taken_handle_and_zero() public {
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.HandleTaken.selector, ACME));
        lock.registerPayee(ACME, attacker);
        vm.expectRevert(PayeeLock.ZeroAddress.selector);
        lock.registerPayee("other", address(0));
    }

    function test_pay_full() public {
        uint256 id = _invoice(payer, 100e6);
        vm.prank(payer);
        lock.pay(id, 100e6, payout);
        assertEq(token.balanceOf(payout), 100e6);
        assertEq(uint8(lock.invoiceOf(id).status), uint8(PayeeLock.Status.Paid));
        assertEq(lock.remaining(id), 0);
        assertEq(token.balanceOf(address(lock)), 0);
    }

    function test_partial_payments_then_paid() public {
        uint256 id = _invoice(address(0), 100e6);
        vm.startPrank(payer);
        lock.pay(id, 40e6, payout);
        assertEq(lock.remaining(id), 60e6);
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.Overpayment.selector, id, 60e6));
        lock.pay(id, 61e6, payout);
        lock.pay(id, 60e6, payout);
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.InvoiceNotOpen.selector, id));
        lock.pay(id, 1, payout);
        vm.stopPrank();
        assertEq(token.balanceOf(payout), 100e6);
    }

    function test_wrong_payer_reverts() public {
        uint256 id = _invoice(payer, 10e6);
        token.mint(attacker, 10e6);
        vm.startPrank(attacker);
        token.approve(address(lock), 10e6);
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.WrongPayer.selector, id, attacker));
        lock.pay(id, 10e6, payout);
        vm.stopPrank();
    }

    function test_expected_payout_mismatch_reverts() public {
        uint256 id = _invoice(payer, 10e6);
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.PayoutMismatch.selector, attacker, payout));
        lock.pay(id, 10e6, attacker);
        assertEq(token.balanceOf(payer), 1_000e6);
    }

    function test_only_owner_creates_and_cancels() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.NotPayeeOwner.selector, ACME));
        lock.createInvoice(ACME, payer, 1e6, 0, bytes32(0));
        uint256 id = _invoice(payer, 1e6);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.NotPayeeOwner.selector, ACME));
        lock.cancelInvoice(id);
        vm.prank(owner);
        lock.cancelInvoice(id);
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.InvoiceNotOpen.selector, id));
        lock.pay(id, 1e6, payout);
    }

    function test_zero_amount_reverts() public {
        vm.prank(owner);
        vm.expectRevert(PayeeLock.ZeroAmount.selector);
        lock.createInvoice(ACME, payer, 0, 0, bytes32(0));
        uint256 id = _invoice(payer, 1e6);
        vm.prank(payer);
        vm.expectRevert(PayeeLock.ZeroAmount.selector);
        lock.pay(id, 0, payout);
    }

    /// The core scenario: a payout change is proposed (say, by someone who took over the account).
    /// Payments keep going to the old address during the delay, and the change is visible.
    function test_timelock_protects_payments_during_change() public {
        uint256 id = _invoice(payer, 100e6);
        vm.prank(owner);
        lock.proposePayout(ACME, attacker);

        (bool ok, bool pending, address next, uint64 eff,) = lock.confirmPayee(ACME, payout);
        assertTrue(ok);
        assertTrue(pending);
        assertEq(next, attacker);
        assertEq(eff, block.timestamp + DELAY);

        // the new address cannot be paid yet
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.PayoutMismatch.selector, attacker, payout));
        lock.pay(id, 50e6, attacker);
        // the confirmed address still works
        vm.prank(payer);
        lock.pay(id, 50e6, payout);
        assertEq(token.balanceOf(payout), 50e6);

        vm.warp(block.timestamp + DELAY - 1);
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.ChangeNotReady.selector, ACME, eff));
        lock.activatePayout(ACME);
    }

    function test_owner_can_cancel_change() public {
        vm.startPrank(owner);
        lock.proposePayout(ACME, attacker);
        lock.cancelPayoutChange(ACME);
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.NoPendingChange.selector, ACME));
        lock.cancelPayoutChange(ACME);
        vm.stopPrank();
        vm.warp(block.timestamp + DELAY + 1);
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.NoPendingChange.selector, ACME));
        lock.activatePayout(ACME);
        assertEq(lock.payeeOf(ACME).payout, payout);
    }

    function test_change_after_delay_and_old_confirmation_fails_safe() public {
        address newPayout = makeAddr("newPayout");
        uint256 id = _invoice(payer, 100e6);
        vm.prank(owner);
        lock.proposePayout(ACME, newPayout);
        vm.warp(block.timestamp + DELAY);
        vm.prank(attacker); // anyone can activate once the delay passed
        lock.activatePayout(ACME);
        assertEq(lock.payeeOf(ACME).payout, newPayout);
        assertEq(lock.payeeOf(ACME).payoutSetAt, block.timestamp);

        // a payer still holding the old confirmation is stopped, not misdirected
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.PayoutMismatch.selector, payout, newPayout));
        lock.pay(id, 10e6, payout);
        // after re-confirming, payment goes to the new address
        vm.prank(payer);
        lock.pay(id, 10e6, newPayout);
        assertEq(token.balanceOf(newPayout), 10e6);
    }

    function test_propose_again_restarts_clock() public {
        vm.startPrank(owner);
        lock.proposePayout(ACME, attacker);
        vm.warp(block.timestamp + DELAY - 10);
        address second = makeAddr("second");
        lock.proposePayout(ACME, second);
        vm.stopPrank();
        vm.warp(block.timestamp + 20);
        vm.expectRevert();
        lock.activatePayout(ACME);
        vm.warp(block.timestamp + DELAY);
        lock.activatePayout(ACME);
        assertEq(lock.payeeOf(ACME).payout, second);
    }

    function test_propose_rejects_same_and_zero() public {
        vm.startPrank(owner);
        vm.expectRevert(PayeeLock.SamePayout.selector);
        lock.proposePayout(ACME, payout);
        vm.expectRevert(PayeeLock.ZeroAddress.selector);
        lock.proposePayout(ACME, address(0));
        vm.stopPrank();
    }

    function _signedPay(uint256 id, uint256 amount, address expected, bytes32 salt)
        internal
        view
        returns (uint8 v, bytes32 r, bytes32 s, uint256 deadline)
    {
        deadline = block.timestamp + 3 days;
        Signing.Auth memory a = Signing.Auth({
            from: payer,
            to: address(lock),
            value: amount,
            validAfter: 0,
            validBefore: deadline,
            nonce: lock.authorizationNonce(id, expected, salt)
        });
        (v, r, s) = Signing.signReceive(vm, payerKey, token.DOMAIN_SEPARATOR(), a);
    }

    function test_gasless_payment_via_relayer() public {
        uint256 id = _invoice(payer, 30e6);
        (uint8 v, bytes32 r, bytes32 s, uint256 dl) = _signedPay(id, 30e6, payout, "p1");
        vm.prank(makeAddr("relayer"));
        lock.payWithAuthorization(id, payer, 30e6, payout, "p1", PayeeLock.Authorization(0, dl, v, r, s));
        assertEq(token.balanceOf(payout), 30e6);
        assertEq(token.balanceOf(address(lock)), 0);
        assertEq(uint8(lock.invoiceOf(id).status), uint8(PayeeLock.Status.Paid));
    }

    function test_gasless_relayer_cannot_swap_expected_payout() public {
        address newPayout = makeAddr("newPayout");
        uint256 id = _invoice(payer, 30e6);
        // payer signs against the old, confirmed payout
        (uint8 v, bytes32 r, bytes32 s, uint256 dl) = _signedPay(id, 30e6, payout, "p1");
        // the payout address changes before the relayer submits
        vm.prank(owner);
        lock.proposePayout(ACME, newPayout);
        vm.warp(block.timestamp + DELAY);
        lock.activatePayout(ACME);
        // submitting with the old expected address fails the payee check
        vm.expectRevert(abi.encodeWithSelector(PayeeLock.PayoutMismatch.selector, payout, newPayout));
        lock.payWithAuthorization(id, payer, 30e6, payout, "p1", PayeeLock.Authorization(0, dl, v, r, s));
        // swapping in the new address breaks the signature (nonce mismatch)
        vm.expectRevert(MockUSD8.InvalidSignature.selector);
        lock.payWithAuthorization(id, payer, 30e6, newPayout, "p1", PayeeLock.Authorization(0, dl, v, r, s));
        assertEq(token.balanceOf(payer), 1_000e6);
    }

    function test_gasless_partial_payments_need_fresh_salt() public {
        uint256 id = _invoice(payer, 30e6);
        (uint8 v, bytes32 r, bytes32 s, uint256 dl) = _signedPay(id, 10e6, payout, "p1");
        lock.payWithAuthorization(id, payer, 10e6, payout, "p1", PayeeLock.Authorization(0, dl, v, r, s));
        vm.expectRevert(MockUSD8.AuthorizationUsedAlready.selector);
        lock.payWithAuthorization(id, payer, 10e6, payout, "p1", PayeeLock.Authorization(0, dl, v, r, s));
        (v, r, s, dl) = _signedPay(id, 20e6, payout, "p2");
        lock.payWithAuthorization(id, payer, 20e6, payout, "p2", PayeeLock.Authorization(0, dl, v, r, s));
        assertEq(lock.remaining(id), 0);
    }

    function test_late_payment_is_flagged() public {
        vm.prank(owner);
        uint256 id = lock.createInvoice(ACME, payer, 5e6, uint64(block.timestamp + 1 days), bytes32(0));
        vm.warp(block.timestamp + 2 days);
        vm.expectEmit(true, true, true, true);
        emit PayeeLock.InvoicePayment(id, payer, payout, 5e6, 5e6, true);
        vm.prank(payer);
        lock.pay(id, 5e6, payout);
    }

    function testFuzz_partials_never_exceed_amount(uint96 total, uint96 first) public {
        vm.assume(total > 0 && total <= 1_000e6);
        uint256 a = bound(first, 1, total);
        uint256 id = _invoice(payer, total);
        vm.startPrank(payer);
        lock.pay(id, a, payout);
        if (a < total) {
            vm.expectRevert();
            lock.pay(id, uint256(total) - a + 1, payout);
            lock.pay(id, uint256(total) - a, payout);
        }
        vm.stopPrank();
        assertEq(token.balanceOf(payout), total);
        assertEq(lock.remaining(id), 0);
    }
}
