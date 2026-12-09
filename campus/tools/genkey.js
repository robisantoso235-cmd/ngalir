'use strict';
// genkey.js - pasangan kunci P-256 untuk enroll MASQUE (PATCH /reg/{id}).
//
// Kenapa P-256 dan bukan curve25519:
//   MASQUE Cloudflare memakai mTLS; `private_key` di warp-N.json adalah EC
//   SEC1 DER (base64, awalan "MHcCAQEE...") dan `endpoint_pub_key` adalah
//   kunci server P-256. Repo unlimitedcode (internal/masque/client.go,
//   enrollNewKey) mengirim {"key_type":"secp256r1","tunnel_type":"masque"}
//   dengan key = base64(PKIX DER). Jadi enroll key memakai secp256r1,
//   sedangkan curve25519 hanya dipakai saat POST /reg (registrasi akun baru).
//
// Output satu baris JSON:
//   {"private_key":"<b64 SEC1 DER>","public_key":"<b64 SPKI DER>","public_key_pem":"..."}
const crypto = require('crypto');

const { privateKey, publicKey } = crypto.generateKeyPairSync('ec', {
  namedCurve: 'prime256v1',
});

const out = {
  private_key: privateKey.export({ type: 'sec1', format: 'der' }).toString('base64'),
  public_key: publicKey.export({ type: 'spki', format: 'der' }).toString('base64'),
  public_key_pem: publicKey.export({ type: 'spki', format: 'pem' }),
};

process.stdout.write(JSON.stringify(out));
