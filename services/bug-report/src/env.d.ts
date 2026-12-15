interface Env {
  REPORTS: R2Bucket;
  LEDGER: DurableObjectNamespace<import("./ledger.ts").Ledger>;
  PER_MINUTE: RateLimit;
  EMAIL: SendEmail;
  MAX_REPORTS_PER_DAY: number;
  MAX_BYTES_PER_DAY: number;
  MAX_REPORTS_PER_NETWORK_PER_DAY: number;
  MAX_ATTEMPTS_PER_DAY: number;
  MAX_ATTEMPTS_PER_NETWORK_PER_DAY: number;
  MAX_LARGE_UPLOADS_PER_DAY: number;
  /** Secrets, so either may be missing until DEPLOY.md's step for them is done. */
  MAIL_TO?: string;
  MAIL_FROM?: string;
}
