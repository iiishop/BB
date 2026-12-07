// Presentation only. These classifications never decide whether binding may retry.
const restrictions = new Set([
  "stale_identity",
  "stale_binding",
  "session_identity_mismatch",
  "recovery_session_required",
  "consumption_gap",
  "idempotency_conflict",
]);
export const ownerConflict = (error) =>
  error?.status === 409 &&
    (error.code === "stale_binding" || error.code === "session_identity_mismatch");

export const retryDelay = (failures) =>
  failures >= 20 ? 300_000 : Math.min(30_000, 1000 * 2 ** (failures - 1));

const diagnostics = new Set([
  ...restrictions,
  "unauthenticated",
  "unsupported_version",
  "invalid_response",
  "validation_error",
  "not_found",
  "storage_unavailable",
  "storage_busy",
  "storage_io_error",
  "migration_pending",
  "migration_in_progress",
  "schema_version_ahead",
  "server_contract_mismatch",
  "local_contract_mismatch",
  "invalid_server_readiness",
  "invalid_consumption_cursor",
  "invalid_consumption_scope",
  "invalid_operation_status",
  "journal_turn_evidence_missing",
  "operation_journal_row_expired",
  "group_receipt_expired",
  "sender_server_offline",
  "upstream_unavailable",
  "upstream_timeout",
  "network_error",
  "payload_too_large",
  "unsupported_media_type",
]);
export function diagnostic(error, fallback) {
  if (diagnostics.has(error?.code)) return error.code;
  if (error?.name === "SyntaxError") return "invalid_response";
  const cause = error?.cause;
  if (error?.name === "TypeError" && cause?.message === "bad port")
    return "client_port_restricted";
  if (cause?.code === "ECONNREFUSED") return "client_connection_refused";
  if (
    error?.name === "TimeoutError" ||
    [
      "ETIMEDOUT",
      "UND_ERR_CONNECT_TIMEOUT",
      "UND_ERR_HEADERS_TIMEOUT",
    ].includes(cause?.code)
  )
    return "client_connection_timeout";
  if (error?.name === "TypeError" && error?.message === "fetch failed")
    return "client_connection_failed";
  // Arbitrary upstream errors/messages can contain credentials or stack details.
  if (Number.isInteger(error?.status) && error.status >= 400 && error.status <= 599)
    return `client_http_${error.status}`;
  if (["EACCES", "EPERM", "ENOSPC", "EIO", "EROFS"].includes(error?.code))
    return `local_storage_${error.code.toLowerCase()}`;
  return fallback;
}
export function reportDiagnostic(ctx, category, fields) {
  const event = "bb-bridge/" + category;
  console.warn("[" + event + "] " + JSON.stringify(fields));
  ctx.emit?.(event, fields);
}
export function stoppedState(code) {
  if (restrictions.has(code)) return "blocked";
  if (
    [
      "client_port_restricted",
      "client_connection_refused",
      "client_connection_timeout",
      "client_connection_failed",
    ].includes(code)
  )
    return "connection_unavailable";
  if (code === "unauthenticated") return "login_required";
  return "stopped";
}
