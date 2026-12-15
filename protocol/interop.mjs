// Deterministic test vector only. Never use fixture keys or nonces for live sessions.
import { createHash, hkdfSync, createCipheriv } from 'node:crypto'
import { readFileSync, writeFileSync } from 'node:fs'
import { strict as assert } from 'node:assert'

const json = value => Buffer.from(JSON.stringify(value))
const b64 = bytes => bytes.toString('base64')
const key = Buffer.from(Array.from({length: 32}, (_, i) => i))
const hello = (n, name) => ({
  device: '00000000-0000-4000-8000-00000000000' + n,
  name, nonce: b64(Buffer.alloc(32, n)), version: 1
})
const sender = hello(1, 'Desktop / 테스트')
const recipient = hello(2, 'Mobile')
const transcript = [sender, recipient].map(h => JSON.stringify(h).replaceAll('/', '\\/')).join('')
const salt = createHash('sha256').update('NearClip session v1' + transcript).digest()
const aes = hkdfSync('sha256', key, salt, Buffer.from('NearClip sender:' + sender.device), 32)
const id = '00000000-0000-4000-8000-000000000003'
const payload = Buffer.from([0, 127, 128, 255])
const header = json({file: {id, offset: 0, dragImage: false}})
const prefix = Buffer.alloc(11)
prefix.writeBigUInt64BE(3n, 1)
prefix.writeUInt16BE(header.length, 9)
const offer = {kind:'offer', id, name:'한글.bin', size:4, bulk:true, resumable:true}
const frames = [
  json({sequence:1, kind:'ready', clock:0, features:['files-v1','binary-bulk-v1','file-resume-v1']}),
  json({sequence:2, kind:'feature', data:b64(json({file:offer}))}),
  Buffer.concat([prefix, header, payload]),
  json({sequence:4, kind:'feature', data:b64(json({file:{kind:'finish', id, digest:createHash('sha256').update(payload).digest('base64')}}))})
].map((plain, i) => {
  const iv = Buffer.alloc(12, i + 1)
  const cipher = createCipheriv('aes-256-gcm', aes, iv)
  const body = Buffer.concat([iv, cipher.update(plain), cipher.final(), cipher.getAuthTag()])
  const length = Buffer.alloc(4)
  length.writeUInt32BE(body.length)
  return b64(Buffer.concat([length, body]))
})
const vector = {sender, recipient, key:b64(key), frames}
const path = new URL('file-v1.json', import.meta.url)
if (process.argv.includes('--write')) writeFileSync(path, JSON.stringify(vector, null, 2) + '\n')
else assert.deepEqual(JSON.parse(readFileSync(path)), vector)
