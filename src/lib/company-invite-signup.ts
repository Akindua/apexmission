export const COMPANY_INVITE_HANDOFF_KEY = "company_invite_handoff";

export function isCompanyInviteHandoff(value: unknown): value is string {
  return typeof value === "string" && /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(value);
}
