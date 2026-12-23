// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {FHE, ebool, euint64, externalEuint64} from "@fhevm/solidity/lib/FHE.sol";
import {ZamaMultiChainConfig} from "@fhevm/solidity/config/ZamaConfig.sol";
import {IERC7984Receiver} from "../interfaces/IERC7984Receiver.sol";

/// @title MockConfidentialUSDC
/// @notice Local-test replica of the Zama ERC-7984 confidential wrapper (cUSDCMock) on BSC testnet.
/// @dev Reproduces the semantics NoFalta relies on, checked against the verified cUSDCMock source:
///      - transfers never revert on insufficient balance; they silently move 0 instead;
///      - the sender, the recipient and the token get ACL access to the transferred handle;
///      - confidentialTransferFrom requires the caller to be an operator and grants it transient access;
///      - confidentialTransferAndCall refunds the sender when the receiver hook returns encrypted false.
///      Test-only: never deployed publicly (BSC testnet uses the official cUSDCMock).
contract MockConfidentialUSDC is ZamaMultiChainConfig {
    string public constant name = "Confidential USDC Mock";
    string public constant symbol = "cUSDCMock";
    uint8 public constant decimals = 6;

    mapping(address => euint64) private _balances;
    mapping(address => mapping(address => uint48)) private _operators;

    event ConfidentialTransfer(address indexed from, address indexed to, euint64 amount);
    event OperatorSet(address indexed holder, address indexed operator, uint48 until);
    event Wrap(address indexed to, uint256 amount);

    /// @notice Test faucet mirroring cUSDCMock.wrap: credits a PUBLIC amount as confidential balance.
    function mint(address to, uint64 amount) external returns (euint64) {
        euint64 minted = FHE.asEuint64(amount);
        euint64 ptr = FHE.add(_balances[to], minted);
        FHE.allowThis(ptr);
        FHE.allow(ptr, to);
        _balances[to] = ptr;
        emit Wrap(to, amount);
        return minted;
    }

    function confidentialBalanceOf(address account) external view returns (euint64) {
        return _balances[account];
    }

    function isOperator(address holder, address spender) public view returns (bool) {
        return holder == spender || block.timestamp <= _operators[holder][spender];
    }

    function setOperator(address operator, uint48 until) external {
        _operators[msg.sender][operator] = until;
        emit OperatorSet(msg.sender, operator, until);
    }

    function confidentialTransfer(address to, externalEuint64 enc, bytes calldata proof) external returns (euint64) {
        return _transfer(msg.sender, to, FHE.fromExternal(enc, proof));
    }

    function confidentialTransfer(address to, euint64 amount) external returns (euint64) {
        require(FHE.isAllowed(amount, msg.sender), "MockCUsdc: unauthorized handle");
        return _transfer(msg.sender, to, amount);
    }

    function confidentialTransferFrom(address from, address to, euint64 amount) external returns (euint64 transferred) {
        require(FHE.isAllowed(amount, msg.sender), "MockCUsdc: unauthorized handle");
        require(isOperator(from, msg.sender), "MockCUsdc: unauthorized spender");
        transferred = _transfer(from, to, amount);
        FHE.allowTransient(transferred, msg.sender);
    }

    function confidentialTransferAndCall(
        address to,
        externalEuint64 enc,
        bytes calldata proof,
        bytes calldata data
    ) external returns (euint64 transferred) {
        euint64 sent = _transfer(msg.sender, to, FHE.fromExternal(enc, proof));
        ebool success;
        if (to.code.length > 0) {
            success = IERC7984Receiver(to).onConfidentialTransferReceived(msg.sender, msg.sender, sent, data);
            require(!FHE.isInitialized(success) || FHE.isAllowed(success, to), "MockCUsdc: unauthorized retval");
        } else {
            success = FHE.asEbool(true);
        }
        euint64 refund = _transfer(to, msg.sender, FHE.select(success, FHE.asEuint64(0), sent));
        transferred = FHE.sub(sent, refund);
    }

    function _transfer(address from, address to, euint64 amount) internal returns (euint64 transferred) {
        require(to != address(0), "MockCUsdc: zero receiver");
        ebool ok = FHE.ge(_balances[from], amount);
        transferred = FHE.select(ok, amount, FHE.asEuint64(0));

        euint64 fromPtr = FHE.sub(_balances[from], transferred);
        FHE.allowThis(fromPtr);
        FHE.allow(fromPtr, from);
        _balances[from] = fromPtr;

        euint64 toPtr = FHE.add(_balances[to], transferred);
        FHE.allowThis(toPtr);
        FHE.allow(toPtr, to);
        _balances[to] = toPtr;

        FHE.allow(transferred, from);
        FHE.allow(transferred, to);
        FHE.allowThis(transferred);
        emit ConfidentialTransfer(from, to, transferred);
    }
}
