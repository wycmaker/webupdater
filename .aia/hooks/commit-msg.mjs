// commit-msg hook (node). Same rules + output as commit-msg.ps1; data in commit-msg.rules.json (next to this file).
// Usage: node commit-msg.mjs <message-file> | --help. Exit 0 ok, 1 rule violated, 2 usage.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HELP = 'Usage: node commit-msg.mjs <message-file>\nValidates a commit message against commit-msg.rules.json. Exit 0 ok, 1 violation, 2 usage.';
const arg = process.argv[2];
if (!arg || arg === '--help' || arg === '-h') {
  process.stdout.write(HELP + '\n');
  process.exit(arg ? 0 : 2);
}
const rulesFile = path.join(path.dirname(fileURLToPath(import.meta.url)), 'commit-msg.rules.json');
let rules;
let text;
try {
  rules = JSON.parse(fs.readFileSync(rulesFile, 'utf8').replace(/^\uFEFF/, ''));
  text = fs.readFileSync(arg, 'utf8').replace(/^\uFEFF/, '');
} catch (e) {
  process.stderr.write(`commit-msg: cannot read input: ${e.message}\n`);
  process.exit(2);
}

const cp = (s) => Array.from(s).length;
const lines = text.split(/\r?\n/).filter((l) => !l.startsWith('#'));
while (lines.length && lines[lines.length - 1].trim() === '') lines.pop();
const header = lines[0] ?? '';
const out = [];
const fail = (id, detail) => out.push(`commit-msg: ${id}: ${detail}`);

if (!rules.skipPatterns.some((p) => new RegExp(p).test(header))) {
  const re = new RegExp(`^(${rules.types.join('|')})(\\([A-Za-z0-9_\\-./ ]+\\))?: (\\S.*)$`);
  const m = re.exec(header);
  if (!m) fail('title-format', `title must be <type>(<scope>)?: <summary>, type one of ${rules.types.join('|')}`);
  else {
    const len = cp(header);
    if (len > rules.maxHeader) fail('title-length', `title is ${len} chars; max ${rules.maxHeader}`);
    if (rules.titleNoTrailingPeriod && /[.\u3002]$/.test(m[3])) fail('title-period', 'summary must not end with a period');
    if (rules.titleRequiresCjk) {
      const ranges = rules.cjkRanges.map((r) => r.split('-').map((h) => parseInt(h, 16)));
      const ok = Array.from(m[3]).some((ch) => { const c = ch.codePointAt(0); return ranges.some(([a, b]) => c >= a && c <= b); });
      if (!ok) fail('title-cjk', 'summary must contain Traditional Chinese characters');
    }
  }
  if (rules.blankLineAfterTitle && lines.length > 1 && lines[1].trim() !== '') fail('blank-line', 'title and body must be separated by a blank line');
  const long = lines.slice(2).find((l) => cp(l) > rules.maxBodyLine);
  if (long !== undefined) fail('body-length', `body line is ${cp(long)} chars; max ${rules.maxBodyLine}`);
  const name = new RegExp(rules.trailer.allowedNamePattern);
  const tre = new RegExp(`^${rules.trailer.name}:\\s*(.+?)\\s*(?:<[^>]*>)?\\s*$`, 'i');
  for (const l of lines) {
    const t = tre.exec(l);
    if (t && !name.test(t[1].trim())) fail('trailer-name', `${rules.trailer.name} name must match ${rules.trailer.allowedNamePattern}`);
  }
  if (rules.sessionTrailer) {
    const sre = new RegExp(`^${rules.sessionTrailer.name}:\\s*(.*?)\\s*$`, 'i');
    const sp = new RegExp(rules.sessionTrailer.pattern);
    for (const l of lines) {
      const s = sre.exec(l);
      if (s && !sp.test(s[1])) fail('trailer-session', `${rules.sessionTrailer.name} must match ${rules.sessionTrailer.pattern}`);
    }
  }
}
if (out.length) {
  process.stderr.write(out.join('\n') + '\n');
  process.exit(1);
}
process.exit(0);
