// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice EIP-3009 (USDC-style) signed transfers. tUSD8 on Aevum implements this.
interface IERC3009 {
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;
}

/// @title PayeeLock
/// @notice Invoice payments in one stablecoin with confirmation of payee and a time lock on
///         payout address changes.
///
///         The problem: invoice redirection fraud. An attacker who gets into a supplier's email or
///         account sends customers "our bank details have changed" and the next payments go to the
///         attacker. On-chain payments make this worse, because a transfer cannot be pulled back.
///
///         How PayeeLock handles it:
///         1. A business registers a payee name (a bytes32 handle) with a payout address.
///         2. Changing that payout address takes `changeDelay` seconds. During the wait, payments
///            still go to the old address, and anyone can see the pending change on-chain.
///         3. Every payment names the payout address the payer expects (the one they confirmed).
///            If the registry says something else, the payment reverts and no money moves.
///         4. Gasless payments bind that expected address into the EIP-3009 nonce, so a relayer
///            cannot swap it.
///
///         Invoices support an optional fixed payer, partial payments and cancellation.
///         The contract never holds funds after a call.
contract PayeeLock {
    using SafeERC20 for IERC20;

    enum Status {
        None,
        Open,
        Paid,
        Cancelled
    }

    struct Payee {
        address owner; // manages the payee and creates invoices
        address payout; // receives payments now
        address pendingPayout; // proposed new payout address, or zero
        uint64 pendingSince; // when the pending change was proposed
        uint64 payoutSetAt; // when `payout` last took effect
    }

    struct Invoice {
        bytes32 payee;
        address payer; // zero means anyone may pay
        uint128 amount;
        uint128 paid;
        uint64 dueBy; // informational due date (unix seconds); late payments are allowed and flagged
        Status status;
        bytes32 ref; // hash of the off-chain invoice document, PO number, etc.
    }

    IERC20 public immutable token;
    uint64 public immutable changeDelay;

    mapping(bytes32 handle => Payee) private _payees;
    mapping(uint256 invoiceId => Invoice) private _invoices;
    uint256 public invoiceCount;

    event PayeeRegistered(bytes32 indexed handle, address indexed owner, address payout);
    event PayoutChangeProposed(
        bytes32 indexed handle, address indexed from, address indexed to, uint64 effectiveAt
    );
    event PayoutChangeCancelled(bytes32 indexed handle, address cancelled);
    event PayoutChanged(bytes32 indexed handle, address indexed from, address indexed to);
    event InvoiceCreated(
        uint256 indexed invoiceId,
        bytes32 indexed payee,
        address indexed payer,
        uint256 amount,
        uint64 dueBy,
        bytes32 ref
    );
    event InvoiceCancelled(uint256 indexed invoiceId);
    event InvoicePayment(
        uint256 indexed invoiceId,
        address indexed payer,
        address indexed payout,
        uint256 amount,
        uint256 totalPaid,
        bool late
    );

    error ZeroAddress();
    error ZeroAmount();
    error HandleTaken(bytes32 handle);
    error UnknownPayee(bytes32 handle);
    error NotPayeeOwner(bytes32 handle);
    error NoPendingChange(bytes32 handle);
    error ChangeNotReady(bytes32 handle, uint64 effectiveAt);
    error SamePayout();
    error InvoiceNotOpen(uint256 invoiceId);
    error WrongPayer(uint256 invoiceId, address payer);
    error Overpayment(uint256 invoiceId, uint256 remaining);
    error PayoutMismatch(address expected, address actual);
    error AmountTooLarge();

    constructor(IERC20 token_, uint64 changeDelay_) {
        if (address(token_) == address(0)) revert ZeroAddress();
        token = token_;
        changeDelay = changeDelay_;
    }

    // ---------------------------------------------------------------- payees

    function registerPayee(bytes32 handle, address payout) external {
        if (payout == address(0)) revert ZeroAddress();
        if (_payees[handle].owner != address(0)) revert HandleTaken(handle);
        _payees[handle] = Payee({
            owner: msg.sender,
            payout: payout,
            pendingPayout: address(0),
            pendingSince: 0,
            payoutSetAt: uint64(block.timestamp)
        });
        emit PayeeRegistered(handle, msg.sender, payout);
    }

    /// @notice Start a payout address change. It takes effect after `changeDelay`.
    ///         Proposing again replaces the pending change and restarts the clock.
    function proposePayout(bytes32 handle, address newPayout) external onlyPayeeOwner(handle) {
        if (newPayout == address(0)) revert ZeroAddress();
        Payee storage p = _payees[handle];
        if (newPayout == p.payout) revert SamePayout();
        p.pendingPayout = newPayout;
        p.pendingSince = uint64(block.timestamp);
        emit PayoutChangeProposed(handle, p.payout, newPayout, uint64(block.timestamp) + changeDelay);
    }

    function cancelPayoutChange(bytes32 handle) external onlyPayeeOwner(handle) {
        Payee storage p = _payees[handle];
        address pending = p.pendingPayout;
        if (pending == address(0)) revert NoPendingChange(handle);
        p.pendingPayout = address(0);
        p.pendingSince = 0;
        emit PayoutChangeCancelled(handle, pending);
    }

    /// @notice Apply a pending change once the delay has passed. Anyone may call this.
    function activatePayout(bytes32 handle) external {
        Payee storage p = _payees[handle];
        if (p.owner == address(0)) revert UnknownPayee(handle);
        address pending = p.pendingPayout;
        if (pending == address(0)) revert NoPendingChange(handle);
        uint64 effectiveAt = p.pendingSince + changeDelay;
        if (block.timestamp < effectiveAt) revert ChangeNotReady(handle, effectiveAt);
        address old = p.payout;
        p.payout = pending;
        p.payoutSetAt = uint64(block.timestamp);
        p.pendingPayout = address(0);
        p.pendingSince = 0;
        emit PayoutChanged(handle, old, pending);
    }

    // -------------------------------------------------------------- invoices

    function createInvoice(bytes32 handle, address payer, uint256 amount, uint64 dueBy, bytes32 ref)
        external
        onlyPayeeOwner(handle)
        returns (uint256 invoiceId)
    {
        if (amount == 0) revert ZeroAmount();
        if (amount > type(uint128).max) revert AmountTooLarge();
        invoiceId = ++invoiceCount;
        _invoices[invoiceId] = Invoice({
            payee: handle,
            payer: payer,
            amount: uint128(amount),
            paid: 0,
            dueBy: dueBy,
            status: Status.Open,
            ref: ref
        });
        emit InvoiceCreated(invoiceId, handle, payer, amount, dueBy, ref);
    }

    /// @notice Stop further payments. Amounts already paid stay with the payee; refunds are off-chain.
    function cancelInvoice(uint256 invoiceId) external {
        Invoice storage inv = _invoices[invoiceId];
        if (inv.status != Status.Open) revert InvoiceNotOpen(invoiceId);
        if (_payees[inv.payee].owner != msg.sender) revert NotPayeeOwner(inv.payee);
        inv.status = Status.Cancelled;
        emit InvoiceCancelled(invoiceId);
    }

    /// @notice Pay `amount` toward `invoiceId` with tokens approved to this contract.
    /// @param expectedPayout the payout address the payer confirmed. Reverts if it no longer matches.
    function pay(uint256 invoiceId, uint256 amount, address expectedPayout) external {
        address payout = _record(invoiceId, msg.sender, amount, expectedPayout);
        token.safeTransferFrom(msg.sender, payout, amount);
    }

    /// @notice Pay with an EIP-3009 `ReceiveWithAuthorization` signed by `from`; anyone may submit it.
    /// @dev The signed nonce must equal `authorizationNonce(invoiceId, expectedPayout, salt)`, which
    ///      ties the signature to this contract, this invoice and the payout address the payer
    ///      confirmed. Use a fresh `salt` for each partial payment.
    /// @notice EIP-3009 signature fields, grouped to keep the call readable.
    struct Authorization {
        uint256 validAfter;
        uint256 validBefore;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    function payWithAuthorization(
        uint256 invoiceId,
        address from,
        uint256 amount,
        address expectedPayout,
        bytes32 salt,
        Authorization calldata auth
    ) external {
        address payout = _record(invoiceId, from, amount, expectedPayout);
        bytes32 nonce = authorizationNonce(invoiceId, expectedPayout, salt);
        IERC3009(address(token))
            .receiveWithAuthorization(
                from, address(this), amount, auth.validAfter, auth.validBefore, nonce, auth.v, auth.r, auth.s
            );
        token.safeTransfer(payout, amount);
    }

    // ----------------------------------------------------------------- views

    function authorizationNonce(uint256 invoiceId, address expectedPayout, bytes32 salt)
        public
        view
        returns (bytes32)
    {
        return keccak256(abi.encode(address(this), invoiceId, expectedPayout, salt));
    }

    /// @notice Confirmation of payee: does `payout` match what `handle` pays out to right now?
    /// @return matches true if `payout` is the current payout address
    /// @return changePending true if a payout change is waiting to take effect
    /// @return pendingPayout the proposed new address, or zero
    /// @return effectiveAt when the pending change can be activated, or zero
    /// @return payoutSetAt when the current payout address took effect
    function confirmPayee(bytes32 handle, address payout)
        external
        view
        returns (
            bool matches,
            bool changePending,
            address pendingPayout,
            uint64 effectiveAt,
            uint64 payoutSetAt
        )
    {
        Payee storage p = _payees[handle];
        if (p.owner == address(0)) revert UnknownPayee(handle);
        matches = p.payout == payout;
        changePending = p.pendingPayout != address(0);
        pendingPayout = p.pendingPayout;
        effectiveAt = changePending ? p.pendingSince + changeDelay : 0;
        payoutSetAt = p.payoutSetAt;
    }

    function payeeOf(bytes32 handle) external view returns (Payee memory) {
        return _payees[handle];
    }

    function invoiceOf(uint256 invoiceId) external view returns (Invoice memory) {
        return _invoices[invoiceId];
    }

    function remaining(uint256 invoiceId) external view returns (uint256) {
        Invoice storage inv = _invoices[invoiceId];
        return inv.status == Status.Open ? inv.amount - inv.paid : 0;
    }

    // -------------------------------------------------------------- internal

    function _record(uint256 invoiceId, address payer, uint256 amount, address expectedPayout)
        private
        returns (address payout)
    {
        if (amount == 0) revert ZeroAmount();
        Invoice storage inv = _invoices[invoiceId];
        if (inv.status != Status.Open) revert InvoiceNotOpen(invoiceId);
        if (inv.payer != address(0) && inv.payer != payer) revert WrongPayer(invoiceId, payer);
        uint256 left = inv.amount - inv.paid;
        if (amount > left) revert Overpayment(invoiceId, left);
        payout = _payees[inv.payee].payout;
        if (payout != expectedPayout) revert PayoutMismatch(expectedPayout, payout);
        inv.paid += uint128(amount);
        if (inv.paid == inv.amount) inv.status = Status.Paid;
        emit InvoicePayment(
            invoiceId, payer, payout, amount, inv.paid, inv.dueBy != 0 && block.timestamp > inv.dueBy
        );
    }

    modifier onlyPayeeOwner(bytes32 handle) {
        address owner = _payees[handle].owner;
        if (owner == address(0)) revert UnknownPayee(handle);
        if (owner != msg.sender) revert NotPayeeOwner(handle);
        _;
    }
}
