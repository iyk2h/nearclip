#!/usr/bin/env python3
"""Publish signed artifacts from trusted tag builds to the public download repository."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import time
import xml.etree.ElementTree as ET

REPO = 'iyk2h/nearclip-releases'
ROOT = Path(__file__).resolve().parents[1]
APK = 'NearClip-Android.apk'
ANDROID = 'android-preview'
BASE = f'https://github.com/{REPO}/releases/download/'
SP = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def run(*args, cwd=None):
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


def version(tag):
    if tag.startswith('android-v'):
        manifest = ET.parse(ROOT / 'android/AndroidManifest.xml').getroot()
        ns = '{http://schemas.android.com/apk/res/android}'
        name, number = manifest.get(ns+'versionName'), int(manifest.get(ns+'versionCode'))
        require(re.fullmatch(r'\d+(?:\.\d+)+', name) and tag == 'android-v'+name, 'Tag must match Android versionName')
        return 'android', name, number
    info = plistlib.loads((ROOT / 'Info.plist').read_bytes())
    name, number = info['CFBundleShortVersionString'], int(info['CFBundleVersion'])
    require(re.fullmatch(r'v\d+\.\d+\.\d+-build\d+', tag) and tag == f'v{name}-build{number}', 'Tag must match Info.plist')
    return 'mac', name, number


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def api(path, *args):
    return json.loads(run('gh', 'api', f'repos/{REPO}/'+path, *args) or 'null')


def release(tag):
    return api('releases/tags/'+tag)


def verify_assets(rel, files):
    actual = {a['name']: a.get('digest') for a in rel['assets'] if a['state'] == 'uploaded'}
    for file in files:
        require(actual.get(file.name) == 'sha256:'+digest(file), 'Remote digest mismatch: '+file.name)


def publish_mac(tag, files):
    # Never overwrite an existing version. A retry can finish a matching draft.
    found = json.loads(run('gh','release','list','-R',REPO,'--limit','100','--json','tagName,isDraft'))
    existing = next((r for r in found if r['tagName'] == tag), None)
    if not existing:
        run('gh','release','create',tag,'-R',REPO,'--draft','--prerelease','--title','NearClip '+tag,
            '--notes','macOS beta. Download the DMG for a new installation. The ZIP is for in-app updates.')
    if not existing or existing['isDraft']:
        rel = json.loads(run('gh','release','view',tag,'-R',REPO,'--json','databaseId'))
        rid = str(rel['databaseId'])
        draft = api('releases/'+rid)
        require(draft['draft'], 'Release is no longer a draft')
        run('gh','release','upload',tag,'-R',REPO,*files,'--clobber')
        verify_assets(api('releases/'+rid), files)
        api('releases/'+rid,'-X','PATCH','-F','draft=false','-F','prerelease=true')
    verify_assets(release(tag), files)


def publish_android(files):
    # Stage all files before swapping names. Keep old assets until the new set verifies.
    rel = release(ANDROID)
    old = {a['name']: a for a in rel['assets']}
    prefix = 'stage-'+str(time.time_ns())+'-'
    def rename(asset, name):
        api('releases/assets/'+str(asset['id']),'-X','PATCH','-f','name='+name)
    with tempfile.TemporaryDirectory() as tmp:
        staged = []
        for f in files:
            p = Path(tmp)/(prefix+f.name)
            p.write_bytes(f.read_bytes())
            staged.append(p)
        run('gh','release','upload',ANDROID,'-R',REPO,*staged)
        uploaded = release(ANDROID)
        verify_assets(uploaded, staged)
    by_name = {a['name']:a for a in uploaded['assets']}
    undo = []
    try:
        for f in files:
            name = f.name
            if name in old:
                rename(old[name],prefix+'previous-'+name)
                undo.append((old[name],name))
            new = by_name[prefix+name]
            rename(new,name)
            undo.append((new,prefix+name))
        verify_assets(release(ANDROID),files)
    except BaseException:
        for asset,name in reversed(undo):
            rename(asset,name)
        raise
    for f in files:
        if f.name in old:
            api('releases/assets/'+str(old[f.name]['id']),'-X','DELETE')


def prepare(tag, dist, public):
    platform, name, number = version(tag)
    if platform == 'mac':
        feed = public/'updates/appcast.xml'
        old = int(ET.parse(feed).findtext('.//item/'+SP+'version'))
        require(number > old, 'Mac build must increase')
        files = [dist/f'NearClip-{name}-build{number}-macOS.{ext}' for ext in ('dmg','zip')]
        new = dist/'appcast.xml'
        item = ET.parse(new).find('.//item')
        require(item.findtext(SP+'version') == str(number) and
                item.find('enclosure').get('url') == BASE+tag+'/'+files[1].name and
                item.find('enclosure').get(SP+'edSignature') and b'<!-- sparkle-signatures:' in new.read_bytes(),
                'Signed feed does not match release')
        sums = dist/'SHA256SUMS.txt'
        require(sums.read_text().splitlines() == [digest(f)+'  '+f.name for f in files], 'Mac checksum mismatch')
        files.append(sums)
        feed.write_bytes(new.read_bytes())
        for filename in ('README.md','README.ko.md'):
            path = public/filename
            text,count = re.subn(re.escape(BASE)+r'v[\d.]+-build\d+/NearClip-[\d.]+-build\d+-macOS\.dmg',
                                 BASE+tag+'/'+files[0].name,path.read_text())
            require(count == 1,'Expected one Mac download in '+filename)
            path.write_text(text)
    else:
        meta = public/'updates/android.json'
        old = json.loads(meta.read_text())['versionCode'] if meta.exists() else 8
        require(number > old, 'Android versionCode must increase')
        apk = dist/APK
        sha = digest(apk)
        meta.write_text(json.dumps(dict(versionCode=number,versionName=name,sha256=sha,url=BASE+ANDROID+'/'+APK),indent=2)+'\n')
        files = [dist/'SHA256SUMS.txt',dist/(APK+'.sha256'),apk]
        for f in files[:2]:
            f.write_text(sha+'  '+APK+'\n')
    return files


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('tag')
    parser.add_argument('--dist',type=Path)
    parser.add_argument('--publish',action='store_true')
    args = parser.parse_args()
    platform, _, _ = version(args.tag)
    if not args.dist:
        require(not args.publish,'Missing artifact directory')
        return
    if args.publish:
        os.environ['GH_TOKEN'] = ''.join(os.environ.get('GH_TOKEN','').split())
        require(os.environ.get('GH_TOKEN'), 'Set NEARCLIP_RELEASES_TOKEN with Contents write on '+REPO)
        require(os.environ.get('GITHUB_REF') == 'refs/tags/'+args.tag and os.environ.get('GITHUB_EVENT_NAME') == 'push', 'Tag push required')
    with tempfile.TemporaryDirectory() as tmp:
        public = Path(tmp)/'public'
        run('git','clone','--depth=1','--branch','main','https://github.com/'+REPO+'.git',public)
        files = prepare(args.tag,args.dist.resolve(),public)
        run('git','add','README.md','README.ko.md','updates',cwd=public)
        run('git','-c','user.name=github-actions[bot]','-c','user.email=41898282+github-actions[bot]@users.noreply.github.com',
            'commit','-m','Publish '+args.tag,cwd=public)
        if not args.publish:
            return
        if platform == 'mac':
            publish_mac(args.tag,files)
        else:
            publish_android(files)
        run('git','-c','credential.helper=','-c','credential.helper=!gh auth git-credential','push','origin','HEAD:main',cwd=public)
        print('Published',args.tag)


if __name__ == '__main__':
    main()
