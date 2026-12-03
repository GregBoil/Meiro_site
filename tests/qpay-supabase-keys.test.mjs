import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { stripTypeScriptTypes } from "node:module";
import vm from "node:vm";

const source = stripTypeScriptTypes(readFileSync(
  new URL("../supabase/functions/_shared/supabase-keys.ts", import.meta.url), "utf8",
).replace(/^export /gm, ""));

test("QPay uses modern API keys and preserves user JWTs", async () => {
  const env = {
    SUPABASE_SECRET_KEYS: '{"default":"sb_secret_mock"}',
    SUPABASE_PUBLISHABLE_KEYS: '{"default":"sb_publishable_mock"}',
  };
  const requests = [];
  const { supabaseApiKey, supabaseApiFetch } = vm.runInNewContext(
    source + "\n({ supabaseApiKey, supabaseApiFetch });",
    { Deno: { env: { get: name => env[name] } }, Headers,
      fetch: async (_, init) => { requests.push(init.headers); } },
  );
  const key = supabaseApiKey("secret");
  await supabaseApiFetch("https://test.invalid", { headers: { apikey: key, Authorization: "Bearer " + key } });
  assert.equal(requests[0].get("apikey"), key);
  assert.equal(requests[0].get("authorization"), null);
  const publishable = supabaseApiKey("publishable");
  await supabaseApiFetch("https://test.invalid", { headers: { apikey: publishable, Authorization: "Bearer user.jwt" } });
  assert.equal(requests[1].get("authorization"), "Bearer user.jwt");
  delete env.SUPABASE_SECRET_KEYS;
  assert.throws(() => supabaseApiKey("secret"), /not configured/);
});
