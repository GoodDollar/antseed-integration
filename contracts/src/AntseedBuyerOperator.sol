// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);

    function transferFrom(address from, address to, uint256 amount) external returns (bool);

    function approve(address spender, uint256 amount) external returns (bool);

    function balanceOf(address account) external view returns (uint256);
}

import {IAntseedChannels} from "./interfaces/IAntseedChannels.sol";
import {IAntseedDeposits} from "./interfaces/IAntseedDeposits.sol";
import {IAntseedRegistry} from "./interfaces/IAntseedRegistry.sol";

contract AntseedBuyerOperator is Initializable, UUPSUpgradeable {
    IAntseedRegistry public immutable registry;
    IERC20 public immutable usdc;

    address public admin;
    address public owner;
    bool private locked;
    mapping(bytes32 => bool) public usedDepositIds;
    mapping(address => uint256) public totalPrincipalDeposited;
    mapping(address => uint256) public totalBonusDeposited;
    mapping(address => uint256) public totalPrincipalWithdrawn;

    bytes32 public DOMAIN_SEPARATOR;

    mapping(address => uint256) public totalBonusWithdrawn;
    mapping(address => uint256) public principalRemaining;
    mapping(address => uint256) public bonusRemaining;
    mapping(address => uint256) public lastAccountedBalance;
    /// @dev Slot kept for upgrade-safe storage layout; the accounting migration was removed.
    mapping(address => bool) private _deprecatedBuyerAccountingMigrated;
    mapping(address => uint256) public usedNonces;
    mapping(address => uint256) public earnedBonus;
    mapping(address => uint256) public lastDepositAt;

    uint256[48] private __gap;

    uint256 public constant WITHDRAWAL_LOCK_DURATION = 14 days;
    bytes32 public constant WITHDRAW_TYPEHASH = keccak256("WithdrawPrincipal(address buyer,uint256 amount,address recipient,uint256 nonce)");
    bytes32 public constant REQUEST_CLOSE_TYPEHASH = keccak256("RequestClose(bytes32 channelId,uint256 nonce)");
    bytes32 public constant WITHDRAW_CHANNEL_TYPEHASH = keccak256("WithdrawChannel(bytes32 channelId,uint256 nonce)");
    bytes32 public constant REVOKE_OPERATOR_TYPEHASH = keccak256("RevokeOperator(address buyer,uint256 nonce)");

    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event AdminTransferred(address indexed previousAdmin, address indexed newAdmin);
    event BuyerOperatorAccepted(address indexed buyer, uint256 nonce);
    event BuyerDepositFunded(address indexed buyer, uint256 principal, uint256 bonus);
    event BuyerDepositFundedWithId(address indexed buyer, uint256 principal, uint256 bonus, string id);
    event BuyerDepositWithdrawn(address indexed buyer, address indexed recipient, uint256 amount);
    event BuyerPrincipalWithdrawn(address indexed buyer, address indexed recipient, uint256 amount);
    event BuyerBonusWithdrawn(address indexed buyer, uint256 amount);
    event BuyerDepositReclaimed(address indexed buyer, address indexed recipient, uint256 principal, uint256 bonus);
    event BuyerOperatorRevoked(address indexed buyer);
    event ChannelCloseRequested(bytes32 indexed channelId, address indexed buyer, address indexed caller);
    event ChannelWithdrawn(bytes32 indexed channelId, address indexed buyer, address indexed caller);
    event TokenSwept(address indexed token, address indexed recipient, uint256 amount);

    error NotOwner();
    error InvalidAddress();
    error InvalidAmount();
    error NotBuyerOrAdmin();
    error NotDepositsOperator();
    error TransferFailed();
    error ApproveFailed();
    error DuplicateDepositId();
    error InsufficientPrincipal();
    error InvalidSignature();
    error InvalidNonce();
    error CloseChannelsBeforeRevoke(uint256 reserved);
    error WithdrawalLocked(uint256 unlockAt);

    modifier onlyAdmin() {
        if (msg.sender != admin && msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier nonReentrant() {
        require(!locked, "REENTRANT");
        locked = true;
        _;
        locked = false;
    }

    constructor(address _registry) {
        if (_registry == address(0)) revert InvalidAddress();

        registry = IAntseedRegistry(_registry);

        address depositsAddress = registry.deposits();
        if (depositsAddress == address(0) || registry.channels() == address(0)) revert InvalidAddress();

        usdc = IERC20(IAntseedDeposits(depositsAddress).usdc());

        _disableInitializers();
    }

    function initialize(address owner_) external initializer {
        if (owner_ == address(0)) revert InvalidAddress();
        admin = owner_;
        owner = owner_;
        emit AdminTransferred(address(0), owner_);
        emit OwnershipTransferred(address(0), owner_);

        address depositsAddress = registry.deposits();
        _forceApprove(usdc, depositsAddress, type(uint256).max);

        DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("AntseedBuyerOperator"),
                keccak256("1"),
                block.chainid,
                address(this)
            )
        );
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert InvalidAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    function transferAdmin(address newAdmin) external onlyAdmin {
        if (newAdmin == address(0)) revert InvalidAddress();
        emit AdminTransferred(admin, newAdmin);
        admin = newAdmin;
    }

    function acceptBuyerOperator(address buyer, uint256 nonce, bytes calldata buyerSig) external nonReentrant onlyAdmin {
        if (buyer == address(0)) revert InvalidAddress();
        _deposits().setOperator(buyer, address(this), nonce, buyerSig);
        emit BuyerOperatorAccepted(buyer, nonce);
    }

    /// @dev Principal, bonus, and earned (non-forfeitable on withdraw) bonus left after applying usage since the last snapshot.
    ///      Usage consumes principal first and vests locked bonus proportionally to principal spent (rounded down).
    function _pendingCredits(
        address buyer
    ) internal view returns (uint256 principal, uint256 bonus, uint256 earned, uint256 available, uint256 currentBalance) {
        uint256 reserved;
        (available, reserved, ) = _deposits().getBuyerBalance(buyer);
        currentBalance = available + reserved;
        principal = principalRemaining[buyer];
        bonus = bonusRemaining[buyer];
        earned = _min(earnedBonus[buyer], bonus);
        uint256 previousBalance = lastAccountedBalance[buyer];

        if (previousBalance > currentBalance) {
            uint256 used = previousBalance - currentBalance;
            uint256 principalUsed = _min(used, principal);
            if (principalUsed > 0) {
                uint256 lockedBonus = bonus - earned;
                earned += Math.mulDiv(lockedBonus, principalUsed, principal, Math.Rounding.Floor);
                principal -= principalUsed;
            }
            uint256 bonusUsed = _min(used - principalUsed, bonus);
            bonus -= bonusUsed;
            if (earned > bonus) earned = bonus;
        }
    }

    function _accountForUsage(address buyer) internal returns (uint256 principal, uint256 bonus, uint256 earned, uint256 available) {
        uint256 currentBalance;
        (principal, bonus, earned, available, currentBalance) = _pendingCredits(buyer);
        principalRemaining[buyer] = principal;
        bonusRemaining[buyer] = bonus;
        earnedBonus[buyer] = earned;
        lastAccountedBalance[buyer] = currentBalance;
    }

    function _recordDeposit(address buyer, uint256 principal, uint256 bonus) internal {
        _accountForUsage(buyer);
        totalPrincipalDeposited[buyer] += principal;
        totalBonusDeposited[buyer] += bonus;
        principalRemaining[buyer] += principal;
        bonusRemaining[buyer] += bonus;
        lastAccountedBalance[buyer] += principal + bonus;
        lastDepositAt[buyer] = block.timestamp;
    }

    function depositFor(address buyer, uint256 principal, uint256 bonus) external nonReentrant onlyAdmin {
        if (buyer == address(0)) revert InvalidAddress();
        //revoke bonus if we are not operators
        if (_deposits().getOperator(buyer) != address(this)) bonus = 0;
        uint256 total = principal + bonus;
        if (total == 0) revert InvalidAmount();

        _recordDeposit(buyer, principal, bonus);
        _deposits().deposit(buyer, total);
        emit BuyerDepositFunded(buyer, principal, bonus);
    }

    function depositForWithId(address buyer, uint256 principal, uint256 bonus, string calldata id) external nonReentrant onlyAdmin {
        if (buyer == address(0)) revert InvalidAddress();
        //revoke bonus if we are not operators
        if (_deposits().getOperator(buyer) != address(this)) bonus = 0;
        uint256 total = principal + bonus;
        if (total == 0) revert InvalidAmount();
        bytes32 idHash = keccak256(bytes(id));
        if (usedDepositIds[idHash]) revert DuplicateDepositId();
        usedDepositIds[idHash] = true;

        _recordDeposit(buyer, principal, bonus);
        _deposits().deposit(buyer, total);
        emit BuyerDepositFundedWithId(buyer, principal, bonus, id);
    }

    /// @notice Withdraws principal on behalf of a buyer, authorized by their EIP-712 signature.
    ///         Forfeits ceil(lockedBonus * amount / principalRemaining) of the unearned bonus to this contract;
    ///         bonus already earned via prior principal spend remains spendable in AntSeed.
    /// @param buyer The buyer whose principal is being withdrawn.
    /// @param amount The amount in USDC micro-units to withdraw.
    /// @param recipient The address to receive the withdrawn USDC.
    /// @param buyerSig The buyer's EIP-712 signature (ECDSA, or ERC-1271 for contract wallets) authorizing this withdrawal.
    function withdrawPrincipal(address buyer, uint256 amount, address recipient, uint256 nonce, bytes calldata buyerSig) external nonReentrant {
        if (buyer == address(0) || recipient == address(0)) revert InvalidAddress();
        if (amount == 0) revert InvalidAmount();
        _useBuyerSig(buyer, nonce, keccak256(abi.encode(WITHDRAW_TYPEHASH, buyer, amount, recipient, nonce)), buyerSig);
        _requireWithdrawalUnlocked(buyer);

        _requireDepositsOperator(buyer);
        uint256 forfeit;
        uint256 total;
        {
            (uint256 principal, uint256 bonus, uint256 earned, uint256 available) = _accountForUsage(buyer);
            if (amount > _withdrawablePrincipal(principal, bonus, available)) revert InsufficientPrincipal();
            forfeit = _bonusForfeit(principal, bonus - earned, amount);
            total = amount + forfeit;
            principalRemaining[buyer] = principal - amount;
            bonusRemaining[buyer] = bonus - forfeit;
        }
        totalPrincipalWithdrawn[buyer] += amount;
        totalBonusWithdrawn[buyer] += forfeit;
        lastAccountedBalance[buyer] -= total;

        _withdrawFromDeposits(buyer, total);
        _safeTransfer(usdc, recipient, amount);
        emit BuyerPrincipalWithdrawn(buyer, recipient, amount);
        if (forfeit > 0) emit BuyerBonusWithdrawn(buyer, forfeit);
    }

    /// @notice Returns the amount of principal a buyer can still withdraw.
    /// @dev Reserved funds count as principal, so the unused bonus must stay available in deposits.
    function withdrawablePrincipal(address buyer) public view returns (uint256) {
        (uint256 principal, uint256 bonus, , uint256 available, ) = _pendingCredits(buyer);
        if (block.timestamp < withdrawalUnlockAt(buyer)) return 0;
        return _withdrawablePrincipal(principal, bonus, available);
    }

    /// @notice Returns the timestamp at which buyer-initiated withdrawal and revoke actions unlock.
    function withdrawalUnlockAt(address buyer) public view returns (uint256) {
        uint256 depositedAt = lastDepositAt[buyer];
        return depositedAt + WITHDRAWAL_LOCK_DURATION;
    }

    /// @notice Returns the buyer's unused principal and bonus, including usage not yet accounted.
    function remainingCredits(address buyer) external view returns (uint256 principal, uint256 bonus) {
        (principal, bonus, , , ) = _pendingCredits(buyer);
    }

    /// @notice Returns the buyer's unused bonus split into locked (forfeitable on withdraw) and earned (vested by spend),
    ///         including usage not yet accounted.
    function remainingBonusBreakdown(address buyer) external view returns (uint256 lockedBonus, uint256 earned) {
        (, uint256 bonus, uint256 earned_, , ) = _pendingCredits(buyer);
        return (bonus - earned_, earned_);
    }

    /// @notice Returns the locked (unearned) bonus forfeited when withdrawing `amount` of principal.
    /// @dev Preview helper: silently clamps `amount` to `principalRemaining` and does not enforce `withdrawablePrincipal`
    ///      (callers should validate `amount <= withdrawablePrincipal(buyer)` separately).
    function bonusForfeitOnWithdraw(address buyer, uint256 amount) public view returns (uint256) {
        (uint256 principal, uint256 bonus, uint256 earned, , ) = _pendingCredits(buyer);
        return _bonusForfeit(principal, bonus - earned, amount);
    }

    function _withdrawUnusedBonus(address buyer) internal returns (uint256 amount) {
        (uint256 principal, uint256 bonus, uint256 earned, uint256 available) = _accountForUsage(buyer);
        if (available <= principal) return 0;

        amount = _min(available - principal, bonus);
        if (amount == 0) return 0;

        uint256 newBonus = bonus - amount;
        bonusRemaining[buyer] = newBonus;
        if (earned > newBonus) earnedBonus[buyer] = newBonus;
        totalBonusWithdrawn[buyer] += amount;
        lastAccountedBalance[buyer] -= amount;

        _withdrawFromDeposits(buyer, amount);
        emit BuyerBonusWithdrawn(buyer, amount);
    }

    function _withdrawFromDeposits(address buyer, uint256 amount) internal {
        uint256 beforeBalance = usdc.balanceOf(address(this));
        _deposits().withdraw(buyer, amount);
        if (usdc.balanceOf(address(this)) - beforeBalance < amount) revert InvalidAmount();
    }

    function _revokeOperator(address buyer) internal {
        _requireWithdrawalUnlocked(buyer);
        _requireDepositsOperator(buyer);
        _withdrawUnusedBonus(buyer);
        (, uint256 reserved, ) = _deposits().getBuyerBalance(buyer);
        if (bonusRemaining[buyer] != 0 && reserved > 0) revert CloseChannelsBeforeRevoke(reserved);

        _deposits().transferOperator(buyer, address(0));
        emit BuyerOperatorRevoked(buyer);
    }

    function revokeOperator(address buyer, uint256 nonce, bytes memory buyerSig) public nonReentrant {
        if (buyerSig.length > 0) {
            _useBuyerSig(buyer, nonce, keccak256(abi.encode(REVOKE_OPERATOR_TYPEHASH, buyer, nonce)), buyerSig);
        } else {
            _requireBuyerOrAdmin(buyer);
        }
        _revokeOperator(buyer);
    }

    function revokeOperator(address buyer) external {
        revokeOperator(buyer, 0, "");
    }

    function requestClose(bytes32 channelId, uint256 nonce, bytes memory buyerSig) public nonReentrant {
        address buyer = _channelBuyer(channelId);
        if (buyerSig.length > 0) {
            _useBuyerSig(buyer, nonce, keccak256(abi.encode(REQUEST_CLOSE_TYPEHASH, channelId, nonce)), buyerSig);
        } else {
            _requireBuyerOrAdmin(buyer);
        }
        _channels().requestClose(channelId);
        emit ChannelCloseRequested(channelId, buyer, msg.sender);
    }

    function requestClose(bytes32 channelId) external {
        requestClose(channelId, 0, "");
    }

    function withdrawChannel(bytes32 channelId, uint256 nonce, bytes memory buyerSig) public nonReentrant {
        address buyer = _channelBuyer(channelId);
        if (buyerSig.length > 0) {
            _useBuyerSig(buyer, nonce, keccak256(abi.encode(WITHDRAW_CHANNEL_TYPEHASH, channelId, nonce)), buyerSig);
        } else {
            _requireBuyerOrAdmin(buyer);
        }

        _channels().withdraw(channelId);
        emit ChannelWithdrawn(channelId, buyer, msg.sender);
    }

    function withdrawChannel(bytes32 channelId) external {
        withdrawChannel(channelId, 0, "");
    }

    function sweepToken(address token, address recipient, uint256 amount) external onlyOwner {
        if (token == address(0) || recipient == address(0)) revert InvalidAddress();
        if (amount == 0) revert InvalidAmount();
        _safeTransfer(IERC20(token), recipient, amount);
        emit TokenSwept(token, recipient, amount);
    }

    /// @notice Owner-only emergency reclaim of erroneously funded principal and/or bonus from `AntseedDeposits`.
    /// @dev Bypasses the buyer signature and 14-day withdrawal lock. Pass `recipient = address(this)` to retain
    ///      the reclaimed USDC inside the operator contract for future deposits.
    /// @param buyer The buyer account in `AntseedDeposits` whose available balance is being reclaimed.
    /// @param principalAmount Principal amount in USDC micro-units to reclaim.
    /// @param bonusAmount Bonus amount in USDC micro-units to reclaim.
    /// @param recipient Address to receive the reclaimed USDC (may be `address(this)`).
    function adminReclaimDeposit(
        address buyer,
        uint256 principalAmount,
        uint256 bonusAmount,
        address recipient
    ) external nonReentrant onlyOwner {
        if (buyer == address(0) || recipient == address(0)) revert InvalidAddress();
        uint256 total = principalAmount + bonusAmount;
        if (total == 0) revert InvalidAmount();

        _requireDepositsOperator(buyer);
        (uint256 principal, uint256 bonus, uint256 earned, uint256 available) = _accountForUsage(buyer);
        if (principalAmount > principal || bonusAmount > bonus || total > available) revert InsufficientPrincipal();

        principalRemaining[buyer] = principal - principalAmount;
        uint256 newBonus = bonus - bonusAmount;
        bonusRemaining[buyer] = newBonus;
        if (earned > newBonus) earnedBonus[buyer] = newBonus;
        totalPrincipalWithdrawn[buyer] += principalAmount;
        totalBonusWithdrawn[buyer] += bonusAmount;
        lastAccountedBalance[buyer] -= total;

        _withdrawFromDeposits(buyer, total);
        if (recipient != address(this)) {
            _safeTransfer(usdc, recipient, total);
        }
        emit BuyerDepositReclaimed(buyer, recipient, principalAmount, bonusAmount);
    }

    function approveCurrentDeposits() external onlyAdmin {
        _forceApprove(usdc, address(_deposits()), type(uint256).max);
    }

    function _requireDepositsOperator(address buyer) internal view {
        if (_deposits().getOperator(buyer) != address(this)) revert NotDepositsOperator();
    }

    /// @dev The delay prevents deposit/withdraw cycling from being used to abuse the credit program.
    function _requireWithdrawalUnlocked(address buyer) internal view {
        uint256 unlockAt = withdrawalUnlockAt(buyer);
        if (block.timestamp < unlockAt) revert WithdrawalLocked(unlockAt);
    }

    function _requireBuyerOrAdmin(address buyer) internal view {
        if (msg.sender == admin || msg.sender == owner || msg.sender == buyer) return;
        revert NotBuyerOrAdmin();
    }

    /// @dev Checks `nonce`, verifies the buyer's EIP-712 signature over `structHash`, then consumes the nonce.
    function _useBuyerSig(address buyer, uint256 nonce, bytes32 structHash, bytes memory buyerSig) internal {
        if (nonce != usedNonces[buyer]) revert InvalidNonce();
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, structHash));
        if (!_isValidBuyerSig(buyer, digest, buyerSig)) revert InvalidSignature();
        usedNonces[buyer] = nonce + 1;
    }

    /// @dev Buyer ECDSA sig, else ERC-1271 if buyer has code; ECDSA first keeps EIP-7702 EOAs working.
    function _isValidBuyerSig(address buyer, bytes32 digest, bytes memory buyerSig) internal view returns (bool) {
        (address recovered, ECDSA.RecoverError err, ) = ECDSA.tryRecover(digest, buyerSig);
        if (err == ECDSA.RecoverError.NoError && recovered == buyer) return true;
        return buyer.code.length > 0 && SignatureChecker.isValidERC1271SignatureNow(buyer, digest, buyerSig);
    }

    function _channelBuyer(bytes32 channelId) internal view returns (address buyer) {
        (buyer, , , , , , , , ) = IAntseedChannelsState(address(_channels())).channels(channelId);
        if (buyer == address(0)) revert InvalidAddress();
    }

    function _deposits() internal view returns (IAntseedDeposits deposits_) {
        address depositsAddress = registry.deposits();
        if (depositsAddress == address(0)) revert InvalidAddress();
        deposits_ = IAntseedDeposits(depositsAddress);
    }

    function _channels() internal view returns (IAntseedChannels channels_) {
        address channelsAddress = registry.channels();
        if (channelsAddress == address(0)) revert InvalidAddress();
        channels_ = IAntseedChannels(channelsAddress);
    }

    function _safeTransfer(IERC20 token, address to, uint256 amount) private {
        (bool ok, bytes memory data) = address(token).call(abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }

    function _safeApprove(IERC20 token, address spender, uint256 amount) private {
        (bool ok, bytes memory data) = address(token).call(abi.encodeWithSelector(IERC20.approve.selector, spender, amount));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert ApproveFailed();
    }

    function _forceApprove(IERC20 token, address spender, uint256 amount) private {
        _safeApprove(token, spender, 0);
        _safeApprove(token, spender, amount);
    }

    function _withdrawablePrincipal(uint256 principal, uint256 bonus, uint256 available) private pure returns (uint256) {
        return available > bonus ? _min(principal, available - bonus) : 0;
    }

    function _bonusForfeit(uint256 principal, uint256 lockedBonus, uint256 amount) private pure returns (uint256) {
        if (principal == 0 || lockedBonus == 0) return 0;
        return Math.mulDiv(lockedBonus, _min(amount, principal), principal, Math.Rounding.Ceil);
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }
}

interface IAntseedChannelsState {
    function channels(
        bytes32 channelId
    )
        external
        view
        returns (
            address buyer,
            address seller,
            uint128 deposit,
            uint128 settled,
            bytes32 metadataHash,
            uint256 deadline,
            uint256 settledAt,
            uint256 closeRequestedAt,
            uint8 status
        );
}
