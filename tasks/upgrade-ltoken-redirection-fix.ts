import { task } from "hardhat/config";
import { HardhatRuntimeEnvironment } from "hardhat/types";
import fs from "fs";
import path from "path";
import {
  UNLINKED_LTOKENS_BY_CHAIN,
  VAULTS_BY_CHAIN,
} from "./upgrade-ltoken-withdrawal-only";

/**
 * Prepares the rewards redirection fix of the legacy v1 LTokens on the connected chain
 * (December 2026 reports: anyone could attach a 251-hop chain or a cycle to any account
 * and make all its transfers revert):
 *   1. deploys the new LToken implementation (LTokenSonic on Sonic) from the deployer,
 *      linked to the chain's existing APRHistory library,
 *   2. resolves the legacy LTokens from the live v2 vaults (`lToken()`) plus the unlinked
 *      ones, and checks they are all withdrawal only and owned by one Safe,
 *   3. writes a Safe Transaction Builder batch with one `upgradeTo(newImplementation)`
 *      per legacy LToken.
 *
 * Nothing is changed on the proxies by this task: their owner is the Safe, which
 * executes the batch from data/safe/<network>-ltoken-redirection-fix.json.
 *
 * Usage: `npm run upgrade-ltoken-redirection:<chain>` (live),
 * `npm run upgrade-ltoken-redirection-fork:<chain>` (hardhat fork) or
 * `npx hardhat upgrade-ltoken-redirection-fix --network localhost` (anvil fork, for the
 * Safe rehearsal of ledgity-api/scripts/rehearseMultisigBundle.ts).
 */

/// @dev Deployment records folder of each chain, to link the live APRHistory on a fork
const DEPLOYMENTS_DIR_BY_CHAIN: Record<number, string> = {
  8453: "base",
  42161: "arbitrum",
  59144: "linea",
  146: "sonic",
};

const IMPLEMENTATION_SLOT =
  "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc";

const VAULT_ABI = ["function lToken() view returns (address)"];
const LTOKEN_ABI = [
  "function owner() view returns (address)",
  "function symbol() view returns (string)",
  "function withdrawalOnly() view returns (bool)",
  "function upgradeTo(address newImplementation)",
  "function clearRewardsRedirections(address to, uint256 count)",
];

task(
  "upgrade-ltoken-redirection-fix",
  "Deploys the LToken implementation closing rewards redirections and writes the Safe batch upgrading the legacy LTokens",
).setAction(async (_, hre: HardhatRuntimeEnvironment) => {
  const { deployments, getNamedAccounts, ethers, network } = hre;
  const { deployer } = await getNamedAccounts();
  const chainId = Number(await hre.getChainId());
  const isFork = network.name === "hardhat";
  const isRehearsal = isFork || network.name === "localhost";
  const forkName = process.env.HARDHAT_DEPLOY_FORK?.toLowerCase();
  const label = isFork ? `${forkName}-fork` : network.name;

  const vaults = VAULTS_BY_CHAIN[chainId];
  if (!vaults) throw Error(`No legacy LToken to upgrade on chain ${chainId}`);

  console.log(
    `\n=> Close the rewards redirections of the legacy LTokens on ${label}`.cyan,
  );
  console.log("==> Deployer".cyan, deployer);

  // A custom task does not compile by itself: without this the stale artifacts get deployed
  await hre.run("compile");

  // 1. New implementation, linked to the APRHistory library the live one uses
  const isSonic = chainId === 146;
  let aprHistoryAddress = (await deployments.getOrNull("APRHistory"))
    ?.address;
  if (!aprHistoryAddress && isRehearsal) {
    const record = path.join(
      __dirname,
      "..",
      "deployers",
      "deployments",
      DEPLOYMENTS_DIR_BY_CHAIN[chainId],
      "APRHistory.json",
    );
    aprHistoryAddress = JSON.parse(fs.readFileSync(record, "utf8")).address;
    console.log("==> APRHistory of the forked chain".cyan, aprHistoryAddress);
  }
  if (!aprHistoryAddress)
    throw Error(`No APRHistory record on ${network.name}`);
  if ((await ethers.provider.getCode(aprHistoryAddress)) === "0x")
    throw Error(`No APRHistory code at ${aprHistoryAddress}`);

  const implementation = await deployments.deploy(
    isSonic ? "LTokenSonic_Implementation" : "LToken_Implementation",
    {
      contract: isSonic ? "LTokenSonic" : "LToken",
      from: deployer,
      log: true,
      waitConfirmations: isRehearsal ? 1 : 3,
      libraries: { APRHistory: aprHistoryAddress },
    },
  );
  console.log("==> New implementation".cyan, implementation.address);

  // Never write a batch towards an implementation without the fix
  const deployedCode = await ethers.provider.getCode(implementation.address);
  const clearSelector = new ethers.utils.Interface(LTOKEN_ABI)
    .getSighash("clearRewardsRedirections")
    .slice(2);
  if (!deployedCode.includes(`63${clearSelector}`))
    throw Error(
      `${implementation.address} has no clearRewardsRedirections(address,uint256): stale artifact deployed, nothing written`,
    );

  // 2. Legacy LTokens, read from the live vaults, and their Safe owner
  const lTokenInterface = new ethers.utils.Interface(LTOKEN_ABI);
  const lTokens: { label: string; address: string }[] = [];
  for (const vault of vaults) {
    const lTokenAddress: string = await (
      await ethers.getContractAt(VAULT_ABI, vault.address)
    ).lToken();
    if (lTokenAddress === ethers.constants.AddressZero) {
      console.log(`==> ${vault.symbol}: no lToken set, skipped`.yellow);
      continue;
    }
    lTokens.push({ label: vault.symbol, address: lTokenAddress });
  }
  for (const unlinked of UNLINKED_LTOKENS_BY_CHAIN[chainId] ?? []) {
    lTokens.push({ label: "no vault", address: unlinked.address });
  }

  const owners = new Set<string>();
  const transactions: {
    to: string;
    value: string;
    data: string;
    contractMethod: null;
    contractInputsValues: null;
  }[] = [];
  for (const { label: vaultLabel, address: lTokenAddress } of lTokens) {
    const lToken = await ethers.getContractAt(LTOKEN_ABI, lTokenAddress);
    const [symbol, owner, withdrawalOnly, currentImplementation] =
      await Promise.all([
        lToken.symbol(),
        lToken.owner(),
        lToken.withdrawalOnly(),
        ethers.provider.getStorageAt(lTokenAddress, IMPLEMENTATION_SLOT),
      ]);
    if (!withdrawalOnly)
      throw Error(
        `${symbol} ${lTokenAddress} is not withdrawal only: this release assumes the previous one is live`,
      );
    owners.add(owner);

    console.log(
      `==> ${vaultLabel} <- ${symbol}`.cyan,
      lTokenAddress,
      `\n    owner ${owner}\n    implementation ${ethers.utils.getAddress("0x" + currentImplementation.slice(26))} -> ${implementation.address}`,
    );

    // 3. The Safe transaction for this LToken
    transactions.push({
      to: lTokenAddress,
      value: "0",
      data: lTokenInterface.encodeFunctionData("upgradeTo", [
        implementation.address,
      ]),
      contractMethod: null,
      contractInputsValues: null,
    });
  }

  if (owners.size !== 1)
    throw Error(
      `Expected a single Safe owning every legacy LToken, got: ${[...owners].join(", ")}`,
    );
  const [safe] = [...owners];

  const batch = {
    version: "1.0",
    chainId: chainId.toString(),
    createdAt: Date.now(),
    meta: {
      name: `Legacy LTokens: security update (${label})`,
      description:
        "Upgrade the legacy LTokens to a new version that turns off an unused feature. Balances, transfers, withdrawals and migration to the vaults are unchanged.",
      txBuilderVersion: "1.16.5",
      createdFromSafeAddress: safe,
      createdFromOwnerAddress: "",
      checksum: "",
    },
    transactions,
  };

  const outDir = path.join(__dirname, "..", "data", "safe");
  fs.mkdirSync(outDir, { recursive: true });
  const outFile = path.join(outDir, `${label}-ltoken-redirection-fix.json`);
  fs.writeFileSync(outFile, JSON.stringify(batch, null, 2) + "\n", "utf8");

  console.log(
    `\n==> Safe batch (${transactions.length} transactions) written to`.green,
    path.relative(process.cwd(), outFile),
  );
  console.log(
    `==> Push it to the admin page: cd ../ledgity-api && npx tsx scripts/proposeMultisigBundle.ts ${path.relative(path.join(process.cwd(), "..", "ledgity-api"), outFile)}`
      .green,
  );
  console.log(
    `==> (or import it in the Safe Transaction Builder from ${safe}), then run npm run verify:${isFork ? forkName : network.name} for the implementation`
      .green,
  );
});
