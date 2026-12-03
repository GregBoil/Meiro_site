// Injected by hosted Supabase. Fail closed if the replacement key is unavailable.
export function supabaseApiKey(kind: "publishable" | "secret"): string {
  const variable = kind === "secret" ? "SUPABASE_SECRET_KEYS" : "SUPABASE_PUBLISHABLE_KEYS";
  const keys = JSON.parse(Deno.env.get(variable) ?? "{}");
  const key = keys?.default;
  if (typeof key !== "string" || !key.startsWith(`sb_${kind}_`)) {
    throw new Error(`Supabase ${kind} API key is not configured`);
  }
  return key;
}

// supabase-js also copies the API key to Authorization when no user JWT is set.
export function supabaseApiFetch(input: RequestInfo | URL, init?: RequestInit): Promise<Response> {
  const headers = new Headers(init?.headers);
  const key = headers.get("apikey");
  if (key?.startsWith("sb_") && headers.get("authorization") === `Bearer ${key}`) {
    headers.delete("authorization");
  }
  return fetch(input, { ...init, headers });
}
