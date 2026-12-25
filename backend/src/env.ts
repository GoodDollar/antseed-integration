import { parseEther, parseUnits } from "ethers";
import { notifySlackOnFailure, type FailureReporter } from "./http.js";

export interface Env {
  ANTSEED_KV: KVNamespace;

  ANTSEED_FUNDING_RPC_URL?: string;
  ANTSEED_FUNDING_VAULT_ADDRESS?: string;
  ANTSEED_FUNDING_OPERATOR_PRIVATE_KEY?: string;
  SLACK_WEBHOOK_URL?: string;

  GD_USD_PRICE?: string;
  GD_USD_PRICE_MIN?: string;
  GD_USD_PRICE_MAX?: string;
  CELO_RPC_URL?: string;
  CELO_VAULT_ADDRESS?: string;
  CELO_GD_SUPERTOKEN_ADDRESS?: string;
  CELO_GOODID_ADDRESS?: string;
  CELO_STATIC_ORACLE_ADDRESS?: string;
  CELO_USD_ADDRESS?: string;
  CELO_GD_POOL_ADDRESS?: string;
  SUPERFLUID_SUBGRAPH_URL?: string;
  CELO_BLOCKSCOUT_API_URL?: string;
  BASE_BLOCKSCOUT_API_URL?: string;
  BLOCKSCOUT_API_KEY?: string;
  ANTSEED_CHANNELS_ADDRESS?: string;
  MAX_BONUS_CAP_USD?: string;
  REGULAR_BONUS_BPS?: string;
  STREAMING_BONUS_BPS?: string;
  MIN_GD_STREAMED_FOR_BONUS?: string;
}

export type RuntimeConfig = {
  reportFailure?: FailureReporter;
  ANTSEED_FUNDING_RPC_URL?: string;
  ANTSEED_FUNDING_VAULT_ADDRESS?: string;
  ANTSEED_FUNDING_OPERATOR_PRIVATE_KEY?: string;
  SLACK_WEBHOOK_URL?: string;
  /** G$ price in USD as a decimal number, e.g. 0.000115 means 1 G$ = $0.000115 */
  GD_USD_PRICE: number;
  /** Minimum accepted oracle G$/USD price before falling back to GD_USD_PRICE */
  GD_USD_PRICE_MIN?: number;
  /** Maximum accepted oracle G$/USD price before falling back to GD_USD_PRICE */
  GD_USD_PRICE_MAX?: number;
  CELO_RPC_URL?: string;
  CELO_VAULT_ADDRESS?: string;
  CELO_GD_SUPERTOKEN_ADDRESS?: string;
  CELO_GOODID_ADDRESS?: string;
  CELO_STATIC_ORACLE_ADDRESS?: string;
  CELO_USD_ADDRESS?: string;
  /** Pinned Uniswap V3 pool address queried on StaticOracle for G$/USD TWAP */
  CELO_GD_POOL_ADDRESS?: string;
  SUPERFLUID_SUBGRAPH_URL?: string;
  CELO_BLOCKSCOUT_API_URL?: string;
  BASE_BLOCKSCOUT_API_URL?: string;
  BLOCKSCOUT_API_KEY?: string;
  ANTSEED_CHANNELS_ADDRESS?: string;
  MAX_BONUS_CAP_USD: bigint;
  REGULAR_BONUS_BPS: bigint;
  STREAMING_BONUS_BPS: bigint;
  MIN_STREAM_BONUS_WEI: bigint;
};

export function configFromEnv(env: Env): RuntimeConfig {
  return {
    reportFailure: (details) => notifySlackOnFailure(env, details),
    ANTSEED_FUNDING_RPC_URL: env.ANTSEED_FUNDING_RPC_URL,
    ANTSEED_FUNDING_VAULT_ADDRESS: env.ANTSEED_FUNDING_VAULT_ADDRESS,
    ANTSEED_FUNDING_OPERATOR_PRIVATE_KEY: env.ANTSEED_FUNDING_OPERATOR_PRIVATE_KEY,
    SLACK_WEBHOOK_URL: env.SLACK_WEBHOOK_URL,
    GD_USD_PRICE: floatEnv(env.GD_USD_PRICE, 0.0001),
    GD_USD_PRICE_MIN: floatEnv(env.GD_USD_PRICE_MIN, 0.00001),
    GD_USD_PRICE_MAX: floatEnv(env.GD_USD_PRICE_MAX, 0.01),
    CELO_RPC_URL: env.CELO_RPC_URL,
    CELO_VAULT_ADDRESS: env.CELO_VAULT_ADDRESS,
    CELO_GD_SUPERTOKEN_ADDRESS: env.CELO_GD_SUPERTOKEN_ADDRESS,
    CELO_GOODID_ADDRESS: env.CELO_GOODID_ADDRESS,
    CELO_STATIC_ORACLE_ADDRESS: env.CELO_STATIC_ORACLE_ADDRESS,
    CELO_USD_ADDRESS: env.CELO_USD_ADDRESS,
    CELO_GD_POOL_ADDRESS: env.CELO_GD_POOL_ADDRESS,
    SUPERFLUID_SUBGRAPH_URL: env.SUPERFLUID_SUBGRAPH_URL,
    CELO_BLOCKSCOUT_API_URL: env.CELO_BLOCKSCOUT_API_URL,
    BASE_BLOCKSCOUT_API_URL: env.BASE_BLOCKSCOUT_API_URL,
    BLOCKSCOUT_API_KEY: env.BLOCKSCOUT_API_KEY,
    ANTSEED_CHANNELS_ADDRESS: env.ANTSEED_CHANNELS_ADDRESS,
    MAX_BONUS_CAP_USD: parseUnits(env.MAX_BONUS_CAP_USD || "100", 6),
    REGULAR_BONUS_BPS: bigintEnv(env.REGULAR_BONUS_BPS, 1_000n),
    STREAMING_BONUS_BPS: bigintEnv(env.STREAMING_BONUS_BPS, 2_000n),
    MIN_STREAM_BONUS_WEI: parseEther(env.MIN_GD_STREAMED_FOR_BONUS || "4000")
  };
}

function bigintEnv(value: string | undefined, fallback: bigint): bigint {
  if (!value) return fallback;
  return BigInt(value);
}

function floatEnv(value: string | undefined, fallback: number): number {
  if (!value) return fallback;
  const n = parseFloat(value);
  return isFinite(n) && n > 0 ? n : fallback;
}
