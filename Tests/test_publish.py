import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('publish',Path(__file__).resolve().parents[1]/'scripts/publish-downloads.py')
p = importlib.util.module_from_spec(spec)
spec.loader.exec_module(p)


class Publishing(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.pub = root = Path(temp.name)
        self.dist = root/'dist'
        self.dist.mkdir()
        (root/'updates').mkdir()
        (root/'android').mkdir()
        (root/'android/AndroidManifest.xml').write_text('<manifest xmlns:android="http://schemas.android.com/apk/res/android" android:versionCode="9" android:versionName="0.9"/>')
        (root/'Info.plist').write_bytes(p.plistlib.dumps(dict(CFBundleVersion='108',CFBundleShortVersionString='0.5.3')))
        ctx = patch.object(p,'ROOT',root)
        ctx.start()
        self.addCleanup(ctx.stop)

    def test_wrong_tags(self):
        for tag in ('android-v0.8','v0.5.3-build107','v0.5.2-build108','android-v0.9/other'):
            with self.assertRaises(SystemExit):
                p.version(tag)

    def test_mac(self):
        tag = 'v0.5.3-build108'
        for name in ('README.md','README.ko.md'):
            (self.pub/name).write_text(p.BASE+'v0.5.2-build107/NearClip-0.5.2-build107-macOS.dmg')
        files = [self.dist/('NearClip-0.5.3-build108-macOS.'+ext) for ext in ('dmg','zip')]
        for f in files:
            f.write_bytes(b'fixture')
        (self.dist/'SHA256SUMS.txt').write_text(''.join(p.digest(f)+'  '+f.name+'\n' for f in files))
        feed = f'<rss xmlns:sparkle="{p.SP[1:-1]}"><item><sparkle:version>108</sparkle:version><enclosure url="{p.BASE}{tag}/{files[1].name}" sparkle:edSignature="test"/></item></rss><!-- sparkle-signatures: test -->'
        (self.pub/'updates/appcast.xml').write_text(feed.replace('108','107'))
        (self.dist/'appcast.xml').write_text(feed)
        p.prepare(tag,self.dist,self.pub)
        for name in ('README.md','README.ko.md'):
            self.assertEqual((self.pub/name).read_text(),p.BASE+tag+'/'+files[0].name)
        self.assertEqual((self.pub/'updates/appcast.xml').read_text(),feed)
        with self.assertRaises(SystemExit):
            p.prepare(tag,self.dist,self.pub)

    def test_android(self):
        (self.dist/p.APK).write_bytes(b'apk')
        files = p.prepare('android-v0.9',self.dist,self.pub)
        self.assertEqual(files[0].read_text(),files[1].read_text())
        self.assertEqual(json.loads((self.pub/'updates/android.json').read_text())['versionCode'],9)
        with self.assertRaises(SystemExit):
            p.prepare('android-v0.9',self.dist,self.pub)

    def test_corruption(self):
        f = self.dist/p.APK
        f.write_bytes(b'bad')
        with self.assertRaises(SystemExit):
            p.verify_assets(dict(assets=[dict(name=p.APK,state='uploaded',digest='sha256:bad')]),[f])

    def test_android_rollback(self):
        files = [self.dist/'SHA256SUMS.txt', self.dist/p.APK]
        orig = {}
        for i,f in enumerate(files):
            f.write_bytes(b'new')
            orig[i] = f.name
        assets = dict(orig)
        def upload(*args):
            for i,f in enumerate(args[6:]):
                assets[i+2] = f.name
        def get(tag):
            return dict(assets=[dict(id=i,name=n,state='uploaded',digest='sha256:'+p.digest(files[0])) for i,n in assets.items()])
        def rename(path,*args):
            name = args[-1][5:]
            if name==p.APK and path.endswith('/3'):
                raise RuntimeError('simulated upload failure')
            assets[int(path.split('/')[-1])] = name
        with patch.object(p,'release',get), patch.object(p,'api',rename), patch.object(p,'run',upload):
            with self.assertRaises(RuntimeError):
                p.publish_android(files)
        for i,n in orig.items():
            self.assertEqual(assets[i],n)


if __name__ == '__main__':
    unittest.main()
