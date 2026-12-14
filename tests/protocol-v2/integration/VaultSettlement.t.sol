// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "tests/protocol-v2/helpers/Fixtures.sol";

contract VaultSettlementTest is Fixtures {
  LedgityYieldVault vault;
  uint256 constant AMOUNT = 1000e6;

  uint256 constant APR = 76_969_155 * 1e18;

  function setUp() public {
    _setUpLocalVaultAssets();
    vault = _createVaultWithConfig(mockUsdc, IERC20(address(0)), false);
    vault.updateFeeRates(0, 0, 3 * RAY / 1000);
    vault.updateAPR(APR);
    for (uint256 i; i < 2; i++) {
      mockUsdc.mint(users[i], AMOUNT);
      vm.deal(users[i], 1 ether);
      vm.prank(users[i]);
      mockUsdc.approve(address(vault), AMOUNT);
    }
    vm.prank(liquidityManager);
    mockUsdc.approve(address(vault), type(uint256).max);
  }

  function test_bufferSurplusDoesNotChangeShareClaims() public {
    vm.prank(testAccount1);
    uint256 shares = vault.deposit(AMOUNT, testAccount1);
    uint256 claim = vault.convertToAssets(shares);
    uint256 nav = vault.totalAssets();
    uint256 remaining = mockUsdc.balanceOf(liquidityManager);
    vm.prank(liquidityManager);
    vault.depositToBuffer(remaining);
    assertGt(vault.getBufferAssets(), nav);
    assertEq(vault.getWithdrawalRequestCount(), 0);
    assertEq(vault.totalAssets(), nav);
    assertEq(vault.convertToAssets(shares), claim);
    vm.prank(testAccount1);
    uint256 paid = vault.redeem(shares, testAccount1, testAccount1);
    assertEq(mockUsdc.balanceOf(testAccount1), paid);
    assertEq(paid + vault.totalAssets(), nav);
  }

  function testFuzz_queueSettlement(uint96 seed) public {
    uint256[] memory ids = new uint256[](2);
    uint256[2] memory owed;
    for (uint256 i; i < 2; i++) {
      vm.prank(users[i]);
      vault.deposit(AMOUNT, users[i]);
    }
    uint256 nav = vault.totalAssets();
    for (uint256 i; i < 2; i++) {
      uint256 shares = vault.balanceOf(users[i]);
      if (i == 1) shares = bound(seed, 1e18, shares);
      // Fixture charges 30 bps in shares, rounded up.
      uint256 net = shares - (3 * shares + 999) / 1000;
      uint256 expected = net * (vault.totalAssets() + 1) / (vault.totalSupply() + 1e12);
      uint256 gasFee = vault.withdrawalGasFee();
      vm.prank(users[i]);
      vault.requestWithdrawal{value: gasFee}(shares);
      (address user, uint256 amount,, bool done) = vault.withdrawalRequests(i);
      assertEq(user, users[i]);
      assertFalse(done);
      assertEq(amount, expected);
      owed[i] = amount;
    }
    uint256 due = owed[0] + owed[1];
    assertEq(nav, vault.totalAssets() + due);
    vm.warp(block.timestamp + 7 days);
    uint256 accruedNav = vault.totalAssets();
    assertGt(accruedNav, nav - due);
    uint256 needed = due - vault.getBufferAssets();
    vm.startPrank(liquidityManager);
    vm.expectRevert(LedgityYieldVault.RequestAlreadyProcessed.selector);
    vault.processRequests(ids, needed);
    ids[0] = 1;
    vm.expectRevert(LedgityYieldVault.InsufficientLiquidity.selector);
    vault.processRequests(ids, needed - 1);
    vault.processRequests(ids, needed);
    vm.expectRevert(LedgityYieldVault.RequestAlreadyProcessed.selector);
    vault.processRequests(ids, 0);
    vm.stopPrank();
    for (uint256 i; i < 2; i++) {
      (,,,bool done) = vault.withdrawalRequests(i);
      assertTrue(done);
      assertEq(mockUsdc.balanceOf(users[i]), owed[i]);
    }
    assertEq(vault.getBufferAssets(), 0);
    assertEq(vault.totalAssets(), accruedNav);
  }

  function test_migrationCreditAndAccrual() public {
    MockERC20 legacy = new MockERC20("Legacy", "L", 6);
    vault = _createVaultWithConfig(mockUsdc, legacy, false);
    vault.updateFeeRates(0, 0, 0);
    vault.updateAPR(APR);
    legacy.mint(testAccount1, AMOUNT);
    vm.startPrank(testAccount1);
    legacy.approve(address(vault), AMOUNT);
    uint256 migrated = vault.migrateLToken(AMOUNT);
    vm.stopPrank();
    vm.startPrank(testAccount2);
    mockUsdc.approve(address(vault), AMOUNT);
    uint256 deposited = vault.deposit(AMOUNT, testAccount2);
    vm.stopPrank();
    assertEq(legacy.balanceOf(liquidityManager), AMOUNT);
    assertEq(vault.convertToAssets(migrated), AMOUNT);
    assertLt(deposited, migrated);
    emit log_named_uint("deposit value", vault.convertToAssets(deposited));
    vm.warp(vault.lastCompoundTime() + 1 days);
    uint256 credit = vault.convertToAssets(migrated);
    assertApproxEqAbs(credit, AMOUNT + AMOUNT * vault.yieldAPR() / RAY / 365, 1);
    emit log_named_uint("migration after accrual", credit);
  }

  function test_previewMintWithdrawAndRedeem() public {
    // At initialization the inherited preview uses the raw share units.
    assertEq(vault.previewMint(1000e18), 1000e18);
    vm.prank(testAccount1);
    vault.deposit(AMOUNT, testAccount1);
    uint256 shares = 50e18;
    uint256 preview = vault.previewRedeem(shares);
    uint256 quotedBurn = vault.previewWithdraw(50e6);
    assertLt(quotedBurn, vault.convertToShares(50e6));
    vm.prank(testAccount1);
    uint256 received = vault.redeem(shares, testAccount1, testAccount1);
    assertGt(preview, received);
    assertEq(received, 49_850_000);
    assertEq(mockUsdc.balanceOf(testAccount1), received);
  }

  function test_documentedLimitsAndPreviews() public {
    uint256 requested = 1000e18;
    vm.prank(testAccount1);
    uint256 minted = vault.mint(requested, testAccount1);
    assertEq(minted, vault.balanceOf(testAccount1));
    assertLt(minted, requested);
    uint256 preview = vault.previewDeposit(AMOUNT);
    vm.prank(testAccount2);
    uint256 deposited = vault.deposit(AMOUNT, testAccount2);
    assertGt(preview, deposited);
    uint256 maxAssets = vault.maxWithdraw(testAccount1);
    uint256 maxShares = vault.maxRedeem(testAccount1);
    emit log_named_uint("maxWithdraw", maxAssets);
    emit log_named_uint("buffer", vault.getBufferAssets());
    assertGt(maxAssets, vault.getBufferAssets());
    assertGt(vault.convertToAssets(maxShares), vault.getBufferAssets());
    vm.startPrank(testAccount1);
    vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
    vault.withdraw(maxAssets, testAccount1, testAccount1);
    vm.expectRevert(bytes("ERC20: transfer amount exceeds balance"));
    vault.redeem(maxShares, testAccount1, testAccount1);
    uint256 returned = vault.withdraw(100e6, testAccount1, testAccount1);
    vm.stopPrank();
    assertEq(returned, mockUsdc.balanceOf(testAccount1));
    assertEq(returned, 99_700_000);
    assertEq(minted - vault.balanceOf(testAccount1), 100e18);
    emit log_named_uint("minted", minted);
    emit log_named_uint("previewDeposit", preview);
    emit log_named_uint("deposited", deposited);
    emit log_named_uint("withdraw received", returned);
  }
}
