/**
 * Deploys NoFaltaConfidentialPOS to BNB Smart Chain testnet (chainId 97), bound to Zama cUSDCMock.
 *
 * Usage:
 *   export DEPLOYER_PRIVATE_KEY=0x...        # funded with free tBNB from a BSC testnet faucet
 *   export BSC_TESTNET_RPC_URL=https://bsc-testnet-rpc.publicnode.com   # optional
 *   npm run deploy:bsc-testnet
 *
 * Writes deployments/bsc-testnet.json and docs/deployment.json (read by the GitHub Pages demo).
 */
import { network } from 'hardhat';
import { formatEther } from 'viem';
import fs from 'node:fs';
import path from 'node:path';

const CUSDC_MOCK = '0xbD875FBC6048461f703691793049Da082CeF9e78' as const;

async function main() {
  if (!process.env.DEPLOYER_PRIVATE_KEY) {
    throw new Error('Set DEPLOYER_PRIVATE_KEY to a test account funded with tBNB (BSC testnet faucet).');
  }
  const connection = await network.connect('bscTestnet' as never);
  const { viem } = connection as any;
  const publicClient = await viem.getPublicClient();
  const [deployer] = await viem.getWalletClients();
  const chainId = await publicClient.getChainId();
  if (chainId !== 97) throw new Error('Expected BSC testnet chainId 97, got ' + chainId);

  const balance = await publicClient.getBalance({ address: deployer.account.address });
  console.log('Deployer:', deployer.account.address, 'balance:', formatEther(balance), 'tBNB');
  if (balance === 0n) throw new Error('Deployer has 0 tBNB. Fund it from a BSC testnet faucet and retry.');

  const code = await publicClient.getCode({ address: CUSDC_MOCK });
  if (!code || code === '0x') throw new Error('cUSDCMock not found on this RPC');

  const pos = await viem.deployContract('NoFaltaConfidentialPOS', [CUSDC_MOCK]);
  console.log('NoFaltaConfidentialPOS deployed at:', pos.address);

  const bound = await pos.read.cusdc();
  const protocolId = await pos.read.confidentialProtocolId();
  console.log('Bound confidential token:', bound, '| confidentialProtocolId:', protocolId.toString());

  const out = {
    network: 'bscTestnet',
    chainId,
    pos: pos.address,
    cusdc: CUSDC_MOCK,
    deployer: deployer.account.address,
    deploymentTx: pos.deploymentTransaction?.hash ?? null,
    deployedAt: new Date().toISOString(),
    explorer: 'https://testnet.bscscan.com/address/' + pos.address,
  };
  fs.mkdirSync('deployments', { recursive: true });
  fs.writeFileSync(path.join('deployments', 'bsc-testnet.json'), JSON.stringify(out, null, 2));
  fs.writeFileSync(path.join('docs', 'deployment.json'), JSON.stringify(out, null, 2));
  console.log('Saved deployments/bsc-testnet.json and docs/deployment.json');
  console.log('Verify: npx hardhat verify --network bscTestnet ' + pos.address + ' ' + CUSDC_MOCK);
}

main().catch((e) => {
  console.error(e.message ?? e);
  process.exit(1);
});
