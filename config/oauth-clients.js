// Writes the OAuth client configuration Firefox needs.
//
// FxA ships the Firefox OAuth clients and the Sync scope in
// config/dev.json. Their redirect URIs point at http://localhost:3030;
// this script rewrites them to the public content server and gives every
// public client a fresh secret that nobody knows (Firefox uses PKCE).
//
// Run from packages/fxa-auth-server/dist/packages/fxa-auth-server, before
// gen_keys.js and bin/key_server.js. The output file is read through
// CONFIG_FILES.

'use strict';

const crypto = require('crypto');
const fs = require('fs');

const CLIENT_IDS = [
  '5882386c6d801776', // Firefox desktop
  'a2270f727f45f648', // Firefox for Android
  '1b1a3e44c54fbb58', // Firefox for iOS
  '3c49430b43dfba77', // Android Components Reference Browser
  'ea3ca969f8c6bb0d', // Firefox Accounts
  '98e6508e88680e1a', // Firefox Accounts settings
];
const SYNC_SCOPE = 'https://identity.mozilla.com/apps/oldsync';
const CONTENT_URL = (process.env.CONTENT_SERVER_URL || '').replace(/\/$/, '');
if (!CONTENT_URL) {
  console.error('CONTENT_SERVER_URL is not set');
  process.exit(1);
}

const dev = JSON.parse(fs.readFileSync('config/dev.json', 'utf8'));
const clients = dev.oauthServer.clients
  .filter((c) => CLIENT_IDS.includes(c.id))
  .map(({ hashedSecret, hashedSecretPrevious, ...client }) => ({
    ...client,
    hashedSecret: crypto.createHash('sha256').update(crypto.randomBytes(32)).digest('hex'),
    redirectUri: client.redirectUri.split('http://localhost:3030').join(CONTENT_URL),
  }));

const missing = CLIENT_IDS.filter((id) => !clients.some((c) => c.id === id));
if (missing.length) {
  console.error(`OAuth clients missing from config/dev.json: ${missing.join(', ')}`);
  process.exit(1);
}
const notPublic = clients.filter((c) => !c.publicClient);
if (notPublic.length) {
  console.error(`Expected public clients only: ${notPublic.map((c) => c.id).join(', ')}`);
  process.exit(1);
}

const scopes = dev.oauthServer.scopes.filter(
  (s) => s.scope === SYNC_SCOPE && s.hasScopedKeys
);
if (scopes.length !== 1) {
  console.error(`The Sync scope with keys is missing from config/dev.json`);
  process.exit(1);
}

const config = { oauthServer: { clients, scopes } };

// The auth server uses MFA JWTs to protect password/email/2FA changes after a
// fresh confirmation. Derive a stable key from the OAuth secret unless the
// operator supplied one.
if (!process.env.MFA__JWT__KEY) {
  const secret = process.env.OAUTH_SERVER_SECRET_KEY || '';
  if (!secret) {
    console.error('OAUTH_SERVER_SECRET_KEY is not set');
    process.exit(1);
  }
  config.mfa = {
    jwt: {
      secretKey: crypto
        .createHmac('sha256', secret)
        .update('firefox-sync mfa.jwt.secretKey')
        .digest('hex'),
    },
  };
}

// STARTTLS policy for the mailer. Empty means "require it when a password is
// sent and the connection is not implicit TLS".
const rawRequireTLS = (process.env.FXA_SMTP_REQUIRE_TLS || '').trim().toLowerCase();
let requireTLS;
if (rawRequireTLS) {
  if (['1', 'true', 'yes', 'on'].includes(rawRequireTLS)) requireTLS = true;
  else if (['0', 'false', 'no', 'off'].includes(rawRequireTLS)) requireTLS = false;
  else {
    console.error(`FXA_SMTP_REQUIRE_TLS must be true, false or empty, not ${JSON.stringify(rawRequireTLS)}`);
    process.exit(1);
  }
} else {
  const hasPassword = Boolean(process.env.SMTP_USER && process.env.SMTP_PASS);
  const implicitTLS = (process.env.SMTP_SECURE || '').trim().toLowerCase() === 'true';
  const insecureAuth = ['1', 'true', 'yes', 'on'].includes(
    (process.env.SMTP_INSECURE_AUTH || '').trim().toLowerCase()
  );
  requireTLS = hasPassword && !implicitTLS && !insecureAuth;
}
if (requireTLS) config.smtp = { requireTLS: true };

const output = process.argv[2];
if (!output) {
  console.error('usage: oauth-clients.js <output.json>');
  process.exit(1);
}
fs.writeFileSync(output, JSON.stringify(config, null, 2), { mode: 0o600 });
fs.chmodSync(output, 0o600);
console.log(`Wrote ${clients.length} OAuth clients and the Sync scope for ${CONTENT_URL}`);
