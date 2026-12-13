// Prepares the FxA content server:
//
// - writes the settings that can only come from a config file (the session
//   cookie secret) to the file named by the first argument
// - points the accounts pages' asset URLs from Mozilla's CDN to this
//   deployment, which serves the same files. Without this the pages load from
//   Mozilla (or stay blank if the CDN build differs).

'use strict';

const fs = require('fs');
const path = require('path');

const output = process.argv[2];
if (!output) {
  console.error('usage: content-server.js <config.json>');
  process.exit(1);
}
fs.writeFileSync(
  output,
  JSON.stringify({ client_sessions: { secret: process.env.CONTENT_SESSION_SECRET } }, null, 2)
);

const CDN = 'https://cdn.accounts.firefox.com';
const publicUrl = (process.env.PUBLIC_URL || '').replace(/\/$/, '');
if (!publicUrl) {
  console.error('PUBLIC_URL is not set');
  process.exit(1);
}

let rewritten = 0;
(function walk(dir) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const file = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      walk(file);
    } else if (/\.(html|js|css|json|map)$/.test(entry.name)) {
      const content = fs.readFileSync(file, 'utf8');
      if (content.includes(CDN)) {
        fs.writeFileSync(file, content.split(CDN).join(publicUrl));
        rewritten++;
      }
    }
  }
})('dist/settings/prod');

console.log(`Pointed ${rewritten} settings files from ${CDN} to ${publicUrl}`);
