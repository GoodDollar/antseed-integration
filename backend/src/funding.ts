import { AntSeedFundingVaultClient } from "./antseed-funding-vault.js";
import { KVCreditStore } from "./kv-credit-store.js";
import { GdCreditEntry } from "./types.js";
import { errorMessage, logError, logInfo, logWarn, redactAddress, redactHash } from "./logging.js";
import type { FailureReporter } from "./http.js";
import type { RuntimeConfig } from "./env.js";

export async function retryFailedDeposits(
  store: KVCreditStore,
  antseedFundingVault: AntSeedFundingVaultClient,
  reportFailure?: FailureReporter,
  cfg?: RuntimeConfig
): Promise<{ found: number; retried: number; funded: number; failed: number }> {
  const failedDeposits = await store.getFailedDeposits();
  const failedDepositChanges = new Map<string, boolean>();
  const deferFailedDepositRecordUpdate = (entryId: string, shouldContain: boolean) => {
    failedDepositChanges.set(entryId, shouldContain);
  };
  let retried = 0;
  let funded = 0;
  let failed = 0;

  try {
    for (const failedDeposit of failedDeposits) {
      retried += 1;

      try {
        const result = await fundCredit(failedDeposit, store, antseedFundingVault, reportFailure, cfg, {
          deferFailedDepositRecordUpdate
        });
        if (result.fundingStatus === "funded") funded += 1;
        else failed += 1;
      } catch (error) {
        failed += 1;
        await reportFailure?.({
          operation: "funding.deposit.retry",
          chain: "base",
          error,
          entryId: failedDeposit.id,
          buyer: failedDeposit.buyerAddress || failedDeposit.account
        });
      }
    }
  } finally {
    // Flush all `failRecords` mutations in at most one KV write per cron run to avoid 429s.
    await store.applyFailedDepositRecordChanges(failedDepositChanges);
  }

  return { found: failedDeposits.length, retried, funded, failed };
}

export async function fundCredit(
  entry: GdCreditEntry,
  store: KVCreditStore,
  antseedFundingVault: AntSeedFundingVaultClient,
  reportFailureOrConfig?: FailureReporter | RuntimeConfig,
  cfg?: RuntimeConfig,
  options?: { deferFailedDepositRecordUpdate?: (entryId: string, shouldContain: boolean) => void }
): Promise<{ [key: string]: unknown }> {
  const reportFailure = typeof reportFailureOrConfig === "function" ? reportFailureOrConfig : reportFailureOrConfig?.reportFailure;
  const runtimeConfig = cfg ?? (typeof reportFailureOrConfig === "object" ? reportFailureOrConfig : undefined);
  const deferFailedDepositRecordUpdate = options?.deferFailedDepositRecordUpdate;
  const buyer = entry.buyerAddress || entry.account;
  if (entry.fundingStatus === "funded") {
    logInfo("funding.already-funded", {
      entryId: entry.id,
      source: entry.source,
      account: redactAddress(entry.account),
      buyer: redactAddress(buyer),
      fundingTxHash: redactHash(entry.fundingTxHash)
    });
    return {
      ...entry,
      bridge: {
        enabled: antseedFundingVault.enabled,
        buyer,
        amountUsd: entry.totalCreditUsd,
        txHash: entry.fundingTxHash,
        alreadyFunded: true
      }
    };
  }
  if (entry.fundingStatus === "failed") {
    // Check on-chain idempotency before recalculating amounts or transitioning state so an
    // already-funded retry reconciles quietly without mutating USD amounts or alerting.
    if (typeof antseedFundingVault.isDepositUsed === "function") {
      try {
        if (await antseedFundingVault.isDepositUsed(entry.id)) {
          const previousFundingTxHash = entry.fundingTxHash;
          const pending = await store.retryFailedFunding(entry);
          const shouldCredit = BigInt(pending.principalUsd) + BigInt(pending.bonusUsd) > 0n;
          const updated = await store.markFundingResult(pending, {
            funded: true,
            txHash: previousFundingTxHash,
            error: undefined,
            credited: shouldCredit,
            deferFailedDepositRecordUpdate
          });
          logInfo("funding.retry.already-funded-on-chain", {
            entryId: entry.id,
            source: entry.source,
            account: redactAddress(entry.account),
            buyer: redactAddress(buyer),
            txHash: redactHash(previousFundingTxHash)
          });
          return {
            ...updated,
            bridge: {
              enabled: antseedFundingVault.enabled,
              buyer,
              amountUsd: pending.totalCreditUsd,
              txHash: previousFundingTxHash,
              alreadyFunded: true
            }
          };
        }
      } catch (checkError) {
        logWarn("funding.retry.on-chain-check-failed", {
          entryId: entry.id,
          buyer: redactAddress(buyer),
          message: errorMessage(checkError)
        });
      }
    }
    if (runtimeConfig) {
      entry = await store.recalculateFundingAmounts(entry, runtimeConfig, { writeEntry: false });
    }
    entry = await store.retryFailedFunding(entry);
  }
  const previousFundingTxHash = entry.fundingTxHash;
  const principalUsd = BigInt(entry.principalUsd);
  const bonusUsd = BigInt(entry.bonusUsd);
  logInfo("funding.start", {
    entryId: entry.id,
    source: entry.source,
    account: redactAddress(entry.account),
    buyer: redactAddress(buyer),
    principalUsd: entry.principalUsd,
    bonusUsd: entry.bonusUsd,
    totalCreditUsd: entry.totalCreditUsd
  });
  try {
    const shouldCredit = principalUsd + bonusUsd > 0n;
    const bridge = shouldCredit
      ? await antseedFundingVault.depositForBuyerWithId(buyer, principalUsd, bonusUsd, entry.id, true)
      : { enabled: antseedFundingVault.enabled, buyer, amountUsd: "0" };
    if (!shouldCredit) {
      logInfo("funding.skipped.zero-amount", {
        entryId: entry.id,
        source: entry.source,
        account: redactAddress(entry.account),
        buyer: redactAddress(buyer)
      });
    } else if (!bridge.enabled) {
      logWarn("funding.bridge.disabled", {
        entryId: entry.id,
        source: entry.source,
        buyer: redactAddress(buyer)
      });
    }
    if (bridge.skipped) {
      const updated = await store.markFundingResult(entry, {
        funded: false,
        txHash: previousFundingTxHash,
        error: bridge.skipReason,
        // Below-minimum deposits are intentionally not retried on Base by cron.
        retryable: false,
        deferFailedDepositRecordUpdate
      });
      logInfo("funding.skipped", {
        entryId: entry.id,
        source: entry.source,
        buyer: redactAddress(buyer),
        reason: bridge.skipReason
      });
      return { ...updated, bridge };
    }
    const fundingTxHash = bridge.txHash ?? previousFundingTxHash;
    const updated = await store.markFundingResult(entry, {
      funded: true,
      txHash: fundingTxHash,
      error: undefined,
      credited: shouldCredit,
      deferFailedDepositRecordUpdate
    });
    logInfo("funding.success", {
      entryId: entry.id,
      source: entry.source,
      buyer: redactAddress(buyer),
      txHash: redactHash(fundingTxHash),
      bridgeEnabled: bridge.enabled,
      reconciled: bridge.alreadyFunded === true
    });
    return { ...updated, bridge };
  } catch (error) {
    await reportFailure?.({ operation: "funding.deposit", chain: "base", error, entryId: entry.id, buyer });
    const message = errorMessage(error);
    logError("funding.failed", {
      entryId: entry.id,
      source: entry.source,
      account: redactAddress(entry.account),
      buyer: redactAddress(buyer),
      message
    });
    let updated: GdCreditEntry;
    const fundingTxHash = error && typeof error === "object" && "fundingTxHash" in error ? String(error.fundingTxHash) : undefined;
    try {
      updated = await store.markFundingResult(entry, {
        funded: false,
        txHash: fundingTxHash ?? previousFundingTxHash,
        error: message,
        deferFailedDepositRecordUpdate
      });
    } catch (persistenceError) {
      logError("funding.failure-persistence.failed", { entryId: entry.id, message: errorMessage(persistenceError) });
      throw error;
    }
    return {
      ...updated,
      depositId: entry.id,
      bridge: {
        enabled: antseedFundingVault.enabled,
        buyer,
        amountUsd: entry.totalCreditUsd,
        error: message
      }
    };
  }
}
