#!/usr/bin/env node
/**
 * Verify iOS Runner.app / IPA includes chat-bar iconfont.
 * Missing font shows boxed "?" on voice / emoji / add buttons.
 *
 * Usage:
 *   node tool/verify-ios-iconfont.js build/ios/iphoneos/Runner.app
 *   node tool/verify-ios-iconfont.js build/ios/Runner-unsigned-prod.ipa
 */
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');

const FAMILY = 'iconfont';
const TTF_NAME = 'iconfont.ttf';

function fail(msg) {
  console.error('[verify-ios-iconfont] FAIL: ' + msg);
  process.exit(1);
}

function ok(msg) {
  console.log('[verify-ios-iconfont] OK: ' + msg);
}

function findFlutterAssetsRoot(appRoot) {
  const candidates = [
    path.join(appRoot, 'Frameworks', 'App.framework', 'flutter_assets'),
    path.join(appRoot, 'flutter_assets'),
  ];
  for (const p of candidates) {
    if (fs.existsSync(path.join(p, 'FontManifest.json'))) return p;
  }
  return null;
}

function assertIconfontInFlutterAssets(flutterAssets) {
  const manifestPath = path.join(flutterAssets, 'FontManifest.json');
  if (!fs.existsSync(manifestPath)) {
    fail('missing FontManifest.json: ' + manifestPath);
  }

  let manifest;
  try {
    manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  } catch (e) {
    fail('FontManifest.json parse error: ' + e.message);
  }

  if (!Array.isArray(manifest)) {
    fail('FontManifest.json must be an array');
  }

  const entry = manifest.find((f) => f && f.family === FAMILY);
  if (!entry) {
    fail('FontManifest.json missing family="' + FAMILY + '"');
  }

  const fonts = Array.isArray(entry.fonts) ? entry.fonts : [];
  const assetRel = fonts.map((f) => f && f.asset).find(Boolean);
  if (!assetRel) {
    fail('family="' + FAMILY + '" has no asset path');
  }

  const ttfPath = path.join(flutterAssets, assetRel);
  if (!fs.existsSync(ttfPath)) {
    fail('font file missing: ' + ttfPath);
  }

  const size = fs.statSync(ttfPath).size;
  if (size < 1024) {
    fail('font file too small (' + size + ' bytes): ' + ttfPath);
  }

  if (!path.basename(ttfPath).toLowerCase().includes('iconfont')) {
    console.warn(
      '[verify-ios-iconfont] WARN: asset name is not ' +
        TTF_NAME +
        ': ' +
        assetRel,
    );
  }

  ok('family=' + FAMILY + ', asset=' + assetRel + ', size=' + size);
}

function extractIpaToTemp(ipaPath) {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'verify-iconfont-'));
  const payloadDir = path.join(tmp, 'Payload');
  try {
    execFileSync('unzip', ['-q', ipaPath, '-d', tmp], { stdio: 'inherit' });
  } catch (e) {
    fail('unzip IPA failed: ' + e.message);
  }
  if (!fs.existsSync(payloadDir)) {
    fail('IPA has no Payload: ' + ipaPath);
  }
  const apps = fs
    .readdirSync(payloadDir)
    .filter((n) => n.endsWith('.app'))
    .map((n) => path.join(payloadDir, n));
  if (apps.length === 0) {
    fail('IPA Payload has no .app: ' + ipaPath);
  }
  return { tmp: tmp, appRoot: apps[0] };
}

function rmrf(p) {
  fs.rmSync(p, { recursive: true, force: true });
}

function main() {
  const target = process.argv[2];
  if (!target) {
    fail(
      'pass Runner.app or .ipa path\n' +
        '  node tool/verify-ios-iconfont.js build/ios/iphoneos/Runner.app',
    );
  }

  const abs = path.resolve(target);
  if (!fs.existsSync(abs)) {
    fail('path not found: ' + abs);
  }

  let appRoot = abs;
  let tmp = null;
  const stat = fs.statSync(abs);

  if (stat.isFile() && abs.toLowerCase().endsWith('.ipa')) {
    const extracted = extractIpaToTemp(abs);
    tmp = extracted.tmp;
    appRoot = extracted.appRoot;
    ok('extracted IPA -> ' + appRoot);
  } else if (!stat.isDirectory() || !abs.endsWith('.app')) {
    fail('target must be .app dir or .ipa file: ' + abs);
  }

  try {
    const flutterAssets = findFlutterAssetsRoot(appRoot);
    if (!flutterAssets) {
      fail(
        'flutter_assets/FontManifest.json not found (App.framework missing?): ' +
          appRoot,
      );
    }
    ok('flutter_assets=' + flutterAssets);
    assertIconfontInFlutterAssets(flutterAssets);
    ok('iconfont check passed');
  } finally {
    if (tmp) rmrf(tmp);
  }
}

main();
