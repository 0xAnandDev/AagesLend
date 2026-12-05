// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC3156FlashBorrower} from "@openzeppelin/contracts/interfaces/IERC3156FlashBorrower.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {LendingPool} from "../../src/LendingPool.sol";
import {MockERC20} from "../../src/mocks/MockERC20.sol";

/// @dev Configurable EIP-3156 receiver: repays, under-repays, returns a bad magic value, or tries to re-enter.
contract FlashBorrower is IERC3156FlashBorrower {
    enum Mode {
        Repay,
        NoApprove,
        BadReturn,
        Reenter
    }

    LendingPool internal immutable pool;
    Mode public mode;
    uint256 public seenAmount;
    uint256 public seenFee;
    address public seenInitiator;

    constructor(LendingPool pool_) {
        pool = pool_;
    }

    function setMode(Mode m) external {
        mode = m;
    }

    function onFlashLoan(address initiator, address token, uint256 amount, uint256 fee, bytes calldata)
        external
        returns (bytes32)
    {
        require(msg.sender == address(pool), "untrusted lender");
        seenInitiator = initiator;
        seenAmount = amount;
        seenFee = fee;
        require(IERC20(token).balanceOf(address(this)) >= amount, "funds not received");
        if (mode == Mode.Reenter) {
            IERC20(token).approve(address(pool), amount);
            pool.supply(token, amount, address(this));
        }
        if (mode == Mode.BadReturn) return bytes32(0);
        if (mode != Mode.NoApprove) IERC20(token).approve(address(pool), amount + fee);
        return keccak256("ERC3156FlashBorrower.onFlashLoan");
    }
}

contract FlashLoanTest is BaseTest {
    FlashBorrower internal receiver;

    function setUp() public override {
        super.setUp();
        receiver = new FlashBorrower(pool);
        _supply(alice, usdc, 1_000_000e6);
        _supply(alice, weth, 100e18);
    }

    function _reserves(address asset) internal view returns (uint256) {
        return pool.getMarket(asset).reserves;
    }

    function test_flashLoan_feeGoesToReservesAndSuppliersUnchanged() public {
        uint256 amount = 500_000e6;
        uint256 fee = pool.flashFee(address(usdc), amount);
        assertEq(fee, 450e6); // 0.09%
        usdc.mint(address(receiver), fee);

        uint256 suppliedBefore = pool.getMarket(address(usdc)).totalSupplied;
        uint256 rateBefore = pool.getMarket(address(usdc)).exchangeRate;

        vm.expectEmit(true, true, true, true, address(pool));
        emit LendingPool.FlashLoan(address(receiver), carol, address(usdc), amount, fee);
        vm.prank(carol);
        assertTrue(pool.flashLoan(receiver, address(usdc), amount, ""));

        assertEq(receiver.seenInitiator(), carol);
        assertEq(receiver.seenAmount(), amount);
        assertEq(receiver.seenFee(), fee);
        assertEq(_reserves(address(usdc)), fee);
        assertEq(pool.getMarket(address(usdc)).cash, 1_000_000e6 + fee);
        assertEq(usdc.balanceOf(address(pool)), 1_000_000e6 + fee);
        // The fee is all protocol revenue: suppliers' claim and the share price don't move.
        assertEq(pool.getMarket(address(usdc)).totalSupplied, suppliedBefore);
        assertEq(pool.getMarket(address(usdc)).exchangeRate, rateBefore);
    }

    function test_flashFee_roundsUp() public view {
        assertEq(pool.flashFee(address(usdc), 1), 1);
        assertEq(pool.flashFee(address(usdc), 10_000), 9);
        assertEq(pool.flashFee(address(usdc), 10_001), 10);
    }

    function test_maxFlashLoan() public {
        assertEq(pool.maxFlashLoan(address(usdc)), 1_000_000e6);
        assertEq(pool.maxFlashLoan(address(wbtc)), 0);
        assertEq(pool.maxFlashLoan(makeAddr("unlisted")), 0);
        _guardianFlags(usdc, 4); // borrow paused also stops flash loans
        assertEq(pool.maxFlashLoan(address(usdc)), 0);
    }

    function test_flashLoan_cashAfterBorrowsIsTheLimit() public {
        _supply(bob, weth, 10e18);
        _borrow(bob, usdc, 10_000e6);
        assertEq(pool.maxFlashLoan(address(usdc)), 990_000e6);
        vm.expectRevert(LendingPool.InsufficientLiquidity.selector);
        pool.flashLoan(receiver, address(usdc), 990_000e6 + 1, "");
    }

    function test_flashFee_unlistedReverts() public {
        address unlisted = makeAddr("unlisted");
        vm.expectRevert(abi.encodeWithSelector(LendingPool.MarketNotListed.selector, unlisted));
        pool.flashFee(unlisted, 1e18);
    }

    function test_flashLoan_revertsWithoutRepayment() public {
        receiver.setMode(FlashBorrower.Mode.NoApprove);
        vm.expectRevert();
        pool.flashLoan(receiver, address(usdc), 1000e6, "");
    }

    function test_flashLoan_revertsIfFeeNotCovered() public {
        // Approves amount + fee but only holds the principal.
        vm.expectRevert();
        pool.flashLoan(receiver, address(usdc), 1000e6, "");
    }

    function test_flashLoan_revertsOnBadCallbackReturn() public {
        receiver.setMode(FlashBorrower.Mode.BadReturn);
        vm.expectRevert(LendingPool.FlashLoanCallbackFailed.selector);
        pool.flashLoan(receiver, address(usdc), 1000e6, "");
    }

    function test_flashLoan_cannotReenterPool() public {
        receiver.setMode(FlashBorrower.Mode.Reenter);
        usdc.mint(address(receiver), 1e6);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        pool.flashLoan(receiver, address(usdc), 1000e6, "");
    }

    function test_flashLoan_zeroAndPausedAndUnlisted() public {
        vm.expectRevert(LendingPool.ZeroAmount.selector);
        pool.flashLoan(receiver, address(usdc), 0, "");

        address unlisted = makeAddr("unlisted");
        vm.expectRevert(abi.encodeWithSelector(LendingPool.MarketNotListed.selector, unlisted));
        pool.flashLoan(receiver, unlisted, 1, "");

        _guardianFlags(usdc, 1); // frozen
        vm.expectRevert(abi.encodeWithSelector(LendingPool.MarketFrozen.selector, address(usdc)));
        pool.flashLoan(receiver, address(usdc), 1000e6, "");
    }

    function test_flashLoan_feeWithdrawableAsReserves() public {
        uint256 fee = pool.flashFee(address(weth), 50e18);
        weth.mint(address(receiver), fee);
        pool.flashLoan(receiver, address(weth), 50e18, "");
        vm.prank(admin);
        configurator.withdrawReserves(address(weth), fee, admin);
        assertEq(weth.balanceOf(admin), fee);
    }

    /// @notice Any successful flash loan adds exactly its fee to reserves and leaves the share price untouched.
    function testFuzz_flashLoan(uint256 amount, uint8 which) public {
        MockERC20 token = which % 2 == 0 ? usdc : weth;
        uint256 cash = pool.getMarket(address(token)).cash;
        amount = bound(amount, 1, cash);
        uint256 fee = pool.flashFee(address(token), amount);
        assertGe(fee * 10_000, amount * 9);
        token.mint(address(receiver), fee);

        uint256 rate = pool.getMarket(address(token)).exchangeRate;
        uint256 reserves = _reserves(address(token));
        pool.flashLoan(receiver, address(token), amount, "");

        assertEq(_reserves(address(token)), reserves + fee);
        assertEq(pool.getMarket(address(token)).cash, cash + fee);
        assertEq(pool.getMarket(address(token)).exchangeRate, rate);
    }
}
