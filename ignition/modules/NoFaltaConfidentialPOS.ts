import { buildModule } from '@nomicfoundation/hardhat-ignition/modules';

/// Zama cUSDCMock (ERC-7984 confidential wrapper) on BNB Smart Chain testnet, chainId 97.
/// Source: https://github.com/zama-ai/protocol-registry/blob/main/testnet.md
const BSC_TESTNET_CUSDC_MOCK = '0xbD875FBC6048461f703691793049Da082CeF9e78';

export default buildModule('NoFaltaConfidentialPOSModule', (m) => {
  const cusdc = m.getParameter('cusdc', BSC_TESTNET_CUSDC_MOCK);
  const pos = m.contract('NoFaltaConfidentialPOS', [cusdc]);
  return { pos };
});
