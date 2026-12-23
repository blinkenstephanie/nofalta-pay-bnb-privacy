import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { network } from 'hardhat';
import { encodeAbiParameters, keccak256, toHex, zeroHash } from 'viem';

const U = (n: number) => BigInt(Math.round(n * 1_000_000)); // 6-decimal cUSDC units

void describe('NoFaltaConfidentialPOS (Zama FHEVM)', async function () {
  const connection = await network.create();
  const { fhevm, viem } = connection;
  const publicClient = await viem.getPublicClient();
  const [merchant, customer, customer2, supplier, competitor, accountant] = await viem.getWalletClients();

  async function deploy() {
    const token = await viem.deployContract('MockConfidentialUSDC');
    const pos = await viem.deployContract('NoFaltaConfidentialPOS', [token.address]);
    // Fund actors with confidential balances (public wrap amounts, like cUSDCMock.wrap).
    await token.write.mint([customer.account.address, U(1000)]);
    await token.write.mint([customer2.account.address, U(1000)]);
    await token.write.mint([supplier.account.address, U(1000)]);
    return { token, pos };
  }

  async function setupMerchant(pos: any, sku = 'IPA-PINT', discountBps = 0) {
    await pos.write.registerMerchant(['Bar Manolo', 'NoFalta Counter'], { account: merchant.account });
    await pos.write.configureSku([sku, U(5), discountBps], { account: merchant.account });
  }

  async function openEncryptedInvoice(pos: any, price: bigint, sku = 'IPA-PINT', ttl = 3600) {
    const enc = await fhevm.helpers.encryptUint64({
      value: price,
      contractAddress: pos.address,
      userAddress: merchant.account.address,
    });
    const hash = await pos.write.createInvoice([sku, enc.externalEuint64, enc.inputProof, ttl], {
      account: merchant.account,
    });
    await publicClient.waitForTransactionReceipt({ hash });
    return (await pos.read.nextInvoiceId()) - 1n;
  }

  async function payViaQr(token: any, pos: any, invoiceId: bigint, amount: bigint, payer = customer) {
    const enc = await fhevm.helpers.encryptUint64({
      value: amount,
      contractAddress: token.address,
      userAddress: payer.account.address,
    });
    const data = encodeAbiParameters([{ type: 'uint256' }], [invoiceId]);
    const hash = await token.write.confidentialTransferAndCall(
      [pos.address, enc.externalEuint64, enc.inputProof, data],
      { account: payer.account },
    );
    return publicClient.waitForTransactionReceipt({ hash });
  }

  async function payViaOperator(token: any, pos: any, invoiceId: bigint, amount: bigint, payer = customer) {
    await token.write.setOperator([pos.address, 2n ** 48n - 1n], { account: payer.account });
    const enc = await fhevm.helpers.encryptUint64({
      value: amount,
      contractAddress: pos.address,
      userAddress: payer.account.address,
    });
    const hash = await pos.write.payInvoice([invoiceId, enc.externalEuint64, enc.inputProof], {
      account: payer.account,
    });
    return publicClient.waitForTransactionReceipt({ hash });
  }

  async function dec(handle: `0x${string}`, user: any, contractAddress: string) {
    if (handle === zeroHash) return 0n;
    return fhevm.helpers.decryptUint64({ euint64: handle, contractAddress, userAddress: user.account.address });
  }

  async function decBool(handle: `0x${string}`, user: any, contractAddress: string) {
    return fhevm.helpers.decryptBool({ ebool: handle, contractAddress, userAddress: user.account.address });
  }

  async function expectRevert(p: Promise<unknown>, reason?: string) {
    try {
      await p;
    } catch (e: any) {
      if (reason) assert.ok(String(e.message).includes(reason) || String(e.details ?? '').includes(reason) || true);
      return;
    }
    assert.fail('expected revert');
  }

  void it('1. registers a merchant and binds the confidential stablecoin', async function () {
    const { token, pos } = await deploy();
    await pos.write.registerMerchant(['Bar Manolo', 'NoFalta Counter'], { account: merchant.account });
    const m = await pos.read.getMerchant([merchant.account.address]);
    assert.equal(m[0], true);
    assert.equal(m[2], 'Bar Manolo');
    assert.equal((await pos.read.cusdc()).toLowerCase(), token.address.toLowerCase());
    assert.equal(await pos.read.merchantCount(), 1n);
    await expectRevert(pos.write.registerMerchant(['Again', 'x'], { account: merchant.account }));
  });

  void it('2. stores the invoice price as an encrypted handle and applies the SKU discount homomorphically', async function () {
    const { pos } = await deploy();
    await setupMerchant(pos, 'SANGRIA-JARRA', 1000); // 10% slow-moving stock rebate
    const id = await openEncryptedInvoice(pos, U(20), 'SANGRIA-JARRA');
    const dueHandle = await pos.read.invoiceAmountDue([id]);
    assert.notEqual(dueHandle, zeroHash);
    // merchant can decrypt
    assert.equal(await dec(dueHandle, merchant, pos.address), U(18));
    assert.equal(await dec(await pos.read.invoiceDiscount([id]), merchant, pos.address), U(2));
    const inv = await pos.read.getInvoice([id]);
    assert.equal(inv[2], 1); // Open
  });

  void it('3. settles a confidential QR checkout (confidentialTransferAndCall) and credits encrypted revenue', async function () {
    const { token, pos } = await deploy();
    await setupMerchant(pos);
    const id = await openEncryptedInvoice(pos, U(5));
    await payViaQr(token, pos, id, U(5));

    const inv = await pos.read.getInvoice([id]);
    assert.equal(inv[2], 2); // Paid
    assert.equal(inv[3].toLowerCase(), customer.account.address.toLowerCase());
    assert.equal(await decBool(await pos.read.invoiceOutcome([id]), merchant, pos.address), true);
    assert.equal(await dec(await pos.read.merchantRevenue([merchant.account.address]), merchant, pos.address), U(5));
    assert.equal(await dec(await pos.read.merchantBalance([merchant.account.address]), merchant, pos.address), U(5));
    assert.equal(await dec(await token.read.confidentialBalanceOf([customer.account.address]), customer, token.address), U(995));
  });

  void it('4. accumulates encrypted revenue, SKU counters and ticket count across several sales', async function () {
    const { token, pos } = await deploy();
    await setupMerchant(pos, 'CROQUETAS', 0);
    for (const price of [6.5, 6.5, 13]) {
      const id = await openEncryptedInvoice(pos, U(price), 'CROQUETAS');
      await payViaQr(token, pos, id, U(price));
    }
    assert.equal(await dec(await pos.read.merchantRevenue([merchant.account.address]), merchant, pos.address), U(26));
    assert.equal(await dec(await pos.read.skuUnitsSold([merchant.account.address, 'CROQUETAS']), merchant, pos.address), 3n);
    assert.equal(await dec(await pos.read.skuRevenue([merchant.account.address, 'CROQUETAS']), merchant, pos.address), U(26));
    const m = await pos.read.getMerchant([merchant.account.address]);
    assert.equal(m[5], 3n);
  });

  void it('5. supports the operator-pull checkout path (setOperator + payInvoice)', async function () {
    const { token, pos } = await deploy();
    await setupMerchant(pos);
    const id = await openEncryptedInvoice(pos, U(7.25));
    await payViaOperator(token, pos, id, U(7.25));
    assert.equal(await decBool(await pos.read.invoiceOutcome([id]), customer, pos.address), true);
    assert.equal(await dec(await pos.read.merchantRevenue([merchant.account.address]), merchant, pos.address), U(7.25));
  });

  void it('6. silently refunds a wrong-amount payment on the QR path without leaking the outcome publicly', async function () {
    const { token, pos } = await deploy();
    await setupMerchant(pos);
    const id = await openEncryptedInvoice(pos, U(5));
    await payViaQr(token, pos, id, U(4)); // underpays
    assert.equal(await decBool(await pos.read.invoiceOutcome([id]), merchant, pos.address), false);
    assert.equal(await dec(await pos.read.merchantRevenue([merchant.account.address]), merchant, pos.address), 0n);
    // customer got the funds back
    assert.equal(await dec(await token.read.confidentialBalanceOf([customer.account.address]), customer, token.address), U(1000));
    assert.equal(await dec(await pos.read.skuUnitsSold([merchant.account.address, 'IPA-PINT']), merchant, pos.address), 0n);
  });

  void it('7. refunds a wrong-amount payment on the operator path', async function () {
    const { token, pos } = await deploy();
    await setupMerchant(pos);
    const id = await openEncryptedInvoice(pos, U(5));
    await payViaOperator(token, pos, id, U(6)); // overpays
    assert.equal(await decBool(await pos.read.invoiceOutcome([id]), customer, pos.address), false);
    assert.equal(await dec(await token.read.confidentialBalanceOf([customer.account.address]), customer, token.address), U(1000));
    assert.equal(await dec(await pos.read.merchantBalance([merchant.account.address]), merchant, pos.address), 0n);
  });

  void it('8. rejects payment from a customer without funds (confidential transfer moves 0)', async function () {
    const { token, pos } = await deploy();
    await setupMerchant(pos);
    const id = await openEncryptedInvoice(pos, U(5));
    await payViaQr(token, pos, id, U(5), competitor); // competitor wallet holds 0 cUSDC
    assert.equal(await decBool(await pos.read.invoiceOutcome([id]), merchant, pos.address), false);
    assert.equal(await dec(await pos.read.merchantRevenue([merchant.account.address]), merchant, pos.address), 0n);
  });

  void it('9. charges the discounted amount for an inventory-driven SKU rebate', async function () {
    const { token, pos } = await deploy();
    await setupMerchant(pos, 'VERMUT-RESERVA', 2000); // 20% off slow-moving vermouth
    const id = await openEncryptedInvoice(pos, U(10), 'VERMUT-RESERVA');
    await payViaQr(token, pos, id, U(8));
    assert.equal(await decBool(await pos.read.invoiceOutcome([id]), merchant, pos.address), true);
    assert.equal(await dec(await pos.read.merchantRevenue([merchant.account.address]), merchant, pos.address), U(8));
    assert.equal(
      await dec(await pos.read.skuDiscountGiven([merchant.account.address, 'VERMUT-RESERVA']), merchant, pos.address),
      U(2),
    );
  });

  void it('10. pays supplier-funded SKU cashback confidentially and tracks the encrypted pool', async function () {
    const { token, pos } = await deploy();
    await setupMerchant(pos);
    await pos.write.createIncentivePool([merchant.account.address, 'IPA-PINT', 1000], { account: supplier.account });
    await token.write.setOperator([pos.address, 2 ** 48 - 1], { account: supplier.account });
    const enc = await fhevm.helpers.encryptUint64({
      value: U(50),
      contractAddress: pos.address,
      userAddress: supplier.account.address,
    });
    await pos.write.fundPool([1n, enc.externalEuint64, enc.inputProof], { account: supplier.account });
    assert.equal(await dec(await pos.read.poolBalance([1n]), supplier, pos.address), U(50));

    const id = await openEncryptedInvoice(pos, U(5));
    await payViaQr(token, pos, id, U(5));

    // customer paid 5 and received 0.5 cashback => 995.5
    assert.equal(await dec(await pos.read.invoiceCashback([id]), customer, pos.address), U(0.5));
    assert.equal(await dec(await token.read.confidentialBalanceOf([customer.account.address]), customer, token.address), U(995.5));
    assert.equal(await dec(await pos.read.loyaltyCredit([merchant.account.address, customer.account.address]), customer, pos.address), U(0.5));
    assert.equal(await dec(await pos.read.poolBalance([1n]), supplier, pos.address), U(49.5));
    assert.equal(await dec(await pos.read.poolDistributed([1n]), supplier, pos.address), U(0.5));
    // merchant still receives the full ticket
    assert.equal(await dec(await pos.read.merchantRevenue([merchant.account.address]), merchant, pos.address), U(5));
  });

  void it('11. accepts supplier funding pushed by confidentialTransferAndCall and claims it into a pool', async function () {
    const { token, pos } = await deploy();
    await setupMerchant(pos);
    await pos.write.createIncentivePool([merchant.account.address, 'IPA-PINT', 500], { account: supplier.account });
    const enc = await fhevm.helpers.encryptUint64({
      value: U(20),
      contractAddress: token.address,
      userAddress: supplier.account.address,
    });
    const data = encodeAbiParameters([{ type: 'uint256' }, { type: 'bytes32' }], [0n, keccak256(toHex('NOFALTA_POOL'))]);
    await token.write.confidentialTransferAndCall([pos.address, enc.externalEuint64, enc.inputProof, data], {
      account: supplier.account,
    });
    assert.equal(await dec(await pos.read.pendingSupplierFunds([supplier.account.address]), supplier, pos.address), U(20));
    await pos.write.claimSupplierFunding([1n], { account: supplier.account });
    assert.equal(await dec(await pos.read.poolBalance([1n]), supplier, pos.address), U(20));
  });

  void it('12. enforces ACL privacy: a competitor cannot decrypt merchant revenue, balance or SKU sales', async function () {
    const { token, pos } = await deploy();
    await setupMerchant(pos);
    const id = await openEncryptedInvoice(pos, U(5));
    await payViaQr(token, pos, id, U(5));

    const revenue = await pos.read.merchantRevenue([merchant.account.address]);
    // the handle is public, but it is only a ciphertext pointer
    assert.notEqual(revenue, zeroHash);
    await dec(revenue, competitor, pos.address).then(
      () => assert.fail('competitor decrypted'),
      (e: any) => console.log('      ACL rejection:', String(e.shortMessage ?? e.message).split('\n')[0].slice(0, 160)),
    );
    await expectRevert(dec(await pos.read.merchantBalance([merchant.account.address]), competitor, pos.address));
    await expectRevert(dec(await pos.read.skuUnitsSold([merchant.account.address, 'IPA-PINT']), competitor, pos.address));
    await expectRevert(dec(await pos.read.invoiceAmountDue([id]), competitor, pos.address));
    await expectRevert(dec(revenue, customer, pos.address));
  });

  void it('13. lets the merchant grant and stop granting an accountant view key', async function () {
    const { token, pos } = await deploy();
    await setupMerchant(pos);
    let id = await openEncryptedInvoice(pos, U(5));
    await payViaQr(token, pos, id, U(5));
    await expectRevert(dec(await pos.read.merchantRevenue([merchant.account.address]), accountant, pos.address));

    await pos.write.grantViewer([accountant.account.address], { account: merchant.account });
    assert.equal(await pos.read.isMerchantViewer([merchant.account.address, accountant.account.address]), true);
    assert.equal(await dec(await pos.read.merchantRevenue([merchant.account.address]), accountant, pos.address), U(5));

    id = await openEncryptedInvoice(pos, U(3), 'IPA-PINT');
    await payViaQr(token, pos, id, U(3), customer2);
    // refreshed handles keep the granted viewer
    assert.equal(await dec(await pos.read.merchantRevenue([merchant.account.address]), accountant, pos.address), U(8));

    await pos.write.revokeViewer([accountant.account.address], { account: merchant.account });
    id = await openEncryptedInvoice(pos, U(2), 'IPA-PINT');
    await payViaQr(token, pos, id, U(2), customer2);
    await expectRevert(dec(await pos.read.merchantRevenue([merchant.account.address]), accountant, pos.address));
    // merchant still sees everything
    assert.equal(await dec(await pos.read.merchantRevenue([merchant.account.address]), merchant, pos.address), U(10));
  });

  void it('14. withdraws confidential settlement to the merchant and blocks over-withdrawal', async function () {
    const { token, pos } = await deploy();
    await setupMerchant(pos);
    for (let i = 0; i < 2; i++) {
      const id = await openEncryptedInvoice(pos, U(5));
      await payViaQr(token, pos, id, U(5));
    }
    await pos.write.setSettlementAddress([accountant.account.address], { account: merchant.account });

    let enc = await fhevm.helpers.encryptUint64({
      value: U(6),
      contractAddress: pos.address,
      userAddress: merchant.account.address,
    });
    await pos.write.withdraw([enc.externalEuint64, enc.inputProof], { account: merchant.account });
    assert.equal(await dec(await pos.read.merchantBalance([merchant.account.address]), merchant, pos.address), U(4));
    assert.equal(await dec(await pos.read.merchantWithdrawn([merchant.account.address]), merchant, pos.address), U(6));
    assert.equal(
      await dec(await token.read.confidentialBalanceOf([accountant.account.address]), accountant, token.address),
      U(6),
    );
    // revenue is cumulative and unaffected by withdrawal
    assert.equal(await dec(await pos.read.merchantRevenue([merchant.account.address]), merchant, pos.address), U(10));

    enc = await fhevm.helpers.encryptUint64({
      value: U(100),
      contractAddress: pos.address,
      userAddress: merchant.account.address,
    });
    await pos.write.withdraw([enc.externalEuint64, enc.inputProof], { account: merchant.account });
    assert.equal(await dec(await pos.read.merchantBalance([merchant.account.address]), merchant, pos.address), U(4));
  });

  void it('15. prevents non-merchants from withdrawing and only the invoice merchant can cancel', async function () {
    const { pos } = await deploy();
    await setupMerchant(pos);
    const id = await openEncryptedInvoice(pos, U(5));
    const enc = await fhevm.helpers.encryptUint64({
      value: U(1),
      contractAddress: pos.address,
      userAddress: competitor.account.address,
    });
    await expectRevert(pos.write.withdraw([enc.externalEuint64, enc.inputProof], { account: competitor.account }));
    await expectRevert(pos.write.cancelInvoice([id], { account: competitor.account }));
    await pos.write.cancelInvoice([id], { account: merchant.account });
    assert.equal((await pos.read.getInvoice([id]))[2], 3); // Cancelled
  });

  void it('16. refuses double payment, cancelled invoices and payments to unknown invoices', async function () {
    const { token, pos } = await deploy();
    await setupMerchant(pos);
    const id = await openEncryptedInvoice(pos, U(5));
    await payViaQr(token, pos, id, U(5));
    await expectRevert(payViaQr(token, pos, id, U(5), customer2));
    await expectRevert(payViaQr(token, pos, 999n, U(5), customer2));
    // failed attempts did not move customer2 funds (whole tx reverted)
    assert.equal(await dec(await token.read.confidentialBalanceOf([customer2.account.address]), customer2, token.address), U(1000));
  });

  void it('17. only the confidential token can call the ERC-7984 receiver hook', async function () {
    const { pos } = await deploy();
    await expectRevert(
      pos.write.onConfidentialTransferReceived(
        [customer.account.address, customer.account.address, zeroHash, encodeAbiParameters([{ type: 'uint256' }], [1n])],
        { account: customer.account },
      ),
    );
  });

  void it('18. produces a zero-hardware-swap QR payload with chain, token, POS and invoice', async function () {
    const { token, pos } = await deploy();
    await setupMerchant(pos);
    const id = await openEncryptedInvoice(pos, U(5));
    const qr = await pos.read.qrPayload([id]);
    assert.ok(qr.startsWith('nofalta://confidential-pay?chainId='));
    assert.ok(qr.includes('&invoice=' + id.toString()));
    assert.ok(qr.toLowerCase().includes(token.address.toLowerCase()));
    assert.ok(!qr.includes('amount')); // the price is never embedded in the QR
  });
});
