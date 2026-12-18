#!/usr/bin/env python3
"""Build a signed appcast for an already packaged NearClip release."""
import argparse
import base64
import datetime
import hashlib
import os
import tempfile
import pathlib
import plistlib
import re
import subprocess
import xml.etree.ElementTree as ET

ROOT = pathlib.Path(__file__).resolve().parents[1]
SPARKLE = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
ET.register_namespace('sparkle', SPARKLE)
p = argparse.ArgumentParser()
p.add_argument('app', type=pathlib.Path)
p.add_argument('archive', type=pathlib.Path)
p.add_argument('output', type=pathlib.Path)
p.add_argument('--download-url')
p.add_argument('--notes-file', type=pathlib.Path)
p.add_argument('--test-local', action='store_true', help='Allow a loopback-only URL for an isolated update test')
a = p.parse_args()
with (a.app / 'Contents/Info.plist').open('rb') as f:
    info = plistlib.load(f)
version, build = info['CFBundleShortVersionString'], str(info['CFBundleVersion'])
if not re.fullmatch(r'\d+\.\d+\.\d+', version) or not re.fullmatch(r'\d+', build):
    raise SystemExit('Invalid release version/build')
if info['CFBundleIdentifier'] != 'dev.nearclip.mac':
    raise SystemExit('Unexpected app identifier')
subprocess.run(['codesign', '--verify', '--deep', '--strict', str(a.app)], check=True)
# Builds 108 and 109 share this macOS identity. A matching Sparkle key
# alone cannot preserve macOS permissions across a certificate rotation.
if not a.test_local:
    requirement = 'identifier "dev.nearclip.mac" and certificate root = H"625c291acbbe0e28ced7a7134a58a4f1e9ed3c3b"'
    subprocess.run(['codesign', '--verify', '--strict', '--test-requirement', '='+requirement, str(a.app)], check=True)
    designated = subprocess.check_output(['codesign', '-d', '-r-', str(a.app)], stderr=subprocess.STDOUT, text=True)
    if 'designated => '+requirement not in designated.splitlines():
        raise SystemExit('Signing requirement changed. Review macOS permission migration before publishing.')
# Do not sign metadata for one app while uploading a different archive.
def bundle_digest(path):
    digest = hashlib.sha256()
    for entry in sorted(path.rglob('*')):
        digest.update(str(entry.relative_to(path)).encode())
        if entry.is_symlink():
            digest.update(b'link:' + str(entry.readlink()).encode())
        elif entry.is_file():
            digest.update(b'file:' + hashlib.sha256(entry.read_bytes()).digest())
    return digest.digest()
with tempfile.TemporaryDirectory(prefix='nearclip-release-verify-') as temporary:
    subprocess.run(['ditto', '-x', '-k', str(a.archive), temporary], check=True)
    root_entries = [entry.name for entry in pathlib.Path(temporary).iterdir() if entry.name != '__MACOSX']
    if root_entries != ['NearClip.app']:
        raise SystemExit(f'Unexpected archive root entries: {root_entries}')
    extracted = pathlib.Path(temporary) / 'NearClip.app'
    if not extracted.is_dir() or bundle_digest(extracted) != bundle_digest(a.app):
        raise SystemExit('Archive contents do not match the validated app bundle')
    subprocess.run(['codesign', '--verify', '--deep', '--strict', str(extracted)], check=True)

vendor_root = pathlib.Path(subprocess.check_output(['bash', str(ROOT / 'scripts/fetch-sparkle.sh')], text=True).strip())
vendor = vendor_root / 'bin'
key_file = pathlib.Path(os.environ.get('SPARKLE_ED_KEY_FILE', str(pathlib.Path.home() / '.config/nearclip/sparkle-eddsa.key')))
if key_file.is_file():
    swift_derive = (
        'import CryptoKit\n'
        'import Foundation\n'
        'let p = ProcessInfo.processInfo.environment["SPARKLE_ED_KEY_FILE"]!\n'
        'let s = try String(contentsOfFile: p, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)\n'
        'guard let raw = Data(base64Encoded: s), raw.count >= 32 else { exit(2) }\n'
        'let k = try Curve25519.Signing.PrivateKey(rawRepresentation: raw.prefix(32))\n'
        'print(k.publicKey.rawRepresentation.base64EncodedString())\n'
    )
    public = subprocess.check_output(['xcrun', 'swift', '-'], input=swift_derive, text=True,
                                     env={**os.environ, 'SPARKLE_ED_KEY_FILE': str(key_file)}).strip()
else:
    public = subprocess.check_output([str(vendor / 'generate_keys'), '--account', 'dev.nearclip.updates', '-p'], text=True).strip()
if public != info['SUPublicEDKey']:
    raise SystemExit('Signing key does not match the public key in the app')
url = a.download_url or f'https://github.com/iyk2h/nearclip/releases/download/v{version}-build{build}/{a.archive.name}'
from urllib.parse import urlsplit
parsed = urlsplit(url)
lower_url = url.lower()
has_traversal = '..' in parsed.path.split('/') or '%2e%2e' in lower_url
valid = (not has_traversal and parsed.scheme == 'https' and parsed.netloc == 'github.com'
         and parsed.path.startswith('/iyk2h/nearclip/releases/download/') and not parsed.query and not parsed.fragment)
if a.test_local:
    valid = valid or (parsed.scheme == 'http' and parsed.hostname == '127.0.0.1')
if not valid:
    raise SystemExit('Unexpected download URL')
sign = [str(vendor / 'sign_update'), '--ed-key-file', str(key_file)] if key_file.is_file() else [str(vendor / 'sign_update'), '--account', 'dev.nearclip.updates']
signature = subprocess.check_output(sign + ['-p', str(a.archive)], text=True).strip()
if len(base64.b64decode(signature, validate=True)) != 64:
    raise SystemExit('Invalid archive signature')
root = ET.Element('rss', {'version': '2.0'})
channel = ET.SubElement(root, 'channel')
ET.SubElement(channel, 'title').text = 'NearClip updates'
ET.SubElement(channel, 'link').text = 'https://github.com/iyk2h/nearclip/releases'
ET.SubElement(channel, 'description').text = 'Signed NearClip beta updates for macOS.'
ET.SubElement(channel, f'{{{SPARKLE}}}bundleIdentifier').text = 'dev.nearclip.mac'
item = ET.SubElement(channel, 'item')
ET.SubElement(item, 'title').text = f'NearClip {version} · build {build} beta'
ET.SubElement(item, 'pubDate').text = datetime.datetime.now(datetime.timezone.utc).strftime('%a, %d %b %Y %H:%M:%S +0000')
ET.SubElement(item, f'{{{SPARKLE}}}version').text = build
ET.SubElement(item, f'{{{SPARKLE}}}shortVersionString').text = f'{version} (build {build})'
ET.SubElement(item, f'{{{SPARKLE}}}minimumSystemVersion').text = info['LSMinimumSystemVersion']
description = 'Update within NearClip, then restart. Pairing and settings are kept. Input sharing remains experimental.'
if a.notes_file and a.notes_file.is_file():
    note_text = a.notes_file.read_text(encoding='utf-8').strip()
    if note_text:
        description = note_text
ET.SubElement(item, 'description').text = description
ET.SubElement(item, 'enclosure', {'url': url, f'{{{SPARKLE}}}edSignature': signature, 'length': str(a.archive.stat().st_size), 'type': 'application/octet-stream'})
a.output.parent.mkdir(parents=True, exist_ok=True)
ET.indent(root)
ET.ElementTree(root).write(a.output, encoding='utf-8', xml_declaration=True)
subprocess.run(sign + [str(a.output)], check=True)
subprocess.run(sign + ['--verify', str(a.output)], check=True)
subprocess.run(sign + ['--verify', str(a.archive), signature], check=True)
print(f'Prepared signed feed for {version} build {build}: {a.output}')
