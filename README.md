# PayeeLock

Invoice payments in tUSD8 on QDay Aevum testnet, with confirmation of payee and a time lock on payout address changes.

## The problem

Invoice redirection fraud costs businesses money. Someone gets into a supplier's email or account and tells customers that the payment details have changed. The next invoices are paid to the attacker. With stablecoin payments the loss is final, because a transfer cannot be recalled.

## How PayeeLock works

1. **Register a payee.** A business registers a name (a `bytes32` handle, for example `acme-supplies`) and the address that should receive its payments.
2. **Changes wait.** Changing the payout address takes `changeDelay` seconds (2 days by default). During the wait, payments still go to the old address, the pending change is public on-chain, and the owner can cancel it.
3. **Payers confirm.** Every payment names the payout address the payer expects. If the registry says something different, the payment reverts and no money moves. `confirmPayee(handle, address)` tells a wallet or accounting tool whether an address matches and whether a change is pending.
4. **Gasless payments stay pinned.** With EIP-3009 `receiveWithAuthorization`, the expected payout address is part of the signed nonce. A relayer can submit the payment, but cannot point it anywhere else.

Invoices also support an optional fixed payer, partial payments, cancellation, a due date (late payments are allowed and flagged in the event) and a reference hash for the off-chain invoice document. The contract never keeps funds after a call.

## Contract

`src/PayeeLock.sol`

| Function | Who | What it does |
|---|---|---|
| `registerPayee(handle, payout)` | anyone | claims an unused handle; caller becomes its owner |
| `proposePayout(handle, newPayout)` | owner | starts a payout change; proposing again restarts the clock |
| `cancelPayoutChange(handle)` | owner | drops the pending change |
| `activatePayout(handle)` | anyone | applies the change after the delay |
| `createInvoice(handle, payer, amount, dueBy, ref)` | owner | opens an invoice; `payer = 0` lets anyone pay |
| `cancelInvoice(id)` | owner | stops further payments |
| `pay(id, amount, expectedPayout)` | payer | pays with an approval |
| `payWithAuthorization(id, from, amount, expectedPayout, salt, auth)` | anyone (relayer) | pays with the payer's EIP-3009 signature |
| `confirmPayee(handle, payout)` | view | match, pending change, effective time, when the current address took effect |
| `authorizationNonce(id, expectedPayout, salt)` | view | the nonce the payer signs |

Events: `PayeeRegistered`, `PayoutChangeProposed`, `PayoutChangeCancelled`, `PayoutChanged`, `InvoiceCreated`, `InvoiceCancelled`, `InvoicePayment`.

## Network

| | |
|---|---|
| Network | QDay Aevum testnet, chain id 44005 |
| RPC | https://rpc-test.qday.info |
| Explorer | https://explorer-test.qday.info |
| tUSD8 | `0x456569838f1d43009A91ebA4263147Afd7233483` (6 decimals, EIP-3009) |
| EVM version | Shanghai (set in `foundry.toml`) |

## Run it

Requires Foundry.

```sh
forge build
forge test --no-match-path 'test/fork/*'                  # unit tests with a local tUSD8 stand-in
forge test --match-path 'test/fork/*' --fork-url aevum    # against the real tUSD8 on a local fork
forge script script/Demo.s.sol --fork-url aevum           # walk-through of a redirection attempt
```

The demo registers a supplier, opens an invoice, simulates a payout change pushed through a compromised account, shows that paying the new address fails during the delay, pays the confirmed address, and cancels the change.

Delay at deploy time: `script/Deploy.s.sol` reads the `CHANGE_DELAY` environment variable, in seconds, and uses 2 days (172,800 seconds) if it is not set. Once the contract is deployed the delay cannot be changed.

Deploy (bring your own signer; no key is stored in this repo):

```sh
forge script script/Deploy.s.sol --rpc-url aevum --broadcast --account <keystore-name>
```

## Deployment on Aevum testnet

| | |
|---|---|
| PayeeLock contract | [`0xd5d5DbeA2304853eFE8Ad53536ECB197A110834c`](https://explorer-test.qday.info/address/0xd5d5DbeA2304853eFE8Ad53536ECB197A110834c) (source code verified on the explorer, exact match) |
| Deploy transaction | [`0x12befca0434ec675e55762c84ba86a844ab02758d5c1d6e0bbfd0993d409f470`](https://explorer-test.qday.info/tx/0x12befca0434ec675e55762c84ba86a844ab02758d5c1d6e0bbfd0993d409f470) (block 5,208,009) |
| Deployed from | `0x96031f4cfd4F080d8f3f9a3463D0F90181d1a322` |
| Payout change delay | 2 days (172,800 seconds) |
| Source commit | `cc25a64` |

Live demo on Aevum testnet (Dec 8, 2026). The supplier registered the payee `acme-supplies` with payout address `0x7C2b01Ea4296abB173c08A77F9A4718abeaf5dDC`. The customer `0x465d027262432755C8eDBf7a6fa71D5e3E045251` paid by signing EIP-3009 authorizations offline, and the supplier relayed them.

| Step | Transaction | Result |
|---|---|---|
| Register payee `acme-supplies` | [`0x7bceca43550db6e0718663862fe295c317f61dd055adea23de34100c991b5e52`](https://explorer-test.qday.info/tx/0x7bceca43550db6e0718663862fe295c317f61dd055adea23de34100c991b5e52) | success |
| Create invoice 1 (1 tUSD8) | [`0x212fe1a6f5f287d6743860ed7cc364b14c0f79e19fc470cf1cdec5863404e8e2`](https://explorer-test.qday.info/tx/0x212fe1a6f5f287d6743860ed7cc364b14c0f79e19fc470cf1cdec5863404e8e2) | success |
| Gasless payment of invoice 1 to the confirmed payout address | [`0xb69a2b84770e5ce9862178be92e14c67c42cba087ecb7b0f84d096a0f838b90d`](https://explorer-test.qday.info/tx/0xb69a2b84770e5ce9862178be92e14c67c42cba087ecb7b0f84d096a0f838b90d) | success, 1 tUSD8 to the payout address |
| Propose a new payout address `0x1154aE6F36D0A8a7EeA6D1F068532f499225Dd41` | [`0x540b065ef9afd372878ced0eee55e691b50135c33deb21f45414f0c4922af323`](https://explorer-test.qday.info/tx/0x540b065ef9afd372878ced0eee55e691b50135c33deb21f45414f0c4922af323) | success, change effective after 2 days |
| Create invoice 2 (1 tUSD8) | [`0xac310c4f3e3cf04bea2b32751b4bf27e2625bd1db9359fbd4eb6475a7169b01c`](https://explorer-test.qday.info/tx/0xac310c4f3e3cf04bea2b32751b4bf27e2625bd1db9359fbd4eb6475a7169b01c) | success |
| Gasless payment of invoice 2 aimed at the new address | [`0x2288827ee3ceca77c36f727eb3370655604d54b99a717358dded757de343de71`](https://explorer-test.qday.info/tx/0x2288827ee3ceca77c36f727eb3370655604d54b99a717358dded757de343de71) | reverted with `PayoutMismatch`, no money moved |
| Gasless payment of invoice 2 to the confirmed payout address | [`0x325e6a326b5152f8b146e0b0a0986fdfbbd76f1284cc8fa80e77478bd47cd3b5`](https://explorer-test.qday.info/tx/0x325e6a326b5152f8b146e0b0a0986fdfbbd76f1284cc8fa80e77478bd47cd3b5) | success, 1 tUSD8 to the payout address |
| Supplier cancels the payout change | [`0x4e2e5b503142e35a3128952f9f79d2395f8c65c6eb53887a3eafe0266fdfc58c`](https://explorer-test.qday.info/tx/0x4e2e5b503142e35a3128952f9f79d2395f8c65c6eb53887a3eafe0266fdfc58c) | success |

## Tests

18 unit tests (including a fuzz test on partial payments) and 2 fork tests against the live tUSD8 contract cover: registration, full and partial payments, overpayment, wrong payer, payout mismatch, owner-only actions, the time lock (pay during a pending change, early activation, cancel, re-propose), re-confirmation after a change, gasless payments, a relayer trying to swap the payout address, salt reuse, and late-payment flags.

## Limits

- A handle owner's key is still the root of trust. The delay gives customers and the owner time to notice a change; it does not stop an owner who waits it out. Tools should warn on any pending change and on a recently changed address (`payoutSetAt`).
- Refunds for cancelled invoices are handled off-chain.
- Testnet only. Not audited.

## License

MIT. Third-party notices are in `NOTICE.md`.
