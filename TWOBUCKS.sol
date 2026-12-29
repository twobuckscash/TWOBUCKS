// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title TWOBUCKS
 * @notice Fixed-supply gift token: one token per address, fixed nominal price
 *         of 2 USDT or 2 USDC, and no BNB payment or price oracle.
 * @dev Original-sale numbers are historical purchase IDs, NOT unique token IDs.
 *      Stablecoins are treated at nominal USD parity, without depeg protection.
 *      No additional mint, burn function, upgrade, rescue or asset withdrawal.
 */
contract TWOBUCKS is ERC20, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant INITIAL_SUPPLY = 10_000_000;
    uint256 public constant MAX_HOLD = 1;
    uint256 public constant PRICE_CENTS = 200;

    address public immutable treasury;
    address public immutable usdt;
    address public immutable usdc;
    uint256 private immutable usdtUnit;
    uint256 private immutable usdcUnit;

    address public owner;
    bool public saleStarted;
    uint256 public totalSold;

    // Records of PRIMARY SALES, not transferable token serial numbers.
    mapping(address => uint256) public purchasesByPayer;
    mapping(address => uint256) public lastSaleNumberByPayer;
    mapping(address => uint256) public lastSaleNumberReceived;

    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event SaleStarted(uint256 timestamp, uint256 totalSold);
    event Purchased(
        uint256 indexed saleNumber,
        address indexed payer,
        address indexed recipient,
        address paymentAsset,
        uint256 priceCents,
        uint256 paymentAmount
    );

    error NotOwner();
    error InvalidAddress();
    error InvalidPaymentConfiguration();
    error InvalidDecimals();
    error SaleNotStarted();
    error SaleAlreadyStarted();
    error FirstSaleRequired();
    error RenounceBeforeStart();
    error TreasuryCannotBuyAfterFirstSale();
    error RecipientAlreadyHolds();
    error SoldOut();
    error UnsupportedPaymentAsset();
    error IncorrectStablecoinReceipt();
    error MaxHoldExceeded();
    error InventoryDepositForbidden();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /**
     * @param name_ Token name, e.g. TWOBUCKS.
     * @param symbol_ Token symbol, e.g. TWOBUCKS.
     * @param usdt_ USDT contract on THIS chain (test tokens on testnet).
     * @param usdc_ USDC contract on THIS chain (test tokens on testnet).
     * @dev Deploy directly from the intended treasury wallet.
     */
    constructor(
        string memory name_,
        string memory symbol_,
        address usdt_,
        address usdc_
    ) ERC20(name_, symbol_) {
        if (usdt_ == address(0) || usdc_ == address(0) || usdt_ == usdc_) {
            revert InvalidPaymentConfiguration();
        }
        if (usdt_.code.length == 0 || usdc_.code.length == 0) {
            revert InvalidPaymentConfiguration();
        }

        uint8 dUsdt = IERC20Metadata(usdt_).decimals();
        uint8 dUsdc = IERC20Metadata(usdc_).decimals();
        if (dUsdt == 0 || dUsdt > 18 || dUsdc == 0 || dUsdc > 18) {
            revert InvalidDecimals();
        }

        treasury = msg.sender;
        owner = msg.sender;
        usdt = usdt_;
        usdc = usdc_;
        usdtUnit = 10 ** uint256(dUsdt);
        usdcUnit = 10 ** uint256(dUsdc);

        emit OwnershipTransferred(address(0), msg.sender);
        _mint(address(this), INITIAL_SUPPLY);
    }

    function decimals() public pure override returns (uint8) {
        return 0;
    }

    /** @notice Fixed nominal USD price; retained for simple website integration. */
    function getCurrentPriceCents() external pure returns (uint256) {
        return PRICE_CENTS;
    }

    function remainingInventory() external view returns (uint256) {
        return balanceOf(address(this));
    }

    /** @notice Exact payment amount in the stablecoin's smallest units. */
    function quotePayment(address paymentAsset) public view returns (uint256) {
        if (paymentAsset == usdt) return 2 * usdtUnit;
        if (paymentAsset == usdc) return 2 * usdcUnit;
        revert UnsupportedPaymentAsset();
    }

    /**
     * @notice Buy exactly one TWOBUCKS for your wallet or a different recipient.
     * @dev Before start only the deployer may make primary sale #1 to itself.
     *      The first sale does not create net revenue (treasury pays itself).
     *      Thereafter treasury cannot be the payer: self-payments would allow
     *      unlimited nominal sales with no incoming stablecoin.
     *      Stablecoin allowance must be approved separately by payer.
     */
    function buyFor(address recipient, address paymentAsset)
        external
        nonReentrant
        returns (uint256 saleNumber)
    {
        if (!saleStarted) {
            if (msg.sender != treasury || recipient != treasury || totalSold != 0) {
                revert SaleNotStarted();
            }
        } else if (msg.sender == treasury) {
            revert TreasuryCannotBuyAfterFirstSale();
        }

        if (recipient == address(0) || recipient == address(this)) revert InvalidAddress();
        if (balanceOf(recipient) != 0) revert RecipientAlreadyHolds();
        if (balanceOf(address(this)) == 0) revert SoldOut();

        uint256 due = quotePayment(paymentAsset);

        // State updates precede the external stablecoin call. Reverts roll back
        // every state change, inventory transfer, and event.
        saleNumber = ++totalSold;
        ++purchasesByPayer[msg.sender];
        lastSaleNumberByPayer[msg.sender] = saleNumber;
        lastSaleNumberReceived[recipient] = saleNumber;
        _transfer(address(this), recipient, 1);

        IERC20 paymentToken = IERC20(paymentAsset);
        uint256 beforeBalance = paymentToken.balanceOf(treasury);
        paymentToken.safeTransferFrom(msg.sender, treasury, due);

        // Initial primary sale #1 is treasury->treasury, intentionally net zero.
        // All later payments must increase the treasury balance by exactly due.
        if (msg.sender != treasury) {
            uint256 afterBalance = paymentToken.balanceOf(treasury);
            if (afterBalance < beforeBalance || afterBalance - beforeBalance != due) {
                revert IncorrectStablecoinReceipt();
            }
        }

        emit Purchased(saleNumber, msg.sender, recipient, paymentAsset, PRICE_CENTS, due);
    }

    /** @notice Permanently activate public purchases after sale #1. */
    function startBuy() external onlyOwner {
        if (saleStarted) revert SaleAlreadyStarted();
        if (totalSold != 1) revert FirstSaleRequired();
        saleStarted = true;
        emit SaleStarted(block.timestamp, totalSold);
    }

    /** @notice Manual and irreversible; permitted only AFTER public sale starts. */
    function renounceOwnership() external onlyOwner {
        if (!saleStarted) revert RenounceBeforeStart();
        address previous = owner;
        owner = address(0);
        emit OwnershipTransferred(previous, address(0));
    }

    /**
     * @dev Inventory address is the sole max-hold exception. No one may deposit
     *      TWOBUCKS into the inventory, including with transferFrom().
     *      Ordinary self-transfers remain permitted.
     */
    function _update(address from, address to, uint256 value) internal override {
        if (to == address(this) && from != address(0)) revert InventoryDepositForbidden();
        if (to != address(0) && to != address(this) && from != to) {
            if (balanceOf(to) + value > MAX_HOLD) revert MaxHoldExceeded();
        }
        super._update(from, to, value);
    }

    /** @notice Do not accept accidental direct BNB deposits. */
    receive() external payable {
        revert();
    }
}
