# HackQuest Submission: BNB Chain Privacy Hackathon

Ready-to-paste fields for https://www.hackquest.io/hackathons/BNB-Privacy-Hackathon

## Project Title

NoFalta Confidential POS: Private Stablecoin Checkout for Bars, Restaurants & Shops

## Tagline

Accept stablecoins at the counter without publishing your daily revenue, ticket sizes or supplier margins on-chain, powered by Zama FHE on BNB Chain.

## Track

**Zama Track ($10K)**: built on the real Zama FHEVM (`@fhevm/solidity` 0.14.9, `ZamaBscConfig`) and Zama's ERC-7984 `cUSDCMock` `0xbD875FBC6048461f703691793049Da082CeF9e78` on BSC Testnet (chainId 97).

### Why it deserves the Zama Track prize

- **Real FHE, not a mock-only demo.** Invoice prices, revenue, balances, SKU counters, cashback and payment outcomes are `euint64`/`ebool` ciphertexts computed homomorphically (encrypted discount math, encrypted equality checks, encrypted accumulation).
- **ACL privacy is the product.** Only the merchant can decrypt revenue and SKU analytics; the merchant can grant and revoke an accountant view key; suppliers decrypt only their own pool; payers decrypt only their own cashback. Test 12 proves a competitor cannot decrypt.
- **Privacy that survives side channels.** A wrong-amount payment is silently refunded and the outcome stays encrypted, so success or failure never leaks publicly.
- **A real market need.** Hospitality merchants won't adopt on-chain payments if competitors can read the till. Confidential POS removes that blocker for BNB Chain stablecoin payments.
- **Shipped and tested.** 18/18 Hardhat tests passing, 0 TypeScript errors, an interactive GitHub Pages demo, and a deploy script targeting BSC testnet.

## Full Description

**Problem.** Public blockchains expose every payment. A bar or restaurant accepting stablecoins lets any competitor compute its daily revenue, average ticket and peak hours, and lets suppliers and rivals see discounts and margins. That transparency is a deal-breaker for hospitality merchants.

**Solution.** NoFalta Confidential POS is a countertop checkout layer for bars, restaurants and shops in Spain and Portugal. The merchant opens an invoice whose list price is encrypted by the terminal. Inventory-driven SKU discounts are applied homomorphically. The customer scans a QR code and pays in Zama's ERC-7984 confidential cUSDC, either with `confidentialTransferAndCall` (QR path) or `setOperator` + `payInvoice` (operator path). Settlement credits the merchant's encrypted revenue and per-SKU counters. Suppliers can fund confidential SKU cashback pools that pay customers encrypted loyalty cashback. The merchant withdraws confidentially to a settlement address, and can grant an accountant a view key.

**What the public sees:** ciphertext handles and merchant/invoice metadata only. **What the merchant sees:** decrypted revenue, balance, SKU units, SKU revenue and discounts.

**No hardware swap:** the QR payload `nofalta://confidential-pay?chainId=97&token=…&pos=…&invoice=…` works with any phone wallet.

**Tech:** Solidity 0.8.27, Zama FHEVM (`@fhevm/solidity` 0.14.9), ERC-7984 confidential tokens, Hardhat 3 + `@fhevm/hardhat-plugin-v3`, viem, static demo on GitHub Pages.

**Links**
- Repo: https://github.com/blinkenstephanie/nofalta-pay-bnb-privacy
- Demo: https://blinkenstephanie.github.io/nofalta-pay-bnb-privacy/
- Product: https://nofalta.com

## 3-minute Demo Video Script

**0:00–0:25 | The leak**
"If a bar accepts stablecoins on a public chain, anyone can watch its wallet and work out its daily revenue. Competitors learn its busy hours; suppliers learn its margins. That's why hospitality merchants hesitate to go on-chain."

**0:25–0:50 | The fix**
"NoFalta Confidential POS runs checkout on Zama's Fully Homomorphic Encryption on BNB Chain. Prices, payments, revenue and SKU sales stay encrypted. Only the merchant can decrypt them." Show the architecture diagram from the README.

**0:50–1:30 | Merchant flow**
Open the live demo (https://blinkenstephanie.github.io/nofalta-pay-bnb-privacy/). Register "Bar Manolo", configure SKU IPA-PINT with an inventory discount, open an invoice. Show that the stored price is a ciphertext handle. Show the generated QR code.

**1:30–2:10 | Customer flow**
Customer scans the QR and pays with confidential cUSDC. Show settlement: merchant revenue and SKU counters update as encrypted values. Then pay a wrong amount: it is silently refunded, and nothing public reveals success or failure.

**2:10–2:35 | Privacy proof**
Switch to a competitor account and try to decrypt merchant revenue: the FHEVM ACL rejects it. Grant the accountant a view key: the accountant can now read. Revoke it for future data.

**2:35–2:50 | Supplier cashback**
A supplier funds a confidential cashback pool for a SKU; the customer receives encrypted loyalty cashback.

**2:50–3:00 | Close**
Show the test run: "18 of 18 tests passing, including ACL privacy enforcement." "NoFalta Confidential POS: private by default, built on Zama FHE and BNB Chain. nofalta.com."

## X Thread Copy

**1/**
Bars and restaurants won't accept stablecoins if the whole street can read their till. 🍺
Public chains expose daily revenue, ticket sizes and supplier margins.
So we built **NoFalta Confidential POS** on @zama FHE + BNB Chain. 🧵

**2/**
The merchant opens an invoice with an **encrypted** price. Inventory-driven SKU discounts are applied homomorphically. The customer scans a QR and pays in confidential ERC-7984 cUSDC. No hardware swap.

**3/**
Revenue, balance, per-SKU sales and supplier cashback pools are all FHE ciphertexts. Only the merchant (plus an accountant they authorize) can decrypt. A competitor trying to decrypt gets rejected by the ACL. ✅

**4/**
Wrong amount? The payment is **silently refunded**, and even success/failure stays encrypted. No side-channel leak.

**5/**
18/18 tests passing. Live demo: https://blinkenstephanie.github.io/nofalta-pay-bnb-privacy/
Code: https://github.com/blinkenstephanie/nofalta-pay-bnb-privacy
Product: https://nofalta.com
Built for the BNB Chain Privacy Hackathon, Zama Track. #BNBChain #FHE #Zama
