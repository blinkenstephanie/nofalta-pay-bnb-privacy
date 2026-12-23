# NoFalta Confidential POS — Private Merchant Checkout on BNB Chain with Zama FHE

> **BNB Chain Privacy Hackathon (HackQuest) · Zama Track**
> A countertop POS checkout for bars, restaurants and shops where ticket prices, daily revenue, SKU sales and supplier margins stay **encrypted on-chain**, while the merchant (and anyone the merchant authorizes, such as an accountant) can decrypt their own analytics.

- **Live product:** https://nofalta.com
- **Live interactive demo (GitHub Pages):** https://blinkenstephanie.github.io/nofalta-pay-bnb-privacy/
- **Source:** https://github.com/blinkenstephanie/nofalta-pay-bnb-privacy
- **FHE stack:** real Zama FHEVM, [`@fhevm/solidity` 0.14.9](https://www.npmjs.com/package/@fhevm/solidity) (`ZamaBscConfig`)
- **Confidential token:** Zama `cUSDCMock`, ERC-7984, [`0xbD875FBC6048461f703691793049Da082CeF9e78`](https://testnet.bscscan.com/address/0xbD875FBC6048461f703691793049Da082CeF9e78) on **BNB Smart Chain Testnet (chainId 97)**

---

## The problem

Public blockchains are transparent by default. If a bar or restaurant accepts stablecoins on a normal chain, **every payment is public**:

- A competitor across the street can watch the venue's wallet and compute its **daily revenue**, average ticket and busy hours.
- **Supplier margins leak.** Discounts, rebates and supplier-funded promotions are visible, so suppliers and rivals can undercut or renegotiate.
- Customers' spending habits are exposed too.

This is the main reason merchants in hospitality hesitate to accept on-chain payments. Card networks and cash don't publish the till. A public chain does.

## The solution

**NoFalta Confidential POS** puts the checkout on **Zama's Fully Homomorphic Encryption (FHEVM)** on BNB Smart Chain:

| What happens | What the public chain sees | Who can decrypt |
|---|---|---|
| Merchant opens an invoice (encrypted list price, or public menu price) | A ciphertext handle | Merchant, customer paying |
| Inventory-driven SKU discount applied **homomorphically** (`amountDue = listPrice − listPrice × bps / 10000`) | Nothing but handles | Merchant |
| Customer scans QR and pays in ERC-7984 cUSDC (`confidentialTransferAndCall`) or via operator pull (`setOperator` + `payInvoice`) | Encrypted transfer | Payer, POS |
| Wrong amount? **Silently refunded in full**; success/failure is an encrypted `ebool` | No success/failure signal | Payer |
| Revenue, balance, per-SKU units/revenue/discounts accumulate as `euint64` | Ciphertexts | **Merchant only** (+ granted viewers) |
| Supplier funds a confidential SKU cashback pool; customer gets encrypted loyalty cashback | Ciphertexts | Supplier (pool), customer (cashback) |
| Merchant grants/revokes an accountant **view key** | ACL events | Accountant |

No hardware swap: the POS emits a `nofalta://confidential-pay?chainId=97&token=…&pos=…&invoice=…` QR payload that any phone wallet can scan.

## Architecture

```mermaid
flowchart LR
    A[POS Counter<br/>bar / restaurant / shop terminal] -->|encrypted list price + SKU| B[Encrypted QR Checkout<br/>nofalta://confidential-pay?chainId=97...]
    B -->|customer scans, pays ERC-7984 cUSDC<br/>confidentialTransferAndCall| C[NoFaltaConfidentialPOS<br/>Zama FHEVM on BNB Chain]
    C --> D[Public Chain<br/>sees only ciphertext handles]
    C -->|FHE ACL user-decrypt| E[Merchant<br/>decrypts revenue, balance,<br/>SKU analytics]
    C -->|merchant-granted view key| F[Accountant / Auditor]
    G[Supplier<br/>confidential cashback pool] -->|encrypted cUSDC funding| C
```

## Smart contracts

- `contracts/NoFaltaConfidentialPOS.sol`: the confidential POS (738 lines), using `ZamaBscConfig`, `IERC7984Receiver`, `ReentrancyGuard`.
- `contracts/interfaces/IERC7984Minimal.sol`, `contracts/interfaces/IERC7984Receiver.sol`: ERC-7984 confidential token interfaces.
- `contracts/mocks/MockConfidentialUSDC.sol`: local ERC-7984 mock used by the FHEVM mock-mode tests.
- `scripts/deploy-bsc-testnet.ts`: deploys to BSC testnet bound to the real Zama `cUSDCMock`.
- `ignition/modules/NoFaltaConfidentialPOS.ts`: Hardhat Ignition module.
- `docs/`: static interactive demo served by GitHub Pages (`deployment.json` is read by the demo).

Key functions: `registerMerchant`, `configureSku`, `createInvoice` (encrypted price), `createInvoiceFromSkuPrice`, `onConfidentialTransferReceived` (QR path), `payInvoice` (operator path), `withdraw`, `createIncentivePool`, `fundPool`, `claimSupplierFunding`, `grantViewer` / `revokeViewer`, `qrPayload`, plus encrypted getters `merchantRevenue`, `merchantBalance`, `skuUnitsSold`, `skuRevenue`, `skuDiscountGiven`, `invoiceOutcome`, `poolBalance`, `loyaltyCredit`.

## Test results

```
  NoFaltaConfidentialPOS (Zama FHEVM)
    ✔ 1. registers a merchant and binds the confidential stablecoin
    ✔ 2. stores the invoice price as an encrypted handle and applies the SKU discount homomorphically
    ✔ 3. settles a confidential QR checkout (confidentialTransferAndCall) and credits encrypted revenue
    ✔ 4. accumulates encrypted revenue, SKU counters and ticket count across several sales
    ✔ 5. supports the operator-pull checkout path (setOperator + payInvoice)
    ✔ 6. silently refunds a wrong-amount payment on the QR path without leaking the outcome publicly
    ✔ 7. refunds a wrong-amount payment on the operator path
    ✔ 8. rejects payment from a customer without funds (confidential transfer moves 0)
    ✔ 9. charges the discounted amount for an inventory-driven SKU rebate
    ✔ 10. pays supplier-funded SKU cashback confidentially and tracks the encrypted pool
    ✔ 11. accepts supplier funding pushed by confidentialTransferAndCall and claims it into a pool
    ✔ 12. enforces ACL privacy: a competitor cannot decrypt merchant revenue, balance or SKU sales
    ✔ 13. lets the merchant grant and stop granting an accountant view key
    ✔ 14. withdraws confidential settlement to the merchant and blocks over-withdrawal
    ✔ 15. prevents non-merchants from withdrawing and only the invoice merchant can cancel
    ✔ 16. refuses double payment, cancelled invoices and payments to unknown invoices
    ✔ 17. only the confidential token can call the ERC-7984 receiver hook
    ✔ 18. produces a zero-hardware-swap QR payload with chain, token, POS and invoice

  18 passing
```

**18/18 passing**, including **ACL privacy enforcement** (test 12: a competitor's decryption of merchant revenue is rejected by the FHEVM ACL). Full log: [`docs/test-output.txt`](docs/test-output.txt). TypeScript check (`npx tsc --noEmit`): **0 errors**.

## Quickstart

Requirements: Node.js ≥ 22.

```bash
git clone https://github.com/blinkenstephanie/nofalta-pay-bnb-privacy.git
cd nofalta-pay-bnb-privacy
npm install
npx hardhat build          # compile contracts
npx hardhat test           # 18 passing
npx tsc --noEmit           # 0 errors
```

To view the demo locally: `npx serve docs` (or open `docs/index.html`).

## Deploy to BSC Testnet (chainId 97)

The deploy script is `scripts/deploy-bsc-testnet.ts` (run via `npm run deploy:bsc-testnet`). It checks chainId 97, checks that `cUSDCMock` exists, deploys `NoFaltaConfidentialPOS(cUSDCMock)`, and writes `deployments/bsc-testnet.json` and `docs/deployment.json`.

```bash
export DEPLOYER_PRIVATE_KEY=0x...     # test account funded with free tBNB from a BSC testnet faucet
export BSC_TESTNET_RPC_URL=https://data-seed-prebsc-1-s1.bnbchain.org:8545   # optional
npm run deploy:bsc-testnet
```

Or with Ignition:

```bash
npx hardhat ignition deploy ignition/modules/NoFaltaConfidentialPOS.ts --network bscTestnet
```

Deployment status is recorded in [`docs/deployment.json`](docs/deployment.json).

## Links

- Live product: https://nofalta.com
- Live interactive demo: https://blinkenstephanie.github.io/nofalta-pay-bnb-privacy/
- Hackathon: https://www.hackquest.io/hackathons/BNB-Privacy-Hackathon
- Submission copy: [SUBMISSION.md](SUBMISSION.md)

## License

[MIT](LICENSE) © 2026 Paulo Cesar Garcia Jr. (NoFalta)
