// Writes dashboard/config.js at deploy time from environment variables.
import { writeFileSync } from 'node:fs';

const url = process.env.SUPABASE_URL;
const key = process.env.SUPABASE_ANON_KEY || process.env.SUPABASE_PUBLISHABLE_KEY;

if (!url || !key) {
  console.error('Set SUPABASE_URL and SUPABASE_ANON_KEY (or SUPABASE_PUBLISHABLE_KEY).');
  process.exit(1);
}

// This file is public. Refuse a secret or service_role key.
const role = key.split('.').length === 3
  ? JSON.parse(Buffer.from(key.split('.')[1], 'base64url').toString()).role
  : null;
if (key.startsWith('sb_secret_') || role === 'service_role') {
  console.error('That is a secret key. Use the anon or publishable key.');
  process.exit(1);
}

writeFileSync('dashboard/config.js',
  `const SUPABASE_URL = ${JSON.stringify(url)};\nconst SUPABASE_ANON_KEY = ${JSON.stringify(key)};\n`);
console.log('Wrote dashboard/config.js');
