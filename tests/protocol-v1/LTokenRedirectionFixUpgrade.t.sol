// SPDX-License-Identifier: MIT
pragma solidity 0.8.18;

import "../../foundry/lib/forge-std/src/Test.sol";

import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

import { LToken } from "../../src/protocol-v1/LToken.sol";
import { LTokenSonic } from "../../src/protocol-v1/sonic/LTokenSonic.sol";
import { LedgityYieldVault } from "../../src/protocol-v2/LedgityYieldVault.sol";

/// @dev The live implementation's signature: the new source declares the function pure,
/// which would compile the calls below to a STATICCALL
interface ILiveLToken {
  function startRewardsRedirection(address from, address to) external;
}

/// @dev On the live implementation, redirects its own empty rewards to `to`: the caller
/// is `from`, so `to` never consents.
contract RedirectHop {
  constructor(ILiveLToken lToken, address to) {
    lToken.startRewardsRedirection(address(this), to);
  }
}

/**
 * @title Skip_LTokenRedirectionFixUpgradeFork
 * @notice Rehearses the December 2026 rewards redirection fix of the legacy v1 LTokens
 * on a fork of the target chain. Before the upgrade, the live implementation lets anyone
 * freeze an account (a 300-hop chain onto the liquidity manager blocks every migration,
 * a cycle locks its members, the owner cannot undo either). After it: storage and
 * getters unchanged, startRewardsRedirection() closed for everyone, and
 * clearRewardsRedirections() undoes what was built before.
 *
 * @dev Skipped by the default suites (Skip_ prefix). Run one chain at a time with
 * `npm run test:upgrade-ltoken-redirection:<chain>`, which sets HARDHAT_DEPLOY_FORK
 * and expects <CHAIN>_RPC_URL (and optionally <CHAIN>_FORKING_BLOCK) in the environment.
 */
contract Skip_LTokenRedirectionFixUpgradeFork is Test {
  struct ChainSetup {
    // Legacy LTokens migrated by `vaults` (same index)
    address[] lTokens;
    address[] vaults;
    // Legacy LTokens no vault points to
    address[] unlinkedLTokens;
    // Holds every linked LToken of the chain
    address holder;
    bool isSonic;
  }

  bytes32 constant IMPLEMENTATION_SLOT =
    0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
  // Gas budget of every call expected to revert, as in a real transaction
  uint256 constant TX_GAS = 30_000_000;
  // Deeper than the 251 hops that overflow the stack of the live implementation
  uint256 constant CHAIN_DEPTH = 300;

  ChainSetup setup_;
  address[] allLTokens;
  address newImplementation;

  function setUp() public {
    string memory fork = vm.envOr(
      "HARDHAT_DEPLOY_FORK",
      string("base")
    );

    if (_eq(fork, "base")) {
      _fork("BASE");
      setup_.lTokens.push(0x3C769d0e8D21d380228dFB7918c6933bb6ecB6D4); // LUSDC
      setup_.lTokens.push(0x77ce973744745310359B0d1a3415A34FF983708F); // LEURC
      setup_.vaults.push(0x916f179D5D9B7d8Ad815AC2f8570aabF0C6a6e38); // lyUSD
      setup_.vaults.push(0xFaA1e3720e6Ef8cC76A800DB7B3dF8944833b134); // lyEUR
      setup_.holder = 0x972c17D0adA071db4a0395505dD3Ad0a80809053;
    } else if (_eq(fork, "arbitrum")) {
      _fork("ARBITRUM");
      setup_.lTokens.push(0xd54d564606611A3502FE8909bBD3075dbeb77813); // LUSDC
      setup_.vaults.push(0x283F35b6406a0e19a786ed119869eF2c0fE157Ee); // lyUSD
      setup_.holder = 0x4307ea9A2DC3e220d605F93Aa93C6625dbDb8d4e;
    } else if (_eq(fork, "linea")) {
      _fork("LINEA");
      setup_.lTokens.push(0x4AF215DbE27fc030F37f73109B85F421FAB45B7a); // LUSDC
      setup_.vaults.push(0x43b3c64dbc95F9eD83795E051fc00014059e698F); // lyUSD
      setup_.holder = 0xE7616e98d2506E571E8f6E38e7Bfd0b55642ACac;
    } else if (_eq(fork, "sonic")) {
      _fork("SONIC");
      setup_.lTokens.push(0xD7cCABfBEfE332C9784FF3debeBdDbc787E75e69); // LUSDC
      setup_.vaults.push(0x65f75c675Cc76474662DfBF7B6e8683764223001); // lyUSD
      setup_.unlinkedLTokens.push(
        0x88dC8674339731A12a08624f455Fd41Fe2d6DC82
      ); // LEURC
      setup_.holder = 0xE7616e98d2506E571E8f6E38e7Bfd0b55642ACac;
      setup_.isSonic = true;
    } else {
      revert(string.concat("Unsupported fork target: ", fork));
    }

    for (uint256 i; i < setup_.lTokens.length; i++)
      allLTokens.push(setup_.lTokens[i]);
    for (uint256 i; i < setup_.unlinkedLTokens.length; i++)
      allLTokens.push(setup_.unlinkedLTokens[i]);

    newImplementation = setup_.isSonic
      ? address(new LTokenSonic())
      : address(new LToken());
    vm.label(newImplementation, "LToken (redirection fix)");
  }

  // ======== HELPERS ======== //

  function _fork(string memory prefix) internal {
    string memory rpcUrl = vm.envString(
      string.concat(prefix, "_RPC_URL")
    );
    string memory blockStr = vm.envOr(
      string.concat(prefix, "_FORKING_BLOCK"),
      string("")
    );
    if (bytes(blockStr).length > 0 && !_eq(blockStr, "latest")) {
      vm.createSelectFork(rpcUrl, vm.parseUint(blockStr));
    } else {
      vm.createSelectFork(rpcUrl);
    }
  }

  function _eq(
    string memory a,
    string memory b
  ) internal pure returns (bool) {
    return keccak256(bytes(a)) == keccak256(bytes(b));
  }

  function _nextBlock() internal {
    vm.roll(block.number + 1);
    vm.warp(block.timestamp + 12);
  }

  function _upgrade(LToken lToken) internal {
    vm.prank(lToken.owner());
    UUPSUpgradeable(address(lToken)).upgradeTo(newImplementation);
  }

  /// @dev Every getter whose value the upgrade must not change
  function _getters(
    LToken t
  ) internal view returns (bytes[] memory calls) {
    calls = new bytes[](26);
    uint256 n;
    calls[n++] = abi.encodeCall(t.name, ());
    calls[n++] = abi.encodeCall(t.symbol, ());
    calls[n++] = abi.encodeCall(t.decimals, ());
    calls[n++] = abi.encodeCall(t.underlying, ());
    calls[n++] = abi.encodeCall(t.globalOwner, ());
    calls[n++] = abi.encodeCall(t.globalPause, ());
    calls[n++] = abi.encodeCall(t.globalBlacklist, ());
    calls[n++] = abi.encodeCall(t.ldyStaking, ());
    calls[n++] = abi.encodeCall(t.withdrawer, ());
    calls[n++] = abi.encodeCall(t.fund, ());
    calls[n++] = abi.encodeCall(t.retentionRateUD7x3, ());
    calls[n++] = abi.encodeCall(t.feesRateUD7x3, ());
    calls[n++] = abi.encodeCall(t.getAPR, ());
    calls[n++] = abi.encodeCall(t.withdrawalFeeInEth, ());
    calls[n++] = abi.encodeCall(t.usableUnderlyings, ());
    calls[n++] = abi.encodeCall(t.totalQueued, ());
    calls[n++] = abi.encodeCall(t.unclaimedFees, ());
    calls[n++] = abi.encodeCall(t.realTotalSupply, ());
    calls[n++] = abi.encodeCall(t.totalSupply, ());
    calls[n++] = abi.encodeCall(t.withdrawalQueueCursor, ());
    calls[n++] = abi.encodeCall(t.withdrawalOnly, ());
    calls[n++] = abi.encodeCall(t.onlyHighTierInstantWithdrawal, ());
    calls[n++] = abi.encodeCall(t.paused, ());
    calls[n++] = abi.encodeCall(t.owner, ());
    calls[n++] = abi.encodeCall(t.realBalanceOf, (setup_.holder));
    calls[n++] = abi.encodeCall(t.balanceOf, (setup_.holder));
  }

  function _read(
    address target,
    bytes[] memory calls
  ) internal view returns (bytes[] memory values) {
    values = new bytes[](calls.length);
    for (uint256 i; i < calls.length; i++) {
      (bool ok, bytes memory ret) = target.staticcall(calls[i]);
      require(ok, string.concat("getter reverted ", vm.toString(i)));
      values[i] = ret;
    }
  }

  // ======== TESTS ======== //

  function test_upgrade_keepsStateAndClosesRedirection() public {
    for (uint256 i; i < allLTokens.length; i++) {
      LToken lToken = LToken(allLTokens[i]);
      bytes[] memory calls = _getters(lToken);
      bytes[] memory before = _read(address(lToken), calls);

      _upgrade(lToken);

      assertEq(
        address(
          uint160(uint256(vm.load(address(lToken), IMPLEMENTATION_SLOT)))
        ),
        newImplementation,
        "implementation slot"
      );
      bytes[] memory afterUpgrade = _read(address(lToken), calls);
      for (uint256 j; j < calls.length; j++)
        assertEq(
          afterUpgrade[j],
          before[j],
          string.concat("getter changed ", vm.toString(j))
        );
      assertTrue(lToken.withdrawalOnly(), "withdrawal only");

      // Closed for everyone, the owner included
      ILiveLToken live = ILiveLToken(address(lToken));
      vm.expectRevert(bytes("L15"));
      vm.prank(makeAddr("attacker"));
      live.startRewardsRedirection(makeAddr("attacker"), setup_.holder);
      address owner = lToken.owner();
      vm.expectRevert(bytes("L15"));
      vm.prank(owner);
      live.startRewardsRedirection(makeAddr("a"), makeAddr("b"));

      vm.expectRevert(bytes("Ownable: caller is not the owner"));
      vm.prank(makeAddr("attacker"));
      lToken.clearRewardsRedirections(setup_.holder, 1);
    }
  }

  function test_upgrade_keepsExits() public {
    for (uint256 i; i < setup_.lTokens.length; i++) {
      LToken lToken = LToken(setup_.lTokens[i]);
      LedgityYieldVault vault = LedgityYieldVault(setup_.vaults[i]);
      _upgrade(lToken);
      assertGt(lToken.realBalanceOf(setup_.holder), 2, "holder balance");

      address recipient = makeAddr("recipient");
      vm.prank(setup_.holder);
      lToken.transfer(recipient, 1);
      assertEq(lToken.realBalanceOf(recipient), 1, "transfer");

      uint256 queuedBefore = lToken.totalQueued();
      uint256 fee = lToken.withdrawalFeeInEth();
      vm.deal(setup_.holder, fee);
      vm.prank(setup_.holder);
      lToken.requestWithdrawal{ value: fee }(1);
      assertEq(lToken.totalQueued(), queuedBefore + 1, "withdrawal request");

      vm.startPrank(setup_.holder);
      lToken.approve(address(vault), 1);
      assertGt(vault.migrateLToken(1), 0, "migration");
      vm.stopPrank();
    }
  }

  function test_upgrade_undoesChainOntoLiquidityManager() public {
    for (uint256 i; i < setup_.lTokens.length; i++) {
      LToken lToken = LToken(setup_.lTokens[i]);
      LedgityYieldVault vault = LedgityYieldVault(setup_.vaults[i]);
      address lm = vault.liquidityManager();

      // Live implementation: anyone chains hops onto the liquidity manager
      address head = lm;
      for (uint256 d; d < CHAIN_DEPTH; d++)
        head = address(new RedirectHop(ILiveLToken(address(lToken)), head));
      _nextBlock();

      vm.startPrank(setup_.holder);
      lToken.approve(address(vault), 2);
      vm.expectRevert();
      vault.migrateLToken{ gas: TX_GAS }(1);
      vm.stopPrank();

      // The upgrade alone does not remove what was built
      _upgrade(lToken);
      vm.expectRevert();
      vm.prank(setup_.holder);
      vault.migrateLToken{ gas: TX_GAS }(1);

      // Dropping the first link frees the liquidity manager
      address owner = lToken.owner();
      vm.prank(owner);
      lToken.clearRewardsRedirections(lm, 1);
      vm.prank(setup_.holder);
      assertGt(vault.migrateLToken(1), 0, "migration after clearing");
    }
  }

  function test_upgrade_breaksCycle() public {
    for (uint256 i; i < setup_.lTokens.length; i++) {
      LToken lToken = LToken(setup_.lTokens[i]);
      address a = makeAddr(string.concat("cycleA", vm.toString(i)));
      address b = makeAddr(string.concat("cycleB", vm.toString(i)));
      vm.prank(setup_.holder);
      lToken.transfer(a, 2);

      // Live implementation: two consenting accounts lock themselves
      vm.prank(a);
      ILiveLToken(address(lToken)).startRewardsRedirection(a, b);
      vm.prank(b);
      ILiveLToken(address(lToken)).startRewardsRedirection(b, a);
      _nextBlock();

      vm.expectRevert();
      vm.prank(a);
      lToken.transfer{ gas: TX_GAS }(setup_.holder, 1);

      _upgrade(lToken);
      address owner = lToken.owner();
      vm.prank(owner);
      lToken.clearRewardsRedirections(b, 1);

      vm.prank(a);
      lToken.transfer(setup_.holder, 1);
      assertGe(lToken.realBalanceOf(a), 1, "cycle member can move again");
    }
  }
}
