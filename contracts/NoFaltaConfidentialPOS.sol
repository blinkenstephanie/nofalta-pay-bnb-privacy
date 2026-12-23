// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {FHE, ebool, euint64, externalEuint64} from "@fhevm/solidity/lib/FHE.sol";
import {ZamaBscConfig} from "@fhevm/solidity/config/ZamaConfig.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC7984Minimal} from "./interfaces/IERC7984Minimal.sol";
import {IERC7984Receiver} from "./interfaces/IERC7984Receiver.sol";

/// @title NoFaltaConfidentialPOS
/// @author Paulo Cesar Garcia Jr. (NoFalta - https://nofalta.com)
/// @notice Confidential merchant POS checkout and encrypted-revenue protocol for bars, restaurants and shops,
///         built with the Zama Protocol (FHEVM) for BNB Smart Chain.
///
/// @dev Privacy model
///  - Customers pay invoices in an ERC-7984 confidential stablecoin (Zama cUSDCMock on BSC testnet).
///    Transfer amounts are FHE ciphertexts; the public chain only sees handles.
///  - The invoice price is stored ENCRYPTED (the merchant terminal posts an encrypted list price), so
///    competitors cannot read ticket sizes, daily revenue or supplier margins.
///  - Merchant cumulative revenue, withdrawable balance, per-SKU sales counters and supplier-funded
///    incentive-pool balances are euint64 ciphertexts.
///  - The FHEVM ACL decides who can decrypt: only the merchant (plus viewers the merchant explicitly grants,
///    e.g. an accountant) can user-decrypt merchant revenue; the supplier can decrypt its pool balance;
///    the payer can decrypt its own cashback and payment outcome.
///  - Whether a payment matched the encrypted price is itself encrypted. A non-matching payment is silently
///    refunded in full, so success/failure never leaks on chain.
///
/// @dev Payment paths
///  1. QR / transfer-and-call: the customer calls
///     cUSDC.confidentialTransferAndCall(pos, encAmount, proof, abi.encode(invoiceId)).
///     If the hook returns encrypted false the token refunds the customer.
///  2. Operator pull: the customer calls cUSDC.setOperator(pos, expiry) once, then pos.payInvoice(...).
///     The POS refunds a non-matching payment itself.
///
/// @dev A payment is accepted only if it EXACTLY equals the encrypted amount due. Confidential tokens silently
///      move 0 when the payer lacks funds, so an "at least" check would still accept a zero transfer.
contract NoFaltaConfidentialPOS is ZamaBscConfig, IERC7984Receiver, ReentrancyGuard {
    uint16 public constant MAX_DISCOUNT_BPS = 5_000; // 50%
    uint16 public constant BPS_DENOMINATOR = 10_000;
    bytes32 public constant SUPPLIER_TAG = keccak256("NOFALTA_POOL");

    /// @notice ERC-7984 confidential stablecoin accepted at checkout.
    IERC7984Minimal public immutable cusdc;

    enum InvoiceStatus {
        None,
        Open,
        Paid,
        Cancelled
    }

    struct Merchant {
        address owner;
        address settlementAddress;
        string name;
        string posSystem;
        uint64 registeredAt;
        uint64 invoicesCreated;
        uint64 paymentsProcessed;
        bool registered;
        euint64 revenue; // cumulative accepted sales
        euint64 balance; // withdrawable confidential balance held by this contract
        euint64 withdrawn; // cumulative confidential withdrawals
        euint64 cashbackFunded; // supplier-funded cashback paid to this merchant's customers
    }

    struct Sku {
        bool registered;
        uint16 discountBps; // inventory-driven discount (e.g. slow-moving stock rebate)
        uint64 listPrice; // optional public menu price (6 decimals)
        string code;
        euint64 unitsSold;
        euint64 revenue;
        euint64 discountGiven;
    }

    struct Invoice {
        uint256 id;
        address merchant;
        bytes32 skuKey;
        uint64 createdAt;
        uint64 expiresAt;
        InvoiceStatus status;
        address payer;
        euint64 listPrice;
        euint64 amountDue; // after SKU discount
        euint64 discount;
        euint64 cashback;
        ebool accepted;
    }

    struct IncentivePool {
        uint256 id;
        address supplier;
        address merchant;
        bytes32 skuKey;
        uint16 cashbackBps;
        bool active;
        euint64 balance;
        euint64 distributed;
    }

    uint256 public nextInvoiceId = 1;
    uint256 public nextPoolId = 1;

    mapping(address => Merchant) private _merchants;
    mapping(address => address[]) private _merchantViewers;
    mapping(address => mapping(address => bool)) public isMerchantViewer;
    mapping(address => mapping(bytes32 => Sku)) private _skus;
    mapping(uint256 => Invoice) private _invoices;
    mapping(uint256 => IncentivePool) private _pools;
    mapping(address => mapping(bytes32 => uint256)) public poolForSku;
    mapping(address => mapping(address => euint64)) private _loyalty;
    mapping(address => euint64) private _pendingSupplierFunds;
    address[] private _merchantList;

    event MerchantRegistered(address indexed merchant, string name, string posSystem);
    event SettlementAddressUpdated(address indexed merchant, address indexed settlementAddress);
    event ViewerGranted(address indexed merchant, address indexed viewer);
    event ViewerRevoked(address indexed merchant, address indexed viewer);
    event SkuConfigured(address indexed merchant, bytes32 indexed skuKey, string skuCode, uint16 discountBps);
    event InvoiceCreated(uint256 indexed invoiceId, address indexed merchant, bytes32 indexed skuKey, uint64 expiresAt);
    event InvoicePaymentProcessed(uint256 indexed invoiceId, address indexed merchant, address indexed payer);
    event InvoiceCancelled(uint256 indexed invoiceId, address indexed merchant);
    event MerchantWithdrawal(address indexed merchant, address indexed to);
    event PoolCreated(
        uint256 indexed poolId,
        address indexed supplier,
        address indexed merchant,
        bytes32 skuKey,
        uint16 cashbackBps
    );
    event PoolFunded(uint256 indexed poolId, address indexed supplier);
    event PoolStatusChanged(uint256 indexed poolId, bool active);
    event SupplierFundsReceived(address indexed supplier);
    event SupplierFundsClaimed(uint256 indexed poolId, address indexed supplier);

    error MerchantAlreadyRegistered();
    error MerchantNotRegistered();
    error ZeroAddress();
    error InvalidSku();
    error SkuNotRegistered();
    error DiscountTooHigh();
    error CashbackTooHigh();
    error InvoiceNotFound();
    error InvoiceNotOpen();
    error InvoiceExpired();
    error NotInvoiceMerchant();
    error OnlyConfidentialToken();
    error InvalidCallbackData();
    error PoolNotFound();
    error NotPoolSupplier();

    constructor(address cusdc_) {
        if (cusdc_ == address(0)) revert ZeroAddress();
        cusdc = IERC7984Minimal(cusdc_);
    }

    // ---------------------------------------------------------------------
    // Merchant setup
    // ---------------------------------------------------------------------

    function registerMerchant(string calldata name, string calldata posSystem) external {
        if (_merchants[msg.sender].registered) revert MerchantAlreadyRegistered();
        Merchant storage m = _merchants[msg.sender];
        m.owner = msg.sender;
        m.settlementAddress = msg.sender;
        m.name = name;
        m.posSystem = posSystem;
        m.registeredAt = uint64(block.timestamp);
        m.registered = true;
        _merchantList.push(msg.sender);
        emit MerchantRegistered(msg.sender, name, posSystem);
    }

    function setSettlementAddress(address settlementAddress) external {
        _onlyMerchant(msg.sender);
        if (settlementAddress == address(0)) revert ZeroAddress();
        _merchants[msg.sender].settlementAddress = settlementAddress;
        emit SettlementAddressUpdated(msg.sender, settlementAddress);
    }

    /// @notice Grants a viewer (accountant, auditor, co-owner) decryption rights over the merchant's current handles.
    /// @dev Every refreshed handle re-grants all current viewers.
    function grantViewer(address viewer) external {
        _onlyMerchant(msg.sender);
        if (viewer == address(0)) revert ZeroAddress();
        if (!isMerchantViewer[msg.sender][viewer]) {
            isMerchantViewer[msg.sender][viewer] = true;
            _merchantViewers[msg.sender].push(viewer);
        }
        _refreshMerchantTotals(msg.sender);
        emit ViewerGranted(msg.sender, viewer);
    }

    /// @notice Stops granting a viewer access to FUTURE handles (ACL grants on existing handles are permanent).
    function revokeViewer(address viewer) external {
        _onlyMerchant(msg.sender);
        isMerchantViewer[msg.sender][viewer] = false;
        emit ViewerRevoked(msg.sender, viewer);
    }

    /// @notice Registers or updates a SKU. discountBps is the inventory-driven discount for slow-moving stock.
    function configureSku(
        string calldata skuCode,
        uint64 listPrice,
        uint16 discountBps
    ) external returns (bytes32 skuKey) {
        _onlyMerchant(msg.sender);
        if (bytes(skuCode).length == 0) revert InvalidSku();
        if (discountBps > MAX_DISCOUNT_BPS) revert DiscountTooHigh();
        skuKey = skuKeyOf(skuCode);
        Sku storage s = _skus[msg.sender][skuKey];
        if (!s.registered) {
            s.registered = true;
            s.code = skuCode;
        }
        s.listPrice = listPrice;
        s.discountBps = discountBps;
        emit SkuConfigured(msg.sender, skuKey, skuCode, discountBps);
    }

    // ---------------------------------------------------------------------
    // Invoices
    // ---------------------------------------------------------------------

    /// @notice Opens an invoice whose list price is ENCRYPTED by the merchant terminal (full ticket confidentiality).
    /// @dev The SKU discount is applied homomorphically: amountDue = listPrice - listPrice * discountBps / 10000.
    function createInvoice(
        string calldata skuCode,
        externalEuint64 encryptedListPrice,
        bytes calldata inputProof,
        uint64 ttlSeconds
    ) external returns (uint256 invoiceId) {
        _onlyMerchant(msg.sender);
        if (bytes(skuCode).length == 0) revert InvalidSku();
        euint64 listPrice = FHE.fromExternal(encryptedListPrice, inputProof);
        invoiceId = _openInvoice(msg.sender, skuKeyOf(skuCode), skuCode, listPrice, ttlSeconds);
    }

    /// @notice Opens an invoice from the SKU's public menu price (for merchants that publish menu prices).
    function createInvoiceFromSkuPrice(string calldata skuCode, uint64 ttlSeconds) external returns (uint256 invoiceId) {
        _onlyMerchant(msg.sender);
        Sku storage s = _skus[msg.sender][skuKeyOf(skuCode)];
        if (!s.registered) revert SkuNotRegistered();
        invoiceId = _openInvoice(msg.sender, skuKeyOf(skuCode), skuCode, FHE.asEuint64(s.listPrice), ttlSeconds);
    }

    function cancelInvoice(uint256 invoiceId) external {
        Invoice storage inv = _invoices[invoiceId];
        if (inv.status == InvoiceStatus.None) revert InvoiceNotFound();
        if (inv.merchant != msg.sender) revert NotInvoiceMerchant();
        if (inv.status != InvoiceStatus.Open) revert InvoiceNotOpen();
        inv.status = InvoiceStatus.Cancelled;
        emit InvoiceCancelled(invoiceId, msg.sender);
    }

    // ---------------------------------------------------------------------
    // Confidential checkout
    // ---------------------------------------------------------------------

    /// @notice ERC-7984 hook. Customers pay with
    ///         cUSDC.confidentialTransferAndCall(pos, encAmount, proof, abi.encode(invoiceId)).
    ///         Suppliers push pool funds with data = abi.encode(uint256 0, SUPPLIER_TAG).
    function onConfidentialTransferReceived(
        address,
        address from,
        euint64 amount,
        bytes calldata data
    ) external nonReentrant returns (ebool) {
        if (msg.sender != address(cusdc)) revert OnlyConfidentialToken();

        ebool accepted;
        if (data.length == 32) {
            uint256 invoiceId = abi.decode(data, (uint256));
            accepted = _settleInvoice(invoiceId, from, amount);
        } else if (data.length == 64) {
            (, bytes32 tag) = abi.decode(data, (uint256, bytes32));
            if (tag != SUPPLIER_TAG) revert InvalidCallbackData();
            _pendingSupplierFunds[from] = FHE.add(_pendingSupplierFunds[from], amount);
            FHE.allowThis(_pendingSupplierFunds[from]);
            FHE.allow(_pendingSupplierFunds[from], from);
            emit SupplierFundsReceived(from);
            accepted = FHE.asEbool(true);
        } else {
            revert InvalidCallbackData();
        }

        // The token must be allowed to read the decision to execute an encrypted refund.
        FHE.allowThis(accepted);
        FHE.allow(accepted, msg.sender);
        return accepted;
    }

    /// @notice Operator-pull checkout: the customer first calls cUSDC.setOperator(pos, expiry).
    function payInvoice(
        uint256 invoiceId,
        externalEuint64 encryptedAmount,
        bytes calldata inputProof
    ) external nonReentrant {
        Invoice storage inv = _invoices[invoiceId];
        if (inv.status == InvoiceStatus.None) revert InvoiceNotFound();
        if (inv.status != InvoiceStatus.Open) revert InvoiceNotOpen();

        euint64 requested = FHE.fromExternal(encryptedAmount, inputProof);
        FHE.allowTransient(requested, address(cusdc));
        euint64 received = cusdc.confidentialTransferFrom(msg.sender, address(this), requested);

        ebool accepted = _settleInvoice(invoiceId, msg.sender, received);

        euint64 refund = FHE.select(accepted, FHE.asEuint64(0), received);
        FHE.allowThis(refund);
        FHE.allowTransient(refund, address(cusdc));
        cusdc.confidentialTransfer(msg.sender, refund);
    }

    // ---------------------------------------------------------------------
    // Merchant settlement
    // ---------------------------------------------------------------------

    /// @notice Merchant withdraws an encrypted amount of its confidential balance to its settlement address.
    /// @dev If the requested amount exceeds the balance nothing moves (silent, like ERC-7984 transfers).
    function withdraw(externalEuint64 encryptedAmount, bytes calldata inputProof) external nonReentrant {
        _onlyMerchant(msg.sender);
        Merchant storage m = _merchants[msg.sender];
        euint64 requested = FHE.fromExternal(encryptedAmount, inputProof);

        ebool ok = FHE.le(requested, m.balance);
        euint64 amount = FHE.select(ok, requested, FHE.asEuint64(0));

        m.balance = FHE.sub(m.balance, amount);
        m.withdrawn = FHE.add(m.withdrawn, amount);
        _refreshMerchantTotals(msg.sender);

        FHE.allowThis(amount);
        FHE.allow(amount, msg.sender);
        FHE.allowTransient(amount, address(cusdc));
        cusdc.confidentialTransfer(m.settlementAddress, amount);
        emit MerchantWithdrawal(msg.sender, m.settlementAddress);
    }

    // ---------------------------------------------------------------------
    // Supplier-funded SKU incentive pools
    // ---------------------------------------------------------------------

    function createIncentivePool(
        address merchant,
        string calldata skuCode,
        uint16 cashbackBps
    ) external returns (uint256 poolId) {
        if (!_merchants[merchant].registered) revert MerchantNotRegistered();
        if (cashbackBps == 0 || cashbackBps > MAX_DISCOUNT_BPS) revert CashbackTooHigh();
        if (bytes(skuCode).length == 0) revert InvalidSku();
        bytes32 skuKey = skuKeyOf(skuCode);
        poolId = nextPoolId++;
        IncentivePool storage p = _pools[poolId];
        p.id = poolId;
        p.supplier = msg.sender;
        p.merchant = merchant;
        p.skuKey = skuKey;
        p.cashbackBps = cashbackBps;
        p.active = true;
        poolForSku[merchant][skuKey] = poolId;
        emit PoolCreated(poolId, msg.sender, merchant, skuKey, cashbackBps);
    }

    /// @notice Supplier funds a pool with an encrypted cUSDC amount (supplier must set this POS as operator).
    function fundPool(uint256 poolId, externalEuint64 encryptedAmount, bytes calldata inputProof) external nonReentrant {
        IncentivePool storage p = _pools[poolId];
        if (p.id == 0) revert PoolNotFound();
        if (p.supplier != msg.sender) revert NotPoolSupplier();
        euint64 requested = FHE.fromExternal(encryptedAmount, inputProof);
        FHE.allowTransient(requested, address(cusdc));
        euint64 received = cusdc.confidentialTransferFrom(msg.sender, address(this), requested);
        p.balance = FHE.add(p.balance, received);
        _refreshPool(poolId);
        emit PoolFunded(poolId, msg.sender);
    }

    /// @notice Moves supplier funds pushed through confidentialTransferAndCall into one of the supplier's pools.
    function claimSupplierFunding(uint256 poolId) external nonReentrant {
        IncentivePool storage p = _pools[poolId];
        if (p.id == 0) revert PoolNotFound();
        if (p.supplier != msg.sender) revert NotPoolSupplier();
        euint64 pending = _pendingSupplierFunds[msg.sender];
        _pendingSupplierFunds[msg.sender] = FHE.asEuint64(0);
        FHE.allowThis(_pendingSupplierFunds[msg.sender]);
        p.balance = FHE.add(p.balance, pending);
        _refreshPool(poolId);
        emit SupplierFundsClaimed(poolId, msg.sender);
    }

    function setPoolActive(uint256 poolId, bool active) external {
        IncentivePool storage p = _pools[poolId];
        if (p.id == 0) revert PoolNotFound();
        if (p.supplier != msg.sender) revert NotPoolSupplier();
        p.active = active;
        emit PoolStatusChanged(poolId, active);
    }

    // ---------------------------------------------------------------------
    // Encrypted views (return handles; decryption is enforced by the FHEVM ACL)
    // ---------------------------------------------------------------------

    function merchantRevenue(address merchant) external view returns (euint64) {
        return _merchants[merchant].revenue;
    }

    function merchantBalance(address merchant) external view returns (euint64) {
        return _merchants[merchant].balance;
    }

    function merchantWithdrawn(address merchant) external view returns (euint64) {
        return _merchants[merchant].withdrawn;
    }

    function merchantCashbackFunded(address merchant) external view returns (euint64) {
        return _merchants[merchant].cashbackFunded;
    }

    function skuUnitsSold(address merchant, string calldata skuCode) external view returns (euint64) {
        return _skus[merchant][skuKeyOf(skuCode)].unitsSold;
    }

    function skuRevenue(address merchant, string calldata skuCode) external view returns (euint64) {
        return _skus[merchant][skuKeyOf(skuCode)].revenue;
    }

    function skuDiscountGiven(address merchant, string calldata skuCode) external view returns (euint64) {
        return _skus[merchant][skuKeyOf(skuCode)].discountGiven;
    }

    function invoiceAmountDue(uint256 invoiceId) external view returns (euint64) {
        return _invoices[invoiceId].amountDue;
    }

    function invoiceListPrice(uint256 invoiceId) external view returns (euint64) {
        return _invoices[invoiceId].listPrice;
    }

    function invoiceDiscount(uint256 invoiceId) external view returns (euint64) {
        return _invoices[invoiceId].discount;
    }

    function invoiceCashback(uint256 invoiceId) external view returns (euint64) {
        return _invoices[invoiceId].cashback;
    }

    function invoiceOutcome(uint256 invoiceId) external view returns (ebool) {
        return _invoices[invoiceId].accepted;
    }

    function poolBalance(uint256 poolId) external view returns (euint64) {
        return _pools[poolId].balance;
    }

    function poolDistributed(uint256 poolId) external view returns (euint64) {
        return _pools[poolId].distributed;
    }

    function loyaltyCredit(address merchant, address customer) external view returns (euint64) {
        return _loyalty[merchant][customer];
    }

    function pendingSupplierFunds(address supplier) external view returns (euint64) {
        return _pendingSupplierFunds[supplier];
    }

    // ---------------------------------------------------------------------
    // Public (non-sensitive) views
    // ---------------------------------------------------------------------

    function getMerchant(
        address merchant
    )
        external
        view
        returns (
            bool registered,
            address settlementAddress,
            string memory name,
            string memory posSystem,
            uint64 invoicesCreated,
            uint64 paymentsProcessed
        )
    {
        Merchant storage m = _merchants[merchant];
        return (m.registered, m.settlementAddress, m.name, m.posSystem, m.invoicesCreated, m.paymentsProcessed);
    }

    function getSku(
        address merchant,
        string calldata skuCode
    ) external view returns (bool registered, uint64 listPrice, uint16 discountBps) {
        Sku storage s = _skus[merchant][skuKeyOf(skuCode)];
        return (s.registered, s.listPrice, s.discountBps);
    }

    function getInvoice(
        uint256 invoiceId
    )
        external
        view
        returns (
            address merchant,
            bytes32 skuKey,
            InvoiceStatus status,
            address payer,
            uint64 createdAt,
            uint64 expiresAt
        )
    {
        Invoice storage inv = _invoices[invoiceId];
        return (inv.merchant, inv.skuKey, inv.status, inv.payer, inv.createdAt, inv.expiresAt);
    }

    function getPool(
        uint256 poolId
    ) external view returns (address supplier, address merchant, bytes32 skuKey, uint16 cashbackBps, bool active) {
        IncentivePool storage p = _pools[poolId];
        return (p.supplier, p.merchant, p.skuKey, p.cashbackBps, p.active);
    }

    function merchantCount() external view returns (uint256) {
        return _merchantList.length;
    }

    /// @notice Payload the POS terminal puts in the checkout QR (no hardware swap: any phone wallet can scan it).
    function qrPayload(uint256 invoiceId) external view returns (string memory) {
        Invoice storage inv = _invoices[invoiceId];
        if (inv.status == InvoiceStatus.None) revert InvoiceNotFound();
        return
            string.concat(
                "nofalta://confidential-pay?chainId=",
                _toString(block.chainid),
                "&token=",
                _toHex(address(cusdc)),
                "&pos=",
                _toHex(address(this)),
                "&invoice=",
                _toString(invoiceId)
            );
    }

    function skuKeyOf(string memory skuCode) public pure returns (bytes32) {
        return keccak256(bytes(skuCode));
    }

    // ---------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------

    function _openInvoice(
        address merchant,
        bytes32 skuKey,
        string calldata skuCode,
        euint64 listPrice,
        uint64 ttlSeconds
    ) internal returns (uint256 invoiceId) {
        Sku storage s = _skus[merchant][skuKey];
        if (!s.registered) {
            s.registered = true;
            s.code = skuCode;
        }
        uint16 bps = s.discountBps;
        euint64 discount = bps == 0
            ? FHE.asEuint64(0)
            : FHE.div(FHE.mul(listPrice, uint64(bps)), uint64(BPS_DENOMINATOR));
        euint64 amountDue = FHE.sub(listPrice, discount);

        invoiceId = nextInvoiceId++;
        Invoice storage inv = _invoices[invoiceId];
        inv.id = invoiceId;
        inv.merchant = merchant;
        inv.skuKey = skuKey;
        inv.createdAt = uint64(block.timestamp);
        inv.expiresAt = ttlSeconds == 0 ? type(uint64).max : uint64(block.timestamp) + ttlSeconds;
        inv.status = InvoiceStatus.Open;
        inv.listPrice = listPrice;
        inv.amountDue = amountDue;
        inv.discount = discount;

        FHE.allowThis(listPrice);
        FHE.allowThis(discount);
        FHE.allowThis(amountDue);
        FHE.allow(listPrice, merchant);
        FHE.allow(discount, merchant);
        FHE.allow(amountDue, merchant);

        _merchants[merchant].invoicesCreated += 1;
        emit InvoiceCreated(invoiceId, merchant, skuKey, inv.expiresAt);
    }

    /// @dev Core settlement. "received" is the confidential amount actually moved into this contract.
    function _settleInvoice(uint256 invoiceId, address payer, euint64 received) internal returns (ebool accepted) {
        Invoice storage inv = _invoices[invoiceId];
        if (inv.status == InvoiceStatus.None) revert InvoiceNotFound();
        if (inv.status != InvoiceStatus.Open) revert InvoiceNotOpen();
        if (block.timestamp > inv.expiresAt) revert InvoiceExpired();

        accepted = FHE.eq(received, inv.amountDue);
        euint64 credited = FHE.select(accepted, received, FHE.asEuint64(0));

        address merchant = inv.merchant;
        Merchant storage m = _merchants[merchant];
        m.revenue = FHE.add(m.revenue, credited);
        m.balance = FHE.add(m.balance, credited);
        _refreshMerchantTotals(merchant);

        Sku storage s = _skus[merchant][inv.skuKey];
        s.unitsSold = FHE.add(s.unitsSold, FHE.select(accepted, FHE.asEuint64(1), FHE.asEuint64(0)));
        s.revenue = FHE.add(s.revenue, credited);
        s.discountGiven = FHE.add(s.discountGiven, FHE.select(accepted, inv.discount, FHE.asEuint64(0)));
        FHE.allowThis(s.unitsSold);
        FHE.allowThis(s.revenue);
        FHE.allowThis(s.discountGiven);
        _allowMerchantReaders(merchant, s.unitsSold);
        _allowMerchantReaders(merchant, s.revenue);
        _allowMerchantReaders(merchant, s.discountGiven);

        euint64 cashback = _payCashback(merchant, inv.skuKey, payer, credited, accepted);

        inv.status = InvoiceStatus.Paid;
        inv.payer = payer;
        inv.accepted = accepted;
        inv.cashback = cashback;
        FHE.allowThis(accepted);
        FHE.allow(accepted, merchant);
        FHE.allow(accepted, payer);
        FHE.allowThis(cashback);
        FHE.allow(cashback, merchant);
        FHE.allow(cashback, payer);

        m.paymentsProcessed += 1;
        emit InvoicePaymentProcessed(invoiceId, merchant, payer);
    }

    function _payCashback(
        address merchant,
        bytes32 skuKey,
        address customer,
        euint64 credited,
        ebool accepted
    ) internal returns (euint64 cashback) {
        uint256 poolId = poolForSku[merchant][skuKey];
        cashback = FHE.asEuint64(0);
        if (poolId != 0) {
            IncentivePool storage p = _pools[poolId];
            if (p.active) {
                euint64 wanted = FHE.div(FHE.mul(credited, uint64(p.cashbackBps)), uint64(BPS_DENOMINATOR));
                ebool funded = FHE.ge(p.balance, wanted);
                cashback = FHE.select(funded, wanted, FHE.asEuint64(0));
                cashback = FHE.select(accepted, cashback, FHE.asEuint64(0));
                p.balance = FHE.sub(p.balance, cashback);
                p.distributed = FHE.add(p.distributed, cashback);
                _refreshPool(poolId);

                Merchant storage m = _merchants[merchant];
                m.cashbackFunded = FHE.add(m.cashbackFunded, cashback);
                FHE.allowThis(m.cashbackFunded);
                _allowMerchantReaders(merchant, m.cashbackFunded);

                FHE.allowThis(cashback);
                FHE.allowTransient(cashback, address(cusdc));
                cusdc.confidentialTransfer(customer, cashback);
            }
        }
        _loyalty[merchant][customer] = FHE.add(_loyalty[merchant][customer], cashback);
        FHE.allowThis(_loyalty[merchant][customer]);
        FHE.allow(_loyalty[merchant][customer], customer);
        FHE.allow(_loyalty[merchant][customer], merchant);
    }

    function _refreshMerchantTotals(address merchant) internal {
        Merchant storage m = _merchants[merchant];
        FHE.allowThis(m.revenue);
        FHE.allowThis(m.balance);
        FHE.allowThis(m.withdrawn);
        _allowMerchantReaders(merchant, m.revenue);
        _allowMerchantReaders(merchant, m.balance);
        _allowMerchantReaders(merchant, m.withdrawn);
    }

    function _refreshPool(uint256 poolId) internal {
        IncentivePool storage p = _pools[poolId];
        FHE.allowThis(p.balance);
        FHE.allowThis(p.distributed);
        FHE.allow(p.balance, p.supplier);
        FHE.allow(p.distributed, p.supplier);
        FHE.allow(p.balance, p.merchant);
        FHE.allow(p.distributed, p.merchant);
    }

    function _allowMerchantReaders(address merchant, euint64 handle) internal {
        if (!FHE.isInitialized(handle)) return;
        FHE.allow(handle, merchant);
        address[] storage viewers = _merchantViewers[merchant];
        for (uint256 i = 0; i < viewers.length; i++) {
            if (isMerchantViewer[merchant][viewers[i]]) {
                FHE.allow(handle, viewers[i]);
            }
        }
    }

    function _onlyMerchant(address account) internal view {
        if (!_merchants[account].registered) revert MerchantNotRegistered();
    }

    function _toString(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0";
        uint256 n = v;
        uint256 digits;
        while (n != 0) {
            digits++;
            n /= 10;
        }
        bytes memory b = new bytes(digits);
        while (v != 0) {
            digits--;
            b[digits] = bytes1(uint8(48 + (v % 10)));
            v /= 10;
        }
        return string(b);
    }

    function _toHex(address a) internal pure returns (string memory) {
        bytes16 symbols = "0123456789abcdef";
        bytes20 data = bytes20(a);
        bytes memory out = new bytes(42);
        out[0] = "0";
        out[1] = "x";
        for (uint256 i = 0; i < 20; i++) {
            out[2 + i * 2] = symbols[uint8(data[i] >> 4)];
            out[3 + i * 2] = symbols[uint8(data[i] & 0x0f)];
        }
        return string(out);
    }
}
