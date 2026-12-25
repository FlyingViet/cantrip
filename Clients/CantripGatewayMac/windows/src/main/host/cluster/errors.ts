// Cluster errors carry an HTTP status so routes and the CLI report them the same way.
export class ClusterError extends Error {
  constructor(
    readonly code: string,
    message: string,
    readonly status = 400,
    /** For logs: what went wrong underneath. */
    cause?: unknown,
  ) {
    super(message, cause === undefined ? undefined : { cause });
  }
}
