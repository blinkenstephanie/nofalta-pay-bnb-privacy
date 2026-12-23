// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {euint64} from "@fhevm/solidity/lib/FHE.sol";

/// @title IERC7984Minimal
/// @notice Minimal subset of the ERC-7984 confidential token interface used by NoFalta Pay Confidential.
/// @dev Matches the Zama cUSDCMock confidential wrapper deployed on BNB Smart Chain testnet
///      (0xbD875FBC6048461f703691793049Da082CeF9e78). Encrypted handles are passed as euint64.
interface IERC7984Minimal {
    function confidentialTransfer(address to, euint64 amount) external returns (euint64 transferred);

    function confidentialTransferFrom(address from, address to, euint64 amount) external returns (euint64 transferred);

    function confidentialBalanceOf(address account) external view returns (euint64);

    function isOperator(address holder, address spender) external view returns (bool);

    function setOperator(address operator, uint48 until) external;
}
